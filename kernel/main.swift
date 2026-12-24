// SPDX-License-Identifier: Apache-2.0
// main.swift — Swift kernel entry point.
//
// The assembly boot stub (arch/aarch64/boot.S) sets up the stack and clears
// BSS, then calls `kernel_main`. We are at EL1, single core, MMU off.
//
// M0 goal: prove the Swift toolchain, boot path, and UART all work by printing
// a banner to the serial console. Everything else arrives in later milestones.

final class HeapProbe {
    let a: UInt
    let b: UInt

    init(_ a: UInt, _ b: UInt) {
        self.a = a
        self.b = b
    }

    func sum() -> UInt {
        a + b
    }
}

private var retainedProbe: HeapProbe? = nil

/// Enable the MMU using the static boot page tables (kernel/mm/vm.c — these do
/// not draw from the PMM). DTB parsing runs before this, so the parser avoids
/// large value-copy layouts that would make Swift emit unaligned wide loads.
private func enableMMU() {
    uartPuts("swift-os M3: enabling MMU\n")
    mmu_init_identity_map()
    // LM4: map RAM above the 1 GiB linear boundary into the high-RAM window so it
    // is usable for bulk user data pages (a real model). No-op when RAM ≤ 1 GiB.
    setupHighRamWindow()
    uartPuts("M3 probe: page tables initialized\n")
    mmu_configure_translation()
    uartPuts("M3 probe: translation registers configured\n")
    mmu_enable_sctlr()
    uartPuts("M3 probe: MMU enable returned\n")

    if mmu_is_enabled() == 0 {
        kpanic("MMU did not enable")
    }
}

/// Exercise the page map/translate/unmap path. Requires the PMM (allocates a
/// scratch frame), so it runs after pmmInit; the MMU is already enabled.
private func runVirtualMemoryProbe() {
    let physicalPage = pmmAllocZeroedPage()
    if physicalPage == 0 {
        kpanic("VM probe page allocation failed")
    }
    let rawPage = UnsafeMutableRawPointer(bitPattern: physicalPage)!
    let testVA: UInt = 0x8000_0000
    if vm_map_page(testVA, physicalPage, UInt32(VM_ATTR_NORMAL)) != 0 {
        kpanic("vm_map_page failed")
    }

    if vm_translate(testVA) != physicalPage {
        kpanic("vm_translate after map failed")
    }

    let mapped = UnsafeMutableRawPointer(bitPattern: testVA)!
    mapped.storeBytes(of: UInt64(0xA11C_A7ED_0000_0003), as: UInt64.self)
    let stored = rawPage.load(as: UInt64.self)
    if stored != 0xA11C_A7ED_0000_0003 {
        kpanic("mapped VA write did not reach PA")
    }

    if vm_unmap_page(testVA) != 0 || vm_translate(testVA) != 0 {
        kpanic("vm_unmap_page failed")
    }

    uartPuts("M3 OK: MMU enabled and page map/unmap works\n")
}

private func runAddressSpaceProbe() {
    uartPuts("swift-os M4.5: per-process address spaces\n")

    let as1 = address_space_create()
    let as2 = address_space_create()
    if as1 == 0 || as2 == 0 {
        kpanic("address_space_create failed")
    }

    let p1 = pmmAllocZeroedPage()
    let p2 = pmmAllocZeroedPage()
    if p1 == 0 || p2 == 0 {
        kpanic("AS probe page allocation failed")
    }

    // Same virtual address, two address spaces, two physical frames.
    let va: UInt = 0x9000_0000
    if address_space_map(as1, va, p1, Int32(VM_PERM_USER_DATA)) != 0 ||
        address_space_map(as2, va, p2, Int32(VM_PERM_USER_DATA)) != 0 {
        kpanic("address_space_map failed")
    }

    UnsafeMutableRawPointer(bitPattern: p1)!.storeBytes(of: UInt64(0xA5A5_0001), as: UInt64.self)
    UnsafeMutableRawPointer(bitPattern: p2)!.storeBytes(of: UInt64(0xB6B6_0002), as: UInt64.self)

    address_space_switch(as1)
    let seenIn1 = UnsafeMutableRawPointer(bitPattern: va)!.load(as: UInt64.self)
    address_space_switch(as2)
    let seenIn2 = UnsafeMutableRawPointer(bitPattern: va)!.load(as: UInt64.self)
    address_space_switch(mmu_kernel_ttbr0())

    if seenIn1 != 0xA5A5_0001 || seenIn2 != 0xB6B6_0002 {
        kpanic("address space isolation broken")
    }
    if address_space_translate(as1, va) != p1 || address_space_translate(as2, va) != p2 {
        kpanic("address_space_translate mismatch")
    }

    uartPuts("M4.5 AS: per-process isolation OK\n")
}

/// D0: bring the persistent "data" disk into play. Independent of the read-only
/// base/store, this is a writable virtio-blk device (sector-0 magic "SWDATAFS")
/// that will host the /data tier (datafs, D1+). Here we only prove end-to-end
/// persistence: read a boot counter near the start of the disk, increment it,
/// write it back, and flush. The counter surviving across reboots is the D0
/// acceptance (tests/data_persist_test.sh).
private func runDataDeviceProbeD0() {
    if !virtioBlkDataAvailable() {
        uartPuts("D0: no data disk attached\n")
        return
    }
    uartPuts("D0: data device, ")
    uartPutUInt(virtioBlkDataCapacitySectors())
    uartPuts(" sectors\n")

    // Boot counter at a fixed byte offset (sector 2), clear of the D1 superblock.
    let counterOff: UInt64 = 1024
    var buf = [UInt8](repeating: 0, count: 8)
    let rrc = buf.withUnsafeMutableBytes { raw -> Int32 in
        virtioBlkDataReadRange(counterOff, raw.baseAddress, 8)
    }
    if rrc != 0 {
        uartPuts("D0: data read failed, rc ")
        uartPutUInt(UInt64(bitPattern: Int64(rrc)))
        uartPuts("\n")
        return
    }
    var count: UInt64 = 0
    var k = 0
    while k < 8 { count |= UInt64(buf[k]) << (8 * UInt64(k)); k += 1 }
    count &+= 1
    k = 0
    while k < 8 { buf[k] = UInt8((count >> (8 * UInt64(k))) & 0xFF); k += 1 }
    let wrc = buf.withUnsafeBytes { raw -> Int32 in
        virtioBlkDataWriteRange(counterOff, raw.baseAddress, 8)
    }
    if wrc != 0 {
        uartPuts("D0: data write failed, rc ")
        uartPutUInt(UInt64(bitPattern: Int64(wrc)))
        uartPuts("\n")
        return
    }
    _ = virtioBlkDataFlush()
    uartPuts("D0 OK: data disk persistent, boot count ")
    uartPutUInt(count)
    uartPuts("\n")
}

/// D2: confirm the durable-sync path. fsync/fdatasync/sync now flush the data
/// disk's write cache to stable media. Here we prove the flush mechanism runs
/// after datafs is mounted; the userland fsync() -> SYS_FSYNC path is exercised
/// end-to-end by durable SQLite (D3).
private func runFsyncProbeD2() {
    if !virtioBlkDataAvailable() { return }
    let rc = virtioBlkDataFlush()
    if rc != 0 {
        uartPuts("D2: data flush failed, rc ")
        uartPutUInt(UInt64(bitPattern: Int64(rc)))
        uartPuts("\n")
        return
    }
    uartPuts("D2 OK: data sync path ready, flush count ")
    uartPutUInt(virtioBlkDataFlushCount())
    uartPuts("\n")
}

/// M11b: probe the virtio-blk disk. Bring up the block device discovered in the
/// virtio-mmio window, read sector 0, and report it. When the attached disk is a
/// packed base image its first bytes are the ASCII magic "SWOSBASE", which we
/// recognise here — the M11c on-disk filesystem will build on this read path.
// H2: prove the virtio transport actually exchanges a virtqueue. After
// virtioRngInit binds (over virtio-mmio on QEMU `virt`, or virtio-pci on
// `-cpu max` / the Hetzner VM), request entropy and confirm bytes came back
// through the used ring — a full descriptor → avail → notify → used round trip.
private func runVirtioRngQueueProbeH2() {
    let page = pmm_alloc_page()
    if page == 0 { return }
    let dst = UnsafeMutablePointer<UInt8>(bitPattern: page)!
    let want = 32
    let n = virtioRngRead(dst, want)
    var nonzero = 0
    if n > 0 {
        var i = 0
        while i < n { if dst[i] != 0 { nonzero += 1 }; i += 1 }
    }
    pmm_free_page(page)

    if n == want {
        uartPuts("H2 OK: virtio-")
        uartPuts(virtioRngTransportName())
        uartPuts(" rng exchanged a queue, bytes ")
        uartPutUInt(UInt64(n))
        uartPuts(" nonzero ")
        uartPutUInt(UInt64(nonzero))
        uartPuts("\n")
        klog(.info, "pci", "H2 OK: virtio transport exchanged a queue", UInt64(n))
    } else {
        uartPuts("H2 WARN: virtio rng queue exchange incomplete\n")
    }
}

private func runVirtioBlkProbe() {
    let cap = virtioBlkInit(platform.virtioMmioBase,
                            platform.virtioMmioStride,
                            platform.virtioMmioCount)
    if cap == 0 {
        uartPuts("M11b: no virtio-blk disk attached\n")
        return
    }
    uartPuts("M11b: virtio-blk disk, capacity ")
    uartPutUInt(cap)
    uartPuts(" sectors\n")

    var sector = [UInt8](repeating: 0, count: 512)
    let rc = sector.withUnsafeMutableBytes { raw -> Int32 in
        virtioBlkRead(0, raw.baseAddress)
    }
    if rc != 0 {
        uartPuts("M11b: sector 0 read failed, rc ")
        uartPutUInt(UInt64(bitPattern: Int64(rc)))
        uartPuts("\n")
        return
    }

    let magic: StaticString = "SWOSBASE"
    var isBase = true
    magic.withUTF8Buffer { m in
        for i in 0..<m.count where sector[i] != m[i] { isBase = false }
    }
    if isBase {
        klog(.info, "disk", "M11b OK: sector 0 read from disk, SWOSBASE magic verified")
    } else {
        uartPuts("M11b: sector 0 read from disk, first bytes ")
        for i in 0..<8 {
            uartPutHex(UInt(sector[i]))
            uartPutc(0x20)
        }
        uartPuts("\n")
    }
}

/// Print a MAC address as `aa:bb:cc:dd:ee:ff`.
private func printMac(_ m: MAC) {
    let bytes = [m.a, m.b, m.c, m.d, m.e, m.f]
    for (i, byte) in bytes.enumerated() {
        if i != 0 { uartPutc(0x3A) } // ':'
        let hi = byte >> 4, lo = byte & 0xF
        uartPutc(hi < 10 ? 0x30 + hi : 0x61 + (hi - 10))
        uartPutc(lo < 10 ? 0x30 + lo : 0x61 + (lo - 10))
    }
}

/// Print an IPv4 address in dotted decimal.
private func printIPv4(_ ip: IPv4) {
    uartPutUInt(UInt64((ip >> 24) & 0xFF))
    uartPutc(0x2E)
    uartPutUInt(UInt64((ip >> 16) & 0xFF))
    uartPutc(0x2E)
    uartPutUInt(UInt64((ip >> 8) & 0xFF))
    uartPutc(0x2E)
    uartPutUInt(UInt64(ip & 0xFF))
}

/// net-a: bring up virtio-net and exercise the sans-IO stack against the QEMU
/// user-net (slirp) gateway. We ARP for 10.0.2.2, then send an ICMP echo request
/// and wait for the reply — proving driver RX/TX plus the Ethernet/ARP/IPv4/ICMP
/// core end to end. A no-op (one log line) when no NIC is attached, so the other
/// boot/test paths are unaffected (mirrors runVirtioBlkProbe).
private func runVirtioNetProbe() {
    netInit()   // brings up the NIC + the shared NetStack the socket layer uses
    if !netIsReady() {
        return  // netInit already logged "net: no virtio-net device attached"
    }
    uartPuts("net-a: virtio-net up, MAC ")
    printMac(netCurrentMac())
    uartPuts("\n")

    let gwIP = netGatewayIP

    // 1) Resolve the gateway's MAC via ARP.
    netProbeSendArpRequest(targetIP: gwIP)
    var gwMac = MAC()
    var resolved = false
    var spins = 0
    while spins < 4_000_000 && !resolved {
        let r = netProbePollArp(targetIP: gwIP)
        if r.resolved { gwMac = r.mac; resolved = true }
        spins += 1
    }
    if !resolved {
        if gwIP == netFallbackGatewayIP {
            uartPuts("net-a: ARP for 10.0.2.2 timed out\n")
        } else {
            uartPuts("net-a: ARP for gateway ")
            printIPv4(gwIP)
            uartPuts(" timed out\n")
        }
        return
    }
    if gwIP == netFallbackGatewayIP {
        uartPuts("net-a: ARP reply, 10.0.2.2 is at ")
    } else {
        uartPuts("net-a: ARP reply, gateway ")
        printIPv4(gwIP)
        uartPuts(" is at ")
    }
    printMac(gwMac)
    uartPuts("\n")

    // 2) Ping the gateway: send an ICMP echo request and await the echo reply.
    netProbeSendEchoRequest(toMac: gwMac, toIP: gwIP, id: 0x1234, seq: 1, payloadLen: 32)
    var got = false
    spins = 0
    while spins < 4_000_000 && !got {
        if netProbePollEcho() { got = true }
        spins += 1
    }
    if got {
        if gwIP == netFallbackGatewayIP {
            uartPuts("net-a OK: ICMP echo reply from 10.0.2.2\n")
        } else {
            uartPuts("net-a OK: ICMP echo reply from gateway ")
            printIPv4(gwIP)
            uartPuts("\n")
        }
    } else {
        uartPuts("net-a: ICMP echo reply timed out\n")
    }
}

private func runInit() {
    uartPuts("swift-os M12c: starting swos-init\n")
    // Keep the system usable: when a session ends, start a fresh login rather
    // than leaving the VM idle.
    //
    // A started session is the healthy boot that clears the consecutive-panic
    // counter. Any earlier, and a machine that cannot start one would reboot forever.
    while true {
        if let initImage = loadProgramImage("/bin/swos-init") {
            let (p, n, argc) = packArgs(["swos-init"])
            let code = processRunElf(initImage, packed: p, packedLen: n, argc: argc,
                                     onStart: panicLoopMarkHealthyBoot)
            uartPuts("M12c: session ended, code ")
            uartPutUInt(UInt64(code))
            uartPuts("; restarting init\n")
            continue
        }
        if let login = loadProgramImage("/bin/console-login") {
            uartPuts("M12c: /bin/swos-init missing; starting console-login\n")
            let (p, n, argc) = packArgs(["console-login"])
            let code = processRunElf(login, packed: p, packedLen: n, argc: argc,
                                     onStart: panicLoopMarkHealthyBoot)
            uartPuts("M12c: session ended, code ")
            uartPutUInt(UInt64(code))
            uartPuts("; restarting login\n")
            continue
        }
        // No init/login program on disk: fall back to a raw shell so the system
        // is still usable (e.g. a minimal base image built without login).
        uartPuts("M12c: init/login missing; starting raw shell\n")
        guard let image = resolveBusyboxImage() else {
            uartPuts("init: no shell or login program on the base image; halting\n")
            while true { wfi() }
        }
        let (p, n, argc) = packArgs(["sh"])
        _ = processRunElf(image, packed: p, packedLen: n, argc: argc,
                          onStart: panicLoopMarkHealthyBoot)
    }
}

private func runTtyDemo() {
    uartPuts("swift-os M7: interactive tty + signals\n")
    guard let img = loadProgramImage("/bin/ttydemo") else { return }
    let (p, n, argc) = packArgs(["ttydemo"])
    let code = processRunElf(img, packed: p, packedLen: n, argc: argc)
    if processLastKilledBySignal() {
        uartPuts("M7 OK: foreground interrupted by Ctrl-C (SIGINT), status ")
    } else {
        uartPuts("M7: tty process exited, code ")
    }
    uartPutUInt(UInt64(code))
    uartPuts("\n")
}

@_cdecl("exception_handler")
func exceptionHandler() {
    uartPuts("panic: unexpected EL1 exception\n")
    uartPuts("  ESR_EL1=")
    uartPutHex(UInt(read_esr_el1()))
    uartPuts("\n  ELR_EL1=")
    uartPutHex(UInt(read_elr_el1()))
    uartPuts("\n  FAR_EL1=")
    uartPutHex(UInt(read_far_el1()))
    uartPuts("\n  SCTLR_EL1=")
    uartPutHex(UInt(read_sctlr_el1()))
    uartPuts("\n  CPACR_EL1=")
    uartPutHex(UInt(read_cpacr_el1()))
    uartPuts("\n")
    // A kernel-level fault is unrecoverable, but a headless server should not be
    // left wedged forever: count down (visible on the console) and auto-reboot so
    // it returns to service. panicReboot never returns. See kernel/power/power.swift.
    panicReboot(seconds: panicRebootDelay)
}

@_cdecl("irq_handler")
func irqHandler(_ framePointer: UnsafeMutableRawPointer) {
    // Capture the interrupted exception level before any handler runs (SPSR_EL1
    // still holds the pre-IRQ PSTATE; no nested EL1 exception is taken here).
    // M[3:0] == 0 means EL0t — user code was running. Used for CPU accounting.
    let fromEL0 = (read_spsr_el1() & 0xF) == 0

    let iar = gicAcknowledge()
    let interruptId = iar & 0x3FF

    if interruptId == physicalTimerIrq && currentCpuId() != 0 {
        smpRecordTimerTickForCurrentCpu()
        if !processSecondarySchedulerCanTickForCurrentCpu() {
            smpRecordIdleTickForCurrentCpu()
        }
        timerScheduleNext()
    } else if interruptId == smpIpiInterruptId {
        smpHandleIpi(iar)
    } else if interruptId == smpRescheduleInterruptId {
        // Nothing to do: the scheduler looks at its run queue when it wakes.
    } else if interruptId == physicalTimerIrq {
        timerHandleTick()
    } else if interruptId == uartIrqId {
        uartHandleRx()
    } else if interruptId != gicSpuriousInterrupt {
        uartPuts("unexpected IRQ ")
        uartPutUInt(UInt64(interruptId))
        uartPuts("\n")
    }

    if interruptId != gicSpuriousInterrupt {
        gicEndInterrupt(iar)
    }

    // Everything below runs after the EOI so a context switch / process
    // termination never leaves an interrupt active at the GIC.
    if interruptId == physicalTimerIrq && currentCpuId() == 0 {
        virtioKbdDrain() // poll the graphical-window keyboard into the tty
        fb_cursor_blink() // blink the on-screen cursor (no-op without a framebuffer)
        schedulerTick()  // M4.5 kernel-thread scheduler (idle once its demo ends)
        processOnTick(fromEL0: fromEL0)  // preempt the current EL0 process + CPU accounting
    } else if interruptId == physicalTimerIrq && processSecondarySchedulerCanTickForCurrentCpu() {
        processOnTick(fromEL0: fromEL0)
    } else if interruptId == uartIrqId {
        processOnConsoleInput()
    }

    // A signal can be raised by another CPU or another process at any time, so
    // every return to user code looks for one. The timer tick bounds the wait to
    // one tick for a process that makes no syscalls. Never when EL1 was
    // interrupted: a blocked syscall notices the signal itself and cleans up.
    if fromEL0 {
        signalDeliverToCurrentFrame(framePointer.assumingMemoryBound(to: UInt.self))
    }
}

// C5i: set once at boot. False when the userland driver service owns virtio-input
// (the kernel never called virtioKbdInit), so the per-tick drain is skipped
// entirely rather than calling into a dormant getchar each tick.
private var kernelPolledKbdActive = false

/// Drain any keystrokes from the virtio-input keyboard into the tty line
/// discipline, exactly as the UART IRQ feeds serial input. No-op when there is
/// no keyboard device, or (C5i) when the userland driver owns it.
private func virtioKbdDrain() {
    if !kernelPolledKbdActive { return }
    while true {
        let b = virtioKbdGetchar()
        if b < 0 { break }
        ttyOnInput(UInt8(b & 0xFF))
    }
}

@_cdecl("sync_lower_el_aarch64_handler")
func syncLowerELAArch64Handler(_ framePointer: UnsafeMutableRawPointer) {
    let esr = read_esr_el1()
    let exceptionClass = (esr >> 26) & 0x3F
    if exceptionClass == 0x15 {
        let frame = framePointer.assumingMemoryBound(to: UInt.self)
        syscallDispatch(number: frame[8], frame: frame)
        return
    }
    if exceptionClass == 0x24 {
        let far = UInt(read_far_el1())
        let dfsc = esr & 0x3F
        // I2b: demand-page a lazily-reserved file-backed mmap region. This is a
        // translation fault on an unmapped page; it is disjoint from COW below,
        // which is a write *permission* fault on a still-mapped shared page.
        let isTranslationFault = dfsc >= 0x4 && dfsc <= 0x7
        if isTranslationFault && processHandleFileFault(far) { return }
        let isWrite = (esr & (1 << 6)) != 0
        let isPermissionFault = dfsc >= 0xC && dfsc <= 0xF
        if isWrite && isPermissionFault {
            let ttbr0 = processCurrentAddressSpace()
            if ttbr0 != 0 {
                let resolved = processWithCurrentAddressSpaceLocked {
                    addressSpaceHandleCowFaultForActiveCpuMask(ttbr0,
                                                               far,
                                                               processCurrentAddressSpaceActiveCpuMask())
                }
                if resolved { return }
            }
        }
    }

    // Any other synchronous exception taken from EL0 is a fault in the user
    // process, not the kernel: a BRK/trap from an aborting runtime (V8 emits
    // `brk` on FatalProcessOutOfMemory / CHECK failures), an illegal/undefined
    // instruction, an alignment fault, or an unhandled data/instruction abort.
    // It must terminate the offending process with the matching signal, never
    // halt the kernel. (A same-EL/EL1 fault routes to a different vector and is
    // still a hard panic there.) Map the exception class to a signal, log the
    // fault for postmortem, then zombify the process and reschedule.
    let sig: Int
    switch exceptionClass {
    case 0x3C, 0x38, 0x30, 0x31, 0x32, 0x33: sig = SIGTRAP // BRK/BKPT/breakpoint/step/watchpoint
    case 0x00, 0x0E:                         sig = SIGILL  // unknown reason / illegal execution state
    case 0x22, 0x26:                         sig = SIGBUS  // PC / SP misalignment
    case 0x20, 0x21, 0x24, 0x25:             sig = SIGSEGV // instruction / data abort
    default:                                 sig = SIGILL
    }
    uartPuts("EL0 fault -> terminate proc by signal ")
    uartPutHex(UInt(sig))
    uartPuts(" ESR_EL1=")
    uartPutHex(UInt(esr))
    uartPuts(" ELR_EL1=")
    uartPutHex(UInt(read_elr_el1()))
    uartPuts(" FAR_EL1=")
    uartPutHex(UInt(read_far_el1()))
    // SP_EL0/FP are what separate a stack overflow (SP has walked below the
    // mapped stack, FAR tracks SP) from a wild store (SP still sane, FAR far
    // away). Postmortem cannot reconstruct either from ESR/FAR alone.
    let faultFrame = framePointer.assumingMemoryBound(to: UInt.self)
    uartPuts(" SP_EL0=")
    uartPutHex(faultFrame[31])
    uartPuts(" FP=")
    uartPutHex(faultFrame[29])
    uartPuts("\n")
    // Bounded user FP-chain dump (AAPCS64). Collapses consecutive identical LRs
    // so a runaway recursion is visible as one repeated entry with a count.
    // Reads user memory only through userReadableBuffer; a bad chain ends the
    // dump, never panics EL1. Does not change the first-line prefix up through
    // FAR_EL1 (tests match that line).
    logEl0UserBacktrace(fp: faultFrame[29])
    processTerminateBySignal(sig)
}

/// A self-test the kernel must pass before it goes on.
private func bootCheck(_ passed: Bool, orPanic message: StaticString) {
    if !passed { kpanic(message) }
}

/// Kernel entry point, called from the boot stub. Must never return.
/// `dtbPhys` is the device-tree pointer the boot stub preserved from x0.
/// `ramdiskBase`/`ramdiskSize` (x4/x5) are the UEFI loader's H3 RAM base-image
/// handoff (0/0 when the base comes from a virtio-blk disk instead).
/// `memmapHandoff` (x7, read by boot.S from the image's handoff slot) points at
/// the UEFI loader's memory-map handoff block (kernel/mm/efi_memmap.swift); 0
/// when the loader predates it and on every other boot path.
@_cdecl("kernel_main")
func kernelMain(_ dtbPhys: UInt, _ fbBase: UInt, _ fbDims: UInt, _ fbStrFmt: UInt,
                _ ramdiskBase: UInt, _ ramdiskSize: UInt, _ acpiRsdp: UInt,
                _ memmapHandoff: UInt) {
    uartInit()  // no-op on QEMU; enables the PL011 on VirtualBox before any output
    // The UEFI loader may hand us a GOP framebuffer (x1=base, x2=w<<32|h,
    // x3=stride<<32|format). When present, mirror the boot log to the screen.
    if fbBase != 0 {
        let w = UInt32(truncatingIfNeeded: fbDims >> 32)
        let h = UInt32(truncatingIfNeeded: fbDims & 0xFFFF_FFFF)
        let stride = UInt32(truncatingIfNeeded: fbStrFmt >> 32)
        fb_init(UInt64(fbBase), w, h, stride)
    }
    ramdiskInit(base: ramdiskBase, size: ramdiskSize)  // H3: RAM-backed base image
    uartPuts("Hello from Swift kernel\n")
    uartPuts("swift-os M0: boot skeleton up on QEMU virt (aarch64, EL1)\n")
    uartPuts("swift-os M1: runtime and memory init\n")

    // M9/H5: discover the hardware map before any subsystem (PMM, GIC, timer)
    // relies on it. Prefer ACPI when the UEFI loader passed an RSDP (the real
    // Hetzner firmware has no FDT), else the device tree, else QEMU virt defaults.
    // The UEFI memory map, when present, sizes RAM on the ACPI path.
    platformInit(dtbPhys, acpiRsdp, memmapHandoff)

    swiftos_heap_init()
    enableMMU()
    platformInitCpuTopology()

    pmmInit()
    if let raw = swiftos_kernel_alloc(32, 16) {
        raw.storeBytes(of: UInt64(0xC0DEFACE_CAFEBEEF), as: UInt64.self)
    } else {
        kpanic("kernelAlloc failed")
    }
    uartPuts("M1 probe: raw heap allocation ok\n")

#if PANIC_LOOP_INJECT
    // Test-only fault injector (the panic-loop-test kernel variant): auto-reboot on
    // every boot, here — after PSCI/MMU/heap are up but long before the steady-state
    // healthy-boot marker (panicLoopMarkHealthyBoot in runInit) and any interactive
    // stage — so the panic-loop guard must bound the consecutive reboots and halt
    // rather than cycle forever. Never compiled into a production kernel.
    // More records than a panic prints, so the test can tell the newest from the oldest.
    for i in 1...40 { klogRing(.info, "panic-loop-test", "filler", UInt64(i)) }
    kpanic("panic-loop-test: injecting an early panic", rebootAfter: 0)
#endif

#if SPINLOCK_MISUSE_INJECT
    // Test-only (the spinlock-misuse-test kernel variant), at the same early point.
    spinLockMisuseInject()
#endif

    let swiftRaw = UnsafeMutableRawPointer.allocate(byteCount: 24, alignment: 16)
    swiftRaw.storeBytes(of: UInt64(0x1234_5678_90AB_CDEF), as: UInt64.self)
    swiftRaw.deallocate()
    uartPuts("M1 probe: Swift raw allocation hook ok\n")

    // Bring up a virtio-gpu scanout console as early as possible (right after the
    // PMM, which it needs for the framebuffer) so the boot log is visible on a
    // hypervisor whose only console is the graphical framebuffer — e.g. Hetzner
    // Cloud's noVNC, which has no serial tab. No-op when there is no virtio-gpu
    // (the GOP/ramfb framebuffer from the loader, if any, stays in use).
    if virtioGpuInit() {
        uartPuts("virtio-gpu: scanout console active\n")
    }

    let probe = HeapProbe(13, 29)
    if probe.sum() != 42 {
        kpanic("Swift class heap probe failed")
    }
    retainedProbe = probe
    uartPuts("M1 probe: Swift class allocation ok\n")

    uartPuts("M1 OK: heap, ARC class, exception vectors\n")
    uartPuts("heap used: ")
    uartPutHex(swiftos_kernel_heap_used_bytes())
    uartPuts("\n")

    runVirtualMemoryProbe()
    runAddressSpaceProbe()
    bootCheck(userCopyFaultSelfTest(), orPanic: "user copy fault self-test failed")

#if BOARD_VIRTUALBOX
    // M10.5: this proves swift-os runs on VirtualBox ARM — the UEFI loader staged
    // the kernel into VBox RAM (0x0800_0000), the boot stub ran, the PL011 at
    // 0xFFDD_F000 carries output, and the MMU is on with a VBox-correct map.
    // Interrupt-driven subsystems are deferred: VBox exposes a GICv3, which the
    // current GICv2 driver cannot drive. Park here rather than fault on GIC init.
    uartPuts("swift-os M10.5: VirtualBox bring-up OK — kernel, UART, RAM, MMU\n")
    uartPuts("swift-os M10.5: GIC/timer/scheduler deferred (VBox is GICv3; see docs/VIRTUALBOX.md)\n")
    while true { wfi() }
#endif

    uartPuts("swift-os M2: enabling GIC and generic timer\n")
    gicInit()
    timerInit(ticksPerSecond: 100) // high tick rate → frequent EL0 preemption
    klog(.info, "timer", "tick rate (Hz)", 100)
    if platformDiscoveredFromAcpi {
        klog(.info, "platform", "M9 OK: hardware discovered from ACPI")
    } else {
        klog(.info, "platform", "M9 OK: hardware discovered from device tree")
    }
    klog(.info, "smp", "S0 OK: foundations ready", UInt64(currentCpuId()))
    bootCheck(smpAtomicSelfTest(), orPanic: "S0b atomic self-test failed")
    klog(.info, "smp", "S0b OK: atomics and barriers ready")
    bootCheck(smpEarlyInitCurrentCpu() && smpPerCpuSelfTest(), orPanic: "S0d per-CPU self-test failed")
    klog(.info, "smp", "S0d OK: per-CPU state ready", UInt64(smpMaxCpuCount()))
    bootCheck(smpSecondaryParkSelfTest(), orPanic: "S0e secondary park mailbox self-test failed")
    klog(.info, "smp", "S0e OK: secondary park mailbox ready")
    bootCheck(smpTopologySelfTest(), orPanic: "S0f CPU topology self-test failed")
    klog(.info, "smp", "S0f OK: CPU topology ready", UInt64(platform.cpuCount))
    bootCheck(smpPsciDiscoverySelfTest(), orPanic: "S0g PSCI discovery self-test failed")
    klog(.info, "smp", "S0g OK: PSCI discovery ready", UInt64(platform.cpuPsciEnableMask))
    bootCheck(smpBringupSecondaries(), orPanic: "S1 secondary CPU bring-up failed")
    klog(.info, "log", "L0 kernel logger active")
    klog(.info, "log", "level filtering active (min INFO)")
    // A .debug line that is suppressed by the L2 default (.info). This proves
    // the filter is active without polluting normal boot logs or test output.
    klog(.debug, "log", "this debug line should be filtered by default")
    klog(.info, "log", "source filtering active")
    klogSetSourceMinLevel("log_filter", .error)
    klog(.info, "log_filter", "this source-filtered info line should be hidden")
    klog(.error, "log_filter", "source override allows error")
    if klogCurrentSinkKind() == .uart {
        klog(.info, "log", "sink indirection active")
    }
    if !klogCanInstallSink(capabilities: 0) &&
        klogCanExportRing(capabilities: capLogExport) {
        klog(.info, "log", "sink capability hook active")
    }
    klogClearSourceMinLevels()
    schedulerInit()
    bootCheck(kernelSchedulerOwnershipSelfTest() && smpS2cKernelSchedulerReadinessSelfTest(),
              orPanic: "S2c kernel scheduler owner self-test failed")
    klog(.info, "smp", "S2c OK: kernel scheduler owner ready", UInt64(currentCpuId()) + 1)
    processInit()
    bootCheck(smpS2ReadinessSelfTest(), orPanic: "S2a scheduler readiness self-test failed")
    klog(.info, "smp", "S2a OK: scheduler owner ready", UInt64(currentCpuId()) + 1)
    bootCheck(processSchedulerContextSelfTest(), orPanic: "S2b process scheduler context self-test failed")
    klog(.info, "smp", "S2b OK: process scheduler context scaffold ready", UInt64(smpMaxCpuCount()))
    bootCheck(processRunQueueScaffoldSelfTest(), orPanic: "S2d process run queue scaffold self-test failed")
    klog(.info, "smp", "S2d OK: process run queue scaffold ready", UInt64(smpMaxCpuCount()))
    bootCheck(processDormantSchedulerCpusSelfTest(),
              orPanic: "S2e dormant process scheduler CPU self-test failed")
    klog(.info, "smp", "S2e OK: dormant process scheduler CPUs published", UInt64(smpMaxCpuCount()))
    bootCheck(processDispatchTelemetrySelfTest(), orPanic: "S2f process dispatch telemetry self-test failed")
    klog(.info, "smp", "S2f OK: process dispatch telemetry ready", UInt64(smpMaxCpuCount()))
    bootCheck(processSecondaryEl0GateSelfTest(), orPanic: "S2h secondary EL0 gate self-test failed")
    klog(.info, "smp", "S2h OK: secondary EL0 gate ready", UInt64(smpMaxCpuCount()))
    bootCheck(processAddressSpaceCpuMaskSelfTest(), orPanic: "S3a address-space CPU mask self-test failed")
    klog(.info, "smp", "S3a OK: address-space CPU mask scaffold ready", UInt64(smpMaxCpuCount()))
    bootCheck(smpIpiSubstrateSelfTest(), orPanic: "S3b IPI substrate self-test failed")
    klog(.info, "smp", "S3b OK: GIC SGI IPI substrate ready", UInt64(platform.cpuCount))
    bootCheck(smpTlbShootdownSelfTest(), orPanic: "S3c TLB shootdown self-test failed")
    klog(.info, "smp", "S3c OK: TLB shootdown IPI scaffold ready", UInt64(platform.cpuCount))
    bootCheck(processAddressSpaceTlbFlushFacadeSelfTest(),
              orPanic: "S3d address-space TLB flush facade self-test failed")
    klog(.info, "smp", "S3d OK: address-space TLB flush facade ready", UInt64(smpMaxCpuCount()))
    bootCheck(pmmS4aConcurrencySelfTest(), orPanic: "S4a PMM lock boundary self-test failed")
    bootCheck(smpPmmStressSelfTest(), orPanic: "S4a PMM SMP stress self-test failed")
    klog(.info, "smp", "S4a OK: PMM lock boundary ready", UInt64(pmmS4aLockAcquireCount()))
    securityInit()
    runVirtioBlkProbe() // M11b: bring up the disk before the VFS may mount from it
    runDataDeviceProbeD0() // D0: persistent /data disk end-to-end persistence check
    if virtioRngInit() {
        uartPuts("virtio-rng: runtime entropy ready\n")
        runVirtioRngQueueProbeH2()
    }
    // Always seed the jitter-entropy DRBG: it is the SYS_RANDOM source whenever
    // no virtio-rng device is present (e.g. the Hetzner Cloud ARM VM), keeping
    // getentropy()/OpenSSL/sshd entropy alive without a hardware RNG.
    sysRngInit()
    if virtioRngAvailable() {
        uartPuts("SYS_RANDOM: source virtio-rng (DRBG fallback armed)\n")
        klog(.info, "rng", "SYS_RANDOM source: virtio-rng", 0)
    } else if sysRngHealthy() {
        uartPuts("SYS_RANDOM: source jitter-entropy DRBG (no virtio-rng device)\n")
        klog(.info, "rng", "SYS_RANDOM source: jitter-entropy DRBG", 1)
    } else {
        uartPuts("SYS_RANDOM WARN: no entropy source available\n")
        klog(.warn, "rng", "SYS_RANDOM has no entropy source", 0)
    }
    pkgStoreInit()      // P3: read active package-store generation, if present
    bootCheck(pkgStoreS4dReadinessSelfTest(), orPanic: "S4d package-store lock boundary self-test failed")
    klog(.info, "smp", "S4d OK: package-store lock boundary ready", UInt64(pkgStoreS4dLockAcquireCount()))
    vfsInit()           // M11c: serves the read-only base from disk when present
    runFsyncProbeD2()   // D2: confirm the data-disk durable-sync path
    bootCheck(vfsS4bReadinessSelfTest(), orPanic: "S4b VFS lock boundary self-test failed")
    klog(.info, "smp", "S4b OK: VFS lock boundary ready", UInt64(vfsS4bLockAcquireCount()))
    bootCheck(swiftos_heap_s4c_self_test(), orPanic: "S4c kernel heap lock boundary self-test failed")
    klog(.info, "smp", "S4c OK: kernel heap lock boundary ready", UInt64(swiftos_heap_lock_acquire_count()))
    espProbe()          // U1g-4a: locate the ESP on the GPT boot disk (if attached on mmio)
    runVirtioNetProbe() // net-a: virtio-net + sans-IO ARP/ICMP against slirp
    bootCheck(netS4eReadinessSelfTest(), orPanic: "S4e network lock boundary self-test failed")
    klog(.info, "smp", "S4e OK: network lock boundary ready", UInt64(netS4eLockAcquireCount()))
    bootCheck(smpPerCpuUtilizationSelfTest(platform.cpuCount),
              orPanic: "S5a per-CPU utilization counter self-test failed")
    klog(.info, "smp", "S5a OK: per-CPU utilization counters ready", UInt64(platform.cpuCount))
    usbProbe()          // USB M1: bring up the xHCI controller and detect attached devices
    ttyInit()
    uartRxInit()
    // C5i: the userland virtio-input driver service owns the device when the
    // registry handed out a mappable MMIO grant (C5h policy). In that case the
    // kernel must NOT bring up its in-kernel polled driver over the same window —
    // the device is driven from EL0. This is an early-init decision (one query),
    // not a per-tick check: kernelPolledKbdActive gates both init and the drain.
    let userlandOwnsKbd = vfsVirtioInputUserlandOwned()
    if userlandOwnsKbd {
        uartPuts("virtio-kbd: kernel skipped virtioKbdInit (userland driver owns virtio-input)\n")
    }
    kernelPolledKbdActive = userlandOwnsKbd ? false : (virtioKbdInit() > 0)
    // `inputKeyboard` reflects the PRESENCE of a window keyboard for the
    // interactive-console boot decision below, independent of whether the kernel
    // or the userland driver owns it — so a graphical session still boots straight
    // to the shell when a virtio keyboard + framebuffer are present.
    let inputKeyboard = userlandOwnsKbd || kernelPolledKbdActive
    // Take the "boot straight into swos-init / services" path (skipping the
    // serial-only milestone demo sequence) when a human is at a graphical window
    // (keyboard + framebuffer), OR when a virtio-gpu scanout console is the only
    // console — a headless server like a Hetzner Cloud VM, whose noVNC console
    // shows virtio-gpu and which has no serial input at all. Without this, the
    // demo sequence runs /bin/ttydemo, which blocks forever on a serial read that
    // never arrives, so swos-init (and therefore sshd) would never start. The
    // pure-serial dev/test path (`make run`, no framebuffer) keeps the demos.
    let interactiveConsole = (inputKeyboard && fb_available() != 0) || virtioGpuActive()
    if inputKeyboard {
        uartPuts("virtio-kbd: window keyboard ready\n")
    }
    enable_irq()

    let schedulingCpus = processEnableDefaultMultiCpuEl0()
    klog(.info, "smp", "S5g OK: default multi-CPU EL0 placement enabled", UInt64(schedulingCpus))
    if !interactiveConsole {
#if KERNEL_SELFTEST
        runBootSelfTests()
#endif
        runTtyDemo() // the test harnesses wait for its prompt before they log in
    }
    runInit()

    while true {
        // Wake on timer IRQ.
        wfi()
    }
}
