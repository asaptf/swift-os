// SPDX-License-Identifier: Apache-2.0
// usercopyprobe.swift — user memory that changes while a syscall works on it.
//
// The kernel checks a user buffer and copies later. Each mode lets a second thread
// change the mapping in between:
//
//   munmap  a thread sleeps in read() on an empty pipe. The other one unmaps the
//           buffer and then fills the pipe. read() has to fail with an errno, and the
//           next read() has to find the data. Then the same with a pty.
//   fork    the same, but the other thread forks, which makes the buffer copy-on-write
//           again. read() has to deliver the data, and the child must not see it.
//   read    read() of 64 KiB from /dev/zero, while the buffer changes between read-only
//           and read-write all the time.
//   small   the same with 8 bytes, so the time between check and copy is minimal.
//   file    the same with a file in the base image and one in /tmp. Whatever read()
//           says it delivered must match the file.
//   write   write() to a pipe and to a file, while the buffer is mapped and unmapped.
//
// `munmap` and `fork` need no second CPU and no luck. The others are races and run
// for a number of seconds (default 10).
//
// Prints `usercopyprobe: <MODE>-OK` and exits with 0, or says what went wrong and
// exits with 1. A kernel with the defect panics instead.
//
// usage: usercopyprobe munmap|fork|read|small|file|write [SECONDS]

private let PROT_R = Int32(SWIFTOS_PROT_READ)
private let PROT_RW = Int32(SWIFTOS_PROT_READ) | Int32(SWIFTOS_PROT_WRITE)
private let pageBytes: UInt = 4096
private let stackBytes: UInt = 64 * 1024
private let bigBytes: UInt = 64 * 1024
private let pipeBytes: UInt = 1000 // fits into an empty pipe, which holds 1023
private let O_RDWR_CREATE: Int32 = 2 | 0x40 // userland/lib/fs.h

private typealias Entry = @convention(c) (UInt) -> Void

// Shared by the two threads.
private var area: UInt = 0
private var pipeRead: Int32 = -1
private var pipeWrite: Int32 = -1
private var stop: UInt32 = 0
private var stopped: UInt32 = 0
private var flips: UInt32 = 0
private var slot: UInt32 = 0    // page of `area` that is mapped now, for `write`

private func say(_ s: StaticString) {
    s.withUTF8Buffer { b in _ = swiftos_write(1, b.baseAddress, UInt(b.count)) }
}

private func printInt(_ v: Int) {
    if v < 0 { swiftos_putc(0x2D) }
    let m = v.magnitude
    if m >= 10 { printInt(Int(m / 10)) }
    swiftos_putc(UInt8(0x30 + m % 10))
}

private func bytes(_ va: UInt) -> UnsafeMutablePointer<UInt8> { UnsafeMutablePointer(bitPattern: va)! }

private func startThread(_ entry: Entry) -> Bool {
    let stack = swiftos_mmap(stackBytes, PROT_RW)
    if stack == 0 { return false }
    let pc = UInt(bitPattern: unsafeBitCast(entry, to: UnsafeRawPointer.self))
    return swiftos_thread_create(pc, 0, stack + stackBytes) > 0
}

private func finishThread() {
    swiftos_atomic_store(&stopped, 1)
    swiftos_thread_exit()
}

// The kernel deals new threads out to the CPUs in turn, so a helper may share the CPU
// of the main thread and never race with it. Such a helper is told to leave.
private var beat: UInt32 = 0
private var verdict: UInt32 = 0 // 0: wait, 1: race, 2: leave

/// Called first by the helper of a race. False if it has to leave.
private func helperMayRace() -> Bool {
    while swiftos_atomic_load(&verdict) == 0 { _ = swiftos_atomic_add(&beat, 1) }
    return swiftos_atomic_load(&verdict) == 1
}

private func startRacingThread(_ entry: Entry) -> Bool {
    for attempt in 0..<8 {
        swiftos_atomic_store(&verdict, 0)
        swiftos_atomic_store(&stopped, 0)
        let first = swiftos_atomic_load(&beat)
        if !startThread(entry) { return false }
        while swiftos_atomic_load(&beat) == first { swiftos_nanosleep(0, 1_000_000) }
        // On another CPU the counter moves all the time, on this one once per tick.
        var changes = 0
        var last = swiftos_atomic_load(&beat)
        for _ in 0..<200_000 {
            let now = swiftos_atomic_load(&beat)
            if now != last { changes += 1; last = now }
        }
        if changes > 1000 || attempt == 7 {
            if changes <= 1000 { say("usercopyprobe: both threads share one CPU\n") }
            swiftos_atomic_store(&verdict, 1)
            return true
        }
        swiftos_atomic_store(&verdict, 2)
        while swiftos_atomic_load(&stopped) == 0 { swiftos_nanosleep(0, 1_000_000) }
    }
    return false
}

private func openPipe() -> Bool {
    var fds: (Int32, Int32) = (-1, -1)
    let rc = withUnsafeMutableBytes(of: &fds) {
        swiftos_pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self))
    }
    pipeRead = fds.0
    pipeWrite = fds.1
    return rc == 0
}

/// A pty in the place of the pipe: what the master writes, the slave reads.
private func openPty() -> Bool { swiftos_openpty(&pipeWrite, &pipeRead) == 0 }

private func openFile(_ path: StaticString, _ flags: Int32) -> Int32 {
    swiftos_open(UnsafeRawPointer(path.utf8Start).assumingMemoryBound(to: CChar.self), flags)
}

// ---- munmap, fork: the reader sleeps with a checked buffer -------------------

private var readResult = 0

@_cdecl("usercopyprobe_reader")
func reader(_ arg: UInt) {
    readResult = swiftos_read(pipeRead, bytes(area), 8)
    finishThread()
}

/// Run once with a pipe or a pty that has just been opened.
private func sleepingReader(_ forks: Bool) -> Bool {
    area = swiftos_mmap(pageBytes, PROT_RW)
    if area == 0 { say("usercopyprobe: setup failed\n"); return false }
    bytes(area)[0] = 0x55
    swiftos_atomic_store(&stopped, 0)
    if !startThread(reader) { say("usercopyprobe: setup failed\n"); return false }
    swiftos_nanosleep(0, 300_000_000) // the thread sleeps in read() by now

    var pid: Int32 = -1
    if forks {
        pid = swiftos_fork()
        if pid == 0 {
            // Holds the page shared until the parent's read() is through.
            swiftos_nanosleep(0, 600_000_000)
            return bytes(area)[0] == 0x55
        }
        if pid < 0 { say("usercopyprobe: fork failed\n"); return false }
    } else if swiftos_munmap(area, pageBytes) != 0 {
        say("usercopyprobe: munmap failed\n"); return false
    }
    var data: UInt64 = 0x0A41_4141_4141_4141 // a line, because a pty delivers lines
    _ = swiftos_write(pipeWrite, &data, 8)
    while swiftos_atomic_load(&stopped) == 0 { swiftos_nanosleep(0, 10_000_000) }
    say("usercopyprobe: read returned "); printInt(readResult); say("\n")
    if !forks {
        var again: UInt64 = 0
        if readResult >= 0 { return false }
        if swiftos_read(pipeRead, &again, 8) == 8 && again == data { return true }
        say("usercopyprobe: the failed read() lost the data\n")
        return false
    }

    var status: Int32 = 0
    if swiftos_waitpid(pid, &status) < 0 || status != 0 {
        say("usercopyprobe: the child sees data read after the fork\n"); return false
    }
    return readResult == 8 && bytes(area)[0] == 0x41 && bytes(area)[7] == 0x0A
}

// ---- read, small, file, write: races -----------------------------------------------

@_cdecl("usercopyprobe_protector")
func protector(_ arg: UInt) {
    if !helperMayRace() { finishThread() }
    while swiftos_atomic_load(&stop) == 0 {
        if swiftos_mprotect(area, bigBytes, PROT_R) != 0
            || swiftos_mprotect(area, bigBytes, PROT_RW) != 0 {
            say("usercopyprobe: mprotect failed\n"); break
        }
        flips &+= 1
    }
    finishThread()
}

@_cdecl("usercopyprobe_mapper")
func mapper(_ arg: UInt) {
    if !helperMayRace() { finishThread() }
    while swiftos_atomic_load(&stop) == 0 {
        let base = swiftos_mmap(pageBytes, PROT_RW)
        if base == 0 { say("usercopyprobe: mmap failed\n"); break }
        swiftos_atomic_store(&slot, UInt32(base / pageBytes))
        for _ in 0..<(flips & 1023) { _ = swiftos_atomic_load(&stop) }
        if swiftos_munmap(base, pageBytes) != 0 { say("usercopyprobe: munmap failed\n"); break }
        flips &+= 1
    }
    finishThread()
}

private func report(_ good: UInt, _ refused: UInt) {
    say("usercopyprobe: "); printInt(Int(good)); say(" copies, ")
    printInt(Int(refused)); say(" refused, "); printInt(Int(flips)); say(" flips\n")
}

private func stopHelper() {
    swiftos_atomic_store(&stop, 1)
    while swiftos_atomic_load(&stopped) == 0 { swiftos_nanosleep(0, 1_000_000) }
}

private func readRace(_ count: UInt, _ seconds: UInt) -> Bool {
    let fd = openFile("/dev/zero", 0)
    area = swiftos_mmap(bigBytes, PROT_RW)
    if fd < 0 || area == 0 || !startRacingThread(protector) { say("usercopyprobe: setup failed\n"); return false }
    var good: UInt = 0, refused: UInt = 0
    let end = swiftos_time() + seconds
    while swiftos_time() < end {
        for _ in 0..<64 {
            if swiftos_read(fd, bytes(area), count) == Int(count) { good += 1 } else { refused += 1 }
        }
    }
    stopHelper()
    report(good, refused)
    return good > 0
}

private func fileRace(_ seconds: UInt) -> Bool {
    let base = openFile("/bin/busybox", 0)
    let tmp = openFile("/tmp/usercopyprobe", O_RDWR_CREATE)
    let model = swiftos_mmap(bigBytes, PROT_RW)
    area = swiftos_mmap(bigBytes, PROT_RW)
    if base < 0 || tmp < 0 || model == 0 || area == 0
        || swiftos_read(base, bytes(model), bigBytes) != Int(bigBytes)
        || swiftos_write(tmp, bytes(model), bigBytes) != Int(bigBytes)
        || !startRacingThread(protector) { say("usercopyprobe: setup failed\n"); return false }
    var good: UInt = 0, refused: UInt = 0
    let end = swiftos_time() + seconds
    while swiftos_time() < end {
        for i in 0..<16 {
            let fd = i & 1 == 0 ? base : tmp
            _ = swiftos_lseek(fd, 0, 0)
            let got = swiftos_read(fd, bytes(area), bigBytes)
            if got == Int(bigBytes) { good += 1 } else { refused += 1 }
            for j in stride(from: 0, to: max(got, 0), by: 61) where bytes(area)[j] != bytes(model)[j] {
                say("usercopyprobe: read() delivered wrong data\n"); return false
            }
            if got > 0 && swiftos_lseek(fd, 0, 1) != got {
                say("usercopyprobe: the file offset does not match read()\n"); return false
            }
        }
    }
    stopHelper()
    report(good, refused)
    return good > 0
}

private func writeRace(_ seconds: UInt) -> Bool {
    let sink = swiftos_mmap(pageBytes, PROT_RW)
    let tmp = openFile("/tmp/usercopyprobe", O_RDWR_CREATE)
    if sink == 0 || tmp < 0 || !openPipe() || !startRacingThread(mapper) {
        say("usercopyprobe: setup failed\n"); return false
    }
    while swiftos_atomic_load(&slot) == 0 { swiftos_nanosleep(0, 1_000_000) }
    var good: UInt = 0, refused: UInt = 0
    let end = swiftos_time() + seconds
    while swiftos_time() < end {
        for _ in 0..<64 {
            _ = swiftos_lseek(tmp, 0, 0)
            _ = swiftos_write(tmp, bytes(UInt(swiftos_atomic_load(&slot)) * pageBytes), pageBytes)
            let n = swiftos_write(pipeWrite, bytes(UInt(swiftos_atomic_load(&slot)) * pageBytes), pipeBytes)
            if n <= 0 { refused += 1; continue }
            good += 1
            var left = n
            while left > 0 {
                let got = swiftos_read(pipeRead, bytes(sink), pipeBytes)
                if got <= 0 { say("usercopyprobe: the pipe lost data\n"); return false }
                left -= got
            }
        }
    }
    stopHelper()
    report(good, refused)
    return good > 0
}

private func number(_ p: UnsafeMutablePointer<CChar>?) -> UInt {
    var v: UInt = 0
    var i = 0
    while let p = p, i < 4, p[i] >= 0x30, p[i] <= 0x39 { v = v * 10 + UInt(p[i] - 0x30); i += 1 }
    return v == 0 ? 10 : v
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    let parent = swiftos_getpid()
    let seconds = argc > 2 ? number(argv?[2]) : 10
    let name: StaticString
    let ok: Bool
    switch argc > 1 ? argv?[1]?[0] ?? 0 : 0 {
    case 0x6D: name = "MUNMAP"
        ok = openPipe() && sleepingReader(false) && openPty() && sleepingReader(false)
    case 0x66 where argv?[1]?[1] == 0x69: name = "FILE"; ok = fileRace(seconds)
    case 0x66: name = "FORK"; ok = openPipe() && sleepingReader(true)
    case 0x72: name = "READ"; ok = readRace(bigBytes, seconds)
    case 0x73: name = "SMALL"; ok = readRace(8, seconds)
    case 0x77: name = "WRITE"; ok = writeRace(seconds)
    default:
        say("usage: usercopyprobe munmap|fork|read|small|file|write [SECONDS]\n")
        return 2
    }
    if swiftos_getpid() != parent { return ok ? 0 : 1 } // the child of `fork`
    say("usercopyprobe: "); say(name); say(ok ? "-OK\n" : "-FAIL\n")
    return ok ? 0 : 1
}
