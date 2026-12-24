// SPDX-License-Identifier: Apache-2.0
// selftest.swift — checks that need the kernel's own view of itself: which CPU ran a
// process, how many page frames are free, whether a table is left clean. What a program
// can check from the shell belongs in tests/, with the kernel that ships.

/// Runs after boot, before the first login, with every CPU running processes. A failed
/// check panics; tests/boot_test.sh and tests/smp_boot_test.sh wait for the lines printed.
func runBootSelfTests() {
    checkFoundations()
    checkKernelThreads()
    runTestPrograms()
    checkScheduling()
    checkProgramsLeakNothing()
    checkOrphansAreReaped()
    runProcessListings()
    checkKernelTables()
    printLogTail()
}

/// Log that `what` holds, or panic.
func selfTestCheck(_ passed: Bool, _ what: StaticString, _ detail: UInt64 = 0) {
    if !passed {
        uartPuts("selftest FAIL: ")
        uartPuts(what)
        uartPuts("\n")
        kpanic("kernel self-test failed")
    }
    klog(.info, "selftest", what, detail)
}

/// The program at `path`, or a panic: an image without it cannot be tested.
func selfTestImage(_ path: StaticString) -> ProgramImage {
    guard let image = loadProgramImage(path) else {
        uartPuts("selftest FAIL: not on the disk: ")
        uartPuts(path)
        uartPuts("\n")
        kpanic("self-test program missing")
    }
    return image
}

/// Run a program on CPU 0 and return its exit code.
@discardableResult
func selfTestRun(_ path: StaticString, _ arguments: [StaticString]) -> Int {
    let (packed, packedLen, argc) = packArgs(arguments)
    defer { swiftos_kernel_free(UnsafeMutableRawPointer(bitPattern: packed)) }
    return processRunElf(selfTestImage(path), packed: packed, packedLen: packedLen, argc: argc)
}

/// The checks above took and dropped every one of these locks on all CPUs, thousands of
/// times. Each function here takes its lock again and looks at what it guards.
private func checkKernelTables() {
    selfTestCheck(processLiveCount() == 0 && processTablesAreClean(), "process tables are clean")
    selfTestCheck(futexWaitTableIsEmpty(), "futex wait table is empty")
    selfTestCheck(pmmS4aConcurrencySelfTest(), "page allocator is sound")
    selfTestCheck(swiftos_heap_s4c_self_test(), "kernel heap is sound")
    selfTestCheck(vfsS4bReadinessSelfTest(), "file tables are sound")
    selfTestCheck(pkgStoreS4dReadinessSelfTest(), "package store is sound")
    selfTestCheck(netS4eReadinessSelfTest(), "network tables are sound")
}

private func printLogTail() {
    klogRing(.info, "log_export", "tail serialization ready")
    logDumpRecent(32)
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 768) { buffer in
        let count = logFormatRecentTail(6, into: buffer.baseAddress!, capacity: buffer.count)
        uartPuts("LOG-EXPORT bytes=")
        uartPutUInt(UInt64(count))
        uartPuts("\nLOG-EXPORT-BEGIN\n")
        for i in 0..<count { uartPutc(buffer[i]) }
        uartPuts("LOG-EXPORT-END\n")
    }
}
