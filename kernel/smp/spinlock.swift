// SPDX-License-Identifier: Apache-2.0
// spinlock.swift - the one kernel spinlock.
//
// Each subsystem lock (vfs, net, pmm, futex, process slots, run queues, ...) used
// to carry its own copy of the same compare-and-swap loop. They all share this
// type now, which turns the ways a spinlock goes wrong from a silent freeze into
// a named panic:
//
//   - Taking a lock this CPU already holds. IRQs are masked while a spinlock is
//     held, so the spin can never end and the machine just stopped answering.
//     This also catches a thread that blocked or yielded while holding a lock,
//     when the next thread on that CPU reaches for it.
//   - Releasing a lock this CPU does not hold.
//
// Both panic with the lock's name and auto-reboot like any other kernel panic.
// A CPU that waits more than a second for a lock prints one warning naming the
// lock and the CPU that holds it, and keeps waiting: a slow holder is not
// necessarily a bug, so this never panics.
//
// The lock word stores the owner's CPU id + 1 (0 = free), which is what makes the
// owner checks possible without any extra state.

struct SpinLock {
    var word: UInt64 = 0
    var acquireCount: UInt64 = 0
    var contentionCount: UInt64 = 0
    let name: StaticString

    init(_ name: StaticString) {
        self.name = name
    }
}

@inline(__always)
private func spinLockOwnerTag() -> UInt64 {
    UInt64(currentCpuId()) &+ 1
}

/// Mask IRQs and take `lock`. Returns the DAIF state to hand back to
/// spinLockRelease.
@inline(__always)
func spinLockAcquire(_ lock: UnsafeMutablePointer<SpinLock>) -> UInt64 {
    let daif = irq_save()
    let me = spinLockOwnerTag()
    withUnsafeMutablePointer(to: &lock.pointee.word) { word in
        if smpAtomicLoad(word) == me {
            spinLockFail(lock, "taken again by the CPU that already holds it", holder: me)
        }
        var contended = false
        var spins: UInt64 = 0
        var waitStart: UInt64 = 0
        var warned = false
        while true {
            var expected: UInt64 = 0
            if smpAtomicCompareExchange(word, expected: &expected, desired: me) { break }
            contended = true
            spins &+= 1
            if !warned && (spins & 0x3FF) == 0 {
                let now = read_cntpct_el0()
                if waitStart == 0 {
                    waitStart = now
                } else if now &- waitStart > read_cntfrq_el0() {
                    warned = true
                    spinLockReportStall(lock, holder: expected)
                }
            }
            smpLoadBarrier()
        }
        if contended {
            withUnsafeMutablePointer(to: &lock.pointee.contentionCount) { count in
                _ = smpAtomicFetchAdd(count, 1)
            }
        }
    }
    withUnsafeMutablePointer(to: &lock.pointee.acquireCount) { count in
        _ = smpAtomicFetchAdd(count, 1)
    }
    smpMemoryBarrier()
    return daif
}

/// Release `lock` and restore the DAIF state spinLockAcquire returned.
@inline(__always)
func spinLockRelease(_ lock: UnsafeMutablePointer<SpinLock>, _ daif: UInt64) {
    withUnsafeMutablePointer(to: &lock.pointee.word) { word in
        let holder = smpAtomicLoad(word)
        if holder != spinLockOwnerTag() {
            spinLockFail(lock, "released by a CPU that does not hold it", holder: holder)
        }
        smpMemoryBarrier()
        smpAtomicStore(word, 0)
    }
    irq_restore(daif)
}

/// True when the running CPU holds `lock`.
@inline(__always)
func spinLockHeldHere(_ lock: UnsafeMutablePointer<SpinLock>) -> Bool {
    withUnsafeMutablePointer(to: &lock.pointee.word) { smpAtomicLoad($0) } == spinLockOwnerTag()
}

/// Panic unless the running CPU holds `lock`. For functions whose name ends in
/// `Locked`: they touch state the lock protects and trust the caller to hold it.
@inline(__always)
func spinLockAssertHeld(_ lock: UnsafeMutablePointer<SpinLock>) {
    if !spinLockHeldHere(lock) {
        let holder = withUnsafeMutablePointer(to: &lock.pointee.word) { smpAtomicLoad($0) }
        spinLockFail(lock, "required but not held by this CPU", holder: holder)
    }
}

/// True when any CPU holds `lock`.
@inline(__always)
func spinLockIsLocked(_ lock: UnsafeMutablePointer<SpinLock>) -> Bool {
    withUnsafeMutablePointer(to: &lock.pointee.word) { smpAtomicLoad($0) } != 0
}

/// True as soon as `lock` is seen free, false if it stays held for two seconds.
/// For self-tests that look for a stuck lock while other CPUs are live: those
/// take their locks all the time, so finding one held at some instant is normal.
func spinLockSeenFree(_ lock: UnsafeMutablePointer<SpinLock>) -> Bool {
    let start = read_cntpct_el0()
    var timeout = read_cntfrq_el0() * 2
    if timeout == 0 { timeout = 100_000_000 }
    while spinLockIsLocked(lock) {
        if read_cntpct_el0() &- start >= timeout { return false }
        smpLoadBarrier()
    }
    return true
}

@inline(__always)
func spinLockAcquireCount(_ lock: UnsafeMutablePointer<SpinLock>) -> UInt64 {
    withUnsafeMutablePointer(to: &lock.pointee.acquireCount) { smpAtomicLoad($0) }
}

@inline(__always)
func spinLockContentionCount(_ lock: UnsafeMutablePointer<SpinLock>) -> UInt64 {
    withUnsafeMutablePointer(to: &lock.pointee.contentionCount) { smpAtomicLoad($0) }
}

/// Free `lock` and zero its counters. Only for subsystem init, before any CPU
/// can be using it.
func spinLockReset(_ lock: UnsafeMutablePointer<SpinLock>) {
    withUnsafeMutablePointer(to: &lock.pointee.word) { smpAtomicStore($0, 0) }
    withUnsafeMutablePointer(to: &lock.pointee.acquireCount) { smpAtomicStore($0, 0) }
    withUnsafeMutablePointer(to: &lock.pointee.contentionCount) { smpAtomicStore($0, 0) }
}

private func spinLockPutHolder(_ holder: UInt64) {
    if holder == 0 {
        uartPuts("none")
    } else {
        uartPuts("cpu ")
        uartPutUInt(holder &- 1)
    }
}

@inline(never)
private func spinLockFail(_ lock: UnsafeMutablePointer<SpinLock>, _ what: StaticString,
                          holder: UInt64) -> Never {
    uartPuts("panic: spinlock '")
    uartPuts(lock.pointee.name)
    uartPuts("' ")
    uartPuts(what)
    uartPuts(" (cpu ")
    uartPutUInt(UInt64(currentCpuId()))
    uartPuts(", holder ")
    spinLockPutHolder(holder)
    uartPuts(")\n")
    klog(.panic, "spinlock", "spinlock misuse", holder)
    panicReboot(seconds: panicRebootDelay)
}

@inline(never)
private func spinLockReportStall(_ lock: UnsafeMutablePointer<SpinLock>, holder: UInt64) {
    uartPuts("warning: spinlock '")
    uartPuts(lock.pointee.name)
    uartPuts("' waited on for over 1 s (cpu ")
    uartPutUInt(UInt64(currentCpuId()))
    uartPuts(", holder ")
    spinLockPutHolder(holder)
    uartPuts(")\n")
}

#if SPINLOCK_MISUSE_INJECT
// Test-only (the spinlock-misuse-test kernel variant). Each mode misuses a lock
// the way that used to freeze the machine or race silently, and must now panic
// naming the lock. The mode comes from /chosen/bootargs:
//   (none)                   take one lock twice on the same CPU;
//   spinlock-misuse=release  release a lock nobody holds;
//   spinlock-misuse=assert   claim a lock is held when it is not.
// Never compiled into a production kernel.
var spinLockMisuseMode = 0
private var spinLockInjectLock = SpinLock("inject-test")

func spinLockMisuseInject() -> Never {
    withUnsafeMutablePointer(to: &spinLockInjectLock) { lock in
        switch spinLockMisuseMode {
        case 1:
            uartPuts("spinlock-misuse-test: releasing a lock nobody holds\n")
            spinLockRelease(lock, irq_save())
        case 2:
            uartPuts("spinlock-misuse-test: asserting a lock nobody holds\n")
            spinLockAssertHeld(lock)
        default:
            uartPuts("spinlock-misuse-test: taking one lock twice\n")
            _ = spinLockAcquire(lock)
            _ = spinLockAcquire(lock)
        }
    }
    uartPuts("spinlock-misuse-test: misuse went unnoticed\n")
    while true { wfi() }
}
#endif
