// SPDX-License-Identifier: Apache-2.0
// scheduling.swift — self-tests of kernel threads and of processes and threads on all CPUs.

private func kernelThreadBody(_ id: UInt) {
    for round in 0..<3 {
        uartPuts("kernel thread ")
        uartPutUInt(UInt64(id))
        uartPuts(" round ")
        uartPutUInt(UInt64(round))
        uartPuts("\n")
        schedYield()
    }
}

private let kernelThreadEntry: @convention(c) (UInt) -> Void = kernelThreadBody

/// Two kernel threads take turns on CPU 0 and end. No other CPU may run kernel threads.
func checkKernelThreads() {
    let started = threadCreate(kernelThreadEntry, 1) >= 0 && threadCreate(kernelThreadEntry, 2) >= 0
    schedYield() // comes back when both have ended
    selfTestCheck(started && schedAllThreadsDone(), "kernel threads took turns")

    var onlyCpu0 = smpPerCpuKernelSchedulerActivityCount(0) != 0
    for cpu in 1..<smpMaxCpuCount()
    where smpPerCpuKernelSchedulerReady(cpu) || smpPerCpuKernelSchedulerActivityCount(cpu) != 0 {
        onlyCpu0 = false
    }
    selfTestCheck(onlyCpu0, "kernel threads ran on CPU 0 only")
}

func checkScheduling() {
    let cpus = platform.cpuCount
    var allRun = true
    for cpu in 0..<cpus where !processCanRun(on: cpu) { allRun = false }
    selfTestCheck(allRun, "every CPU runs processes", UInt64(cpus))

    checkPreemption()
    checkProcessPlacement(cpus)
    checkThreadPlacement(cpus)
    checkResourceChurn(cpus)
}

/// Two processes that never give up the CPU share CPU 0. The first can only have been
/// switched to more than once if the timer took the CPU from it and the second one ran.
private func checkPreemption() {
    let image = selfTestImage("/bin/coproc")
    let (packedA, lengthA, countA) = packArgs(["coproc", "A"])
    let (packedB, lengthB, countB) = packArgs(["coproc", "B"])
    let a = processStart(image, packed: packedA, packedLen: lengthA, argc: countA, on: 0)
    let b = processStart(image, packed: packedB, packedLen: lengthB, argc: countB, on: 0)
    let first = processFinish(a)
    let second = processFinish(b)
    swiftos_kernel_free(UnsafeMutableRawPointer(bitPattern: packedA))
    swiftos_kernel_free(UnsafeMutableRawPointer(bitPattern: packedB))
    selfTestCheck(first.exitCode == 0 && second.exitCode == 0 && first.dispatchCount > 1,
                  "two busy processes shared CPU 0")
}

/// Start `copies` of a program, copy i on CPU i, wrapping around. True when each one ran
/// on its CPU alone and exited with status 0.
private func runCopies(_ copies: Int, of path: StaticString, _ arguments: [StaticString], cpus: UInt32) -> Bool {
    let image = selfTestImage(path)
    let (packed, packedLen, argc) = packArgs(arguments)
    defer { swiftos_kernel_free(UnsafeMutableRawPointer(bitPattern: packed)) }
    var slots = [Int](repeating: -1, count: copies)
    for i in 0..<copies {
        slots[i] = processStart(image, packed: packed, packedLen: packedLen, argc: argc, on: UInt32(i) % cpus)
    }
    var passed = true
    for i in 0..<copies {
        let finished = processFinish(slots[i])
        if finished.exitCode != 0 || finished.cpuMask != 1 << UInt64(UInt32(i) % cpus) { passed = false }
    }
    return passed
}

private func checkProcessPlacement(_ cpus: UInt32) {
    var passed = true
    for _ in 0..<3 where !runCopies(Int(cpus), of: "/bin/coproc", ["coproc", "placed"], cpus: cpus) {
        passed = false
    }
    selfTestCheck(passed, "processes ran on the CPUs they were placed on", UInt64(cpus))
}

/// Each run of threadsdemo starts two threads that share memory and wait for each other
/// on a futex. New threads go to the CPUs in turn, so a run per CPU reaches them all.
private func checkThreadPlacement(_ cpus: UInt32) {
    let image = selfTestImage("/bin/threadsdemo")
    let (packed, packedLen, argc) = packArgs(["threadsdemo"])
    defer { swiftos_kernel_free(UnsafeMutableRawPointer(bitPattern: packed)) }
    var passed = true
    var reached: UInt64 = 0
    for _ in 0..<cpus {
        var before = [UInt64](repeating: 0, count: Int(cpus))
        for cpu in 0..<cpus { before[Int(cpu)] = processDispatchCount(on: cpu) }
        let finished = processFinish(processStart(image, packed: packed, packedLen: packedLen, argc: argc, on: 0))
        if finished.exitCode != 0 || finished.cpuMask != 1 { passed = false }
        if finished.threadCpuMask.nonzeroBitCount != min(2, Int(cpus)) { passed = false }
        for cpu in 0..<cpus where finished.threadCpuMask & (1 << UInt64(cpu)) != 0 {
            if processDispatchCount(on: cpu) == before[Int(cpu)] { passed = false }
        }
        reached |= finished.threadCpuMask
    }
    selfTestCheck(passed && reached == (1 << UInt64(cpus)) - 1, "threads ran on every CPU", UInt64(cpus))
}

/// Copies of smprace allocate memory, files and pipes on all CPUs at once. Each checks its
/// own results, and all page frames must come back.
private func checkResourceChurn(_ cpus: UInt32) {
    let before = pmmFreeCount()
    let passed = runCopies(Int(cpus) + 2, of: "/bin/smprace", ["smprace", "R"], cpus: cpus)
    selfTestCheck(passed, "resource churn on every CPU passed", UInt64(cpus))
    selfTestCheck(pmmFreeCount() == before, "resource churn gave every page frame back")
}
