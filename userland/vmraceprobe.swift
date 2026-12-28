// SPDX-License-Identifier: Apache-2.0
// vmraceprobe.swift — regression probe for memory and process syscalls on several CPUs.
//
// Each mode provokes one way in which the threads of a process, or two processes,
// used to disturb each other when they changed mappings on different CPUs:
//
//   shootdown  four processes map and unmap at the same time, each in one thread.
//              Two TLB flushes that start together must both succeed.
//   stale      a thread keeps using a page that the main thread write-protects or
//              unmaps. The next access must fault, although the main thread never ran
//              on the CPU of that thread.
//   arena      four threads of one process use mmap, mprotect, munmap, file mappings
//              and sbrk at once. No two may get the same memory, and the resident
//              count must be exact at the end.
//   cow        four threads write to the same page right after fork(). Every write
//              must survive, and the child must not see any of them.
//   fork       the main thread forks while the others write. The child must not see
//              anything they write after that.
//   kill       a process is killed while its threads compute. They must have ended
//              when its parent gets to know of its death.
//   slots      four threads fork, and then create threads, at the same time. Every
//              new process and thread must get an id of its own and run.
//   exec       a process with computing threads replaces its image. The threads must
//              have ended when the new image starts. An exec by a thread other than
//              the main one must fail and change nothing.
//   remote     a thread on another CPU kills a process without threads, which is
//              running or going to sleep at that moment. It must die of the signal, and
//              so must a child that is killed before it has run.
//   orphans    processes end just while another CPU reaps their parent. The kernel must
//              reap every one of them.
//   load       four threads start two different programs at the same time, with spawn
//              and with fork and exec. Each must get the program it asked for.
//   member     programs are started in a cell. A program must be confined to the
//              cell from its first instruction on.
//   destroy    a cell is destroyed while a program starts in it. The program must not
//              run outside of the cell instead, and the cell must stay while it runs.
//   setuid     a setuid program is started. It must have the rights of its owner
//              from its first instruction on.
//   turns      twice as many threads as CPUs compute without a system call. Each must
//              get to run, so the threads of one CPU have to take turns.
//   pipe       a thread closes the pipe that another one is blocked reading from. The
//              read must still get the next byte, and only then is the pipe closed.
//
// Prints `vmraceprobe: <MODE>-OK` and exits with 0, or says what went wrong and exits
// with 1. With one CPU most modes pass trivially; tests/vm_race_test.sh uses four.

private let PROT_R = Int32(SWIFTOS_PROT_READ)
private let PROT_W = Int32(SWIFTOS_PROT_WRITE)
private let pageBytes: UInt = 4096
private let stackBytes: UInt = 64 * 1024
private let workers = 4
private let segv: Int32 = 11
private let term: Int32 = 15

private typealias Entry = @convention(c) (UInt) -> Void
private typealias Word = UnsafeMutablePointer<UInt32>

// Shared by the threads of one process.
private var arrived: UInt32 = 0  // spin barrier
private var done: UInt32 = 0     // futex: threads that finished
private var bad: UInt32 = 0      // failures seen by the threads
private var go: UInt32 = 0
private var round: UInt32 = 0    // futex: goes up by one per round
private var stop: UInt32 = 0
private var area: UInt = 0

private func say(_ s: StaticString) {
    s.withUTF8Buffer { b in _ = swiftos_write(1, b.baseAddress, UInt(b.count)) }
}

private func printUInt(_ v: UInt) {
    if v >= 10 { printUInt(v / 10) }
    swiftos_putc(UInt8(0x30 + (v % 10)))
}

private func word(_ va: UInt) -> UnsafeMutablePointer<UInt> { UnsafeMutablePointer(bitPattern: va)! }

private func startThread(_ entry: Entry, _ arg: UInt) -> Bool { startThreadId(entry, arg) > 0 }

/// The id of the new thread, or a value below 1.
private func startThreadId(_ entry: Entry, _ arg: UInt) -> Int32 {
    let stack = swiftos_mmap(stackBytes, PROT_R | PROT_W)
    if stack == 0 { return -1 }
    let pc = UInt(bitPattern: unsafeBitCast(entry, to: UnsafeRawPointer.self))
    return swiftos_thread_create(pc, arg, stack + stackBytes)
}

private func finishThread() {
    _ = swiftos_atomic_add(&done, 1)
    _ = swiftos_futex(&done, SWIFTOS_FUTEX_WAKE, 1)
}

private func waitDone(_ count: Int) {
    while true {
        let seen = swiftos_atomic_load(&done)
        if seen >= UInt32(count) { return }
        _ = swiftos_futex(&done, SWIFTOS_FUTEX_WAIT, seen)
    }
}

private func openPipe(_ fds: inout (Int32, Int32)) -> Bool {
    let rc = withUnsafeMutableBytes(of: &fds) {
        swiftos_pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self))
    }
    if rc != 0 { say("vmraceprobe: no pipe\n") }
    return rc == 0
}

/// Spin until `count` threads in all have come here.
private func meet(_ count: Int) {
    _ = swiftos_atomic_add(&arrived, 1)
    while swiftos_atomic_load(&arrived) < UInt32(count) {}
}

// ---- shootdown ---------------------------------------------------------------

@_cdecl("vmraceprobe_map_worker")
func mapWorker(_ arg: UInt) {
    for i in 0..<UInt(300) {
        let base = swiftos_mmap(4 * pageBytes, PROT_R | PROT_W)
        if base == 0 { say("vmraceprobe: mmap failed\n"); bad = 1; break }
        for p in 0..<UInt(4) { word(base + p * pageBytes).pointee = i }
        if swiftos_munmap(base, 4 * pageBytes) != 0 { say("vmraceprobe: munmap failed\n"); bad = 1; break }
    }
    finishThread()
    swiftos_thread_exit()
}

private func shootdown() -> Bool {
    for _ in 0..<workers {
        let pid = swiftos_fork()
        if pid < 0 { say("vmraceprobe: fork failed\n"); return false }
        if pid == 0 {
            if !startThread(mapWorker, 0) { return false }
            waitDone(1)
            return bad == 0
        }
    }
    var ok = true
    for _ in 0..<workers {
        var status: Int32 = 0
        if swiftos_waitpid(-1, &status) < 0 || status != 0 { ok = false }
    }
    return ok
}

// ---- stale -------------------------------------------------------------------

@_cdecl("vmraceprobe_stale_worker")
func staleWorker(_ unmapped: UInt) {
    let p = word(area)
    var sum: UInt = 0
    // Touch the page all the time, so that this CPU has it in its TLB.
    while swiftos_atomic_load(&go) == 0 {
        if unmapped != 0 { sum &+= swiftosRead(p) } else { swiftosWrite(p, sum) }
        swiftos_atomic_store(&arrived, 1)
    }
    if unmapped != 0 { sum &+= swiftosRead(p) } else { swiftosWrite(p, sum) }
    swiftos_atomic_store(&bad, 1) // must not get here
    while true { swiftos_nanosleep(1, 0) }
}

// Accesses the compiler must not drop, move or merge.
@inline(never) private func swiftosRead(_ p: UnsafeMutablePointer<UInt>) -> UInt {
    UInt(swiftos_atomic_load(UnsafeMutableRawPointer(p).assumingMemoryBound(to: UInt32.self)))
}
@inline(never) private func swiftosWrite(_ p: UnsafeMutablePointer<UInt>, _ v: UInt) {
    swiftos_atomic_store(UnsafeMutableRawPointer(p).assumingMemoryBound(to: UInt32.self),
                         UInt32(truncatingIfNeeded: v))
}

/// Runs in a child, which has to die of SIGSEGV. Returns only if it does not.
private func staleChild(_ unmapped: Bool) {
    area = swiftos_mmap(pageBytes, PROT_R | PROT_W)
    if area == 0 || !startThread(staleWorker, unmapped ? 1 : 0) { return }
    while swiftos_atomic_load(&arrived) == 0 { swiftos_nanosleep(0, 1_000_000) }
    let rc = unmapped ? swiftos_munmap(area, pageBytes) : swiftos_mprotect(area, pageBytes, PROT_R)
    swiftos_atomic_store(&go, 1)
    if rc != 0 { say("vmraceprobe: munmap or mprotect failed\n"); return }
    for _ in 0..<100 {
        swiftos_nanosleep(0, 10_000_000)
        if swiftos_atomic_load(&bad) != 0 { return }
    }
}

private func stale() -> Bool {
    var breaches: UInt = 0
    let rounds = 8 // the thread lands on each CPU twice
    for i in 0..<rounds {
        let unmapped = i >= rounds / 2
        let pid = swiftos_fork()
        if pid < 0 { say("vmraceprobe: fork failed\n"); return false }
        if pid == 0 { staleChild(unmapped); return false }
        var status: Int32 = 0
        if swiftos_waitpid(pid, &status) < 0 || (status & 0x7f) != segv { breaches += 1 }
    }
    if breaches != 0 {
        say("vmraceprobe: page still usable after munmap or mprotect, times: ")
        printUInt(breaches); say("\n")
    }
    return breaches == 0
}

// ---- arena -------------------------------------------------------------------

private let arenaRounds: UInt = 150
private var motd: UInt = 0 // the first 8 bytes of /etc/motd

private func mapMotd() -> UInt {
    let path: StaticString = "/etc/motd"
    let fd = swiftos_open(UnsafeRawPointer(path.utf8Start).assumingMemoryBound(to: CChar.self), 0)
    if fd < 0 { return 0 }
    let base = swiftos_mmap_file(fd, 8, PROT_R)
    _ = swiftos_close(fd)
    return base
}

private func arenaFail(_ s: StaticString) {
    say(s)
    _ = swiftos_atomic_add(&bad, 1)
}

private func arenaRound(_ me: UInt, _ i: UInt) -> Bool {
    let pages = 1 + (i * 7 + me * 3) % 6
    let tag = (me + 1) << 32 | i << 8
    let base = swiftos_mmap(pages * pageBytes, PROT_R | PROT_W)
    if base == 0 { arenaFail("vmraceprobe: mmap failed\n"); return false }
    for p in 0..<pages {
        if word(base + p * pageBytes).pointee != 0 { arenaFail("vmraceprobe: new page is not zero\n"); return false }
        word(base + p * pageBytes).pointee = tag + p
    }
    let file = mapMotd()
    if file == 0 { arenaFail("vmraceprobe: mmap_file failed\n"); return false }
    if word(file).pointee != motd { arenaFail("vmraceprobe: wrong file content\n"); return false }
    if swiftos_munmap(file, 8) != 0 { arenaFail("vmraceprobe: munmap of a file failed\n"); return false }
    if swiftos_mprotect(base, pageBytes, PROT_R) != 0 || word(base).pointee != tag
        || swiftos_mprotect(base, pageBytes, PROT_R | PROT_W) != 0 {
        arenaFail("vmraceprobe: mprotect failed\n"); return false
    }
    for p in 0..<pages where word(base + p * pageBytes).pointee != tag + p {
        arenaFail("vmraceprobe: another thread wrote to this mapping\n"); return false
    }
    if swiftos_munmap(base, pages * pageBytes) != 0 { arenaFail("vmraceprobe: munmap failed\n"); return false }
    return true
}

@_cdecl("vmraceprobe_arena_worker")
func arenaWorker(_ me: UInt) {
    meet(workers)
    // Heap pages of this thread, linked through their first word.
    var last: UInt = 0
    for i in 0..<arenaRounds {
        let heap = swiftos_sbrk(Int(pageBytes))
        if heap == UInt.max { arenaFail("vmraceprobe: sbrk failed\n"); break }
        word(heap).pointee = last
        word(heap + 8).pointee = me
        last = heap
        if !arenaRound(me, i) { break }
    }
    var links: UInt = 0
    while last != 0 && links <= arenaRounds {
        if word(last + 8).pointee != me { arenaFail("vmraceprobe: two threads got the same heap page\n"); break }
        last = word(last).pointee
        links += 1
    }
    finishThread()
    swiftos_thread_exit()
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

private func arena() -> Bool {
    let file = mapMotd()
    if file == 0 { say("vmraceprobe: cannot map /etc/motd\n"); return false }
    motd = word(file).pointee
    _ = swiftos_munmap(file, 8)
    _ = residentPages() // the first call allocates its table
    let before = residentPages()
    for t in 0..<workers where !startThread(arenaWorker, UInt(t)) {
        say("vmraceprobe: cannot start threads\n"); return false
    }
    waitDone(workers)
    let expected = before + UInt(workers) * (arenaRounds + stackBytes / pageBytes)
    let after = residentPages()
    if bad == 0 && after != expected {
        say("vmraceprobe: resident pages "); printUInt(after)
        say(", expected "); printUInt(expected); say("\n")
        return false
    }
    return bad == 0
}

// ---- cow ---------------------------------------------------------------------

private let cowPages = 32
private let cowRounds = 10
private let pattern: UInt = 0x5157_4F53
private var perPageMeet = true

@_cdecl("vmraceprobe_cow_worker")
func cowWorker(_ me: UInt) {
    var last: UInt32 = 0
    while true {
        while swiftos_atomic_load(&round) == last { _ = swiftos_futex(&round, SWIFTOS_FUTEX_WAIT, last) }
        last &+= 1
        if swiftos_atomic_load(&stop) != 0 { swiftos_thread_exit() }
        for p in 0..<cowPages {
            if perPageMeet { meet((p + 1) * workers) }
            word(area + UInt(p) * pageBytes + (me + 1) * 8).pointee = UInt(last) << 8 | me
        }
        finishThread()
    }
}

private func nextRound() {
    swiftos_atomic_store(&arrived, 0)
    swiftos_atomic_store(&done, 0)
    _ = swiftos_atomic_add(&round, 1)
    _ = swiftos_futex(&round, SWIFTOS_FUTEX_WAKE, UInt32(workers))
}

private func freePages() -> UInt {
    _ = swiftos_sysinfo_refresh()
    return swiftos_sys_mem_free() / pageBytes
}

private func cow() -> Bool {
    _ = swiftos_sysinfo_refresh()
    perPageMeet = swiftos_sys_cpu_count() > 1 // on one CPU each meeting costs a few ticks
    area = swiftos_mmap(UInt(cowPages) * pageBytes, PROT_R | PROT_W)
    if area == 0 { say("vmraceprobe: no memory\n"); return false }
    for t in 0..<workers where !startThread(cowWorker, UInt(t)) {
        say("vmraceprobe: cannot start threads\n"); return false
    }
    var ok = true
    var freeAfterFirst: UInt = 0
    for r in 1...cowRounds {
        for p in 0..<cowPages {
            for w in 0...workers { word(area + UInt(p) * pageBytes + UInt(w) * 8).pointee = pattern }
        }
        var fds: (Int32, Int32) = (-1, -1)
        if !openPipe(&fds) { return false }
        let pid = swiftos_fork()
        if pid < 0 { say("vmraceprobe: fork failed\n"); return false }
        if pid == 0 {
            // Keeps the pages shared until the parent's threads have written.
            var byte: UInt8 = 0
            if swiftos_read(fds.0, &byte, 1) != 1 { return false }
            for p in 0..<cowPages {
                for w in 0...workers where word(area + UInt(p) * pageBytes + UInt(w) * 8).pointee != pattern {
                    say("vmraceprobe: the child sees a write of its parent\n")
                    return false
                }
            }
            return true
        }
        nextRound()
        waitDone(workers)
        for p in 0..<cowPages {
            let page = area + UInt(p) * pageBytes
            var intact = word(page).pointee == pattern
            for w in 0..<workers where word(page + UInt(w + 1) * 8).pointee != UInt(r) << 8 | UInt(w) { intact = false }
            if !intact { say("vmraceprobe: a write was lost\n"); ok = false; break }
        }
        var byte: UInt8 = 1
        if swiftos_write(fds.1, &byte, 1) != 1 { ok = false }
        var status: Int32 = 0
        if swiftos_waitpid(pid, &status) < 0 || status != 0 { ok = false }
        _ = swiftos_close(fds.0)
        _ = swiftos_close(fds.1)
        if r == 1 { freeAfterFirst = freePages() }
    }
    // Other processes may take or return a few pages meanwhile.
    let freeAtEnd = freePages()
    if freeAtEnd + 8 < freeAfterFirst || freeAtEnd > freeAfterFirst + 8 {
        say("vmraceprobe: free pages went from "); printUInt(freeAfterFirst)
        say(" to "); printUInt(freeAtEnd); say("\n")
        ok = false
    }
    swiftos_atomic_store(&stop, 1)
    nextRound()
    return ok
}

// ---- fork --------------------------------------------------------------------

private func forkCell(_ t: UInt) -> Word {
    UnsafeMutableRawPointer(bitPattern: area + t * pageBytes)!.assumingMemoryBound(to: UInt32.self)
}

@_cdecl("vmraceprobe_fork_worker")
func forkWorker(_ me: UInt) {
    let p = forkCell(me)
    _ = swiftos_atomic_add(&arrived, 1)
    var v: UInt32 = 0
    while swiftos_atomic_load(&stop) == 0 {
        v &+= 1
        swiftos_atomic_store(p, v)
        if swiftos_atomic_load(p) != v { swiftos_atomic_store(&bad, 1) }
    }
    finishThread()
    swiftos_thread_exit()
}

private func forkSnapshot() -> Bool {
    area = swiftos_mmap(UInt(workers) * pageBytes, PROT_R | PROT_W)
    if area == 0 { say("vmraceprobe: no memory\n"); return false }
    for t in 0..<workers where !startThread(forkWorker, UInt(t)) {
        say("vmraceprobe: cannot start threads\n"); return false
    }
    while swiftos_atomic_load(&arrived) < UInt32(workers) { swiftos_nanosleep(0, 1_000_000) }
    var ok = true
    for _ in 0..<20 {
        var fds: (Int32, Int32) = (-1, -1)
        if !openPipe(&fds) { return false }
        let pid = swiftos_fork()
        if pid < 0 { say("vmraceprobe: fork failed\n"); return false }
        // The threads only count up, so the child may see no number that is higher than
        // what the parent sees once fork has returned.
        var limit: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
        let sound = withUnsafeMutableBytes(of: &limit) { raw -> Bool in
            let cells = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
            if pid != 0 {
                for t in 0..<workers { cells[t] = swiftos_atomic_load(forkCell(UInt(t))) }
                return swiftos_write(fds.1, cells, UInt(raw.count)) == raw.count
            }
            if swiftos_read(fds.0, cells, UInt(raw.count)) != raw.count { return false }
            for t in 0..<workers where swiftos_atomic_load(forkCell(UInt(t))) > cells[t] {
                say("vmraceprobe: the child sees a write made after the fork\n")
                return false
            }
            return true
        }
        if pid == 0 { return sound }
        var status: Int32 = 0
        if swiftos_waitpid(pid, &status) < 0 || status != 0 || !sound { ok = false }
        _ = swiftos_close(fds.0)
        _ = swiftos_close(fds.1)
    }
    swiftos_atomic_store(&stop, 1)
    waitDone(workers)
    if bad != 0 { say("vmraceprobe: a write was lost\n"); ok = false }
    return ok
}

// ---- kill --------------------------------------------------------------------

@_cdecl("vmraceprobe_kill_worker")
func killWorker(_ arg: UInt) {
    _ = swiftos_atomic_add(&arrived, 1)
    while true { _ = swiftos_atomic_add(&round, 1) }
}

private func killThreads() -> Bool {
    var ok = true
    for _ in 0..<5 where ok {
        var fds: (Int32, Int32) = (-1, -1)
        if !openPipe(&fds) { return false }
        let pid = swiftos_fork()
        if pid < 0 { say("vmraceprobe: fork failed\n"); return false }
        var ids: (Int32, Int32, Int32, Int32) = (0, 0, 0, 0)
        ok = withUnsafeMutableBytes(of: &ids) { raw -> Bool in
            let id = raw.baseAddress!.assumingMemoryBound(to: Int32.self)
            if pid == 0 {
                for t in 0..<workers { id[t] = startThreadId(killWorker, 0) }
                while swiftos_atomic_load(&arrived) < UInt32(workers) { swiftos_nanosleep(0, 1_000_000) }
                _ = swiftos_write(fds.1, id, UInt(raw.count))
                waitDone(1) // for ever
                return false
            }
            if swiftos_read(fds.0, id, UInt(raw.count)) != raw.count { return false }
            swiftos_nanosleep(0, 30_000_000) // the child's main thread sleeps by now
            var status: Int32 = 0
            if swiftos_kill(pid, term) != 0 || swiftos_waitpid(pid, &status) != pid || status & 0x7f != term {
                say("vmraceprobe: the process did not die of the signal\n")
                return false
            }
            for t in 0..<workers where swiftos_kill(id[t], 0) == 0 {
                say("vmraceprobe: a thread outlived its process\n")
                return false
            }
            return true
        }
        if pid == 0 { return false }
        _ = swiftos_close(fds.0)
        _ = swiftos_close(fds.1)
    }
    return ok
}

// ---- slots -------------------------------------------------------------------

private var newIds: (Int32, Int32, Int32, Int32) = (0, 0, 0, 0)
private var slotRounds: UInt32 = 0
private var ran: UInt32 = 0 // threads made by the workers that have run

private func idCell(_ worker: Int) -> UnsafeMutablePointer<Int32> {
    withUnsafeMutableBytes(of: &newIds) { $0.baseAddress!.assumingMemoryBound(to: Int32.self) + worker }
}

@_cdecl("vmraceprobe_short_thread")
func shortThread(_ arg: UInt) {
    _ = swiftos_atomic_add(&ran, 1)
    swiftos_thread_exit()
}

/// The ids that the workers got in this round must differ. Every worker checks its own.
private func checkOwnId(_ me: Int, _ what: StaticString) {
    let id = idCell(me).pointee
    if id <= 0 { say("vmraceprobe: "); say(what); say(" failed\n"); swiftos_atomic_store(&bad, 1) }
    for other in 0..<me where idCell(other).pointee == id {
        say("vmraceprobe: two CPUs got the same slot for a "); say(what); say("\n")
        swiftos_atomic_store(&bad, 1)
    }
}

@_cdecl("vmraceprobe_slot_worker")
func slotWorker(_ arg: UInt) {
    let me = Int(arg)
    var meeting = 0
    func meetAgain() { meeting += 1; meet(meeting * workers) }
    for _ in 0..<slotRounds {
        meetAgain()
        let pid = swiftos_fork()
        if pid == 0 { swiftos_thread_exit() } // ends the child, it has no other thread
        idCell(me).pointee = pid
        meetAgain() // nobody has reaped yet, so all the children still have their slots
        checkOwnId(me, "process")
        meetAgain()
        if swiftos_atomic_load(&bad) != 0 { break }
        var status: Int32 = -1
        if swiftos_waitpid(pid, &status) != pid || status != 0 {
            say("vmraceprobe: a forked process got lost\n")
            swiftos_atomic_store(&bad, 1)
        }
        meetAgain()
        if !startThread(shortThread, 0) {
            say("vmraceprobe: cannot start threads\n")
            swiftos_atomic_store(&bad, 1)
        }
        meetAgain()
        if swiftos_atomic_load(&bad) != 0 { break }
    }
    finishThread()
    swiftos_thread_exit()
}

private func slots() -> Bool {
    _ = swiftos_sysinfo_refresh()
    slotRounds = swiftos_sys_cpu_count() > 1 ? 30 : 3 // on one CPU each meeting costs a few ticks
    for t in 0..<workers where !startThread(slotWorker, UInt(t)) {
        say("vmraceprobe: cannot start threads\n"); return false
    }
    waitDone(workers)
    if swiftos_atomic_load(&bad) != 0 { return false }
    for _ in 0..<200 where swiftos_atomic_load(&ran) < slotRounds * UInt32(workers) {
        swiftos_nanosleep(0, 10_000_000)
    }
    if swiftos_atomic_load(&ran) != slotRounds * UInt32(workers) {
        say("vmraceprobe: threads that ran: "); printUInt(UInt(swiftos_atomic_load(&ran)))
        say(", created: "); printUInt(UInt(slotRounds) * UInt(workers)); say("\n")
        return false
    }
    return true
}

// ---- exec --------------------------------------------------------------------

/// Replace this image with `vmraceprobe image <fd>`. Returns the error if that fails.
private func execImage(_ fd: Int32) -> Int32 {
    func chars(_ s: StaticString) -> UnsafeMutablePointer<CChar> {
        UnsafeMutableRawPointer(mutating: s.utf8Start).assumingMemoryBound(to: CChar.self)
    }
    var digit: (CChar, CChar) = (CChar(0x30 + fd), 0)
    return withUnsafeMutableBytes(of: &digit) { raw -> Int32 in
        let number = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
        var argv: (UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?,
                   UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?)
            = (chars("vmraceprobe"), chars("image"), number, nil)
        return withUnsafeMutableBytes(of: &argv) {
            swiftos_execv(chars("/bin/vmraceprobe"),
                          $0.baseAddress!.assumingMemoryBound(to: UnsafeMutablePointer<CChar>?.self))
        }
    }
}

/// The new image: the threads of the old one, whose ids are in the pipe, must be gone.
private func image(_ fd: Int32) -> Bool {
    var ids: (Int32, Int32, Int32, Int32) = (0, 0, 0, 0)
    return withUnsafeMutableBytes(of: &ids) { raw -> Bool in
        let id = raw.baseAddress!.assumingMemoryBound(to: Int32.self)
        if swiftos_read(fd, id, UInt(raw.count)) != raw.count { return false }
        for t in 0..<workers where id[t] <= 0 || swiftos_kill(id[t], 0) == 0 {
            say("vmraceprobe: a thread outlived the image it ran in\n")
            return false
        }
        return true
    }
}

@_cdecl("vmraceprobe_exec_worker")
func execWorker(_ arg: UInt) {
    if execImage(0) == -22 { swiftos_atomic_store(&ran, 1) } // EINVAL
    finishThread()
    swiftos_thread_exit()
}

private func execOverThreads() -> Bool {
    let last = 5
    for r in 0...last {
        var fds: (Int32, Int32) = (-1, -1)
        if !openPipe(&fds) { return false }
        let pid = swiftos_fork()
        if pid < 0 { say("vmraceprobe: fork failed\n"); return false }
        if pid == 0 {
            if r == last { // exec by a thread that is not the main one
                if !startThread(execWorker, 0) { return false }
                waitDone(1)
                return swiftos_atomic_load(&ran) == 1
            }
            let started = withUnsafeMutableBytes(of: &newIds) { raw -> Bool in
                let id = raw.baseAddress!.assumingMemoryBound(to: Int32.self)
                for t in 0..<workers {
                    id[t] = startThreadId(killWorker, 0)
                    if id[t] <= 0 { return false }
                }
                while swiftos_atomic_load(&arrived) < UInt32(workers) { swiftos_nanosleep(0, 1_000_000) }
                return swiftos_write(fds.1, id, UInt(raw.count)) == raw.count
            }
            if !started { say("vmraceprobe: cannot start threads\n"); return false }
            _ = execImage(fds.0)
            say("vmraceprobe: exec failed\n")
            return false
        }
        var status: Int32 = 0
        if swiftos_waitpid(pid, &status) != pid || status != 0 {
            say(r == last ? "vmraceprobe: exec by a thread was not refused with EINVAL\n" : "vmraceprobe: exec over threads failed\n")
            return false
        }
        _ = swiftos_close(fds.0)
        _ = swiftos_close(fds.1)
    }
    return true
}

// ---- remote ------------------------------------------------------------------

@_cdecl("vmraceprobe_remote_killer")
func remoteKiller(_ pid: UInt) {
    // A refusal is a failure. Try again all the same, so that the main thread, which
    // waits for the process, can report it.
    var rc = swiftos_kill(Int32(pid), term)
    if rc != 0 {
        say("vmraceprobe: kill was refused, error "); printUInt(UInt(-rc)); say("\n")
        swiftos_atomic_store(&bad, 1)
    }
    while rc != 0 { rc = swiftos_kill(Int32(pid), term) }
    finishThread()
    swiftos_thread_exit()
}

/// A child that is killed before its first run must not get to run. A tick between the
/// fork and the kill lets it run, so a few may exit first.
private func killBeforeFirstRun() -> Bool {
    var exited = 0
    for _ in 0..<32 {
        let pid = swiftos_fork()
        if pid < 0 { say("vmraceprobe: fork failed\n"); return false }
        if pid == 0 { swiftos_thread_exit() }
        _ = swiftos_kill(pid, term)
        var status: Int32 = 0
        if swiftos_waitpid(pid, &status) != pid { say("vmraceprobe: waitpid failed\n"); return false }
        if status & 0x7f != term { exited += 1 }
    }
    if exited > 8 { say("vmraceprobe: killed processes still ran\n") }
    return exited <= 8
}

private func killFromOtherCpu() -> Bool {
    for r in 0..<UInt32(32) { // the killer runs on each CPU in turn
        let pid = swiftos_fork()
        if pid < 0 { say("vmraceprobe: fork failed\n"); return false }
        if pid == 0 {
            if r < 16 { while true { _ = swiftos_atomic_add(&round, 1) } }
            while true { swiftos_nanosleep(0, 1) } // blocks and wakes all the time
        }
        swiftos_nanosleep(0, 20_000_000)
        if !startThread(remoteKiller, UInt(pid)) { say("vmraceprobe: cannot start threads\n"); return false }
        var status: Int32 = 0
        if swiftos_waitpid(pid, &status) != pid || status & 0x7f != term {
            say("vmraceprobe: the process did not die of the signal\n")
            return false
        }
        waitDone(Int(r) + 1)
        if swiftos_atomic_load(&bad) != 0 { return false }
    }
    return true
}

// ---- orphans -----------------------------------------------------------------

private var leaked: UInt = 0

/// The child: fork a grandchild that ends after `delay` steps, and report its id.
private func orphanChild(_ delay: UInt32, _ out: Int32) {
    var pid = swiftos_fork()
    if pid == 0 {
        for _ in 0..<delay { _ = swiftos_atomic_add(&round, 1) }
    } else {
        _ = swiftos_write(out, &pid, 4)
    }
    swiftos_thread_exit() // ends the process, it has no other thread
}

/// Processes run on CPU0. The grandchild gets it when the child has ended, and ends itself
/// while this thread reaps the child on another CPU. Whether it was still there after the
/// reap tells if it ended too late or too early, so the delay closes in on the moment at
/// which the reap stops looking for ended children and leaves the others to the kernel.
@_cdecl("vmraceprobe_orphan_worker")
func orphanWorker(_ rounds: UInt) {
    var delay: UInt32 = 0
    var step: UInt32 = 1024
    var wasLate = false
    var fds: (Int32, Int32) = (-1, -1)
    if !openPipe(&fds) { swiftos_atomic_store(&bad, 1) }
    for _ in 0..<rounds {
        let pid = swiftos_fork()
        if pid == 0 { orphanChild(delay, fds.1) }
        var status: Int32 = 0
        var grandchild: Int32 = 0
        if pid < 0 || swiftos_waitpid(pid, &status) != pid || status != 0
            || swiftos_read(fds.0, &grandchild, 4) != 4 || grandchild <= 0 {
            say("vmraceprobe: fork or waitpid failed\n")
            swiftos_atomic_store(&bad, 1)
            break
        }
        let late = swiftos_kill(grandchild, 0) == 0
        if late != wasLate { step = max(step / 2, 16) }
        wasLate = late
        delay = late ? delay - min(step, delay) : min(delay + step, 100_000)
        // Whoever is left now is an orphan, which the kernel reaps as soon as it ends.
        var ticks = 0
        while swiftos_kill(grandchild, 0) == 0 && ticks < 50 {
            swiftos_nanosleep(0, 10_000_000)
            ticks += 1
        }
        if swiftos_kill(grandchild, 0) == 0 { leaked += 1 }
    }
    _ = swiftos_close(fds.0)
    _ = swiftos_close(fds.1)
    finishThread()
    swiftos_thread_exit()
}

private func orphans() -> Bool {
    _ = swiftos_sysinfo_refresh()
    let rounds: UInt = swiftos_sys_cpu_count() > 1 ? 700 : 20
    // One after the other, or they would compete for CPU0. Each runs on another CPU.
    for t in 0..<workers {
        if !startThread(orphanWorker, rounds) { say("vmraceprobe: cannot start threads\n"); return false }
        waitDone(t + 1)
    }
    if leaked > 0 {
        say("vmraceprobe: ended processes that nobody reaped: "); printUInt(leaked); say("\n")
    }
    return leaked == 0 && swiftos_atomic_load(&bad) == 0
}

// ---- load --------------------------------------------------------------------

private let loadRounds = 16
private let shellCode = 7
private var probeCode = 0 // what `loaded` returns when nothing else is being loaded

/// Per worker: the first wrong result, and what it should have been. 0 if there is none.
private var wrongResults: (Int, Int, Int, Int) = (0, 0, 0, 0)

private func wrongResult(_ worker: Int) -> UnsafeMutablePointer<Int> {
    withUnsafeMutableBytes(of: &wrongResults) { $0.baseAddress!.assumingMemoryBound(to: Int.self) + worker }
}

/// Run the large program (busybox) or the small one (this one), and return its exit code
/// or an error. `spawn` loads it from this thread, otherwise a forked child execs it.
private func runProgram(large: Bool, spawn: Bool) -> Int {
    func chars(_ s: StaticString) -> UnsafeMutablePointer<CChar> {
        UnsafeMutableRawPointer(mutating: s.utf8Start).assumingMemoryBound(to: CChar.self)
    }
    let path = chars(large ? "/bin/busybox" : "/bin/vmraceprobe")
    var argv: (UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?,
               UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?)
        = large ? (chars("sh"), chars("-c"), chars("exit 7"), nil) : (chars("loaded"), nil, nil, nil)
    return withUnsafeMutableBytes(of: &argv) { raw -> Int in
        let args = raw.baseAddress!.assumingMemoryBound(to: UnsafeMutablePointer<CChar>?.self)
        if spawn { return swiftos_spawn_handles_raw(path, args, nil, 0) }
        let pid = swiftos_fork()
        if pid == 0 {
            _ = swiftos_execv(path, args)
            swiftos_thread_exit() // ends the child with code 0, which no program returns
        }
        var status: Int32 = 0
        if pid < 0 || swiftos_waitpid(pid, &status) != pid { return -1 }
        return status & 0x7f != 0 ? 128 + Int(status & 0x7f) : Int(status >> 8)
    }
}

@_cdecl("vmraceprobe_load_worker")
func loadWorker(_ arg: UInt) {
    let me = Int(arg)
    let large = me % 2 == 0
    let expected = large ? shellCode : probeCode
    for r in 0..<loadRounds where swiftos_atomic_load(&bad) == 0 {
        let code = runProgram(large: large, spawn: r % 2 == 0)
        if code != expected {
            wrongResult(me).pointee = code
            swiftos_atomic_store(&bad, 1)
        }
    }
    finishThread()
    swiftos_thread_exit()
}

private func loadAtOnce() -> Bool {
    // The small program returns its resident pages (the low 8 bits, more do not fit in an
    // exit code), so it also shows a wrong page count.
    probeCode = runProgram(large: false, spawn: true)
    let shell = runProgram(large: true, spawn: true)
    if probeCode <= 0 || probeCode == shellCode || shell != shellCode {
        say("vmraceprobe: cannot run the programs one by one\n"); return false
    }
    let freeBefore = freePages()
    for t in 0..<workers where !startThread(loadWorker, UInt(t)) {
        say("vmraceprobe: cannot start threads\n"); return false
    }
    waitDone(workers)
    for t in 0..<workers where wrongResult(t).pointee != 0 {
        let code = wrongResult(t).pointee
        say(t % 2 == 0 ? "vmraceprobe: busybox" : "vmraceprobe: the probe")
        say(code < 0 ? " did not start, error " : " returned "); printUInt(UInt(abs(code)))
        say(", expected "); printUInt(UInt(t % 2 == 0 ? shellCode : probeCode)); say("\n")
    }
    if swiftos_atomic_load(&bad) != 0 { return false }
    // The stacks of the threads take about 100 pages, a busybox that is not freed 289.
    let freeAfter = freePages()
    if freeAfter + 200 < freeBefore {
        say("vmraceprobe: pages lost by loading: "); printUInt(freeBefore - freeAfter); say("\n")
        return false
    }
    return true
}

// ---- member, destroy and setuid -----------------------------------------------

private enum Start: UInt { case member, destroy, setuid }

private let startRounds = 100
private var cellFd: Int32 = -1
private var doomed: UInt32 = 0 // the control handle of a cell to destroy, or 0
private var delay: UInt32 = 50_000 // loops that the destroyer waits
private var refused = 0
private let again = -11, invalid = -22 // EAGAIN and EINVAL
private let busy: Int32 = -16

private func chars(_ s: StaticString) -> UnsafeMutablePointer<CChar> {
    UnsafeMutableRawPointer(mutating: s.utf8Start).assumingMemoryBound(to: CChar.self)
}

private func exitStatus(_ pid: Int) -> Int {
    var status: Int32 = 0
    if pid <= 0 || swiftos_waitpid(Int32(pid), &status) != Int32(pid) { return -1 }
    return Int(status)
}

/// A program in the cell, which is rooted at /www. The first thing it does is to reach
/// for a file outside.
private func newborn() -> Int32 {
    if swiftos_open("/etc/motd", 0) >= 0 { return 1 }
    return swiftos_open("index.html", 0) >= 0 ? 0 : 2
}

private func spawnMember() -> Int {
    var argv: (UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?) = (chars("newborn"), nil)
    return withUnsafeMutableBytes(of: &argv) {
        swiftos_cell_spawn(cellFd, "/bin/vmraceprobe", $0.baseAddress!, nil, 0)
    }
}

private func createCell() -> Bool {
    cellFd = swiftos_cell_create("/www", 0, 0, nil)
    if cellFd < 0 { say("vmraceprobe: cannot create a cell\n") }
    return cellFd >= 0
}

private func fail(_ s: StaticString) {
    say(s)
    _ = swiftos_atomic_add(&bad, 1)
}

/// Start a program in a cell that another thread destroys meanwhile. The kernel may
/// refuse, but it must not start the program outside of the cell. Once it has started,
/// the cell must stay until the program is reaped.
private func startInDoomedCell() -> Int {
    if !createCell() { return -1 }
    swiftos_atomic_store(&doomed, UInt32(cellFd))
    let pid = spawnMember()
    var status = pid
    if pid == again || pid == invalid {
        refused += 1
        status = 0
        swiftos_atomic_store(&delay, delay + delay / 8)
    } else if pid > 0 {
        swiftos_atomic_store(&delay, delay - delay / 8)
        for _ in 0..<2000 where swiftos_atomic_load(&doomed) == 0 {
            fail("vmraceprobe: a cell with a member was destroyed\n")
            break
        }
        status = exitStatus(pid)
    }
    while swiftos_atomic_load(&doomed) != 0 {}
    _ = swiftos_close(cellFd)
    return status
}

/// sudo asks for no password if the caller is root, but it refuses to work if it did not
/// get the rights of its owner.
private func startSudo(wait: Bool) -> Int {
    var argv: (UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?)
        = (chars("sudo"), chars("id"), nil)
    let result = withUnsafeMutableBytes(of: &argv) {
        wait ? swiftos_spawn_handles_raw("/bin/sudo", $0.baseAddress!, nil, 0)
             : swiftos_spawn_handles_async("/bin/sudo", $0.baseAddress!, nil, 0)
    }
    return wait ? result : exitStatus(result)
}

private func startPrograms(_ kind: Start) {
    for r in 0..<startRounds {
        let code: Int
        switch kind {
        case .member: code = exitStatus(spawnMember())
        case .destroy: code = startInDoomedCell()
        case .setuid: code = startSudo(wait: r % 2 == 0)
        }
        if code < 0 { say("vmraceprobe: a program did not start\n") }
        if code != 0 { _ = swiftos_atomic_add(&bad, 1) }
    }
    swiftos_atomic_store(&stop, 1)
}

/// Keep the lock of the file system for longer than a program needs to get to its first
/// system call: it is held for a whole read.
private func holdFileLock() {
    let fd = swiftos_open("/dev/zero", 0)
    let size: UInt = 2 * 1024 * 1024
    let buffer = swiftos_mmap(size, PROT_R | PROT_W)
    while swiftos_atomic_load(&stop) == 0 {
        if swiftos_read(fd, UnsafeMutableRawPointer(bitPattern: buffer), size) != Int(size) {
            return fail("vmraceprobe: cannot keep the file system busy\n")
        }
    }
}

private func destroyCells() {
    while swiftos_atomic_load(&stop) == 0 {
        let fd = swiftos_atomic_load(&doomed)
        if fd == 0 { continue }
        // Too early and the start is refused, too late and nothing happens. The delay
        // follows the results, so that it stays near the moment in between.
        for _ in 0..<swiftos_atomic_load(&delay) { _ = swiftos_atomic_load(&stop) }
        var rc = busy
        while rc == busy { rc = swiftos_cell_destroy(Int32(fd)) } // until the program is reaped
        if rc != 0 { fail("vmraceprobe: cannot destroy a cell\n") }
        swiftos_atomic_store(&doomed, 0)
    }
}

/// Two threads on one CPU: `me` is 0 or 1, and `round` says whose turn it is.
private func takeTurns(_ me: UInt32) {
    while swiftos_atomic_load(&stop) == 0 {
        let now = swiftos_atomic_load(&round)
        if now % 2 == me {
            _ = swiftos_atomic_add(&round, 1)
            _ = swiftos_futex(&round, SWIFTOS_FUTEX_WAKE, 1)
        } else {
            _ = swiftos_futex(&round, SWIFTOS_FUTEX_WAIT, now)
        }
    }
    _ = swiftos_atomic_add(&round, 1) // the other one may still be waiting
    _ = swiftos_futex(&round, SWIFTOS_FUTEX_WAKE, 1)
}

/// A new process always runs on CPU 0, so only a caller on another CPU can be too late.
/// The four threads get a CPU each, and the main thread keeps CPU 0 busy until three of
/// them have come here. So the fourth is the one on CPU 0. It takes turns with the main
/// thread, which keeps the scheduler there awake, and a new program is picked up at once.
@_cdecl("vmraceprobe_start_worker")
func startWorker(_ arg: UInt) {
    let kind = Start(rawValue: arg)!
    switch swiftos_atomic_add(&arrived, 1) {
    case 0: startPrograms(kind)
    case 1: if kind != .setuid { holdFileLock() }
    case 2: if kind == .destroy { destroyCells() } else if kind == .member { holdFileLock() }
    default: takeTurns(1)
    }
    finishThread()
    swiftos_thread_exit()
}

private func startEarly(_ kind: Start) -> Bool {
    for _ in 0..<workers where !startThread(startWorker, kind.rawValue) {
        say("vmraceprobe: cannot start threads\n"); return false
    }
    while swiftos_atomic_load(&arrived) < UInt32(workers - 1) {}
    takeTurns(0)
    waitDone(workers)
    let failures = swiftos_atomic_load(&bad)
    if failures != 0 {
        say("vmraceprobe: failures: "); printUInt(UInt(failures))
        say(" in "); printUInt(UInt(startRounds)); say(" starts\n")
    }
    return failures == 0
}

private func member() -> Bool {
    if !createCell() { return false }
    let ok = startEarly(.member)
    if swiftos_cell_destroy(cellFd) != 0 { say("vmraceprobe: the cell is not empty\n"); return false }
    return ok
}

private func destroy() -> Bool {
    let ok = startEarly(.destroy)
    if refused == startRounds { say("vmraceprobe: no program started\n"); return false }
    say("vmraceprobe: refused starts: "); printUInt(UInt(refused))
    say(", delay: "); printUInt(UInt(delay)); say("\n")
    return ok
}

// ---- turns --------------------------------------------------------------------

private let turnThreads = 2 * workers

private func turnWorker(_: UInt) {
    _ = swiftos_atomic_add(&arrived, 1)
    while swiftos_atomic_load(&go) == 0 {}
    finishThread()
    swiftos_thread_exit()
}

private func turns() -> Bool {
    for _ in 0..<turnThreads where !startThread(turnWorker, 0) {
        say("vmraceprobe: no thread\n"); return false
    }
    for _ in 0..<300 where swiftos_atomic_load(&arrived) < UInt32(turnThreads) {
        swiftos_nanosleep(0, 10_000_000)
    }
    let ran = swiftos_atomic_load(&arrived)
    swiftos_atomic_store(&go, 1)
    waitDone(turnThreads)
    if ran == UInt32(turnThreads) { return true }
    say("vmraceprobe: threads that never got their turn: ")
    printUInt(UInt(turnThreads) - UInt(ran)); say("\n")
    return false
}

// ---- pipe ----------------------------------------------------------------------

private let sent: UInt8 = 0x5A
private let ebadf: Int32 = -9
private var pipeEnds: (Int32, Int32) = (-1, -1)
private var received: UInt8 = 0
private var readResult: Int32 = 0

private func pipeReader(_: UInt) {
    swiftos_atomic_store(&arrived, 1)
    readResult = Int32(swiftos_read(pipeEnds.0, &received, 1))
    finishThread()
    swiftos_thread_exit()
}

private func closeWhileReading() -> Bool {
    let wanted = 2 * workers // the thread lands on each CPU twice
    var rounds = 0
    var tries = 0
    while rounds < wanted {
        tries += 1
        if tries > 10 * wanted { say("vmraceprobe: the reader was always late\n"); return false }
        swiftos_atomic_store(&arrived, 0)
        swiftos_atomic_store(&done, 0)
        received = 0
        guard openPipe(&pipeEnds), startThread(pipeReader, 0) else { return false }
        while swiftos_atomic_load(&arrived) == 0 { swiftos_nanosleep(0, 1_000_000) }
        swiftos_nanosleep(0, 20_000_000) // let it call read
        if swiftos_close(pipeEnds.0) != 0 { say("vmraceprobe: close failed\n"); return false }
        var byte = sent
        let written = swiftos_write(pipeEnds.1, &byte, 1)
        _ = swiftos_close(pipeEnds.1)
        waitDone(1)
        if readResult == ebadf { continue } // it called read only after the close
        if written != 1 || readResult != 1 || received != sent {
            say("vmraceprobe: the pipe was gone while a thread was reading\n"); return false
        }
        rounds += 1
    }
    return true
}

private func setuid() -> Bool {
    // Root without the right that sudo needs, so that it depends on its owner.
    let capConsole: UInt = 1, allCaps: UInt = 0x3F
    if swiftos_login(1, 1, allCaps & ~capConsole) != 0 { say("vmraceprobe: login failed\n"); return false }
    return startEarly(.setuid)
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    if argc == 1, argv?[0]?[0] == 0x6C { return Int32(residentPages() & 0xFF) } // see loadAtOnce
    if argc == 1, argv?[0]?[0] == 0x6E { return newborn() }
    if argc == 3, let fd = argv?[2] { return image(Int32(fd[0]) - 0x30) ? 0 : 1 }
    let parent = swiftos_getpid()
    var ok = false
    var name: StaticString = "?"
    switch argc == 2 ? argv?[1]?[0] ?? 0 : 0 {
    case 0x61: name = "ARENA"; ok = arena()
    case 0x63: name = "COW"; ok = cow()
    case 0x64: name = "DESTROY"; ok = destroy()
    case 0x65: name = "EXEC"; ok = execOverThreads()
    case 0x66: name = "FORK"; ok = forkSnapshot()
    case 0x6B: name = "KILL"; ok = killThreads()
    case 0x6C: name = "LOAD"; ok = loadAtOnce()
    case 0x6D: name = "MEMBER"; ok = member()
    case 0x6F: name = "ORPHANS"; ok = orphans()
    case 0x70: name = "PIPE"; ok = closeWhileReading()
    case 0x74: name = "TURNS"; ok = turns()
    case 0x72: name = "REMOTE"; ok = killBeforeFirstRun() && killFromOtherCpu()
    default:
        switch argc == 2 && argv![1]![0] == 0x73 ? argv![1]![1] : 0 { // the modes with an s
        case 0x65: name = "SETUID"; ok = setuid()
        case 0x68: name = "SHOOTDOWN"; ok = shootdown()
        case 0x6C: name = "SLOTS"; ok = slots()
        case 0x74: name = "STALE"; ok = stale()
        default:
            say("usage: vmraceprobe shootdown|stale|arena|cow|fork|kill|slots|exec|remote|orphans|load|member|destroy|setuid|turns|pipe\n")
            return 2
        }
    }
    if swiftos_getpid() == parent { // the forked children end here too
        say("vmraceprobe: "); say(name); say(ok ? "-OK\n" : "-FAIL\n")
    }
    return ok ? 0 : 1
}
