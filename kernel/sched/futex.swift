// SPDX-License-Identifier: Apache-2.0
// futex.swift — minimal fast userspace mutex primitive (rt-a).
//
// A futex lets a userland threading runtime block and wake the threads of its
// process by a user virtual address, without a syscall on the uncontended path. We implement
// the two operations a thread runtime needs to bootstrap a lock/condvar:
//
//   op = FUTEX_WAIT (0): if *uaddr == val, block the calling thread on uaddr
//                        until another thread wakes it. If *uaddr != val,
//                        return immediately (the value already changed).
//   op = FUTEX_WAKE (1): wake up to `val` threads waiting on uaddr; returns the
//                        number actually woken.
//
// A waiter is keyed by its address space (TTBR0) and the user VA. The threads of a
// process share one address space (thread_create), so they find each other. The VA
// alone is not enough: after a fork, parent and child wait on the same VAs, and one
// would take the wake-ups of the other. A futex in memory shared between processes
// (shmring) therefore does not work across them; nothing uses one. S5e protects the
// table with a real spinlock so FUTEX_WAIT compare-and-block and FUTEX_WAKE can
// run from different scheduler CPUs without a lost wakeup.

let futexWait = 0
let futexWake = 1

// Sized to the visible process-slot count: at most one thread per slot can be
// parked in futex_wait at any instant, so the table can never legitimately
// overflow. PT3a grows this table whenever process slots grow.
private var maxFutexWaiters = kInitialProcessSlots

// Parallel arrays: a waiter entry is (process slot, its address space, watched user VA).
private var futexSlot: UnsafeMutablePointer<Int>! = nil
private var futexSpace: UnsafeMutablePointer<UInt>! = nil
private var futexAddr: UnsafeMutablePointer<UInt>! = nil
private var futexSpinLock = SpinLock("futex")

@inline(__always)
private func futexLock() -> UInt64 {
    withUnsafeMutablePointer(to: &futexSpinLock) { spinLockAcquire($0) }
}

@inline(__always)
private func futexUnlock(_ daif: UInt64) {
    withUnsafeMutablePointer(to: &futexSpinLock) { spinLockRelease($0, daif) }
}

private func futexGrowTable<T>(_ old: UnsafeMutablePointer<T>?,
                               oldCount: Int,
                               newCount: Int,
                               defaultValue: T) -> UnsafeMutablePointer<T>? {
    if newCount <= 0 { return nil }
    let bytes = MemoryLayout<T>.stride * newCount
    guard let raw = swiftos_kernel_alloc(UInt(bytes), 16) else { return nil }
    let next = raw.bindMemory(to: T.self, capacity: newCount)
    var i = 0
    if let oldTable = old {
        while i < oldCount {
            next[i] = oldTable[i]
            i += 1
        }
    }
    while i < newCount {
        next[i] = defaultValue
        i += 1
    }
    return next
}

func futexEnsureWaiterCapacity(_ requestedCapacity: Int) -> Bool {
    let daif = futexLock()
    defer { futexUnlock(daif) }

    if futexSlot != nil && requestedCapacity <= maxFutexWaiters { return true }
    let oldCapacity = futexSlot == nil ? 0 : maxFutexWaiters
    let newCapacity = requestedCapacity > maxFutexWaiters ? requestedCapacity : maxFutexWaiters
    guard let nextSlot = futexGrowTable(futexSlot,
                                        oldCount: oldCapacity,
                                        newCount: newCapacity,
                                        defaultValue: -1),
          let nextSpace = futexGrowTable(futexSpace,
                                         oldCount: oldCapacity,
                                         newCount: newCapacity,
                                         defaultValue: UInt(0)),
          let nextAddr = futexGrowTable(futexAddr,
                                        oldCount: oldCapacity,
                                        newCount: newCapacity,
                                        defaultValue: UInt(0)) else {
        return false
    }
    futexSlot = nextSlot
    futexSpace = nextSpace
    futexAddr = nextAddr
    maxFutexWaiters = newCapacity
    return true
}

func futexS5eLockAcquireCount() -> UInt64 {
    withUnsafeMutablePointer(to: &futexSpinLock) { spinLockAcquireCount($0) }
}

func futexS5eLockContentionCount() -> UInt64 {
    withUnsafeMutablePointer(to: &futexSpinLock) { spinLockContentionCount($0) }
}

func futexS5eLockBoundaryHeldSelfTest() -> Bool {
    !withUnsafeMutablePointer(to: &futexSpinLock) { spinLockIsLocked($0) } && futexS5eLockAcquireCount() != 0
}

func futexS5eWaitTableIdleSelfTest() -> Bool {
    if withUnsafeMutablePointer(to: &futexSpinLock) { spinLockIsLocked($0) } { return false }
    if futexSlot == nil || futexSpace == nil || futexAddr == nil { return false }
    for i in 0..<maxFutexWaiters {
        if futexSlot[i] != -1 || futexSpace[i] != 0 || futexAddr[i] != 0 { return false }
    }
    return true
}

private let futexPrivateFlag: Int = 128 // FUTEX_PRIVATE_FLAG (Linux); ignored here.

/// futex(uaddr, op, val). Returns 0 (WAIT woke / value mismatch) or the number
/// of threads woken (WAKE); negative on error.
func futexOp(uaddrVA: UInt, op: Int, val: UInt) -> Int {
    var base = op & ~futexPrivateFlag
    // Abseil/V8 may pass FUTEX_WAIT_BITSET (+ optional FUTEX_CLOCK_REALTIME).
    // The kernel waiter is minimal: treat any wait-family op as FUTEX_WAIT.
    if base == 9 || base == (9 | 256) { base = futexWait }
    if base == 10 { base = futexWake } // FUTEX_WAKE_BITSET
    if base == futexWait {
        return futexWaitOn(uaddrVA, expected: UInt32(truncatingIfNeeded: val))
    }
    if base == futexWake {
        return futexWakeOn(uaddrVA, count: Int(bitPattern: val))
    }
    return Errno.invalid.code // EINVAL
}

/// The caller holds the futex lock.
private func futexClearEntry(_ i: Int) {
    futexSlot[i] = -1
    futexSpace[i] = 0
    futexAddr[i] = 0
}

private func futexWaitOn(_ uaddrVA: UInt, expected: UInt32) -> Int {
    // Validate the 4-byte user word lives in mapped, user-owned memory.
    guard let p = userReadableBuffer(uaddrVA, 4) else { return Errno.invalid.code }
    let word = UnsafeRawPointer(p)

    let daif = futexLock()
    // Compare under the futex lock: if it already differs, do not block (the
    // wake we would have waited for has effectively already happened).
    if word.load(as: UInt32.self) != expected {
        futexUnlock(daif)
        return 0
    }
    // Record this thread as a waiter AND mark it blocked under the same lock.
    // Yield happens after unlock so wakeups on other CPUs can take the lock and
    // make this slot runnable.
    let slot = processCurrentSlot()
    if slot < 0 {
        futexUnlock(daif)
        return Errno.invalid.code
    }
    var idx = -1
    for i in 0..<maxFutexWaiters where futexSlot[i] < 0 { idx = i; break }
    if idx < 0 {
        futexUnlock(daif)
        return Errno.again.code // EAGAIN: queue full
    }
    futexSlot[idx] = slot
    futexSpace[idx] = processCurrentAddressSpace()
    futexAddr[idx] = uaddrVA
    if !processPrepareBlockOnFutex() {
        futexClearEntry(idx)
        futexUnlock(daif)
        return Errno.invalid.code
    }
    futexUnlock(daif)
    processYieldAfterPreparedFutexBlock()
    if processSignalHasPending(slot) {
        // Woken by a signal, not by FUTEX_WAKE: the wait record may still be there.
        futexForgetSlot(slot)
        if signalPendingForCurrent() { return Errno.intr.code }
    }
    return 0
}

private func futexWakeOn(_ uaddrVA: UInt, count: Int) -> Int {
    if count <= 0 { return 0 }
    let space = processCurrentAddressSpace()
    let daif = futexLock()
    var woken = 0
    var i = 0
    while i < maxFutexWaiters && woken < count {
        if futexSlot[i] >= 0 && futexSpace[i] == space && futexAddr[i] == uaddrVA {
            let slot = futexSlot[i]
            futexClearEntry(i)
            processWakeFromFutex(slot)
            woken += 1
        }
        i += 1
    }
    futexUnlock(daif)
    return woken
}

/// Drop any futex wait records for a slot that is exiting, so a stale entry can
/// never wake (or be counted against) a reused slot.
func futexForgetSlot(_ slot: Int) {
    let daif = futexLock()
    for i in 0..<maxFutexWaiters where futexSlot[i] == slot {
        futexClearEntry(i)
    }
    futexUnlock(daif)
}
