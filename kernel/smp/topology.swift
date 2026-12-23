// SPDX-License-Identifier: Apache-2.0
// topology.swift - DTB-discovered CPU topology checks for S0f.

func smpTopologySelfTest() -> Bool {
    if platform.cpuCount == 0 { return false }
    if platform.cpuCount > smpMaxCpuCount() { return false }

    var i: UInt32 = 0
    while i < platform.cpuCount {
        let aff0 = platformCpuAff0(i)
        if aff0 == UInt32.max { return false }
        if aff0 >= smpMaxCpuCount() { return false }
        i += 1
    }

    return platformCpuAff0(0) == 0
}

func smpPsciDiscoverySelfTest() -> Bool {
    if platform.psciMethod != platformPsciMethodHvc &&
       platform.psciMethod != platformPsciMethodSmc {
        return false
    }
    if platform.psciCpuOn == 0 { return false }

    // With one CPU the mask depends on where it came from. QEMU virt's device
    // tree only emits per-CPU enable-method properties when there are secondary
    // CPUs to release, so it is empty. ACPI declares PSCI once for the whole
    // platform (FADT), so the MADT walk marks every enabled CPU, the boot CPU
    // included.
    if platform.cpuCount <= 1 {
        let expected: UInt32 = platformDiscoveredFromAcpi ? UInt32(1) << platformCpuAff0(0) : 0
        return platform.cpuPsciEnableMask == expected
    }

    var i: UInt32 = 0
    while i < platform.cpuCount {
        if !platformCpuUsesPsci(i) { return false }
        i += 1
    }
    return true
}
