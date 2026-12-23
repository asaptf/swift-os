// SPDX-License-Identifier: Apache-2.0
// mmapdemo.swift — native Swift `/bin/mmapdemo` for swift-os (Track B demo).
//
// Exercises the mmap/munmap/mprotect syscalls and the W^X invariant end to end:
//
//   B1 — anonymous mmap: map a writable buffer, fill it with a byte pattern,
//        read it back (and confirm a fresh anonymous page reads as 0 first),
//        then munmap it.
//
//   B2 — mprotect + W^X, the JIT pattern: mmap a page RW, write a tiny AArch64
//        function into it (`mov w0,#42; ret`), mprotect the page RW -> RX, then
//        call it through a function pointer and check it returns 42. Finally
//        assert the two things W^X must forbid: mmap RWX fails, and mprotect to
//        RWX on a live mapping fails.
//
//   Shared faults — several threads touch the same fresh pages of a file mapping
//        at the same moment. Every page must be filled once, with the right bytes.
//
// `mmapdemo write-ro fresh|loaded` writes to a read-only file page, before or after
// it was loaded, and must die of SIGSEGV.
//
// Each check prints a single `mmapdemo: <TAG> ...` line the test script greps.

private let PROT_R = Int32(SWIFTOS_PROT_READ)
private let PROT_W = Int32(SWIFTOS_PROT_WRITE)
private let PROT_X = Int32(SWIFTOS_PROT_EXEC)

private func say(_ s: StaticString) {
    s.withUTF8Buffer { b in _ = swiftos_write(1, b.baseAddress, UInt(b.count)) }
}

private func printUInt(_ v: UInt) {
    if v >= 10 { printUInt(v / 10) }
    swiftos_putc(UInt8(0x30 + (v % 10)))
}

// ---- B1: anonymous mmap read/write/zero -----------------------------------

private func b1AnonMmap() -> Bool {
    let len: UInt = 8192 // two pages, to cross a page boundary
    let base = swiftos_mmap(len, PROT_R | PROT_W)
    if base == 0 {
        say("mmapdemo: B1-FAIL mmap returned 0\n")
        return false
    }
    let buf = UnsafeMutablePointer<UInt8>(bitPattern: UInt(base))!

    // Anonymous memory must read as 0 before we touch it.
    var preZero = true
    for i in 0..<Int(len) where buf[i] != 0 { preZero = false; break }
    if !preZero {
        say("mmapdemo: B1-FAIL fresh mapping not zero-filled\n")
        _ = swiftos_munmap(base, len)
        return false
    }

    // Write a position-dependent pattern, then read it back.
    for i in 0..<Int(len) { buf[i] = UInt8((i * 37 + 11) & 0xff) }
    var ok = true
    for i in 0..<Int(len) where buf[i] != UInt8((i * 37 + 11) & 0xff) { ok = false; break }
    if !ok {
        say("mmapdemo: B1-FAIL pattern readback mismatch\n")
        _ = swiftos_munmap(base, len)
        return false
    }

    if swiftos_munmap(base, len) != 0 {
        say("mmapdemo: B1-FAIL munmap returned error\n")
        return false
    }
    say("mmapdemo: B1-OK anon mmap zero+write+read+munmap\n")
    return true
}

// ---- B2: the JIT pattern + W^X --------------------------------------------

// `mov w0, #42 ; ret`, little-endian AArch64 (4 bytes each).
private let jitCode: [UInt8] = [0x40, 0x05, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6]

private func b2JitAndWx() -> Bool {
    var ok = true

    // 1) mmap RW, write the function bytes.
    let len: UInt = 4096
    let base = swiftos_mmap(len, PROT_R | PROT_W)
    if base == 0 {
        say("mmapdemo: B2-FAIL mmap RW returned 0\n")
        return false
    }
    let code = UnsafeMutablePointer<UInt8>(bitPattern: UInt(base))!
    for i in 0..<jitCode.count { code[i] = jitCode[i] }

    // 2) mprotect RW -> RX. This must succeed (W^X allows RX).
    if swiftos_mprotect(base, len, PROT_R | PROT_X) != 0 {
        say("mmapdemo: B2-FAIL mprotect RW->RX rejected\n")
        _ = swiftos_munmap(base, len)
        return false
    }

    // 3) Call the freshly-executable code through a function pointer.
    let fn = unsafeBitCast(UnsafeRawPointer(bitPattern: UInt(base))!,
                           to: (@convention(c) () -> Int32).self)
    let r = fn()
    if r == 42 {
        say("mmapdemo: B2-OK jit RW->RX call returned 42\n")
    } else {
        say("mmapdemo: B2-FAIL jit call returned ")
        printUInt(UInt(bitPattern: Int(r)))
        swiftos_putc(0x0A)
        ok = false
    }

    // 4) W^X: mprotect of a live mapping to RWX must fail.
    if swiftos_mprotect(base, len, PROT_R | PROT_W | PROT_X) == 0 {
        say("mmapdemo: B2-FAIL mprotect ->RWX was allowed (W^X breach)\n")
        ok = false
    } else {
        say("mmapdemo: WX-OK mprotect ->RWX rejected\n")
    }

    _ = swiftos_munmap(base, len)

    // 5) W^X: mmap RWX must fail (return 0, no mapping handed out).
    let rwx = swiftos_mmap(len, PROT_R | PROT_W | PROT_X)
    if rwx != 0 {
        say("mmapdemo: B2-FAIL mmap RWX was allowed (W^X breach)\n")
        _ = swiftos_munmap(rwx, len)
        ok = false
    } else {
        say("mmapdemo: WX-OK mmap RWX rejected\n")
    }

    return ok
}

// ---- I6: munmap of a file-backed mapping drops its demand-page VMA ---------
// The mmap cursor hands a munmap'd bottom region back to the next mmap, so a
// stale file VMA would demand-fill the NEW mapping from the OLD file's disk
// extent. Regression: map /etc/motd, munmap, map /etc/hostname into the reused
// VA — the content must be hostname's. Then recycle mmap_file+munmap more times
// than the per-process VMA table has slots (8) to prove slots are freed.

private func readPrefix(_ path: StaticString, _ out: UnsafeMutablePointer<UInt8>, _ n: Int) -> Int {
    let cpath = UnsafeRawPointer(path.utf8Start).assumingMemoryBound(to: CChar.self)
    let fd = swiftos_open(cpath, 0)
    if fd < 0 { return -1 }
    let r = swiftos_read(fd, out, UInt(n))
    _ = swiftos_close(fd)
    return Int(r)
}

private func mmapFile(_ path: StaticString) -> (UInt, UInt) {
    let cpath = UnsafeRawPointer(path.utf8Start).assumingMemoryBound(to: CChar.self)
    var mode: UInt32 = 0, uid: UInt32 = 0, gid: UInt32 = 0, nlink: UInt32 = 0
    var size: UInt = 0, mtime: UInt = 0
    if swiftos_stat(cpath, &mode, &uid, &gid, &nlink, &size, &mtime) != 0 { return (0, 0) }
    let fd = swiftos_open(cpath, 0)
    if fd < 0 { return (0, 0) }
    let base = swiftos_mmap_file(fd, size, PROT_R)
    _ = swiftos_close(fd)
    return (base, size)
}

private func i6FileMunmap() -> Bool {
    var expect = [UInt8](repeating: 0, count: 8)
    var ok = true

    // 1) motd via mmap_file matches motd via read().
    let motdLen = readPrefix("/etc/motd", &expect, 8)
    if motdLen <= 0 { say("mmapdemo: I6-FAIL cannot read /etc/motd\n"); return false }
    let (mBase, mSize) = mmapFile("/etc/motd")
    if mBase == 0 { say("mmapdemo: I6-FAIL mmap_file(/etc/motd) failed\n"); return false }
    let mPtr = UnsafePointer<UInt8>(bitPattern: UInt(mBase))!
    for i in 0..<motdLen where mPtr[i] != expect[i] { ok = false }
    if !ok { say("mmapdemo: I6-FAIL mmap_file content != read content\n"); return false }
    _ = swiftos_munmap(mBase, mSize)

    // 2) hostname mapped into the recycled VA must show hostname bytes, not
    //    stale motd bytes demand-filled through a surviving VMA.
    let hostLen = readPrefix("/etc/hostname", &expect, 8)
    if hostLen <= 0 { say("mmapdemo: I6-FAIL cannot read /etc/hostname\n"); return false }
    let (hBase, hSize) = mmapFile("/etc/hostname")
    if hBase == 0 { say("mmapdemo: I6-FAIL mmap_file(/etc/hostname) failed\n"); return false }
    let hPtr = UnsafePointer<UInt8>(bitPattern: UInt(hBase))!
    for i in 0..<hostLen where hPtr[i] != expect[i] { ok = false }
    _ = swiftos_munmap(hBase, hSize)
    if !ok { say("mmapdemo: I6-FAIL stale VMA served old file content\n"); return false }
    say("mmapdemo: I6-OK file munmap drops stale VMA\n")

    // 3) Slot recycling: more map/unmap cycles than the 8-slot VMA table.
    var cycles = 0
    while cycles < 12 {
        let (base, size) = mmapFile("/etc/motd")
        if base == 0 {
            say("mmapdemo: I6-FAIL vma slots exhausted at cycle ")
            printUInt(UInt(cycles)); say("\n")
            return false
        }
        // Touch the first byte so the mapping actually demand-faults.
        if UnsafePointer<UInt8>(bitPattern: UInt(base))![0] == 0xFF { say("") }
        _ = swiftos_munmap(base, size)
        cycles += 1
    }
    say("mmapdemo: I6-OK file vma slots recycled\n")
    return true
}

// ---- shared faults: threads touching the same fresh file pages -------------
// Four threads read one new file mapping at once: two from the first page and two
// from the middle, so there are always faults on the same page and faults on
// different pages in flight. Checked: the bytes, that the resident set grew by the
// size of the file exactly, and that repeating it uses up no memory.

private let faultThreads = 4
private let faultRounds = 8
private let pageBytes: UInt = 4096
private let faultStackBytes: UInt = 64 * 1024

private var faultRound: UInt32 = 0    // goes up by one per round; futex
private var faultArrived: UInt32 = 0  // spin barrier, so that all start together
private var faultDone: UInt32 = 0     // futex
private var faultBadPages: UInt32 = 0
private var faultStop = false
private var faultBase: UInt = 0
private var faultCopy: UInt = 0       // the same file, read with read()
private var faultSize: UInt = 0

private func readMappedPages(_ thread: Int) {
    withUnsafeMutablePointer(to: &faultArrived) { p in
        _ = swiftos_atomic_add(p, 1)
        while swiftos_atomic_load(p) < UInt32(faultThreads) {}
    }
    let pages = (faultSize + pageBytes - 1) / pageBytes
    let start = thread < faultThreads / 2 ? 0 : pages / 2
    var bad: UInt32 = 0
    for i in 0..<pages {
        let page = (start + i) % pages
        let offset = page * pageBytes
        // The last page is zero-filled past the end of the file; so is the copy.
        let mapped = UnsafePointer<UInt64>(bitPattern: faultBase + offset)!
        let copy = UnsafePointer<UInt64>(bitPattern: faultCopy + offset)!
        for w in 0..<Int(pageBytes / 8) where mapped[w] != copy[w] { bad += 1; break }
    }
    withUnsafeMutablePointer(to: &faultBadPages) { p in _ = swiftos_atomic_add(p, bad) }
}

@_cdecl("mmapdemo_fault_worker")
func faultWorker(_ arg: UInt) {
    var lastRound: UInt32 = 0
    while true {
        withUnsafeMutablePointer(to: &faultRound) { p in
            while swiftos_atomic_load(p) == lastRound {
                _ = swiftos_futex(p, SWIFTOS_FUTEX_WAIT, lastRound)
            }
        }
        lastRound &+= 1
        if faultStop { swiftos_thread_exit() }
        readMappedPages(Int(arg))
        withUnsafeMutablePointer(to: &faultDone) { p in
            _ = swiftos_atomic_add(p, 1)
            _ = swiftos_futex(p, SWIFTOS_FUTEX_WAKE, 1)
        }
    }
}

private func startFaultRound() {
    withUnsafeMutablePointer(to: &faultRound) { p in
        _ = swiftos_atomic_add(p, 1)
        _ = swiftos_futex(p, SWIFTOS_FUTEX_WAKE, UInt32(faultThreads))
    }
}

private func residentPages() -> UInt {
    let me = UInt32(truncatingIfNeeded: swiftos_getpid())
    let n = swiftos_top_refresh()
    var i: Int32 = 0
    while i < n {
        if swiftos_top_pid(i) == me { return swiftos_top_res_bytes(i) / pageBytes }
        i += 1
    }
    return 0
}

private func freePages() -> UInt {
    _ = swiftos_sysinfo_refresh()
    return swiftos_sys_mem_free() / pageBytes
}

private func sharedFileFaults() -> Bool {
    let path: StaticString = "/bin/busybox"
    let (probe, size) = mmapFile(path)
    if probe == 0 { say("mmapdemo: FAULTS-FAIL cannot map /bin/busybox\n"); return false }
    _ = swiftos_munmap(probe, size)
    faultSize = size
    let pages = (size + pageBytes - 1) / pageBytes

    faultCopy = swiftos_mmap(size, PROT_R | PROT_W)
    if faultCopy == 0 { say("mmapdemo: FAULTS-FAIL no memory\n"); return false }
    let fd = swiftos_open(UnsafeRawPointer(path.utf8Start).assumingMemoryBound(to: CChar.self), 0)
    var got: UInt = 0
    while fd >= 0 && got < size {
        let r = swiftos_read(fd, UnsafeMutablePointer<UInt8>(bitPattern: faultCopy + got)!, size - got)
        if r <= 0 { break }
        got += UInt(r)
    }
    _ = swiftos_close(fd)
    if got != size { say("mmapdemo: FAULTS-FAIL cannot read /bin/busybox\n"); return false }

    let entry = UInt(bitPattern: unsafeBitCast(faultWorker as (@convention(c) (UInt) -> Void),
                                               to: UnsafeRawPointer.self))
    for t in 1..<faultThreads {
        let stack = swiftos_mmap(faultStackBytes, PROT_R | PROT_W)
        if stack == 0 || swiftos_thread_create(entry, UInt(t), stack + faultStackBytes) < 0 {
            say("mmapdemo: FAULTS-FAIL cannot start threads\n")
            return false
        }
    }

    var ok = true
    var freeAfterFirst: UInt = 0
    _ = residentPages() // the first call allocates its table
    for round in 0..<faultRounds {
        (faultBase, _) = mmapFile(path)
        if faultBase == 0 { say("mmapdemo: FAULTS-FAIL mmap_file failed\n"); ok = false; break }
        let before = residentPages()
        faultArrived = 0
        faultDone = 0
        startFaultRound()
        readMappedPages(0)
        withUnsafeMutablePointer(to: &faultDone) { p in
            while true {
                let done = swiftos_atomic_load(p)
                if done == UInt32(faultThreads - 1) { break }
                _ = swiftos_futex(p, SWIFTOS_FUTEX_WAIT, done)
            }
        }
        let grown = residentPages() - before
        if grown != pages {
            say("mmapdemo: FAULTS-FAIL resident set grew by "); printUInt(grown)
            say(" pages, expected "); printUInt(pages); say("\n")
            ok = false
        }
        // Let the workers go to sleep: munmap does not flush the TLB of a CPU that
        // only a sibling thread runs on, and the next round reuses these addresses.
        swiftos_nanosleep(0, 30_000_000)
        _ = swiftos_munmap(faultBase, size)
        if round == 0 { freeAfterFirst = freePages() } // page tables exist from now on
    }
    if faultBadPages != 0 {
        say("mmapdemo: FAULTS-FAIL wrong content in "); printUInt(UInt(faultBadPages)); say(" pages\n")
        ok = false
    }
    // Other processes may take a few pages meanwhile.
    let freeAtEnd = freePages()
    if freeAtEnd + 8 < freeAfterFirst {
        say("mmapdemo: FAULTS-FAIL lost "); printUInt(freeAfterFirst - freeAtEnd); say(" pages of memory\n")
        ok = false
    }

    faultStop = true
    startFaultRound()
    swiftos_nanosleep(0, 100_000_000) // the threads must be gone before the process exits
    if ok { say("mmapdemo: FAULTS-OK threads share fresh file pages\n") }
    return ok
}

// Writes to a read-only file page. Only returns if the kernel let it.
private func writeReadOnlyPage(loadFirst: Bool) {
    let (base, _) = mmapFile("/etc/motd")
    if base == 0 { say("mmapdemo: WRITE-RO cannot map /etc/motd\n"); return }
    let p = UnsafeMutablePointer<UInt8>(bitPattern: base)!
    if loadFirst && p[0] == 0 { say("mmapdemo: /etc/motd starts with a zero byte\n") }
    say(loadFirst ? "mmapdemo: WRITE-RO loaded page\n" : "mmapdemo: WRITE-RO fresh page\n")
    p[0] = 0x58
    say("mmapdemo: WRITE-RO breach, the write went through\n")
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    if argc == 3, let mode = argv?[2] {
        writeReadOnlyPage(loadFirst: mode[0] == 0x6C) // 'l'oaded
        return 0
    }
    var ok = b1AnonMmap()
    if !b2JitAndWx() { ok = false }
    if !i6FileMunmap() { ok = false }
    if !sharedFileFaults() { ok = false }
    say(ok ? "mmapdemo: ALL-OK\n" : "mmapdemo: FAILED\n")
    return ok ? 0 : 1
}
