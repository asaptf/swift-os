// SPDX-License-Identifier: Apache-2.0
// percpu.swift - fixed per-CPU state scaffold for SMP bring-up.
//
// The storage stays heap-free and fixed-size so secondary CPUs can mark their
// own early state without touching allocator-backed scheduler/VFS structures.

private let smpMaxCpus = 8

private let smpCpuFlagInitialized: UInt64 = 1 << 0
private let smpCpuFlagOnline: UInt64 = 1 << 1
private let smpCpuFlagKernelSchedulerReady: UInt64 = 1 << 2
private let smpNoThread: Int32 = -1
private let smpNoProcess: Int32 = -1
private let smpUninitializedCpu: UInt32 = 0xFFFF_FFFF

@_alignment(16) private struct SMPPerCpuState {
    var flags: UInt64 = 0
    var logicalId: UInt32 = smpUninitializedCpu
    var kernelSchedulerActivityCount: UInt32 = 0
    var timerTicks: UInt64 = 0
    var idleTicks: UInt64 = 0
    var currentThread: Int32 = smpNoThread
    var currentProcess: Int32 = smpNoProcess
    var runQueueHead: Int32 = smpNoThread
    var runQueueTail: Int32 = smpNoThread
    var el0SwitchCount: UInt64 = 0
}

// Fixed static storage: no Swift Array, no heap, and safe to address before any
// future secondary CPU is allowed to call allocator-backed code.
private var smpCpuState: InlineArray<8, SMPPerCpuState> = .init(repeating: SMPPerCpuState())
private var smpIpiLastSourceCpu: InlineArray<8, UInt64> = .init(repeating: UInt64.max)
private var smpIpiAnsweredMask: UInt64 = 0

@inline(__always)
private func smpValidCpu(_ cpu: UInt32) -> Bool {
    cpu < UInt32(smpMaxCpus)
}

@inline(__always)
func smpMaxCpuCount() -> UInt32 {
    UInt32(smpMaxCpus)
}

func smpEarlyInitCurrentCpu() -> Bool {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return false }

    let idx = Int(cpu)
    smpCpuState[idx].flags = 0
    smpCpuState[idx].logicalId = cpu
    smpCpuState[idx].kernelSchedulerActivityCount = 0
    smpCpuState[idx].timerTicks = 0
    smpCpuState[idx].idleTicks = 0
    smpCpuState[idx].currentThread = smpNoThread
    smpCpuState[idx].currentProcess = smpNoProcess
    smpCpuState[idx].runQueueHead = smpNoThread
    smpCpuState[idx].runQueueTail = smpNoThread
    smpCpuState[idx].el0SwitchCount = 0

    withUnsafeMutablePointer(to: &smpCpuState[idx].flags) { flags in
        smpAtomicStore(flags, smpCpuFlagInitialized)
    }
    return true
}

func smpCpuInitialized(_ cpu: UInt32) -> Bool {
    if !smpValidCpu(cpu) { return false }
    let idx = Int(cpu)
    let flags = withUnsafeMutablePointer(to: &smpCpuState[idx].flags) { flags in
        smpAtomicLoad(flags)
    }
    return (flags & smpCpuFlagInitialized) != 0 && smpCpuState[idx].logicalId == cpu
}

func smpMarkCurrentCpuOnline() {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    let idx = Int(cpu)
    withUnsafeMutablePointer(to: &smpCpuState[idx].flags) { flags in
        let current = smpAtomicLoad(flags)
        smpAtomicStore(flags, current | smpCpuFlagInitialized | smpCpuFlagOnline)
    }
}

func smpCpuOnline(_ cpu: UInt32) -> Bool {
    if !smpValidCpu(cpu) { return false }
    let idx = Int(cpu)
    let flags = withUnsafeMutablePointer(to: &smpCpuState[idx].flags) { flags in
        smpAtomicLoad(flags)
    }
    return (flags & smpCpuFlagOnline) != 0 && smpCpuState[idx].logicalId == cpu
}

func smpMarkKernelSchedulerReadyForCurrentCpu() {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    let idx = Int(cpu)
    withUnsafeMutablePointer(to: &smpCpuState[idx].flags) { flags in
        let current = smpAtomicLoad(flags)
        smpAtomicStore(flags, current | smpCpuFlagKernelSchedulerReady)
    }
}

func smpSetCurrentThreadForCurrentCpu(_ thread: Int32) {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    smpCpuState[Int(cpu)].currentThread = thread
}

func smpSetCurrentProcessForCurrentCpu(_ process: Int32) {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    smpCpuState[Int(cpu)].currentProcess = process
}

@discardableResult
func smpSetProcessRunQueueForCpu(_ cpu: UInt32, head: Int32, tail: Int32) -> Bool {
    if !smpValidCpu(cpu) { return false }
    let idx = Int(cpu)
    smpCpuState[idx].runQueueHead = head
    smpCpuState[idx].runQueueTail = tail
    return true
}

func smpRecordEl0SwitchForCurrentCpu() {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    smpCpuState[Int(cpu)].el0SwitchCount &+= 1
}

func smpRecordKernelSchedulerActivityForCurrentCpu() {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    smpCpuState[Int(cpu)].kernelSchedulerActivityCount &+= 1
}

func smpRecordTimerTickForCurrentCpu() {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    smpCpuState[Int(cpu)].timerTicks &+= 1
}

func smpRecordIdleTickForCurrentCpu() {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    smpCpuState[Int(cpu)].idleTicks &+= 1
}

func smpPerCpuTimerTicks(_ cpu: UInt32) -> UInt64 {
    if !smpValidCpu(cpu) { return 0 }
    return smpCpuState[Int(cpu)].timerTicks
}

func smpPerCpuIdleTicks(_ cpu: UInt32) -> UInt64 {
    if !smpValidCpu(cpu) { return 0 }
    return smpCpuState[Int(cpu)].idleTicks
}

#if KERNEL_SELFTEST
func smpPerCpuProcessRunQueueIdle(_ cpu: UInt32) -> Bool {
    if !smpValidCpu(cpu) { return false }
    let state = smpCpuState[Int(cpu)]
    return state.runQueueHead == smpNoThread && state.runQueueTail == smpNoThread
}

func smpPerCpuEl0SwitchCount(_ cpu: UInt32) -> UInt64 {
    if !smpValidCpu(cpu) { return 0 }
    return smpCpuState[Int(cpu)].el0SwitchCount
}
#endif

/// Note that this CPU got an inter-processor interrupt, and from whom.
func smpRecordIpiForCurrentCpu(source: UInt32) {
    let cpu = currentCpuId()
    if !smpValidCpu(cpu) { return }
    withUnsafeMutablePointer(to: &smpIpiLastSourceCpu[Int(cpu)]) { lastSource in
        smpAtomicStore(lastSource, UInt64(source))
    }
    withUnsafeMutablePointer(to: &smpIpiAnsweredMask) { mask in
        var seen = smpAtomicLoad(mask)
        while !smpAtomicCompareExchange(mask, expected: &seen, desired: seen | (1 << UInt64(cpu))) {}
    }
}

func smpPerCpuIpiLastSource(_ cpu: UInt32) -> UInt64 {
    if !smpValidCpu(cpu) { return UInt64.max }
    return withUnsafeMutablePointer(to: &smpIpiLastSourceCpu[Int(cpu)]) { source in
        smpAtomicLoad(source)
    }
}

func smpForgetAnsweredIpis() {
    withUnsafeMutablePointer(to: &smpIpiAnsweredMask) { smpAtomicStore($0, 0) }
}

/// The CPUs that got an inter-processor interrupt since smpForgetAnsweredIpis, a bit each.
func smpIpiAnswers() -> UInt64 {
    withUnsafeMutablePointer(to: &smpIpiAnsweredMask) { smpAtomicLoad($0) }
}

#if KERNEL_SELFTEST
func smpPerCpuKernelSchedulerReady(_ cpu: UInt32) -> Bool {
    if !smpValidCpu(cpu) { return false }
    let idx = Int(cpu)
    let flags = withUnsafeMutablePointer(to: &smpCpuState[idx].flags) { flags in
        smpAtomicLoad(flags)
    }
    return (flags & smpCpuFlagOnline) != 0 &&
           (flags & smpCpuFlagKernelSchedulerReady) != 0 &&
           smpCpuState[idx].logicalId == cpu &&
           smpCpuState[idx].currentThread != smpNoThread
}

func smpPerCpuKernelSchedulerActivityCount(_ cpu: UInt32) -> UInt32 {
    if !smpValidCpu(cpu) { return 0 }
    return smpCpuState[Int(cpu)].kernelSchedulerActivityCount
}
#endif

func smpPerCpuSchedulerIdle(_ cpu: UInt32) -> Bool {
    if !smpValidCpu(cpu) { return false }
    let idx = Int(cpu)
    let state = smpCpuState[idx]
    let flags = withUnsafeMutablePointer(to: &smpCpuState[idx].flags) { flags in
        smpAtomicLoad(flags)
    }
    return state.currentThread == smpNoThread &&
           state.currentProcess == smpNoProcess &&
           state.runQueueHead == smpNoThread &&
           state.runQueueTail == smpNoThread &&
           state.kernelSchedulerActivityCount == 0 &&
           state.el0SwitchCount == 0 &&
           (flags & smpCpuFlagKernelSchedulerReady) == 0
}
