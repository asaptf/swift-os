// SPDX-License-Identifier: Apache-2.0
// Polled modern virtio-scsi PCI transport for the Hetzner boot disk. Only
// direct-access, 512-byte LUNs discovered by REPORT LUNS are exposed. Calls are serialized by
// the existing block/VFS boundary, just like virtio-blk. No hotplug or IRQs.
// Wire layout: QEMU include/standard-headers/linux/virtio_scsi.h.
//
// When the disk stops answering: a request that gets no completion in 10 s is
// abandoned by resetting the controller, the queues are rebuilt, and the same
// request is sent again, up to 5 times (about a minute in all). The caller never
// sees a timeout. Either the request completes, or the kernel panics and reboots:
// the base image, /data and the update store all live on this disk, so returning
// I/O errors would only keep a server up that answers the network and can neither
// run a program nor read a file.

private var scsiTransport = VirtioPciTransport(VirtioPciDevice())
private var scsiRing: UInt = 0
private var scsiHeader: UInt = 0
private var scsiAvail: UInt16 = 0
private var scsiUsed: UInt16 = 0
private var scsiReady = false
private var scsiMaxSectors: UInt32 = 0
private var scsiTransferBytes = 0

private let scsiTimeoutSeconds: UInt64 = 10
private let scsiMaxResets = 5
private let scsiUnitAttention: Int32 = -6 // command not executed; send it again
private let scsiNoAnswer: Int32 = -7      // the device may still own the DMA buffers

private func scsiCache(_ address: UInt, _ length: Int, invalidate: Bool = false) {
    dsb_sy()
    var p = address & ~UInt(63)
    while p < address + UInt(length) {
        if invalidate { dc_ivac(p) } else { dc_cvac(p) }
        p += 64
    }
    dsb_sy()
}

private func scsiZero(_ address: UInt, _ length: Int) {
    let p = UnsafeMutableRawPointer(bitPattern: address)!
    for i in 0..<length { p.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self) }
}

private func scsiDescriptor(_ index: Int, _ address: UInt, _ length: Int,
                            _ flags: UInt16, _ next: UInt16 = 0) {
    let p = UnsafeMutableRawPointer(bitPattern: scsiRing + UInt(index * 16))!
    p.storeBytes(of: UInt64(address), as: UInt64.self)
    p.storeBytes(of: UInt32(length), toByteOffset: 8, as: UInt32.self)
    p.storeBytes(of: flags, toByteOffset: 12, as: UInt16.self)
    p.storeBytes(of: next, toByteOffset: 14, as: UInt16.self)
}

private func scsiTimedOut(since began: UInt64) -> Bool {
    read_cntpct_el0() &- began > read_cntfrq_el0() * scsiTimeoutSeconds
}

/// Reset the controller and bring it up with empty queues. Until the device
/// confirms the reset it may still write to the rings and data buffers, so nothing
/// here (or in a caller that gets `false`) touches them before that.
private func scsiStart() -> Bool {
    scsiReady = false
    scsiTransport.reset()
    let began = read_cntpct_el0()
    while scsiTransport.getStatus() != 0 {
        if scsiTimedOut(since: began) { return false }
    }
    scsiTransport.setStatus(VIRTIO_STATUS_ACK | VIRTIO_STATUS_DRIVER)
    if scsiTransport.deviceFeatures() & (UInt64(1) << 32) == 0 { return false }
    if !scsiTransport.negotiateVersion1() { return false }
    // We intentionally retain the specified default request/response lengths.
    if scsiTransport.configRead32(20) != 96 || scsiTransport.configRead32(24) != 32 { return false }
    scsiMaxSectors = scsiTransport.configRead32(8)
    if scsiMaxSectors == 0 { return false }
    // Control and event queues sit in the two pages below the request queue.
    for q in 0..<3 {
        let r = scsiRing - 8192 + UInt(q * 4096)
        scsiZero(r, 4096)
        scsiCache(r, 4096)
        if scsiTransport.setupQueue(UInt16(q), requested: 8, desc: UInt64(r),
                                     avail: UInt64(r + 128), used: UInt64(r + 256)) != 8 { return false }
    }
    scsiAvail = 0; scsiUsed = 0
    scsiTransport.setStatus(VIRTIO_STATUS_ACK | VIRTIO_STATUS_DRIVER |
                            VIRTIO_STATUS_FEATURES_OK | VIRTIO_STATUS_DRIVER_OK)
    scsiReady = true
    return true
}

private func scsiGiveUp(_ reason: StaticString) -> Never {
    uartPuts("panic: virtio-scsi: ")
    uartPuts(reason)
    uartPuts("\n")
    klog(.panic, "storage", reason)
    panicReboot(seconds: panicRebootDelay)
}

/// Run one command to completion, recovering the controller if it stops answering.
///
/// Sending a command again is safe: every one we issue is idempotent, and only one
/// is ever outstanding, so nothing issued later can have overtaken it. Writes keep
/// their order, and a write or cache flush is reported done only when the device
/// completed it. Writes completed before a reset are still covered by the next
/// flush: a controller reset does not drop the disk's write cache.
private func scsiCommand(_ target: UInt8, _ lun: UInt16, _ cdb: InlineArray<16, UInt8>, _ data: UInt,
                         _ length: Int, write: Bool = false, allowShortRead: Bool = false) -> Int32 {
    scsiTransferBytes = 0
    if !scsiReady || lun > 16383 { return -1 }
    var resets = 0
    var attentions = 0
    while true {
        let rc = scsiAttempt(target, lun, cdb, data, length, write: write, allowShortRead: allowShortRead)
        if rc == scsiUnitAttention {
            // Reported once per cause, our own resets included. We expose fixed disks
            // only, so it never means that the medium was swapped under us.
            attentions += 1
            if attentions > scsiMaxResets + 3 { return -3 }
        } else if rc == scsiNoAnswer {
            if resets == scsiMaxResets { scsiGiveUp("disk not answering after repeated controller resets") }
            resets += 1
            uartPuts("virtio-scsi: resetting controller, retry ")
            uartPutUInt(UInt64(resets)); uartPuts(" of "); uartPutUInt(UInt64(scsiMaxResets)); uartPuts("\n")
            klog(.error, "storage", "virtio-scsi controller reset, retrying request", UInt64(resets))
            if !scsiStart() { scsiGiveUp("controller did not come back from a reset") }
        } else {
            if resets > 0 {
                uartPuts("virtio-scsi: disk answering again\n")
                klog(.warn, "storage", "virtio-scsi disk answering again after resets", UInt64(resets))
            }
            return rc
        }
    }
}

// One outstanding request. After scsiNoAnswer the caller must reset the controller
// before anything touches the rings or buffers again.
private func scsiAttempt(_ target: UInt8, _ lun: UInt16, _ cdb: InlineArray<16, UInt8>, _ data: UInt,
                         _ length: Int, write: Bool, allowShortRead: Bool) -> Int32 {
    scsiZero(scsiHeader, 256)
    let request = UnsafeMutableRawPointer(bitPattern: scsiHeader)!
    request.storeBytes(of: UInt8(1), as: UInt8.self)
    request.storeBytes(of: target, toByteOffset: 1, as: UInt8.self)
    request.storeBytes(of: UInt8(0x40) | UInt8(lun >> 8), toByteOffset: 2, as: UInt8.self)
    request.storeBytes(of: UInt8(truncatingIfNeeded: lun), toByteOffset: 3, as: UInt8.self)
    for i in 0..<16 { request.storeBytes(of: cdb[i], toByteOffset: 19 + i, as: UInt8.self) }
    let response = scsiHeader + 128
    // Device-readable descriptors must precede all device-writable ones.
    scsiDescriptor(0, scsiHeader, 51, 1, 1)
    if length == 0 {
        scsiDescriptor(1, response, 108, 2)
    } else if write {
        scsiDescriptor(1, data, length, 1, 2)
        scsiDescriptor(2, response, 108, 2)
    } else {
        scsiDescriptor(1, response, 108, 3, 2)
        scsiDescriptor(2, data, length, 2)
    }
    scsiCache(scsiHeader, 256)
    if length > 0 { scsiCache(data, length) }
    scsiCache(scsiRing, 128)
    let avail = UnsafeMutableRawPointer(bitPattern: scsiRing + 128)!
    avail.storeBytes(of: UInt16(0), toByteOffset: 4 + Int(scsiAvail % 8) * 2, as: UInt16.self)
    scsiAvail &+= 1
    dsb_sy()
    avail.storeBytes(of: scsiAvail, toByteOffset: 2, as: UInt16.self)
    scsiCache(scsiRing + 128, 64)
    scsiTransport.notify(queue: 2)
    let began = read_cntpct_el0()
    let used = UnsafeRawPointer(bitPattern: scsiRing + 256)!
    while true {
        scsiCache(scsiRing + 256, 128, invalidate: true)
        if used.load(fromByteOffset: 2, as: UInt16.self) == scsiUsed &+ 1 { break }
        if scsiTimedOut(since: began) {
            uartPuts("virtio-scsi: request timed out\n")
            return scsiNoAnswer
        }
    }
    let entry = 4 + Int(scsiUsed % 8) * 8
    scsiUsed &+= 1
    scsiTransport.ackInterrupt()
    if used.load(fromByteOffset: entry, as: UInt32.self) != 0 ||
       used.load(fromByteOffset: entry + 4, as: UInt32.self) < 108 {
        uartPuts("virtio-scsi: malformed completion\n")
        return scsiNoAnswer
    }
    scsiCache(response, 108, invalidate: true)
    let rp = UnsafeRawPointer(bitPattern: response)!
    if rp.load(fromByteOffset: 11, as: UInt8.self) != 0 { return -3 }
    if rp.load(fromByteOffset: 10, as: UInt8.self) != 0 {
        let senseLength = rp.load(as: UInt32.self)
        if senseLength >= 3 && senseLength <= 96 &&
           rp.load(fromByteOffset: 14, as: UInt8.self) & 15 == 6 { return scsiUnitAttention }
        return -3
    }
    let residual = Int(rp.load(fromByteOffset: 4, as: UInt32.self))
    if residual > length || (residual != 0 && (!allowShortRead || write)) { return -3 }
    scsiTransferBytes = length - residual
    if !write && Int(used.load(fromByteOffset: entry + 4, as: UInt32.self)) < 108 + scsiTransferBytes { return -3 }
    if length > 0 && !write { scsiCache(data, length, invalidate: true) }
    return 0
}

func virtioScsiInit() -> Bool {
    guard let device = virtioPciFindDevice(deviceType: 8) else {
        klog(.info, "storage", "virtio-scsi controller absent")
        pciLogRootRouting()
        return false
    }
    klog(.info, "storage", "virtio-scsi controller found", UInt64(device.bus))
    scsiTransport = VirtioPciTransport(device)
    let rings = pmm_alloc_pages(3)
    scsiHeader = pmm_alloc_page()
    if rings == 0 || scsiHeader == 0 { return false }
    scsiRing = rings + 8192
    if !scsiStart() {
        klog(.error, "storage", "virtio-scsi controller did not start")
        return false
    }
    return true
}

// Boot-only discovery, bounded to the 4 KiB REPORT LUNS response. Hetzner puts
// its CD-ROM at LUN 0 and the system disk at LUN 1 on the same target.
func virtioScsiLuns(_ target: UInt8, scratch: UInt) -> [UInt16] {
    scsiZero(scratch, 4096)
    var cdb = InlineArray<16, UInt8>(repeating: 0)
    cdb[0] = 0xa0; cdb[8] = 16 // REPORT LUNS, allocation length 4096
    let rc = scsiCommand(target, 0, cdb, scratch, 4096, allowShortRead: true)
    if rc != 0 || scsiTransferBytes < 8 { return [] }
    let p = UnsafeRawPointer(bitPattern: scratch)!
    var length: UInt32 = 0
    for i in 0..<4 { length = (length << 8) | UInt32(p.load(fromByteOffset: i, as: UInt8.self)) }
    if length % 8 != 0 || length > UInt32(scsiTransferBytes - 8) { return [] }
    var luns: [UInt16] = []
    for off in stride(from: 8, to: 8 + Int(length), by: 8) {
        let first = p.load(fromByteOffset: off, as: UInt8.self)
        if first & 0x80 != 0 { continue } // Extended/logical-unit addressing is unsupported.
        var simple = true
        for j in 2..<8 { if p.load(fromByteOffset: off + j, as: UInt8.self) != 0 { simple = false } }
        if !simple { continue }
        let lun = (UInt16(first & 0x3f) << 8) | UInt16(p.load(fromByteOffset: off + 1, as: UInt8.self))
        if !luns.contains(lun) { luns.append(lun) }
    }
    return luns
}

func virtioScsiCapacity(_ target: UInt8, lun: UInt16, scratch: UInt) -> UInt64 {
    var cdb = InlineArray<16, UInt8>(repeating: 0)
    cdb[0] = 0x12; cdb[4] = 36 // INQUIRY: expose only connected direct-access disks.
    if scsiCommand(target, lun, cdb, scratch, 36) != 0 ||
       UnsafeRawPointer(bitPattern: scratch)!.load(as: UInt8.self) != 0 { return 0 }
    cdb = InlineArray<16, UInt8>(repeating: 0)
    cdb[0] = 0x9e; cdb[1] = 0x10; cdb[13] = 32 // READ CAPACITY(16)
    if scsiCommand(target, lun, cdb, scratch, 32) != 0 { return 0 }
    let p = UnsafeRawPointer(bitPattern: scratch)!
    var last: UInt64 = 0
    var size: UInt32 = 0
    for i in 0..<8 { last = (last << 8) | UInt64(p.load(fromByteOffset: i, as: UInt8.self)) }
    for i in 8..<12 { size = (size << 8) | UInt32(p.load(fromByteOffset: i, as: UInt8.self)) }
    if size != 512 || last == UInt64.max { return 0 }
    return last + 1
}

func virtioScsiTransfer(_ target: UInt8, lun: UInt16, sector: UInt64, count: Int,
                        buffer: UInt, write: Bool) -> Int32 {
    if count < 1 || count > 128 || UInt32(count) > scsiMaxSectors { return -2 }
    var cdb = InlineArray<16, UInt8>(repeating: 0)
    cdb[0] = write ? 0x8a : 0x88 // WRITE/READ(16)
    for i in 0..<8 { cdb[2 + i] = UInt8(truncatingIfNeeded: sector >> ((7 - i) * 8)) }
    for i in 0..<4 { cdb[10 + i] = UInt8(truncatingIfNeeded: UInt32(count) >> ((3 - i) * 8)) }
    return scsiCommand(target, lun, cdb, buffer, count * 512, write: write)
}

func virtioScsiFlush(_ target: UInt8, lun: UInt16) -> Int32 {
    var cdb = InlineArray<16, UInt8>(repeating: 0)
    cdb[0] = 0x35 // SYNCHRONIZE CACHE(10), entire LUN (also supported by QEMU scsi-hd).
    return scsiCommand(target, lun, cdb, 0, 0)
}
