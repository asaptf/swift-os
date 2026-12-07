// SPDX-License-Identifier: Apache-2.0
// efi_memmap.swift — the UEFI memory map the loader hands the kernel.
//
// Under UEFI with ACPI (the Hetzner VM) there is no device tree, so nothing told
// the kernel how much RAM it had and it kept the 256 MiB QEMU default. The loader
// now passes the final memory map from ExitBootServices through a small handoff
// block whose address it writes into a slot in the kernel image (boot.S,
// boot/efi/loader.c). This file is the pure logic over that map:
// validate the handoff, find the contiguous RAM run the kernel lives in, and say
// which parts of it the OS must not reuse.
//
// Every read goes through a caller-supplied `load` (an aligned 8-byte load of a
// physical address), so the same code runs with the MMU off (identity), with it
// on (frameVA for RAM above 1 GiB), and on the host in tests/efi_memmap_test.swift.
// Only 8-byte aligned loads are issued: with the MMU off RAM is Device memory,
// where an unaligned or wider access faults.

/// "SWOSMMAP", little-endian. The handoff block is four UInt64 words:
///   +0 magic, +8 physical address of the descriptors, +16 their total size in
///   bytes, +24 the size of one descriptor (the firmware's, ≥ 40 bytes).
let efiMemmapHandoffMagic: UInt64 = 0x5041_4D4D_534F_5753

/// The loader's map buffer is 16 KiB; anything larger is not ours.
let efiMemmapMaxBytes: UInt = 16 * 1024

// EFI_MEMORY_TYPE values used here (UEFI spec, boot/efi/efi.h).
let efiMemLoaderCode: UInt32 = 1
let efiMemLoaderData: UInt32 = 2
let efiMemBootServicesCode: UInt32 = 3
let efiMemBootServicesData: UInt32 = 4
let efiMemConventional: UInt32 = 7
let efiMemMappedIO: UInt32 = 11
let efiMemMappedIOPortSpace: UInt32 = 12

/// A validated view of the descriptor array. All fields are physical/byte
/// values; `descSize == 0` means "no map". 16-byte aligned like `Platform`: it
/// is copied with the MMU off, where Swift's paired/vector copies must not be
/// misaligned.
@_alignment(16) struct EfiMemmap {
    var map: UInt = 0
    var size: UInt = 0
    var descSize: UInt = 0

    var valid: Bool { descSize != 0 }
    var count: UInt { descSize == 0 ? 0 : size / descSize }
}

/// Free for the OS once boot services have exited: the loader's own image and
/// allocations, firmware boot-time memory, and plain conventional RAM. Runtime
/// services, ACPI tables, reserved and persistent memory stay untouched.
@inline(__always)
func efiMemTypeIsUsable(_ type: UInt32) -> Bool {
    type == efiMemLoaderCode || type == efiMemLoaderData ||
        type == efiMemBootServicesCode || type == efiMemBootServicesData ||
        type == efiMemConventional
}

/// Whether a descriptor describes RAM (usable or not) rather than a device
/// window. Used to find where the RAM run ends; reserved RAM is still RAM.
@inline(__always)
func efiMemTypeIsRam(_ type: UInt32) -> Bool {
    type != efiMemMappedIO && type != efiMemMappedIOPortSpace
}

/// Read and check the handoff block at physical address `handoff`. Leaves `out`
/// invalid and returns false when the block is absent (0) or malformed.
func efiMemmapRead(handoff: UInt, load: (UInt) -> UInt64, into out: inout EfiMemmap) -> Bool {
    out = EfiMemmap()
    guard handoff != 0, handoff & 7 == 0, handoff <= UInt.max - 32 else { return false }
    guard load(handoff) == efiMemmapHandoffMagic else { return false }
    let map = UInt(load(handoff + 8))
    let size = UInt(load(handoff + 16))
    let descSize = UInt(load(handoff + 24))
    guard map != 0, map & 7 == 0,
          descSize >= 40, descSize <= 256, descSize & 7 == 0,
          size >= descSize, size <= efiMemmapMaxBytes, size % descSize == 0,
          map <= UInt.max - size else { return false }
    out.map = map
    out.size = size
    out.descSize = descSize
    return true
}

/// Descriptor `index` as [start, end). False for an empty or overflowing entry,
/// which callers skip.
@inline(__always)
func efiMemmapEntry(_ m: EfiMemmap, _ index: UInt, load: (UInt) -> UInt64,
                    type: inout UInt32, start: inout UInt, end: inout UInt) -> Bool {
    let d = m.map + index * m.descSize
    type = UInt32(truncatingIfNeeded: load(d))   // Type is the low half of word 0
    let s = UInt(load(d + 8))
    let pages = UInt(load(d + 24))
    guard pages != 0, s & 0xFFF == 0, pages <= (UInt.max - s) >> 12 else { return false }
    start = s
    end = s + (pages << 12)
    return true
}

/// The largest gap-free run of RAM descriptors that contains `addr`, as
/// [base, end). The firmware's descriptors need not be sorted, so the run grows
/// until no descriptor extends it. False when no RAM descriptor holds `addr`.
func efiMemmapRamRun(_ m: EfiMemmap, containing addr: UInt, load: (UInt) -> UInt64,
                     base: inout UInt, end: inout UInt) -> Bool {
    var lo: UInt = 0
    var hi: UInt = 0
    var found = false
    var type: UInt32 = 0
    var s: UInt = 0
    var e: UInt = 0
    var i: UInt = 0
    while i < m.count {
        if efiMemmapEntry(m, i, load: load, type: &type, start: &s, end: &e),
           efiMemTypeIsRam(type), s <= addr, addr < e {
            lo = s
            hi = e
            found = true
            break
        }
        i += 1
    }
    guard found else { return false }

    // Each pass absorbs at least one descriptor, so count + 1 passes suffice.
    var pass: UInt = 0
    var grew = true
    while grew && pass <= m.count {
        grew = false
        i = 0
        while i < m.count {
            if efiMemmapEntry(m, i, load: load, type: &type, start: &s, end: &e),
               efiMemTypeIsRam(type) {
                if s <= hi && e > hi { hi = e; grew = true }
                if e >= lo && s < lo { lo = s; grew = true }
            }
            i += 1
        }
        pass += 1
    }
    base = lo
    end = hi
    return true
}

/// Call `body(start, end)` for each part of [from, to) the OS must leave alone:
/// the RAM descriptors that are not free after ExitBootServices, clipped to the
/// range. Within a run from efiMemmapRamRun there are no gaps, so these are all
/// of the unusable bytes.
func efiMemmapForEachReserved(_ m: EfiMemmap, from: UInt, to: UInt, load: (UInt) -> UInt64,
                              _ body: (UInt, UInt) -> Void) {
    var type: UInt32 = 0
    var s: UInt = 0
    var e: UInt = 0
    var i: UInt = 0
    while i < m.count {
        if efiMemmapEntry(m, i, load: load, type: &type, start: &s, end: &e),
           !efiMemTypeIsUsable(type) {
            let cs = s > from ? s : from
            let ce = e < to ? e : to
            if ce > cs { body(cs, ce) }
        }
        i += 1
    }
}
