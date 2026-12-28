// SPDX-License-Identifier: Apache-2.0
// foundations.swift — self-tests of what the rest of the kernel stands on: atomics, Swift
// objects on the kernel heap, address spaces, copies from user memory, the log.

func checkFoundations() {
    selfTestCheck(atomicsWork(), "atomic operations work")
    selfTestCheck(spinLocksMaskInterrupts(), "a spinlock keeps interrupts out")
    selfTestCheck(classInstancesAreFreed(), "a class instance is freed with its last reference")
    selfTestCheck(addressSpacesAreSeparate(), "address spaces are separate and give their pages back")
    selfTestCheck(badUserCopiesAreReported(), "a copy from unmapped user memory is an error")
    selfTestCheck(logLevelsFilter(), "log levels decide what is logged")
    selfTestCheck(everyCpuCountsTime(), "every CPU counts its time", UInt64(platform.cpuCount))
}

private func atomicsWork() -> Bool {
    var storage: UInt64 = 1
    return withUnsafeMutablePointer(to: &storage) { word in
        guard smpAtomicFetchAdd(word, 4) == 1, smpAtomicLoad(word) == 5 else { return false }

        var expected: UInt64 = 5
        guard smpAtomicCompareExchange(word, expected: &expected, desired: 9) else { return false }

        // A failed exchange changes nothing and reports the value it found.
        expected = 5
        return !smpAtomicCompareExchange(word, expected: &expected, desired: 11)
            && expected == 9 && smpAtomicLoad(word) == 9
    }
}

/// An interrupt handler that needs a lock its own CPU holds would spin forever.
private func spinLocksMaskInterrupts() -> Bool {
    let irqMasked: UInt64 = 1 << 7
    var lock = SpinLock("selftest")
    let outside = irq_save()
    defer { irq_restore(outside) }
    enable_irq()
    let daif = withUnsafeMutablePointer(to: &lock) { spinLockAcquire($0) }
    let held = irq_save()
    irq_restore(held)
    withUnsafeMutablePointer(to: &lock) { spinLockRelease($0, daif) }
    let released = irq_save()
    return held & irqMasked != 0 && released & irqMasked == 0
}

private final class Counted {
    static var live = 0
    init() { Counted.live += 1 }
    deinit { Counted.live -= 1 }
}

private func classInstancesAreFreed() -> Bool {
    let used = swiftos_kernel_heap_used_bytes()
    var first: Counted? = Counted()
    var second = first
    first = nil
    let keptBySecond = Counted.live == 1 && second != nil
    second = nil
    return keptBySecond && Counted.live == 0 && swiftos_kernel_heap_used_bytes() == used
}

/// The same address in two address spaces leads to two different pages.
private func addressSpacesAreSeparate() -> Bool {
    let address: UInt = 0x9000_0000
    let freePages = pmmFreeCount()
    let spaces = (address_space_create(), address_space_create())
    let pages = (pmmAllocZeroedPage(), pmmAllocZeroedPage())
    guard spaces.0 != 0, spaces.1 != 0, pages.0 != 0, pages.1 != 0,
          address_space_map(spaces.0, address, pages.0, Int32(VM_PERM_USER_DATA)) == 0,
          address_space_map(spaces.1, address, pages.1, Int32(VM_PERM_USER_DATA)) == 0
    else { return false }

    frameStore(pages.0, 0xA5A5_0001)
    frameStore(pages.1, 0xB6B6_0002)
    let daif = irq_save()
    address_space_switch(spaces.0)
    let seenInFirst = frameLoad(address)
    address_space_switch(spaces.1)
    let seenInSecond = frameLoad(address)
    address_space_switch(mmu_kernel_ttbr0())
    irq_restore(daif)

    let translated = address_space_translate(spaces.0, address) == pages.0
        && address_space_translate(spaces.1, address) == pages.1
    address_space_destroy(spaces.0)
    address_space_destroy(spaces.1)
    return seenInFirst == 0xA5A5_0001 && seenInSecond == 0xB6B6_0002 && translated
        && pmmFreeCount() == freePages
}

private func frameStore(_ address: UInt, _ value: UInt64) {
    UnsafeMutableRawPointer(bitPattern: address)!.storeBytes(of: value, as: UInt64.self)
}

private func frameLoad(_ address: UInt) -> UInt64 {
    UnsafeRawPointer(bitPattern: address)!.load(as: UInt64.self)
}

/// A copy from or to a user address that nothing is mapped at reports all bytes as left.
private func badUserCopiesAreReported() -> Bool {
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64) { bytes in
        bytes.initialize(repeating: 0x5A)
        let start = bytes.baseAddress!
        return user_copy_in(start, userAccessMinVA, 64) == 64
            && user_copy_in(start, userAccessMaxVA - 3, 3) == 3
            && user_copy_out(userAccessMinVA + 1, start, 63) == 63
            && bytes.allSatisfy { $0 == 0x5A }
    }
}

/// tests/boot_test.sh also checks that the two hidden lines are not on the console.
private func logLevelsFilter() -> Bool {
    let before = logRingStatsTotalWritten()
    klog(.debug, "log", "this debug line should be filtered by default")
    klogSetSourceMinLevel("log_filter", .error)
    klog(.info, "log_filter", "this source-filtered info line should be hidden")
    let hidden = logRingStatsTotalWritten() == before
    klog(.error, "log_filter", "source override allows error")
    klogClearSourceMinLevels()
    return hidden && logRingStatsTotalWritten() == before + 1
}

private func everyCpuCountsTime() -> Bool {
    for cpu in 0..<platform.cpuCount {
        let idle = smpPerCpuIdleTicks(cpu) // first: both grow while we look
        let all = smpPerCpuTimerTicks(cpu)
        if all == 0 || idle > all { return false }
    }
    return true
}
