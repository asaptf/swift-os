// SPDX-License-Identifier: Apache-2.0
// pmm.swift — physical memory manager.
//
// Wires the host-tested `PageAllocator` bitmap to real RAM and exposes a tiny
// C-callable interface (pmm_alloc_page / pmm_free_page / ...) so both Swift
// kernel code and the C page-table walker (vm.c) draw 4 KiB frames from one
// authority. The small-object kernel heap (heap.c) stays separate; this owns
// page-granular memory: page tables, process stacks, and user pages.
//
// Memory map (QEMU `virt`, -m 256M):
//   [0x4008_0000 .. __image_end)   kernel image + boot stack + early heap
//   [__image_end  .. ramEnd)       managed by the PMM (bitmap lives at its head)
// where ramEnd = platform.ramBase + platform.ramSize, discovered by platformInit
// from the DTB or, on the UEFI/ACPI path, from the loader's memory map (default
// RAM base 0x4000_0000 + 256 MiB = 0x5000_0000). Inside that range the RAM base
// image and the firmware's reserved memory are kept out of the allocator.

private var pmm: PageAllocator? = nil
// LM4 PMM zoning: the kernel's linear identity map covers only the first 1 GiB of
// RAM (physical < 0x8000_0000), so page tables and any frame the kernel touches
// by its identity address must come from this "low" zone. `pmmLowZoneFrames` is
// the number of managed frames below that boundary; frames at/above it are the
// "high" zone, usable for bulk user data pages the kernel reaches only through
// its high-RAM window (frameVA, kernel/mm/vm.swift). 0 means "all frames are low"
// (RAM ≤ 1 GiB), which keeps every existing single-zone profile unchanged.
let pmmLinearLimit: UInt = 0x8000_0000
private var pmmLowZoneFrames = 0
private var pmmSpinLock = SpinLock("pmm")

@inline(__always)
private func pmmLock() -> UInt64 {
    withUnsafeMutablePointer(to: &pmmSpinLock) { spinLockAcquire($0) }
}

@inline(__always)
private func pmmUnlock(_ daif: UInt64) {
    withUnsafeMutablePointer(to: &pmmSpinLock) { spinLockRelease($0, daif) }
}

@inline(__always)
private func pmmWithAllocator<T>(default defaultValue: T,
                                 _ body: (inout PageAllocator) -> T) -> T {
    let daif = pmmLock()
    defer { pmmUnlock(daif) }
    guard pmm != nil else { return defaultValue }
    return body(&pmm!)
}

/// Initialise the PMM over all RAM past the kernel image. Must run once, early
/// (after platformInit so the RAM size is known).
@_cdecl("pmm_init")
func pmmInit() {
    let ramEnd = platform.ramBase + platform.ramSize
    let regionStart = (swiftos_image_end() + 4095) & ~UInt(4095)
    guard regionStart < ramEnd else {
        uartPuts("panic: pmm_init found no free RAM\n")
        while true {}
    }

    let pageCount = Int((ramEnd - regionStart) / PageAllocator.pageSize)
    let bitmap = UnsafeMutablePointer<UInt64>(bitPattern: regionStart)!

    // The bitmap (1 bit/frame) and COW reference-count table (UInt16/frame)
    // both live at the head of the managed region. The allocator reserves their
    // frames immediately below, so normal PMM clients never receive metadata.
    let bitmapWords = (pageCount + 63) / 64
    let bitmapBytes = UInt(bitmapWords) * 8
    let refsStart = (regionStart + bitmapBytes + (PageAllocator.pageSize - 1))
                  & ~(PageAllocator.pageSize - 1)
    let refs = UnsafeMutablePointer<UInt16>(bitPattern: refsStart)!
    let refsBytes = UInt(pageCount) * 2
    let metaEnd = refsStart + refsBytes

    // Creating the allocator zeroes [regionStart, metaEnd). Nothing still needed
    // may sit there: not the base image the loader staged, not the UEFI memory
    // map, which is read below once the allocator exists, and nothing the
    // firmware kept for itself.
    pmmCheckMetadataPlacement(regionStart, metaEnd)
    var allocator = PageAllocator(base: regionStart, pageCount: pageCount, bitmap: bitmap, refs: refs)

    // Protect the bitmap + refcount table frames.
    let metaPages = Int((metaEnd - regionStart + (PageAllocator.pageSize - 1)) / PageAllocator.pageSize)
    allocator.reserve(base: regionStart, count: metaPages)

    // Protect the GOP framebuffer (if any) — it sits in this RAM block, and the
    // display scans it directly, so the PMM must not hand its frames out.
    let fbBase = UInt(fb_phys_base())
    let fbSize = UInt(fb_phys_size())
    if fbBase != 0 && fbSize != 0 {
        let fbStart = fbBase & ~UInt(4095)
        let fbEnd = (fbBase + fbSize + 4095) & ~UInt(4095)
        let s = fbStart < regionStart ? regionStart : fbStart
        let e = fbEnd > ramEnd ? ramEnd : fbEnd
        if e > s {
            allocator.reserve(base: s, count: Int((e - s) / PageAllocator.pageSize))
        }
    }

    // The base image the UEFI loader staged in RAM (H3) is read for as long as
    // the system runs, and the firmware keeps parts of RAM for itself (runtime
    // services, ACPI tables, reserved holes). None of it may be handed out.
    var baseImagePages = 0
    if ramdiskAvailable() {
        baseImagePages = pmmReserveRange(&allocator, ramdiskBase, ramdiskBase + ramdiskSize,
                                         regionStart, ramEnd)
    }
    var firmwarePages = 0
    if platformEfiMemmap.valid {
        efiMemmapForEachReserved(platformEfiMemmap, from: regionStart, to: ramEnd,
                                 load: pmmFrameLoad64) { s, e in
            firmwarePages += pmmReserveRange(&allocator, s, e, regionStart, ramEnd)
        }
    }

    withUnsafeMutablePointer(to: &pmmSpinLock) { spinLockReset($0) }
    pmm = allocator

    // LM4: split into low (identity-mapped, < 0x8000_0000) and high zones. With
    // RAM ≤ 1 GiB the boundary is past every frame, so the whole pool is "low"
    // and allocation behaves exactly as before.
    pmmLowZoneFrames = pmmLinearLimit > regionStart
        ? min(Int((pmmLinearLimit - regionStart) / PageAllocator.pageSize), pageCount)
        : 0

    uartPuts("M4.5 pmm: ")
    uartPutUInt(UInt64(allocator.freePages))
    uartPuts(" free frames (")
    uartPutUInt(UInt64(pmmLowZoneFrames))
    uartPuts(" low)\n")
    if baseImagePages > 0 || firmwarePages > 0 {
        uartPuts("pmm: kept ")
        uartPutUInt(UInt64(baseImagePages * 4))
        uartPuts(" KiB for the base image, ")
        uartPutUInt(UInt64(firmwarePages * 4))
        uartPuts(" KiB for firmware\n")
    }
}

/// Physical read of the UEFI memory map once the MMU is on: low RAM through the
/// identity map, RAM past 1 GiB through the high-RAM window.
@inline(__always)
private func pmmFrameLoad64(_ pa: UInt) -> UInt64 {
    UnsafePointer<UInt64>(bitPattern: frameVA(pa))!.pointee
}

/// Reserve the frames of [start, end) that fall inside the managed region
/// [lo, hi); returns how many frames that covered.
private func pmmReserveRange(_ allocator: inout PageAllocator, _ start: UInt, _ end: UInt,
                             _ lo: UInt, _ hi: UInt) -> Int {
    let s = (start < lo ? lo : start) & ~(PageAllocator.pageSize - 1)
    var e = end > hi ? hi : end
    e = (e + (PageAllocator.pageSize - 1)) & ~(PageAllocator.pageSize - 1)
    guard e > s else { return 0 }
    let count = Int((e - s) / PageAllocator.pageSize)
    allocator.reserve(base: s, count: count)
    return count
}

/// Stop rather than boot on top of something the PMM metadata would erase. With
/// several GiB the metadata runs to a few MiB past the kernel image; the loader
/// places the base image and its own data high, so this only fires if that ever
/// changes — and then loudly, instead of corrupting the root filesystem.
private func pmmCheckMetadataPlacement(_ start: UInt, _ end: UInt) {
    if ramdiskAvailable() && start < ramdiskBase + ramdiskSize && ramdiskBase < end {
        uartPuts("panic: pmm_init metadata would overwrite the RAM base image\n")
        while true {}
    }
    let m = platformEfiMemmap
    guard m.valid else { return }
    if start < m.map + m.size && m.map < end {
        uartPuts("panic: pmm_init metadata would overwrite the UEFI memory map\n")
        while true {}
    }
    var firmwareOverlap = false
    efiMemmapForEachReserved(m, from: start, to: end, load: pmmFrameLoad64) { _, _ in
        firmwareOverlap = true
    }
    if firmwareOverlap {
        uartPuts("panic: pmm_init metadata would overwrite memory the firmware kept\n")
        while true {}
    }
}

@_cdecl("pmm_alloc_page")
func pmmAllocPage() -> UInt {
    // Low zone only: the returned frame may be accessed by the kernel through its
    // identity map (page tables, zeroing, copies), which covers only low RAM.
    pmmWithAllocator(default: UInt(0)) { allocator in
        let lowEnd = pmmLowZoneFrames > 0 ? pmmLowZoneFrames : allocator.pageCount
        return allocator.allocateInRange(0, lowEnd) ?? 0
    }
}

/// LM4: allocate a frame for a bulk user data page (e.g. a demand-paged model
/// page). Prefers the high zone (RAM above the 1 GiB linear map) so the low zone
/// stays available for page tables and kernel structures, falling back to low
/// when no high frame is free. The kernel only ever touches such a frame through
/// frameVA() (vm.swift); userland reaches it directly via its own page tables.
@_cdecl("pmm_alloc_page_high")
func pmmAllocPageHigh() -> UInt {
    pmmWithAllocator(default: UInt(0)) { allocator in
        if pmmLowZoneFrames > 0 && pmmLowZoneFrames < allocator.pageCount,
           let hi = allocator.allocateInRange(pmmLowZoneFrames, allocator.pageCount) {
            return hi
        }
        let lowEnd = pmmLowZoneFrames > 0 ? pmmLowZoneFrames : allocator.pageCount
        return allocator.allocateInRange(0, lowEnd) ?? 0
    }
}

@_cdecl("pmm_alloc_pages")
func pmmAllocPages(_ count: Int) -> UInt {
    pmmWithAllocator(default: UInt(0)) { allocator in
        // Contiguous clients (EL1 stacks, ELF staging, DMA buffers) dereference
        // the returned PA directly. Like pmmAllocPage, stay in the low identity
        // map; a high frame can alias/unmap a user VA under the process TTBR0.
        let lowEnd = pmmLowZoneFrames > 0 ? pmmLowZoneFrames : allocator.pageCount
        return allocator.allocateContiguousInRange(count, 0, lowEnd) ?? 0
    }
}

@_cdecl("pmm_free_page")
func pmmFreePage(_ addr: UInt) {
    let _: Void = pmmWithAllocator(default: ()) { allocator in
        allocator.free(addr)
    }
}

/// A second address space now shares `addr`; bump its COW reference count.
@_cdecl("pmm_frame_ref")
func pmmFrameRef(_ addr: UInt) {
    let _: Void = pmmWithAllocator(default: ()) { allocator in
        allocator.ref(addr)
    }
}

/// Drop one COW reference to `addr`. Returns true when this was the last
/// reference and the caller should raw-free the frame with pmm_free_page().
@_cdecl("pmm_frame_unref")
func pmmFrameUnref(_ addr: UInt) -> Bool {
    pmmWithAllocator(default: false) { allocator in
        allocator.unref(addr)
    }
}

/// Drop one COW reference and raw-free the frame when it was the last owner.
/// This keeps the last-unref -> free transition under one PMM lock.
@_cdecl("pmm_frame_release")
func pmmFrameRelease(_ addr: UInt) {
    let _: Void = pmmWithAllocator(default: ()) { allocator in
        if allocator.unref(addr) {
            allocator.free(addr)
        }
    }
}

/// Current COW reference count for `addr`, or 0 if it is free/untracked.
@_cdecl("pmm_frame_refcount")
func pmmFrameRefcount(_ addr: UInt) -> Int {
    pmmWithAllocator(default: 0) { allocator in
        allocator.refcount(addr)
    }
}

@_cdecl("pmm_free_count")
func pmmFreeCount() -> Int {
    pmmWithAllocator(default: 0) { allocator in
        allocator.freePages
    }
}

/// Total managed frames (the PMM's bitmap size). Used by /bin/top to report the
/// physical memory footprint; the unmanaged hole below the kernel image and the
/// kernel image itself are not counted here (they are never free frames).
@_cdecl("pmm_total_count")
func pmmTotalCount() -> Int {
    pmmWithAllocator(default: 0) { allocator in
        allocator.pageCount
    }
}

/// Allocate a zeroed 4 KiB frame. Returns 0 on failure.
func pmmAllocZeroedPage() -> UInt {
    let addr = pmmAllocPage()
    if addr == 0 { return 0 }
    let words = UnsafeMutablePointer<UInt64>(bitPattern: addr)!
    for i in 0..<Int(PageAllocator.pageSize / 8) { words[i] = 0 }
    return addr
}

func pmmS4aLockAcquireCount() -> UInt64 {
    withUnsafeMutablePointer(to: &pmmSpinLock) { spinLockAcquireCount($0) }
}

func pmmS4aLockContentionCount() -> UInt64 {
    withUnsafeMutablePointer(to: &pmmSpinLock) { spinLockContentionCount($0) }
}

func pmmS4aLockBoundaryHeldSelfTest() -> Bool {
    !withUnsafeMutablePointer(to: &pmmSpinLock) { spinLockIsLocked($0) } && pmmS4aLockAcquireCount() != 0
}

private func pmmS4aExerciseOnePage() -> Bool {
    let page = pmmAllocPage()
    if page == 0 { return false }

    pmmFrameRef(page)
    let sharedCount = pmmFrameRefcount(page)
    let sharedDropWasLast = pmmFrameUnref(page)
    let finalCount = pmmFrameRefcount(page)
    pmmFrameRelease(page)

    return sharedCount == 2 &&
           !sharedDropWasLast &&
           finalCount == 1
}

func pmmS4aBoundedStressForCurrentCpu() -> Bool {
    var i = 0
    while i < 8 {
        if !pmmS4aExerciseOnePage() { return false }
        i += 1
    }

    return true
}

func pmmS4aConcurrencySelfTest() -> Bool {
    let before = pmmFreeCount()
    if !pmmS4aBoundedStressForCurrentCpu() { return false }
    return pmmFreeCount() == before && pmmS4aLockBoundaryHeldSelfTest()
}
