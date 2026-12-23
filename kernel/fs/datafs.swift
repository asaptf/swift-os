// SPDX-License-Identifier: Apache-2.0
// datafs.swift — a minimal on-disk read/write filesystem for the persistent
// /data tier (D1). Unlike the read-only packed base (served via extents) and the
// RAM tmpfs (lost on reboot), datafs lives on a writable virtio-blk disk and
// survives reboot.
//
// V0 (multi-volume): datafs is no longer a singleton. Its former global state
// (geometry + scratch buffers + bound device) now lives in a `DfsVolume` record,
// and the whole API is indexed by a volume slot `vol`. Slot 0 is the legacy
// persistent /data disk (bound to virtioBlkDataDeviceIndex()); later slots bind
// additional writable disks / Hetzner Volumes. Behaviour is unchanged: today the
// VFS only mounts volume 0.
//
// Design (deliberately small, "modern minimalism"):
//   - 4 KiB blocks (8 x 512-byte sectors). Block 0 is the superblock, but only
//     its first sector is written, so the D0 boot counter (sector 2 of the data
//     disk) is preserved.
//   - A fixed inode table (DFS_INODE_COUNT inodes x 128 bytes). Each inode stores
//     its type, parent inode, inline name, size, mode, mtime, and a single index
//     block. Directories have no data blocks: a directory's children are exactly
//     the inodes whose `parent` is that directory — so lookup/readdir is a scan of
//     the (small) inode table. Inode 0 is the root directory.
//   - One index block per file holds up to DFS_PTRS_PER_INDEX (1024) data-block
//     numbers, so a file is capped at ~4 MiB for now (single indirect; a later
//     milestone can add double indirect for larger files).
//   - A block bitmap (kept in memory, written through on change) tracks free
//     data blocks so rewrites/truncation reclaim space (SQLite churns pages).
//
// All disk I/O goes through virtioBlkVolume{ReadRange,WriteRange,Flush} on the
// volume's bound device, which do per-sector read-modify-write, so sub-block
// writes are safe. Native little-endian stores/loads are used directly: the data
// we read back is only ever written by us, on the same aarch64 (LE) target.
//
// Write errors: every write goes to the disk before the call returns, so the call
// that hit an error is the one that reports it (a negative Errno, EIO for the
// disk). Nothing is deferred to a later fsync, which only reports its own flush.
// Two orderings keep a failed call from corrupting other files: a block is marked
// used on disk before anything points at it, and is marked free only after the
// last pointer to it is gone. The worst outcome is a block that stays marked used.
//
// Deleted open files: a file deleted while a descriptor is open loses its name but
// keeps its inode and blocks until the last close. On disk its parent becomes
// DFS_NO_PARENT, so if the machine stops before that close, the next mount finds and
// frees it. No directory has that number, so older kernels ignore such an inode.

private let DFS_BS = 4096
private let DFS_INODE_SIZE = 128
private let DFS_INODE_COUNT = 1024 // New hosting volumes; existing volumes retain their recorded count.
private let DFS_NAME_MAX = 100              // 128 - DI_NAME header bytes
private let DFS_PTRS_PER_INDEX = DFS_BS / 4 // 1024 data-block pointers per file
private let DFS_VERSION: UInt32 = 2          // V2a: superblock carries UUID + label
private let DFS_LABEL_MAX = 31               // label bytes (a short mount-point name)

// Superblock field byte offsets (within sector 0). The 8-byte magic at offset 0
// is also what the virtio-blk scan keys on to identify the data disk.
private let SB_VERSION = 8
private let SB_BLOCKSIZE = 12
private let SB_TOTALBLOCKS = 16
private let SB_INODECOUNT = 20
private let SB_INODEBLOCK = 24
private let SB_INODEBLOCKS = 28
private let SB_BITMAPBLOCK = 32
private let SB_BITMAPBLOCKS = 36
private let SB_DATASTART = 40
// V2a: stable volume identity. UUID is generated once at format; the label is
// provisioned offline (stamped into sector 0 before first boot) and PRESERVED
// across format, so the kernel mounts the volume by its label, not by scan order.
private let SB_UUID = 44        // 16 bytes: 128-bit volume UUID
private let SB_LABELLEN = 60    // u8: label length (0..DFS_LABEL_MAX)
private let SB_LABEL = 61       // up to DFS_LABEL_MAX label bytes (NUL-padded), ends at 91

// Inode on-disk record (128 bytes) field offsets.
private let DI_TYPE = 0      // u8: 0 free, 1 file, 2 dir
private let DI_NAMELEN = 1   // u8
private let DI_PARENT = 2    // u16 inode index
private let DI_SIZE = 4      // u32 byte length
private let DI_MODE = 8      // u32 permission bits
private let DI_INDEX = 12    // u32 index-block number (0 = none)
private let DI_MTIME = 16    // u64 Unix seconds
private let DI_NAME = 24     // inline name bytes

private let DFS_NO_PARENT: UInt16 = 0xFFFF // a deleted file that is still open

private let DFS_T_FREE: UInt8 = 0
private let DFS_T_FILE: UInt8 = 1
private let DFS_T_DIR: UInt8 = 2

// One mounted datafs instance. Geometry is loaded from the superblock at mount;
// the scratch buffers are allocated once from the kernel heap and reused (the
// VFS path is serialized under vfsLock). `device` is the virtio-blk device this
// volume binds to.
private struct DfsVolume {
    var mounted = false
    var device = -1          // bound virtio-blk device index (-1 = unbound)
    var totalBlocks = 0
    var inodeCount = 0
    var inodeBlock = 0
    var inodeBlocks = 0
    var bitmapBlock = 0
    var bitmapBlocks = 0
    var dataStart = 0
    var bitmapPtr: UInt = 0  // in-memory copy of the block bitmap
    var bitmapCap = 0        // bytes allocated at bitmapPtr; kept across mounts
    var zeroPtr: UInt = 0    // a zeroed block, for zero-fills / zeroing
    var idxPtr: UInt = 0     // one file index block
    var inoPtr: UInt = 0     // one 128-byte inode record
    // V2a identity (cached from the superblock at mount).
    var uuidLo: UInt64 = 0   // low 64 bits of the 128-bit volume UUID
    var uuidHi: UInt64 = 0   // high 64 bits
    var labelLen = 0         // 0 = unlabeled
    var labelPtr: UInt = 0   // heap buffer holding up to DFS_LABEL_MAX label bytes
}

private let DFS_MAX_VOLUMES = 4
private var dfsVolumes = [DfsVolume](repeating: DfsVolume(), count: DFS_MAX_VOLUMES)

private func dfsValidVol(_ vol: Int) -> Bool { vol >= 0 && vol < DFS_MAX_VOLUMES }

// --- little-endian field access on a raw buffer -----------------------------
private func dfsU8(_ p: UInt, _ off: Int) -> UInt8 {
    UnsafeRawPointer(bitPattern: p)!.load(fromByteOffset: off, as: UInt8.self)
}
private func dfsSetU8(_ p: UInt, _ off: Int, _ v: UInt8) {
    UnsafeMutableRawPointer(bitPattern: p)!.storeBytes(of: v, toByteOffset: off, as: UInt8.self)
}
private func dfsU16(_ p: UInt, _ off: Int) -> UInt16 {
    UnsafeRawPointer(bitPattern: p)!.load(fromByteOffset: off, as: UInt16.self)
}
private func dfsSetU16(_ p: UInt, _ off: Int, _ v: UInt16) {
    UnsafeMutableRawPointer(bitPattern: p)!.storeBytes(of: v, toByteOffset: off, as: UInt16.self)
}
private func dfsU32(_ p: UInt, _ off: Int) -> UInt32 {
    UnsafeRawPointer(bitPattern: p)!.load(fromByteOffset: off, as: UInt32.self)
}
private func dfsSetU32(_ p: UInt, _ off: Int, _ v: UInt32) {
    UnsafeMutableRawPointer(bitPattern: p)!.storeBytes(of: v, toByteOffset: off, as: UInt32.self)
}
private func dfsU64(_ p: UInt, _ off: Int) -> UInt64 {
    UnsafeRawPointer(bitPattern: p)!.load(fromByteOffset: off, as: UInt64.self)
}
private func dfsSetU64(_ p: UInt, _ off: Int, _ v: UInt64) {
    UnsafeMutableRawPointer(bitPattern: p)!.storeBytes(of: v, toByteOffset: off, as: UInt64.self)
}

// --- raw disk byte I/O (on the volume's bound device) ------------------------
private func dfsReadAt(_ vol: Int, _ off: UInt64, _ buf: UInt, _ len: Int) -> Bool {
    virtioBlkVolumeReadRange(dfsVolumes[vol].device, off,
                             UnsafeMutableRawPointer(bitPattern: buf), UInt32(len)) == 0
}
private func dfsWriteAt(_ vol: Int, _ off: UInt64, _ buf: UInt, _ len: Int) -> Bool {
    virtioBlkVolumeWriteRange(dfsVolumes[vol].device, off,
                              UnsafeRawPointer(bitPattern: buf), UInt32(len)) == 0
}
private func dfsBlockOff(_ b: Int) -> UInt64 { UInt64(b) * UInt64(DFS_BS) }

private func dfsZeroBuf(_ p: UInt, _ len: Int) {
    let m = UnsafeMutableRawPointer(bitPattern: p)!
    var i = 0
    while i < len { m.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self); i += 1 }
}
// Zero a whole data block on disk (used right before allocation).
private func dfsZeroBlock(_ vol: Int, _ b: Int) -> Bool {
    dfsWriteAt(vol, dfsBlockOff(b), dfsVolumes[vol].zeroPtr, DFS_BS)
}

// --- block bitmap ------------------------------------------------------------
private func dfsBitGet(_ vol: Int, _ blk: Int) -> Bool {
    let p = UnsafePointer<UInt8>(bitPattern: dfsVolumes[vol].bitmapPtr)!
    return (p[blk >> 3] & (UInt8(1) << UInt8(blk & 7))) != 0
}
private func dfsBitSet(_ vol: Int, _ blk: Int, _ v: Bool) {
    let p = UnsafeMutablePointer<UInt8>(bitPattern: dfsVolumes[vol].bitmapPtr)!
    let mask = UInt8(1) << UInt8(blk & 7)
    if v { p[blk >> 3] |= mask } else { p[blk >> 3] &= ~mask }
}
// Write the whole bitmap (formatting).
private func dfsBitmapFlush(_ vol: Int) -> Bool {
    dfsWriteAt(vol, dfsBlockOff(dfsVolumes[vol].bitmapBlock),
               dfsVolumes[vol].bitmapPtr, dfsVolumes[vol].bitmapBlocks * DFS_BS)
}
// Change one bit in memory and on disk. Only the sector holding the bit is written,
// so the change reaches the disk completely or not at all; if the disk refuses it
// the bit goes back, and the in-memory bitmap still matches what is written.
private func dfsBitStore(_ vol: Int, _ blk: Int, _ v: Bool) -> Bool {
    let old = dfsBitGet(vol, blk)
    dfsBitSet(vol, blk, v)
    let sector = blk / (512 * 8) * 512 // byte offset of that sector in the bitmap
    if dfsWriteAt(vol, dfsBlockOff(dfsVolumes[vol].bitmapBlock) + UInt64(sector),
                  dfsVolumes[vol].bitmapPtr + UInt(sector), 512) { return true }
    dfsBitSet(vol, blk, old)
    return false
}
// Zero a free data block, then mark it used. Returns the block number, or a
// negative errno: ENOSPC if the volume is full, EIO if the disk refused a write
// (the block then stays free).
private func dfsAllocBlock(_ vol: Int) -> Int {
    var b = dfsVolumes[vol].dataStart
    while b < dfsVolumes[vol].totalBlocks {
        if !dfsBitGet(vol, b) {
            return dfsZeroBlock(vol, b) && dfsBitStore(vol, b, true) ? b : Errno.io.code
        }
        b += 1
    }
    return Errno.noSpace.code
}
// Mark a block free. The caller has already removed the last pointer to it on
// disk. False on a disk error; the block then stays used, which wastes it but
// cannot hand it to a second file.
private func dfsFreeBlock(_ vol: Int, _ b: Int) -> Bool {
    if b < dfsVolumes[vol].dataStart || b >= dfsVolumes[vol].totalBlocks { return true }
    return dfsBitStore(vol, b, false)
}

// --- inode records -----------------------------------------------------------
private func dfsInodeOff(_ vol: Int, _ ino: Int) -> UInt64 {
    UInt64(dfsVolumes[vol].inodeBlock) * UInt64(DFS_BS) + UInt64(ino) * UInt64(DFS_INODE_SIZE)
}
// Load inode `ino` into the volume's inoPtr. Returns false on I/O error / bad index.
private func dfsLoadInode(_ vol: Int, _ ino: Int) -> Bool {
    if ino < 0 || ino >= dfsVolumes[vol].inodeCount { return false }
    return dfsReadAt(vol, dfsInodeOff(vol, ino), dfsVolumes[vol].inoPtr, DFS_INODE_SIZE)
}
private func dfsStoreInode(_ vol: Int, _ ino: Int) -> Bool {
    if ino < 0 || ino >= dfsVolumes[vol].inodeCount { return false }
    return dfsWriteAt(vol, dfsInodeOff(vol, ino), dfsVolumes[vol].inoPtr, DFS_INODE_SIZE)
}

// --- mount / format ----------------------------------------------------------
// Make bitmapPtr hold at least `bytes`. The kernel heap never takes memory back, so
// a slot keeps its buffer across unmounts and failed mounts, and only a larger disk
// needs a new one.
private func dfsReserveBitmap(_ vol: Int, _ bytes: Int) -> Bool {
    if dfsVolumes[vol].bitmapCap >= bytes { return true }
    guard let bm = swiftos_kernel_alloc(UInt(bytes), 16) else { return false }
    dfsVolumes[vol].bitmapPtr = UInt(bitPattern: bm)
    dfsVolumes[vol].bitmapCap = bytes
    return true
}
private func dfsAllocScratch(_ vol: Int) -> Bool {
    if dfsVolumes[vol].zeroPtr == 0 {
        guard let z = swiftos_kernel_alloc(UInt(DFS_BS), 16) else { return false }
        dfsVolumes[vol].zeroPtr = UInt(bitPattern: z); dfsZeroBuf(dfsVolumes[vol].zeroPtr, DFS_BS)
    }
    if dfsVolumes[vol].idxPtr == 0 {
        guard let x = swiftos_kernel_alloc(UInt(DFS_BS), 16) else { return false }
        dfsVolumes[vol].idxPtr = UInt(bitPattern: x)
    }
    if dfsVolumes[vol].inoPtr == 0 {
        guard let n = swiftos_kernel_alloc(UInt(DFS_INODE_SIZE), 16) else { return false }
        dfsVolumes[vol].inoPtr = UInt(bitPattern: n)
    }
    if dfsVolumes[vol].labelPtr == 0 {
        guard let l = swiftos_kernel_alloc(UInt(DFS_LABEL_MAX), 1) else { return false }
        dfsVolumes[vol].labelPtr = UInt(bitPattern: l)
    }
    return true
}

// V2a: a label byte must be a printable, path-safe character so the label can
// name a /mnt mount point. Anything else means the label region is unstamped or
// corrupt — treat the volume as unlabeled.
private func dfsLabelByteOK(_ c: UInt8) -> Bool {
    if c == UInt8(ascii: "/") { return false }
    return c >= 0x21 && c <= 0x7e
}

// V2b guardrail: true iff sector-0 carries the "SWDATAFS" magic. The format path
// only runs when this holds, so datafs NEVER auto-formats a disk that is not
// explicitly marked as ours — a non-blank, non-SWDATAFS disk is left untouched.
private func dfsHasMagic(_ buf: UInt) -> Bool {
    let magic: StaticString = "SWDATAFS"
    var ok = true
    magic.withUTF8Buffer { m in for i in 0..<8 { if dfsU8(buf, i) != m[i] { ok = false } } }
    return ok
}

// V3: true iff sector 0 (the 512-byte superblock region) is entirely zero — a
// genuinely blank disk, safe to format under FORMAT_IF_BLANK. A non-zero sector 0
// without our magic is an unknown disk and is never auto-wiped.
private func dfsSectorBlank(_ buf: UInt) -> Bool {
    var i = 0
    while i < 512 { if dfsU8(buf, i) != 0 { return false }; i += 1 }
    return true
}

// Capture the (pre-stamped or formatted) label from a sector-0 buffer into the
// volume's label cache. Invalid/empty -> labelLen 0 (unlabeled).
private func dfsCaptureLabel(_ vol: Int, _ buf: UInt) {
    var ll = Int(dfsU8(buf, SB_LABELLEN))
    if ll > DFS_LABEL_MAX { ll = 0 }
    let lp = dfsVolumes[vol].labelPtr
    var i = 0
    while i < ll {
        let c = dfsU8(buf, SB_LABEL + i)
        if !dfsLabelByteOK(c) { ll = 0; break }
        if lp != 0 { dfsSetU8(lp, i, c) }
        i += 1
    }
    dfsVolumes[vol].labelLen = ll
}

// V2a: generate the 128-bit volume UUID once, at format time. The RNG is the
// primary source, but it may not yet be producing entropy this early in boot
// (e.g. no virtio-rng device + an unseeded jitter DRBG), so we fold in the wall
// clock and a per-volume salt — a volume UUID needs uniqueness + stability, not
// cryptographic secrecy, so this guarantees a non-zero, unique-enough value in
// every boot configuration.
private func dfsGenUuid(_ vol: Int) {
    var b = [UInt8](repeating: 0, count: 16)
    b.withUnsafeMutableBufferPointer { p in _ = virtioRngRead(p.baseAddress!, 16) }
    var lo: UInt64 = 0, hi: UInt64 = 0
    for i in 0..<8 { lo |= UInt64(b[i]) << (8 * UInt64(i)) }
    for i in 0..<8 { hi |= UInt64(b[8 + i]) << (8 * UInt64(i)) }
    let t = rtcNow()
    lo ^= t &* 0x9e3779b97f4a7c15
    hi ^= (t &+ UInt64(vol) &+ 0xa5a5_a5a5) &* 0xc2b2ae3d27d4eb4f
    if lo == 0 && hi == 0 { lo = 1 }
    dfsVolumes[vol].uuidLo = lo
    dfsVolumes[vol].uuidHi = hi
}

// Write an empty filesystem and flush it. Only sector 0 of block 0 is written, so
// the D0 boot counter survives.
private func dfsFormat(_ vol: Int, _ totalBlocks: Int) -> Bool {
    let inodeCount = totalBlocks >= 128 ? DFS_INODE_COUNT : 256
    let inodeBlocks = (inodeCount * DFS_INODE_SIZE + DFS_BS - 1) / DFS_BS
    let inodeBlock = 1
    let bitmapBlock = inodeBlock + inodeBlocks
    let bitsPerBlock = DFS_BS * 8
    let bitmapBlocks = (totalBlocks + bitsPerBlock - 1) / bitsPerBlock
    let dataStart = bitmapBlock + bitmapBlocks
    if dataStart >= totalBlocks { return false }

    dfsVolumes[vol].inodeCount = inodeCount
    dfsVolumes[vol].totalBlocks = totalBlocks
    dfsVolumes[vol].inodeBlock = inodeBlock
    dfsVolumes[vol].inodeBlocks = inodeBlocks
    dfsVolumes[vol].bitmapBlock = bitmapBlock
    dfsVolumes[vol].bitmapBlocks = bitmapBlocks
    dfsVolumes[vol].dataStart = dataStart

    // Zero the inode table (type 0 = free) and the bitmap region.
    var b = inodeBlock
    while b < bitmapBlock {
        if !dfsWriteAt(vol, dfsBlockOff(b), dfsVolumes[vol].zeroPtr, DFS_BS) { return false }
        b += 1
    }
    // Bitmap: clear all, then mark metadata blocks [0, dataStart) used.
    if !dfsReserveBitmap(vol, bitmapBlocks * DFS_BS) { return false }
    dfsZeroBuf(dfsVolumes[vol].bitmapPtr, bitmapBlocks * DFS_BS)
    var i = 0
    while i < dataStart { dfsBitSet(vol, i, true); i += 1 }
    if !dfsBitmapFlush(vol) { return false }

    // Root directory = inode 0.
    dfsZeroBuf(dfsVolumes[vol].inoPtr, DFS_INODE_SIZE)
    dfsSetU8(dfsVolumes[vol].inoPtr, DI_TYPE, DFS_T_DIR)
    dfsSetU16(dfsVolumes[vol].inoPtr, DI_PARENT, 0)
    dfsSetU32(dfsVolumes[vol].inoPtr, DI_MODE, 0o755)
    dfsSetU64(dfsVolumes[vol].inoPtr, DI_MTIME, rtcNow())
    if !dfsStoreInode(vol, 0) || virtioBlkVolumeFlush(dfsVolumes[vol].device) != 0 { return false }

    // Superblock header in sector 0 (magic at 0 is already stamped on disk). It
    // goes last: its version field is what makes the next boot mount the disk
    // instead of formatting it, so a format that failed above is simply redone.
    let sb = dfsVolumes[vol].zeroPtr  // reuse the zero block as scratch (re-zeroed after)
    dfsZeroBuf(sb, 512)
    let magic: StaticString = "SWDATAFS"
    magic.withUTF8Buffer { m in for i in 0..<8 { dfsSetU8(sb, i, m[i]) } }
    dfsSetU32(sb, SB_VERSION, DFS_VERSION)
    dfsSetU32(sb, SB_BLOCKSIZE, UInt32(DFS_BS))
    dfsSetU32(sb, SB_TOTALBLOCKS, UInt32(totalBlocks))
    dfsSetU32(sb, SB_INODECOUNT, UInt32(inodeCount))
    dfsSetU32(sb, SB_INODEBLOCK, UInt32(inodeBlock))
    dfsSetU32(sb, SB_INODEBLOCKS, UInt32(inodeBlocks))
    dfsSetU32(sb, SB_BITMAPBLOCK, UInt32(bitmapBlock))
    dfsSetU32(sb, SB_BITMAPBLOCKS, UInt32(bitmapBlocks))
    dfsSetU32(sb, SB_DATASTART, UInt32(dataStart))
    // V2a: stamp the volume identity. The UUID was generated by the caller; the
    // label was captured from the pre-stamped sector 0 (preserved across format).
    dfsSetU64(sb, SB_UUID, dfsVolumes[vol].uuidLo)
    dfsSetU64(sb, SB_UUID + 8, dfsVolumes[vol].uuidHi)
    let ll = dfsVolumes[vol].labelLen
    dfsSetU8(sb, SB_LABELLEN, UInt8(ll))
    let lp = dfsVolumes[vol].labelPtr
    if lp != 0 { var i = 0; while i < ll { dfsSetU8(sb, SB_LABEL + i, dfsU8(lp, i)); i += 1 } }
    let okSb = dfsWriteAt(vol, 0, sb, 512)
    dfsZeroBuf(dfsVolumes[vol].zeroPtr, DFS_BS) // restore the all-zero scratch
    return okSb && virtioBlkVolumeFlush(dfsVolumes[vol].device) == 0
}

// Mount volume `vol`'s datafs on `device`, formatting it on first boot. Returns
// false if the device is absent, too small, or I/O fails. Slot 0 binds the
// legacy /data disk (device = virtioBlkDataDeviceIndex()). V2c: when `usePinned`
// is set and the disk is being formatted (first boot), the root volume's UUID is
// stamped to `pinnedLo`/`pinnedHi` (the kernel-cmdline anchor) instead of being
// generated, so future boots match the root by that UUID.
func datafsMount(_ vol: Int, _ device: Int,
                 pinnedLo: UInt64 = 0, pinnedHi: UInt64 = 0, usePinned: Bool = false,
                 formatBlank: Bool = false) -> Bool {
    if !dfsValidVol(vol) || device < 0 { return false }
    if dfsVolumes[vol].mounted { return true }
    dfsVolumes[vol].device = device
    if !dfsAllocScratch(vol) { return false }

    let sectors = virtioBlkVolumeCapacitySectors(device)
    let totalBlocks = Int(sectors / UInt64(DFS_BS / 512))
    if totalBlocks < 16 { return false }
    let z = dfsVolumes[vol].zeroPtr

    // Read the superblock (sector 0) and decide format-vs-mount.
    if !dfsReadAt(vol, 0, z, 512) { dfsZeroBuf(z, DFS_BS); return false }
    // V2a: capture the volume label from sector 0 now, before the format path
    // zeroes the buffer — an offline-provisioned label is preserved across format.
    dfsCaptureLabel(vol, z)
    let version = dfsU32(z, SB_VERSION)
    if version != DFS_VERSION {
        // V2b guardrail: only (re)format a disk explicitly marked as ours. A disk
        // without the SWDATAFS magic — an unknown, possibly-data-bearing disk — is
        // never auto-formatted; refuse the mount instead of wiping it.
        //   V3 FORMAT_IF_BLANK relaxes this for a *genuinely blank* disk (sector 0
        //   all zero — e.g. a freshly attached cloud volume), which we may stamp
        //   and format. A non-zero sector 0 without our magic stays an unknown disk
        //   and is still refused, never wiped.
        if !dfsHasMagic(z) && !(formatBlank && dfsSectorBlank(z)) { dfsZeroBuf(z, DFS_BS); return false }
        // First boot (or an older format): take the cmdline-pinned UUID for the
        // root (V2c), else generate a fresh one; dfsFormat then stamps UUID + the
        // captured label into the new superblock.
        if usePinned { dfsVolumes[vol].uuidLo = pinnedLo; dfsVolumes[vol].uuidHi = pinnedHi }
        else { dfsGenUuid(vol) }
        dfsZeroBuf(z, DFS_BS)
        if !dfsFormat(vol, totalBlocks) { return false }
    } else {
        // Already V2-formatted: load the persisted UUID (label already captured).
        dfsVolumes[vol].uuidLo = dfsU64(z, SB_UUID)
        dfsVolumes[vol].uuidHi = dfsU64(z, SB_UUID + 8)
        dfsVolumes[vol].totalBlocks = Int(dfsU32(z, SB_TOTALBLOCKS))
        dfsVolumes[vol].inodeCount = Int(dfsU32(z, SB_INODECOUNT))
        dfsVolumes[vol].inodeBlock = Int(dfsU32(z, SB_INODEBLOCK))
        dfsVolumes[vol].inodeBlocks = Int(dfsU32(z, SB_INODEBLOCKS))
        dfsVolumes[vol].bitmapBlock = Int(dfsU32(z, SB_BITMAPBLOCK))
        dfsVolumes[vol].bitmapBlocks = Int(dfsU32(z, SB_BITMAPBLOCKS))
        dfsVolumes[vol].dataStart = Int(dfsU32(z, SB_DATASTART))
        let v = dfsVolumes[vol]
        if !dfsHasMagic(z) || dfsU32(z, SB_BLOCKSIZE) != UInt32(DFS_BS) ||
           v.totalBlocks < 16 || v.totalBlocks > totalBlocks ||
           v.inodeCount < 1 || v.inodeCount > DFS_INODE_COUNT || v.inodeBlock != 1 ||
           v.inodeBlocks != (v.inodeCount * DFS_INODE_SIZE + DFS_BS - 1) / DFS_BS ||
           v.bitmapBlock != v.inodeBlock + v.inodeBlocks ||
           v.bitmapBlocks != (v.totalBlocks + DFS_BS * 8 - 1) / (DFS_BS * 8) ||
           v.dataStart != v.bitmapBlock + v.bitmapBlocks || v.dataStart >= v.totalBlocks {
            dfsZeroBuf(z, DFS_BS); return false
        }
        dfsZeroBuf(z, DFS_BS)
        if !dfsReserveBitmap(vol, dfsVolumes[vol].bitmapBlocks * DFS_BS) { return false }
        if !dfsReadAt(vol, dfsBlockOff(dfsVolumes[vol].bitmapBlock),
                      dfsVolumes[vol].bitmapPtr, dfsVolumes[vol].bitmapBlocks * DFS_BS) { return false }
    }
    dfsVolumes[vol].mounted = true
    return true
}

// --- V2a volume identity (used by the VFS mount-point naming) ---------------
// Label length (0 = unlabeled), and a copy of the label bytes into `dst`.
func datafsVolumeLabelLen(_ vol: Int) -> Int { dfsValidVol(vol) ? dfsVolumes[vol].labelLen : 0 }
func datafsVolumeLabelCopy(_ vol: Int, _ dst: UnsafeMutablePointer<UInt8>, _ max: Int) -> Int {
    if !dfsValidVol(vol) { return 0 }
    var n = dfsVolumes[vol].labelLen
    if n > max { n = max }
    let lp = dfsVolumes[vol].labelPtr
    if lp == 0 { return 0 }
    var i = 0
    while i < n { dst[i] = dfsU8(lp, i); i += 1 }
    return n
}
// The two halves of the 128-bit volume UUID (stable across reboot once formatted).
func datafsVolumeUuidLo(_ vol: Int) -> UInt64 { dfsValidVol(vol) ? dfsVolumes[vol].uuidLo : 0 }
func datafsVolumeUuidHi(_ vol: Int) -> UInt64 { dfsValidVol(vol) ? dfsVolumes[vol].uuidHi : 0 }

// V2a: read a device's datafs label WITHOUT mounting it (sector-0 peek), so the
// VFS can pick the root /data disk (the unlabeled one) and route labeled disks to
// /mnt/<label> independent of scan order. Returns the label length (0 = unlabeled,
// not a datafs, or corrupt), copying the bytes into `dst`. Works on a freshly
// provisioned disk (label stamped offline) and on an already-formatted one.
func datafsPeekLabel(_ device: Int, _ dst: UnsafeMutablePointer<UInt8>, _ max: Int) -> Int {
    if device < 0 { return 0 }
    var got = 0
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { buf in
        guard let base = buf.baseAddress else { return }
        if virtioBlkVolumeReadRange(device, 0, base, 512) != 0 { return }
        let p = UInt(bitPattern: base)
        let magic: StaticString = "SWDATAFS"
        var ok = true
        magic.withUTF8Buffer { m in for i in 0..<8 { if dfsU8(p, i) != m[i] { ok = false } } }
        if !ok { return }
        var ll = Int(dfsU8(p, SB_LABELLEN))
        if ll > DFS_LABEL_MAX || ll > max { return }
        var i = 0
        while i < ll {
            let c = dfsU8(p, SB_LABEL + i)
            if !dfsLabelByteOK(c) { ll = 0; break }
            dst[i] = c
            i += 1
        }
        got = ll
    }
    return got
}

// V2c: read a device's datafs UUID without mounting. Returns (lo, hi, formatted);
// `formatted` is true only for an already-v2-formatted disk — a blank/SWDATAFS-
// stamped but unformatted disk returns false so the caller can format it as the
// pinned root.
func datafsPeekUuid(_ device: Int) -> (lo: UInt64, hi: UInt64, formatted: Bool) {
    if device < 0 { return (0, 0, false) }
    var rlo: UInt64 = 0, rhi: UInt64 = 0, fmt = false
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { buf in
        guard let base = buf.baseAddress else { return }
        if virtioBlkVolumeReadRange(device, 0, base, 512) != 0 { return }
        let p = UInt(bitPattern: base)
        if !dfsHasMagic(p) || dfsU32(p, SB_VERSION) != DFS_VERSION { return }
        rlo = dfsU64(p, SB_UUID)
        rhi = dfsU64(p, SB_UUID + 8)
        fmt = true
    }
    return (rlo, rhi, fmt)
}

// --- inode introspection (used by the VFS mirror) ---------------------------
func datafsInodeCount(_ vol: Int) -> Int { dfsValidVol(vol) ? dfsVolumes[vol].inodeCount : 0 }
func datafsRootInode() -> Int { 0 }
func datafsInodeUsed(_ vol: Int, _ ino: Int) -> Bool {
    if !dfsLoadInode(vol, ino) { return false }
    return dfsU8(dfsVolumes[vol].inoPtr, DI_TYPE) != DFS_T_FREE
}
func datafsInodeIsDir(_ vol: Int, _ ino: Int) -> Bool {
    if !dfsLoadInode(vol, ino) { return false }
    return dfsU8(dfsVolumes[vol].inoPtr, DI_TYPE) == DFS_T_DIR
}
func datafsInodeParent(_ vol: Int, _ ino: Int) -> Int {
    if !dfsLoadInode(vol, ino) { return -1 }
    return Int(dfsU16(dfsVolumes[vol].inoPtr, DI_PARENT))
}
func datafsInodeSize(_ vol: Int, _ ino: Int) -> Int {
    if !dfsLoadInode(vol, ino) { return 0 }
    return Int(dfsU32(dfsVolumes[vol].inoPtr, DI_SIZE))
}
func datafsInodeMode(_ vol: Int, _ ino: Int) -> UInt32 {
    if !dfsLoadInode(vol, ino) { return 0 }
    return dfsU32(dfsVolumes[vol].inoPtr, DI_MODE)
}
// Write through permission changes; fsync flushes the device cache afterward.
func datafsSetMode(_ vol: Int, _ ino: Int, _ mode: UInt32) -> Bool {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted || !dfsLoadInode(vol, ino) { return false }
    dfsSetU32(dfsVolumes[vol].inoPtr, DI_MODE, mode & 0o7777)
    return dfsStoreInode(vol, ino)
}
func datafsInodeMtime(_ vol: Int, _ ino: Int) -> UInt64 {
    if !dfsLoadInode(vol, ino) { return 0 }
    return dfsU64(dfsVolumes[vol].inoPtr, DI_MTIME)
}
func datafsInodeNameLen(_ vol: Int, _ ino: Int) -> Int {
    if !dfsLoadInode(vol, ino) { return 0 }
    return Int(dfsU8(dfsVolumes[vol].inoPtr, DI_NAMELEN))
}
// Copy the inode's inline name into `dst` (up to max). Returns the name length.
func datafsInodeNameCopy(_ vol: Int, _ ino: Int, _ dst: UnsafeMutablePointer<UInt8>, _ max: Int) -> Int {
    if !dfsLoadInode(vol, ino) { return 0 }
    var n = Int(dfsU8(dfsVolumes[vol].inoPtr, DI_NAMELEN))
    if n > max { n = max }
    var i = 0
    while i < n { dst[i] = dfsU8(dfsVolumes[vol].inoPtr, DI_NAME + i); i += 1 }
    return n
}

// --- create / remove / rename -----------------------------------------------
// Create a child inode under `parent`. Returns the new inode number, or a negative
// errno.
func datafsCreate(_ vol: Int, _ parent: Int, _ namePtr: UnsafePointer<UInt8>, _ nameLen: Int,
                  isDir: Bool, mode: UInt32) -> Int {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted || nameLen <= 0 || nameLen > DFS_NAME_MAX { return Errno.noSpace.code }
    let ino0 = dfsVolumes[vol].inoPtr
    // Find a free inode (skip 0 = root).
    var ino = 1
    var free = -1
    while ino < dfsVolumes[vol].inodeCount {
        if dfsLoadInode(vol, ino) && dfsU8(ino0, DI_TYPE) == DFS_T_FREE { free = ino; break }
        ino += 1
    }
    if free < 0 { return Errno.noSpace.code }
    dfsZeroBuf(ino0, DFS_INODE_SIZE)
    dfsSetU8(ino0, DI_TYPE, isDir ? DFS_T_DIR : DFS_T_FILE)
    dfsSetU8(ino0, DI_NAMELEN, UInt8(nameLen))
    dfsSetU16(ino0, DI_PARENT, UInt16(parent))
    dfsSetU32(ino0, DI_MODE, mode)
    dfsSetU64(ino0, DI_MTIME, rtcNow())
    var i = 0
    while i < nameLen { dfsSetU8(ino0, DI_NAME + i, namePtr[i]); i += 1 }
    if !dfsStoreInode(vol, free) { return Errno.io.code }
    return free
}

// Free a file/dir inode and any data it owns. The caller guarantees a directory
// is empty. `gone` says whether the inode is free on disk, so the VFS mirror can
// follow the disk; `ok` is false if any disk access failed. Both can hold at once:
// the file is removed, but some of its blocks could not be marked free.
func datafsRemove(_ vol: Int, _ ino: Int) -> (gone: Bool, ok: Bool) {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted || ino <= 0 { return (false, false) }
    if !dfsLoadInode(vol, ino) { return (false, false) }
    if dfsU8(dfsVolumes[vol].inoPtr, DI_TYPE) == DFS_T_FREE { return (true, true) }
    let index = Int(dfsU32(dfsVolumes[vol].inoPtr, DI_INDEX))
    // Free the inode before its blocks: they must not look free while a file on
    // disk still points at them.
    dfsSetU8(dfsVolumes[vol].inoPtr, DI_TYPE, DFS_T_FREE)
    if !dfsStoreInode(vol, ino) { return (false, false) }
    if index == 0 { return (true, true) }
    var ok = dfsReadAt(vol, dfsBlockOff(index), dfsVolumes[vol].idxPtr, DFS_BS)
    if ok { ok = dfsFreePointers(vol, from: 0) }
    if !dfsFreeBlock(vol, index) { ok = false }
    return (true, ok)
}

// Take away an open file's name; the caller frees the inode with datafsRemove on the
// last close. One sector is written, so the file has its name or it does not. False
// on a disk error: the file then keeps its name.
func datafsDetach(_ vol: Int, _ ino: Int) -> Bool {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted || ino <= 0 || !dfsLoadInode(vol, ino) { return false }
    dfsSetU16(dfsVolumes[vol].inoPtr, DI_PARENT, DFS_NO_PARENT)
    dfsSetU8(dfsVolumes[vol].inoPtr, DI_NAMELEN, 0)
    return dfsStoreInode(vol, ino)
}

// Free the files that were deleted but still open when the machine last stopped.
// Called once after a mount, before any file is opened. Returns how many were freed;
// after a disk error the rest stay for the next mount, invisible until then.
func datafsFreeDetached(_ vol: Int) -> Int {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted { return 0 }
    // Read the inode table a block at a time, to keep the mount of a clean volume fast.
    let table = dfsVolumes[vol].idxPtr
    let perBlock = DFS_BS / DFS_INODE_SIZE
    var freed = 0
    var ino = 0
    var loaded = false
    while ino < dfsVolumes[vol].inodeCount {
        if ino % perBlock == 0 || !loaded {
            loaded = dfsReadAt(vol, dfsInodeOff(vol, ino - ino % perBlock), table, DFS_BS)
        }
        let at = ino % perBlock * DFS_INODE_SIZE
        if loaded && dfsU8(table, at + DI_TYPE) == DFS_T_FILE && dfsU16(table, at + DI_PARENT) == DFS_NO_PARENT {
            if datafsRemove(vol, ino).gone { freed += 1 }
            loaded = false // datafsRemove used the same buffer
        }
        ino += 1
    }
    return freed
}

// Free every data block listed in the loaded index block (idxPtr) from entry
// `first` on. Keeps going after a failure so one bad write wastes one block.
private func dfsFreePointers(_ vol: Int, from first: Int) -> Bool {
    var ok = true
    var k = first
    while k < DFS_PTRS_PER_INDEX {
        let dblk = Int(dfsU32(dfsVolumes[vol].idxPtr, k * 4))
        if dblk != 0 && !dfsFreeBlock(vol, dblk) { ok = false }
        k += 1
    }
    return ok
}

// Update an inode's parent and name (rename within datafs). Returns 0 or a negative
// errno; a name that does not fit an inode is ENOSPC, as in datafsCreate.
func datafsSetParentName(_ vol: Int, _ ino: Int, _ newParent: Int,
                         _ namePtr: UnsafePointer<UInt8>, _ nameLen: Int) -> Int {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted || ino < 0 || nameLen <= 0 || nameLen > DFS_NAME_MAX { return Errno.noSpace.code }
    if !dfsLoadInode(vol, ino) { return Errno.io.code }
    let ino0 = dfsVolumes[vol].inoPtr
    dfsSetU16(ino0, DI_PARENT, UInt16(newParent))
    dfsSetU8(ino0, DI_NAMELEN, UInt8(nameLen))
    var i = 0
    while i < nameLen { dfsSetU8(ino0, DI_NAME + i, namePtr[i]); i += 1 }
    // Clear any stale tail of the old (possibly longer) name.
    while i < DFS_NAME_MAX { dfsSetU8(ino0, DI_NAME + i, 0); i += 1 }
    return dfsStoreInode(vol, ino) ? 0 : Errno.io.code
}

// --- file read / write / truncate -------------------------------------------
// Ensure the file inode has an index block; returns its block number, or a
// negative errno.
private func dfsEnsureIndex(_ vol: Int, _ ino: Int) -> Int {
    var index = Int(dfsU32(dfsVolumes[vol].inoPtr, DI_INDEX))
    if index == 0 {
        index = dfsAllocBlock(vol)
        if index < 0 { return index }
        dfsSetU32(dfsVolumes[vol].inoPtr, DI_INDEX, UInt32(index))
        if !dfsStoreInode(vol, ino) { _ = dfsFreeBlock(vol, index); return Errno.io.code }
    }
    return index
}

func datafsRead(_ vol: Int, _ ino: Int, _ off: Int, _ dst: UnsafeMutableRawPointer, _ len: Int) -> Int {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted || off < 0 || len <= 0 { return 0 }
    if !dfsLoadInode(vol, ino) { return -1 }
    if dfsU8(dfsVolumes[vol].inoPtr, DI_TYPE) != DFS_T_FILE { return -1 }
    let size = Int(dfsU32(dfsVolumes[vol].inoPtr, DI_SIZE))
    if off >= size { return 0 }
    let index = Int(dfsU32(dfsVolumes[vol].inoPtr, DI_INDEX))
    var want = len
    if off + want > size { want = size - off }
    let out = dst.assumingMemoryBound(to: UInt8.self)
    var done = 0
    while done < want {
        let pos = off + done
        let fb = pos / DFS_BS
        let within = pos % DFS_BS
        var chunk = DFS_BS - within
        if chunk > want - done { chunk = want - done }
        var dblk = 0
        if index != 0 && fb < DFS_PTRS_PER_INDEX {
            if !dfsReadAt(vol, dfsBlockOff(index), dfsVolumes[vol].idxPtr, DFS_BS) { return done > 0 ? done : -1 }
            dblk = Int(dfsU32(dfsVolumes[vol].idxPtr, fb * 4))
        }
        if dblk == 0 {
            var i = 0
            while i < chunk { out[done + i] = 0; i += 1 } // hole reads as zeros
        } else {
            if !dfsReadAt(vol, dfsBlockOff(dblk) + UInt64(within),
                          UInt(bitPattern: out + done), chunk) {
                return done > 0 ? done : -1
            }
        }
        done += chunk
    }
    return done
}

// Zero [from, to) of a file that is about to grow over it. Blocks past the end of a
// file can hold data: a write that failed before its size was stored leaves its bytes
// there. Holes stay holes.
private func dfsZeroGap(_ vol: Int, _ index: Int, _ from: Int, _ to: Int) -> Bool {
    if from >= to { return true }
    if !dfsReadAt(vol, dfsBlockOff(index), dfsVolumes[vol].idxPtr, DFS_BS) { return false }
    var pos = from
    while pos < to {
        let within = pos % DFS_BS
        var chunk = DFS_BS - within
        if chunk > to - pos { chunk = to - pos }
        let dblk = Int(dfsU32(dfsVolumes[vol].idxPtr, pos / DFS_BS * 4))
        if dblk != 0 && !dfsWriteAt(vol, dfsBlockOff(dblk) + UInt64(within),
                                    dfsVolumes[vol].zeroPtr, chunk) { return false }
        pos += chunk
    }
    return true
}

// Write `len` bytes at `off`. Returns the byte count, or a negative errno. A count
// below `len` means the rest failed; the bytes counted were written, together with
// the size and mtime that cover them.
func datafsWrite(_ vol: Int, _ ino: Int, _ off: Int, _ src: UnsafeRawPointer, _ len: Int) -> Int {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted || off < 0 || len <= 0 { return 0 }
    if !dfsLoadInode(vol, ino) { return Errno.io.code }
    if dfsU8(dfsVolumes[vol].inoPtr, DI_TYPE) != DFS_T_FILE { return Errno.io.code }
    if off + len > DFS_PTRS_PER_INDEX * DFS_BS { return Errno.noSpace.code } // file size cap
    let index = dfsEnsureIndex(vol, ino)
    if index < 0 { return index }
    if !dfsZeroGap(vol, index, Int(dfsU32(dfsVolumes[vol].inoPtr, DI_SIZE)), off) { return Errno.io.code }
    let inBytes = src.assumingMemoryBound(to: UInt8.self)
    var done = 0
    var failure = Errno.io.code
    while done < len {
        let pos = off + done
        let fb = pos / DFS_BS
        let within = pos % DFS_BS
        var chunk = DFS_BS - within
        if chunk > len - done { chunk = len - done }
        if !dfsReadAt(vol, dfsBlockOff(index), dfsVolumes[vol].idxPtr, DFS_BS) { break }
        var dblk = Int(dfsU32(dfsVolumes[vol].idxPtr, fb * 4))
        if dblk == 0 {
            dblk = dfsAllocBlock(vol)
            if dblk < 0 { failure = dblk; break }
            // Write just this pointer: one sector, so after an error it is not on
            // disk and the block can be freed again.
            dfsSetU32(dfsVolumes[vol].idxPtr, fb * 4, UInt32(dblk))
            if !dfsWriteAt(vol, dfsBlockOff(index) + UInt64(fb * 4),
                           dfsVolumes[vol].idxPtr + UInt(fb * 4), 4) { _ = dfsFreeBlock(vol, dblk); break }
        }
        if !dfsWriteAt(vol, dfsBlockOff(dblk) + UInt64(within),
                       UInt(bitPattern: inBytes + done), chunk) { break }
        done += chunk
    }
    if done == 0 { return failure }
    // Grow the recorded size and refresh mtime. Without this write the new bytes
    // may lie past the end of the file, so its failure fails the whole call.
    if !dfsLoadInode(vol, ino) { return Errno.io.code }
    let size = Int(dfsU32(dfsVolumes[vol].inoPtr, DI_SIZE))
    if off + done > size { dfsSetU32(dfsVolumes[vol].inoPtr, DI_SIZE, UInt32(off + done)) }
    dfsSetU64(dfsVolumes[vol].inoPtr, DI_MTIME, rtcNow())
    if !dfsStoreInode(vol, ino) { return Errno.io.code }
    return done
}

// Set the file length. Returns 0 or a negative errno. After an error the length on
// disk may be the old or the new one; the caller re-reads it.
func datafsTruncate(_ vol: Int, _ ino: Int, _ newLen: Int) -> Int {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted || newLen < 0 || newLen > DFS_PTRS_PER_INDEX * DFS_BS { return Errno.noSpace.code }
    if !dfsLoadInode(vol, ino) { return Errno.io.code }
    if dfsU8(dfsVolumes[vol].inoPtr, DI_TYPE) != DFS_T_FILE { return Errno.io.code }
    let old = Int(dfsU32(dfsVolumes[vol].inoPtr, DI_SIZE))
    let index = Int(dfsU32(dfsVolumes[vol].inoPtr, DI_INDEX))
    var freed = true
    if newLen < old && index != 0 {
        if !dfsReadAt(vol, dfsBlockOff(index), dfsVolumes[vol].idxPtr, DFS_BS) { return Errno.io.code }
        // Zero the partial tail of the boundary block so a regrow reads zeros.
        let within = newLen % DFS_BS
        if within != 0 {
            let dblk = Int(dfsU32(dfsVolumes[vol].idxPtr, newLen / DFS_BS * 4))
            if dblk != 0 && !dfsWriteAt(vol, dfsBlockOff(dblk) + UInt64(within),
                                        dfsVolumes[vol].zeroPtr, DFS_BS - within) { return Errno.io.code }
        }
        // Drop the pointers to whole blocks beyond newLen on disk, then free the
        // blocks from the old copy still in idxPtr.
        let first = (newLen + DFS_BS - 1) / DFS_BS
        if first < DFS_PTRS_PER_INDEX {
            if !dfsWriteAt(vol, dfsBlockOff(index) + UInt64(first * 4),
                           dfsVolumes[vol].zeroPtr, DFS_BS - first * 4) { return Errno.io.code }
            freed = dfsFreePointers(vol, from: first)
        }
    } else if index != 0 && !dfsZeroGap(vol, index, old, newLen) {
        return Errno.io.code
    }
    if !dfsLoadInode(vol, ino) { return Errno.io.code }
    dfsSetU32(dfsVolumes[vol].inoPtr, DI_SIZE, UInt32(newLen))
    dfsSetU64(dfsVolumes[vol].inoPtr, DI_MTIME, rtcNow())
    return dfsStoreInode(vol, ino) && freed ? 0 : Errno.io.code
}

// Flush volume `vol`'s data disk write cache to stable media (D2 fsync builds on
// this). Returns the underlying virtio-blk flush result (0 on success).
func datafsFlush(_ vol: Int) -> Int32 {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted { return -1 }
    return virtioBlkVolumeFlush(dfsVolumes[vol].device)
}

// Flush every mounted datafs volume to stable media (D2 sync()). One failing disk
// does not keep the others from being flushed; false if any flush failed.
func datafsSyncAll() -> Bool {
    var ok = true
    var vol = 0
    while vol < DFS_MAX_VOLUMES {
        if dfsVolumes[vol].mounted && virtioBlkVolumeFlush(dfsVolumes[vol].device) != 0 { ok = false }
        vol += 1
    }
    return ok
}

// V3: release a runtime-mounted datafs volume slot so the slot — and its disk —
// can be remounted later. Flush first for durability, then clear the binding. The
// heap buffers are kept for reuse. The slot is released even if the flush fails, so
// a broken disk can be detached; false reports that failure.
func datafsUnmount(_ vol: Int) -> Bool {
    if !dfsValidVol(vol) || !dfsVolumes[vol].mounted { return false }
    let flushed = virtioBlkVolumeFlush(dfsVolumes[vol].device) == 0
    dfsVolumes[vol].mounted = false
    dfsVolumes[vol].device = -1
    dfsVolumes[vol].totalBlocks = 0
    dfsVolumes[vol].uuidLo = 0
    dfsVolumes[vol].uuidHi = 0
    dfsVolumes[vol].labelLen = 0
    return flushed
}

// V3: the first unmounted (free) datafs slot, or -1 if all slots are in use. The
// VFS picks a free slot for a runtime mount.
func datafsFindFreeVolume() -> Int {
    var vol = 0
    while vol < DFS_MAX_VOLUMES {
        if !dfsVolumes[vol].mounted { return vol }
        vol += 1
    }
    return -1
}

// V3: the slot a given virtio-blk device is currently mounted on, or -1 if none.
// Lets the VFS skip an already-mounted disk when resolving a mount selector.
func datafsDeviceMountedSlot(_ device: Int) -> Int {
    if device < 0 { return -1 }
    var vol = 0
    while vol < DFS_MAX_VOLUMES {
        if dfsVolumes[vol].mounted && dfsVolumes[vol].device == device { return vol }
        vol += 1
    }
    return -1
}
