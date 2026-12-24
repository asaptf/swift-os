// SPDX-License-Identifier: Apache-2.0
// topology.swift - is what the firmware says about the CPUs something we can boot with?

/// The kernel keeps its per-CPU state by CPU number and looks for CPUs at 0..<cpuCount, so
/// the numbers must be exactly these, each once. The CPU we boot on is listed first, as 0.
func smpTopologyIsUsable() -> Bool {
    if platform.cpuCount == 0 || platform.cpuCount > smpMaxCpuCount() { return false }

    var seen: UInt64 = 0
    for index in 0..<platform.cpuCount {
        let cpu = platformCpuAff0(index)
        if cpu >= platform.cpuCount { return false }
        if seen & (1 << UInt64(cpu)) != 0 { return false }
        seen |= 1 << UInt64(cpu)
    }

    return platformCpuAff0(0) == 0
}

func smpPsciIsUsable() -> Bool {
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
