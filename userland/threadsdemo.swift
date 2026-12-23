// SPDX-License-Identifier: Apache-2.0
// threadsdemo.swift — native Swift `/bin/threadsdemo` for swift-os (rt-a demo).
//
// Spawns two EL0 threads that share this process's address space. Each thread
// increments a SHARED counter N times under a futex-based mutex; the main thread
// waits (also via a futex) for both to finish, then prints the final value,
// which must equal 2N. This exercises the rt-a kernel primitives end to end:
//   - thread_create (syscall 46): a sibling EL0 thread sharing TTBR0;
//   - futex (syscall 47): WAIT/WAKE used both for the lock and for the join.
//
// `threadsdemo spin` never ends: the workers compute in user mode while the main
// thread waits for them on the join futex. tests/console_ctrlc_test.sh stops it with
// Ctrl-C while the workers run on other CPUs.
//
// `threadsdemo crash` has one worker write to an unmapped address while the other
// computes and the main thread waits on the join futex. The whole process must die of
// SIGSEGV.
//
// `threadsdemo leave` returns from main while both workers compute. They must end too.
//
// `threadsdemo fork` has two processes wait on the same futex address. A wake-up must
// reach only the process that sent it.
//
// `threadsdemo wake` measures futex wake-ups: the main thread and one helper at a time
// pass a turn to each other, both asleep while they wait. Threads are placed on the CPUs
// in turn, so of three helpers at least two run on another CPU than the main thread.
//
// The lock is the classic 3-state futex mutex (Drepper, "Futexes Are Tricky"):
//   0 = unlocked, 1 = locked (no known waiters), 2 = locked (possible waiters).
// Atomic CAS/swap come from the C bridge (LL/SC the Swift layer can't express).

private let iterations: UInt = 2000

// All globals live in the single shared address space, so both threads and the
// main thread see the same words — that is the whole point of thread_create.
private var lockWord: UInt32 = 0   // futex mutex state (0/1/2)
private var counter: UInt = 0      // the shared counter we prove is race-free
private var doneCount: UInt32 = 0  // join futex: workers bump it to 2
private var turn: UInt32 = 0       // futex of `fork`: odd = main's turn, even = partner's
private let turnRounds: UInt32 = 200

// Fixed per-thread stacks (BSS, shared address space). 16-aligned; the kernel
// gets the TOP (stacks grow down). 32 KiB each is ample for this leaf work.
private let stackBytes = 32 * 1024
private var stack0 = [UInt8](repeating: 0, count: stackBytes)
private var stack1 = [UInt8](repeating: 0, count: stackBytes)
private var stack2 = [UInt8](repeating: 0, count: stackBytes)

private func printUInt(_ v: UInt) {
    if v >= 10 { printUInt(v / 10) }
    swiftos_putc(UInt8(0x30 + (v % 10)))
}

// ---- futex mutex -----------------------------------------------------------

private func lockAcquire() {
    withUnsafeMutablePointer(to: &lockWord) { p in
        // Fast path: 0 -> 1 uncontended.
        var c = swiftos_atomic_cas(p, 0, 1)
        if c == 0 { return }
        // Contended: ensure the word reads 2 (locked, waiters) and sleep on it.
        repeat {
            if c == 2 || swiftos_atomic_cas(p, 1, 2) != 0 {
                _ = swiftos_futex(p, SWIFTOS_FUTEX_WAIT, 2)
            }
            c = swiftos_atomic_cas(p, 0, 2)
        } while c != 0
    }
}

private func lockRelease() {
    withUnsafeMutablePointer(to: &lockWord) { p in
        // If we were in state 2, there may be waiters to wake.
        if swiftos_atomic_swap(p, 0) == 2 {
            _ = swiftos_futex(p, SWIFTOS_FUTEX_WAKE, 1)
        }
    }
}

// ---- worker thread ---------------------------------------------------------

// One worker: bump the shared counter `iterations` times under the lock, then
// signal completion through the join futex. @convention(c) so its address is a
// plain function pointer we can hand to thread_create.
@_cdecl("threadsdemo_worker")
func worker(_ arg: UInt) {
    for _ in 0..<iterations {
        lockAcquire()
        counter += 1
        lockRelease()
    }
    // Join handoff: atomically record this worker as done and wake the waiter.
    withUnsafeMutablePointer(to: &doneCount) { p in
        _ = swiftos_atomic_add(p, 1)
        _ = swiftos_futex(p, SWIFTOS_FUTEX_WAKE, 1)
    }
    swiftos_thread_exit()
}

@_cdecl("threadsdemo_spinner")
func spinner(_ arg: UInt) {
    withUnsafeMutablePointer(to: &counter) { p in
        let cell = UnsafeMutableRawPointer(p).assumingMemoryBound(to: UInt32.self)
        while true { _ = swiftos_atomic_add(cell, 1) }
    }
}

// ---- wake-up latency --------------------------------------------------------

private let wakeRounds: UInt = 200
private var wakeTurn: UInt32 = 0   // odd: the helper's turn, even: the main thread's

private func passTurnAndWait(_ p: UnsafeMutablePointer<UInt32>, until mine: UInt32) {
    _ = swiftos_atomic_add(p, 1)
    _ = swiftos_futex(p, SWIFTOS_FUTEX_WAKE, 1)
    waitForTurn(p, mine)
}

private func waitForTurn(_ p: UnsafeMutablePointer<UInt32>, _ mine: UInt32) {
    while true {
        let cur = swiftos_atomic_load(p)
        if cur & 1 == mine { return }
        _ = swiftos_futex(p, SWIFTOS_FUTEX_WAIT, cur)
    }
}

@_cdecl("threadsdemo_wake_helper")
func wakeHelper(_ arg: UInt) {
    withUnsafeMutablePointer(to: &wakeTurn) { p in
        waitForTurn(p, 1)
        for _ in 1..<wakeRounds { passTurnAndWait(p, until: 1) }
        _ = swiftos_atomic_add(p, 1)
        _ = swiftos_futex(p, SWIFTOS_FUTEX_WAKE, 1)
    }
    swiftos_thread_exit()
}

/// Print how long `wakeRounds` round trips (two wake-ups each) take with each helper.
private func measureWakes(_ stackTops: (UInt, UInt, UInt)) -> Int32 {
    let entry = UInt(bitPattern: unsafeBitCast(wakeHelper as (@convention(c) (UInt) -> Void),
                                               to: UnsafeRawPointer.self))
    for helper in 1...3 {
        let top = helper == 1 ? stackTops.0 : helper == 2 ? stackTops.1 : stackTops.2
        if swiftos_thread_create(entry, 0, top) < 0 {
            swiftos_puts("threadsdemo: thread_create failed\n")
            return 1
        }
        _ = swiftos_sysinfo_refresh()
        let start = UInt(swiftos_sys_uptime_ticks())
        withUnsafeMutablePointer(to: &wakeTurn) { p in
            for _ in 0..<wakeRounds { passTurnAndWait(p, until: 0) }
        }
        _ = swiftos_sysinfo_refresh()
        let ticks = UInt(swiftos_sys_uptime_ticks()) - start
        swiftos_puts("threadsdemo: helper ")
        printUInt(UInt(helper))
        swiftos_puts(": ")
        printUInt(wakeRounds)
        swiftos_puts(" round trips in ")
        printUInt(ticks * 1000 / UInt(swiftos_sys_hz()))
        swiftos_puts(" ms\n")
    }
    return 0
}

@_cdecl("threadsdemo_crasher")
func crasher(_ arg: UInt) {
    if arg == 0 { spinner(arg) }
    swiftos_nanosleep(0, 50_000_000) // the main thread is waiting by now
    UnsafeMutablePointer<UInt32>(bitPattern: 0x10)!.pointee = 1
    swiftos_puts("threadsdemo: CRASH breach: the write did not fault\n")
    swiftos_thread_exit()
}

// ---- fork: one futex address, two processes ----------------------------------

private func awaitTurn(_ value: UInt32) {
    withUnsafeMutablePointer(to: &turn) { p in
        while true {
            let cur = swiftos_atomic_load(p)
            if cur == value { return }
            _ = swiftos_futex(p, SWIFTOS_FUTEX_WAIT, cur)
        }
    }
}

private func giveTurn(_ value: UInt32) {
    withUnsafeMutablePointer(to: &turn) { p in
        swiftos_atomic_store(p, value)
        _ = swiftos_futex(p, SWIFTOS_FUTEX_WAKE, 1)
    }
}

/// The other side of `playTurns`. Starts after `arg` milliseconds.
@_cdecl("threadsdemo_partner")
func partner(_ arg: UInt) {
    swiftos_nanosleep(0, arg * 1_000_000)
    for round in 0..<turnRounds {
        giveTurn(2 * round + 1)
        awaitTurn(2 * round + 2)
    }
    swiftos_thread_exit()
}

/// Pass the turn back and forth with a second thread. Each wake-up is for one waiter,
/// so a single one that goes to another process stops both threads for good.
private func playTurns(partnerDelayMs: UInt) -> Bool {
    let entry = UInt(bitPattern: unsafeBitCast(partner as (@convention(c) (UInt) -> Void),
                                               to: UnsafeRawPointer.self))
    let top = stack0.withUnsafeMutableBytes { UInt(bitPattern: $0.baseAddress) + UInt($0.count) }
    if swiftos_thread_create(entry, partnerDelayMs, top & ~UInt(15)) < 0 { return false }
    for round in 0..<turnRounds {
        awaitTurn(2 * round + 1)
        giveTurn(2 * round + 2)
    }
    return true
}

private func forkMode() -> Int32 {
    let child = swiftos_fork()
    if child < 0 {
        swiftos_puts("threadsdemo: fork failed\n")
        return 1
    }
    if child == 0 { return playTurns(partnerDelayMs: 300) ? 0 : 1 }

    // For the first 300 ms the child's main thread sleeps on `turn`. Nobody waits in
    // this process, so there is nobody to wake.
    for _ in 0..<10 {
        swiftos_nanosleep(0, 20_000_000)
        let woken = withUnsafeMutablePointer(to: &turn) { swiftos_futex($0, SWIFTOS_FUTEX_WAKE, 1) }
        if woken != 0 {
            swiftos_puts("threadsdemo: FORK breach: a wake-up reached another process\n")
            return 1
        }
    }
    // Now both processes sleep and wake on that address at the same time.
    let played = playTurns(partnerDelayMs: 100)
    var status: Int32 = 0
    if swiftos_waitpid(child, &status) != child || status != 0 || !played {
        swiftos_puts("threadsdemo: FORK breach: the turns were not finished\n")
        return 1
    }
    swiftos_puts("threadsdemo: FORK-OK\n")
    return 0
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    let mode = argc >= 2 ? argv?[1]?[0] ?? 0 : 0
    let spin = mode == 0x73  // "spin"
    let crash = mode == 0x63 // "crash"
    let leave = mode == 0x6C // "leave"
    if mode == 0x66 { return forkMode() } // "fork"
    let wake = mode == 0x77  // "wake"

    let entry = UInt(bitPattern: unsafeBitCast((spin || leave ? spinner : crash ? crasher : worker) as (@convention(c) (UInt) -> Void),
                                               to: UnsafeRawPointer.self))

    let top0 = stack0.withUnsafeMutableBytes { UInt(bitPattern: $0.baseAddress) + UInt($0.count) }
    let top1 = stack1.withUnsafeMutableBytes { UInt(bitPattern: $0.baseAddress) + UInt($0.count) }

    let top2 = stack2.withUnsafeMutableBytes { UInt(bitPattern: $0.baseAddress) + UInt($0.count) }

    if wake { return measureWakes((top0 & ~UInt(15), top1 & ~UInt(15), top2 & ~UInt(15))) }

    let t0 = swiftos_thread_create(entry, 0, top0 & ~UInt(15))
    let t1 = swiftos_thread_create(entry, 1, top1 & ~UInt(15))
    if t0 < 0 || t1 < 0 {
        swiftos_puts("threadsdemo: thread_create failed\n")
        return 1
    }

    if spin { swiftos_puts("threadsdemo: spinning\n") }
    if leave { return 7 }

    // Join: wait until both workers have signalled completion.
    withUnsafeMutablePointer(to: &doneCount) { p in
        while true {
            let cur = swiftos_atomic_load(p)
            if cur >= 2 { break }
            // Block while doneCount is still `cur`; a worker's WAKE re-runs us.
            _ = swiftos_futex(p, SWIFTOS_FUTEX_WAIT, cur)
        }
    }

    swiftos_puts("threadsdemo: counter=")
    printUInt(counter)
    swiftos_putc(0x0A)
    return 0
}
