// SPDX-License-Identifier: Apache-2.0
// process.swift — preemptive EL0 process model.
//
// A real process table scheduled preemptively. Each process has its own address
// space, kernel stack, and saved CPUContext (the M4.5 switch primitive). The
// scheduler runs on the kernel_main stack as a dedicated context: it switches
// INTO a runnable process and regains control when that process yields, blocks,
// is preempted by the timer, or exits — classic per-CPU scheduler context. S2d
// also routes every pReady transition through a CPU-owned run queue scaffold;
// S2f records the CPU that actually dispatched each EL0 slot. Placement still
// chooses CPU0 until S2 deliberately enables secondary EL0 work.
//
// The kernel launches a top process and drives the scheduler until it exits
// (processRunElf). EL0 processes can spawn children and block waiting for them;
// the same scheduler loop runs the children and wakes the parent. This is the
// foundation for fork/execve/waitpid (next steps).
//
// Process teardown reclaims frames: reapProcess frees the address space (every
// user page + its page tables, via address_space_destroy) and the kernel stack
// back to the PMM, and execve frees the replaced image's address space. Without
// this the OS leaked ~2 MiB per command and exhausted RAM after ~100 commands.

private let userStackTop: UInt = 0x9000_0000
private let userStackPages = 512 // 2 MiB — npm install deep libc/npm call stacks exceed 512 KiB
// Signed-image verification nests Ed25519 field arithmetic beneath storage/syscall
// frames. The former 8 KiB stack overwrote adjacent user pages during OS install.
private let kernelStackPages = 8 // 32 KiB per-process EL1 stack; freed on reap
private let userHeapBase: UInt = 0xA000_0000

// Track B — anonymous mmap arena. The valid user window is [0x8000_0000,
// 0x4_0000_0000) (user_access.swift, 16 GiB). Fixed regions: the ELF image at
// 0x8000_0000 growing UP (Node is ~57 MiB; busybox ~1.1 MiB); the user stack at
// the top of [0x8FFF_8000, 0x9000_0000) (userStackPages); the sbrk heap from 0xA000_0000
// growing UP and capped just below the mmap floor (so ~1.5 GiB of heap); and the
// anonymous mmap arena filling [0x1_0000_0000, 0x4_0000_0000) (12 GiB), growing
// DOWN from the top. The arena is virtual address space — pages commit from the
// PMM on touch, so the 12 GiB ceiling never reserves physical RAM; it just lets
// V8 place its large heap/code reservations without exhausting the arena (the
// previous 128 MiB arena did, intermittently, surfacing as a fatal V8 OOM). The
// cursor is per-process (pMmapTop), reset on exec, copied on fork. Growing down
// (away from the heap) mirrors the classic Linux mmap layout.
private let userMmapTop: UInt = 0x4_0000_0000
private let userMmapFloor: UInt = 0x1_0000_0000 // heap/mmap boundary; arena grows down from the top
// Initial EL0 process-slot storage. PT3 makes this a boot-time starting size, not
// a hard process limit: process/VFS/futex slot tables grow in chunks when the
// allocator exhausts the currently visible range. The value remains 64 because it
// is a good hosting-profile first allocation and preserves embedded/appliance
// footprint until real concurrency asks for more.
//
// PT3b: per-slot metadata is a page-granular segmented SoA table allocated from
// the PMM (freeable), not the kernel heap. Each segment packs ALL per-slot fields
// for processSegmentSlots consecutive slots into one contiguous multi-page block
// so we do not burn one page per field per segment. Growth appends a segment
// (no copy of live tables). Trailing empty segments return to the PMM so kernel
// memory tracks live slots rather than the historical high-water mark.
let kInitialProcessSlots = 64
private let processSlotGrowChunk = 64
// Segment size equals the growth chunk / initial capacity (power of two) so the
// common path is one segment and each growth is exactly one PMM allocation.
private let processSegmentSlots = 64
private let processSegmentShift = 6
private let processSegmentMask = 63
private var processSlotBackingCapacity = 0
private var processSegmentCount = 0
private var processSegmentDirCapacity = 0
private var processSegmentBases: UnsafeMutablePointer<UInt>! = nil
private var processSegmentPageCounts: UnsafeMutablePointer<Int>! = nil
// Layout offsets inside a packed segment (computed once from MemoryLayout).
private var processOffCtx = 0
private var processOffState = 0
private var processOffParent = 0
private var processOffTtbr0 = 0
private var processOffKstack = 0
private var processOffExit = 0
private var processOffKilled = 0
private var processOffThreadFatalSignal = 0
private var processOffWait = 0
private var processOffBrk = 0
private var processOffMmapTop = 0
private var processOffThreadLeader = 0
private var processOffAddressSpaceLock = 0
private var processOffFileVmas = 0
private var processOffAnonVmaTables = 0
private var processOffNameLen = 0
private var processOffName = 0
private var processOffSecurity = 0
private var processOffIsThread = 0
private var processOffSignalFrameActive = 0
private var processOffSignalFrameSP = 0
private var processOffPendingSignals = 0
private var processOffSignalBlocked = 0
private var processOffSignalFrameMask = 0
private var processOffSignalSuspendMask = 0
private var processOffSignalHandlers = 0
private var processOffSignalRestorers = 0
private var processOffCpuTicks = 0
private var processOffStartTick = 0
private var processOffResPages = 0
private var processOffWakeTick = 0
private var processOffHomeCpu = 0
private var processOffRunNext = 0
private var processOffRunQueued = 0
private var processOffLastDispatchCpu = 0
private var processOffDispatchCount = 0
private var processOffDispatchCpuMask = 0
private var processOffAddressSpaceCpuMask = 0
private var processOffThreadCpuMask = 0
private var processOffSchedulerQuiesced = 0
private var processOffReparentedOrphan = 0
private var processOffS5fRunAnySlots = 0
private var processOffS5gDefaultPlacementSlots = 0
private var processSegmentBytes = 0
private var processSegmentPages = 0
private var processSlotLayoutReady = false
// Growth/shrink + full-table scanners that must not observe a half-freed
// trailing segment. Shape matches S4 spinlocks (irq_save + CAS word).
//
// Protocol: any walk of processSlotRange() that dereferences per-slot storage
// MUST hold this lock for the whole walk. Shrink lowers capacity then returns
// segment pages to the PMM under the same lock; without it a concurrent scan
// that already sampled the old capacity is a use-after-free (not a benign stale
// read — retired tables stay allocated, PMM-backed segments do not).
//
// Lock order: never acquire vfsLock / futex locks while holding this lock.
// Nested the other way is OK for short bounded scans already under vfsLock
// (e.g. cell handle-cap checks). Never hold this lock across yield/schedule.
// Hot-path single-slot access (scheduler, current process) names live slots in
// non-empty segments and does not take the lock.
private var processSlotStorageSpinLock = SpinLock("process-slots")
// Admission reserve: refuse growth that would push free physical frames below
// this floor kept for console/init/drivers/network. 2048 frames = 8 MiB.
// Chosen from a healthy idle + console session on QEMU virt -m 256M (idle free
// is on the order of 10^5 frames; a few thousand cover a console session and
// driver/network buffers with headroom without starving legitimate growth).
private let processSlotMemoryReserveFrames = 2048

// PT2a/PT3a: route all process-slot validation and full-table scans through this
// boundary. The backing storage is now growable, so callers must never retain the
// capacity value as a compile-time truth.
@inline(__always)
private func processSlotCapacity() -> Int { processSlotBackingCapacity }

@inline(__always)
private func processSlotRange() -> Range<Int> { 0..<processSlotCapacity() }

@inline(__always)
private func processSlotValid(_ slot: Int) -> Bool {
    slot >= 0 && slot < processSlotCapacity()
}

func processSlotCapacityForSubsystems() -> Int {
    processSlotCapacity()
}

private let procNameMax = 16
private let psInfoRecordSize = 32
private let procStatRecordSize = 56 // richer per-process record for /bin/top
private let cellStatRecordSize = 32 // C6a per-cell accounting aggregate
private let sysInfoLegacySize = 64  // original system-wide stats blob for /bin/top
private let sysInfoCpuMax = 8
private let sysInfoSize = sysInfoLegacySize + 8 + (sysInfoCpuMax * 16)
private let kernelLoadOffset: UInt = 0x80000 // kernel links/loads at ramBase + this

let trapFrameSPIndex = 31
private let trapFrameELRIndex = 32
private let trapFrameSPSRIndex = 33
private let trapFrameTPIDRIndex = 34 // exceptions.S offset 272: user TLS (tpidr_el0)
private let trapFrameBytes = 816
private let trapFrameWords = trapFrameBytes / 8
private let signalFrameMagic: UInt = 0x5349_4746_5241_4D45 // "SIGFRAME"
private let signalFrameHeaderWords = 2
private let signalFrameWords = signalFrameHeaderWords + trapFrameWords
private let signalFrameBytes = signalFrameWords * 8

// Process states.
private let pUnused: Int32 = 0
private let pReady: Int32 = 1
private let pRunning: Int32 = 2
private let pBlocked: Int32 = 3
private let pZombie: Int32 = 4

private let waitNone = -2 // not waiting
private let waitAny = -1  // any child
private let noProcessSlot: Int32 = -1
private let unassignedCpu: UInt32 = 0xFFFF_FFFF
private let processSchedulerCpuSlots = 8
private let s5cPlacementStressRounds: UInt64 = 3
private let s5cPlacementStressCpu0TailCount: UInt64 = 2

// Stable context storage for cpu_switch_context. Per-process contexts live in
// the segmented slot table (processContextPointer); only the per-CPU scheduler
// contexts remain a separate kernel-heap allocation (fixed at boot, never grown).
private var schedCtx: UnsafeMutablePointer<CPUContext>! = nil  // [smpMaxCpuCount()]
private var schedCtxCpuCount: UInt32 = 0

// Field facades over segmented SoA storage. Offsets are bound in
// processBindFieldFacades() once the per-segment layout is known. Subscript
// syntax preserves the old parallel-array call sites.
private struct ProcessSlotField<T> {
    var fieldOffset: Int = 0
    @inline(__always)
    subscript(slot: Int) -> T {
        get { processSlotElemPtr(fieldOffset, slot).pointee }
        nonmutating set { processSlotElemPtr(fieldOffset, slot).pointee = newValue }
    }
}

private struct ProcessSlotStripeField<T> {
    var fieldOffset: Int = 0
    var perSlot: Int = 1
    @inline(__always)
    subscript(index: Int) -> T {
        get { processSlotStripePtr(fieldOffset, perSlot, index).pointee }
        nonmutating set { processSlotStripePtr(fieldOffset, perSlot, index).pointee = newValue }
    }
}

// Per-process metadata facades (segmented SoA; not address-sensitive).
private var pState = ProcessSlotField<Int32>()
private var pParent = ProcessSlotField<Int>()   // parent slot, -1 = kernel
private var pTtbr0 = ProcessSlotField<UInt>()
private var pKstack = ProcessSlotField<UInt>() // kernel stack base (kernelStackPages frames), freed on reap
private var pExit = ProcessSlotField<Int>()
private var pKilled = ProcessSlotField<Bool>()
// The signal a thread of this process died of, or 0. The leader takes it over.
private var pThreadFatalSignal = ProcessSlotField<Int>()
private var pWait = ProcessSlotField<Int>() // slot waited on / waitAny
private var pBrk = ProcessSlotField<UInt>()
// Track B — descending mmap cursor. Next anonymous mmap is placed just below
// pMmapTop[slot]; it starts at userMmapTop and shrinks toward userMmapFloor.
private var pMmapTop = ProcessSlotField<UInt>()

// rt-a: the mmap arena (pMmapTop), anon/file VMAs, and heap (pBrk) are properties
// of the ADDRESS SPACE, which threads share. pThreadLeader[slot] names the slot
// that owns that shared state (a process / fork child is its own leader; a thread
// points at its creator's leader). Memory syscalls resolve through it so threads
// carve from ONE cursor — a private per-thread copy handed out OVERLAPPING regions
// in the shared address space, corrupting memory (intermittent V8-init SIGSEGV).
// -1 = uninitialised → identity.
private var pThreadLeader = ProcessSlotField<Int>()

func processMemLeader(_ slot: Int) -> Int {
    guard processSlotValid(slot) else { return slot }
    let l = pThreadLeader[slot]
    return processSlotValid(l) ? l : slot
}

// The address-space lock, one per process, in the slot of its leader. It guards the
// page tables, pBrk, pMmapTop, the VMAs and pResPages against the other threads of
// the process, which may be in a memory syscall or a page fault on another CPU.
//
// Order: vfs, address-space, then package store, block device, process slots, heap,
// PMM. The vfs lock comes first because vfs code checks user buffers while it holds
// it. So look up whatever needs the vfs lock before taking this one. Nothing under it
// may yield, or wait for another CPU to take an interrupt.
private func processAddressSpaceLockPointer(_ leader: Int) -> UnsafeMutablePointer<SpinLock> {
    processSlotElemPtr(processOffAddressSpaceLock, leader)
}

private func processAddressSpaceLock(_ leader: Int) -> UInt64 {
    spinLockAcquire(processAddressSpaceLockPointer(leader))
}

private func processAddressSpaceUnlock(_ leader: Int, _ daif: UInt64) {
    spinLockRelease(processAddressSpaceLockPointer(leader), daif)
}

/// Run `body` with the address space of the current process locked.
func processWithCurrentAddressSpaceLocked<T>(_ body: () -> T) -> T {
    let leader = processMemLeader(currentProcessSlot())
    let daif = processAddressSpaceLock(leader)
    defer { processAddressSpaceUnlock(leader, daif) }
    return body()
}

// I2b: per-process file-backed mmap regions (lazy / demand-paged). A region
// reserves VA but maps no frames until first touch; the page-fault handler
// (processHandleFileFault) reads the backing disk extent into the faulting page.
private struct FileVma {
    var active = false
    var base: UInt = 0       // region start VA (page-aligned)
    var pages: UInt = 0      // region length in pages
    var diskImage: Int = 0    // VFS image id that owns the file data
    var diskOffset: UInt = 0 // byte offset of the file's data on the virtio-blk device
    var fileLen: UInt = 0    // content bytes (tail of the last page is zero-filled)
    var prot: Int32 = 0
}
private let maxFileVmas = 8
private var pFileVmas = ProcessSlotStripeField<FileVma>(fieldOffset: 0, perSlot: 8)
// Cumulative count of file-backed demand faults serviced (observability). The first
// one logs the "demand paging active" marker.
var fileDemandFaults: UInt64 = 0

// NPM8: anonymous reservations for V8-style reserve/commit/decommit flows.
// A PROT_NONE mmap records VA only; mprotect later commits pages by allocating
// zero-filled frames, and mprotect(PROT_NONE) decommits live pages while leaving
// the reservation active.
private struct AnonVma {
    var active = false
    var base: UInt = 0
    var pages: UInt = 0
}
// V8/cppgc keep many anonymous mmap regions live at once (the heap cage, each
// cppgc/Oilpan page, the code range, per-thread stacks, ...) — far more than the
// old cap of 16, which made anonVmaAdd fail -> mmap ENOMEM -> intermittent V8
// "out of memory" at init (the cppgc/Oilpan allocation failure). 512 covers Node.
private let maxAnonVmas = 512
// PT2b: this is the first heavyweight per-process table moved out of fixed
// process-slot storage. A slot gets its AnonVma table only after it first creates
// or inherits anonymous/device mmap state; processes that never mmap pay one
// pointer, not 512 VMA records.
private var pAnonVmaTables = ProcessSlotField<UInt>()

private func fileVmasClear(_ slot: Int) {
    for i in 0..<maxFileVmas { pFileVmas[slot * maxFileVmas + i] = FileVma() }
}
private func fileVmasCopy(_ dst: Int, _ src: Int) {
    for i in 0..<maxFileVmas { pFileVmas[dst * maxFileVmas + i] = pFileVmas[src * maxFileVmas + i] }
}
private func fileVmaAdd(_ slot: Int, _ base: UInt, _ pages: UInt, _ diskImage: Int,
                        _ diskOffset: UInt, _ fileLen: UInt, _ prot: Int32) -> Bool {
    for i in 0..<maxFileVmas {
        let idx = slot * maxFileVmas + i
        if !pFileVmas[idx].active {
            pFileVmas[idx] = FileVma(active: true, base: base, pages: pages,
                                     diskImage: diskImage, diskOffset: diskOffset,
                                     fileLen: fileLen, prot: prot)
            return true
        }
    }
    return false // table full
}

private func anonVmasClear(_ slot: Int) {
    guard let table = anonVmaTable(slot) else { return }
    for i in 0..<maxAnonVmas { table[i] = AnonVma() }
}

private func anonVmaTable(_ slot: Int) -> UnsafeMutablePointer<AnonVma>? {
    if !processSlotValid(slot) { return nil }
    let addr = pAnonVmaTables[slot]
    if addr == 0 { return nil }
    return UnsafeMutablePointer<AnonVma>(bitPattern: addr)
}

private func anonVmaEnsureTable(_ slot: Int) -> UnsafeMutablePointer<AnonVma>? {
    if let table = anonVmaTable(slot) { return table }
    if !processSlotValid(slot) { return nil }
    let bytes = MemoryLayout<AnonVma>.stride * maxAnonVmas
    guard let raw = swiftos_kernel_alloc(UInt(bytes), 16) else { return nil }
    let table = raw.bindMemory(to: AnonVma.self, capacity: maxAnonVmas)
    for i in 0..<maxAnonVmas { table[i] = AnonVma() }
    pAnonVmaTables[slot] = UInt(bitPattern: raw)
    return table
}

private func anonVmasCopy(_ dst: Int, _ src: Int) -> Bool {
    if !processSlotValid(dst) || !processSlotValid(src) { return false }
    guard let srcTable = anonVmaTable(src) else {
        anonVmasClear(dst)
        return true
    }
    guard let dstTable = anonVmaEnsureTable(dst) else { return false }
    for i in 0..<maxAnonVmas { dstTable[i] = srcTable[i] }
    return true
}
private func anonVmaAdd(_ slot: Int, _ base: UInt, _ pages: UInt) -> Bool {
    guard let table = anonVmaEnsureTable(slot) else { return false }
    for i in 0..<maxAnonVmas {
        if !table[i].active {
            table[i] = AnonVma(active: true, base: base, pages: pages)
            return true
        }
    }
    return false
}
private func anonVmaContains(_ slot: Int, _ addr: UInt, _ pages: UInt) -> Bool {
    guard let table = anonVmaTable(slot) else { return false }
    let len = pages * PageAllocator.pageSize
    for i in 0..<maxAnonVmas {
        let v = table[i]
        if !v.active { continue }
        let vEnd = v.base + v.pages * PageAllocator.pageSize
        if addr >= v.base && addr <= vEnd && len <= vEnd - addr { return true }
    }
    return false
}
private func anonVmaOverlaps(_ slot: Int, _ addr: UInt, _ pages: UInt) -> Bool {
    guard let table = anonVmaTable(slot) else { return false }
    let end = addr + pages * PageAllocator.pageSize
    for i in 0..<maxAnonVmas {
        let v = table[i]
        if !v.active { continue }
        let vEnd = v.base + v.pages * PageAllocator.pageSize
        if addr < vEnd && end > v.base { return true }
    }
    return false
}
private func anonVmasDeactivateOverlap(_ slot: Int, _ addr: UInt, _ pages: UInt) {
    guard let table = anonVmaTable(slot) else { return }
    let end = addr + pages * PageAllocator.pageSize
    for i in 0..<maxAnonVmas {
        if !table[i].active { continue }
        let vBase = table[i].base
        let vEnd = vBase + table[i].pages * PageAllocator.pageSize
        if addr < vEnd && end > vBase { table[i].active = false }
    }
}
// Partial munmap with VMA split. Unlike anonVmasDeactivateOverlap (which drops
// the whole VMA on any overlap), this trims the unmapped sub-range out of each
// overlapping anon VMA and re-adds the surviving head/tail segments. Required by
// V8's aligned allocator: OS::Allocate over-allocates, then munmaps the
// unaligned prefix/suffix — the aligned middle must remain a tracked VMA so a
// later mprotect(commit) can demand-fill it. The re-added segments never overlap
// the unmapped range, so they are safe to encounter later in the same scan.
private func anonVmasUnmapRange(_ slot: Int, _ addr: UInt, _ pages: UInt) {
    guard let table = anonVmaTable(slot) else { return }
    let uStart = addr
    let uEnd = addr + pages * PageAllocator.pageSize
    for i in 0..<maxAnonVmas {
        if !table[i].active { continue }
        let vBase = table[i].base
        let vEnd = vBase + table[i].pages * PageAllocator.pageSize
        if uStart >= vEnd || uEnd <= vBase { continue } // no overlap
        table[i].active = false
        if vBase < uStart {
            _ = anonVmaAdd(slot, vBase, (uStart - vBase) / PageAllocator.pageSize)
        }
        if uEnd < vEnd {
            _ = anonVmaAdd(slot, uEnd, (vEnd - uEnd) / PageAllocator.pageSize)
        }
    }
}
private var pNameLen = ProcessSlotField<Int>()
private var pName = ProcessSlotStripeField<UInt8>(fieldOffset: 0, perSlot: 16)
// Principal / session / capability mask, plus the process's Cell tag, kept as
// one typed record per slot (adding a Cell field is now a struct change, not a
// new parallel array).
private var pSecurity = ProcessSlotField<ProcessSecurityContext>()
// rt-a: a thread shares its creator's address space (TTBR0) instead of owning a
// private one, so its exit must not be treated as an address-space teardown and
// it joins via futex rather than waitpid.
private var pIsThread = ProcessSlotField<Bool>()
private var pSignalFrameActive = ProcessSlotField<Bool>()
private var pSignalFrameSP = ProcessSlotField<UInt>()
// HC36: per-process pending-signal bitmask (index = signo). Signals are now
// targeted at a specific process slot (e.g. a PTY's foreground process) rather
// than a single global foreground, and delivered when that slot next returns to
// EL0. Any CPU may set a bit while the owner clears another, so every update is
// atomic (hence the 64-bit word the atomics work on).
private var pPendingSignals = ProcessSlotField<UInt64>()
// Which signals are blocked (same bits). Each thread has its own mask, and only the
// thread itself changes it; other CPUs read it when they raise a signal.
private var pSignalBlocked = ProcessSlotField<UInt64>()
// The mask to go back to when the running handler returns.
private var pSignalFrameMask = ProcessSlotField<UInt64>()
// The mask to go back to when sigsuspend ends, or noSignalMask outside sigsuspend.
private var pSignalSuspendMask = ProcessSlotField<UInt64>()
private let noSignalMask = ~UInt64(0) // no real mask: SIGKILL cannot be blocked
// What each process does with each signal: SIG_DFL, SIG_IGN or a handler address,
// and the userspace trampoline a handler returns through. Threads use the entries
// of their group leader.
private var pSignalHandlers = ProcessSlotStripeField<UInt>(fieldOffset: 0, perSlot: signalCount)
private var pSignalRestorers = ProcessSlotStripeField<UInt>(fieldOffset: 0, perSlot: signalCount)

// Accounting for /bin/top. CPU is charged one tick per timer interrupt to
// whichever process is current (idle ticks when none is). Resident pages track
// each process's mapped user footprint (ELF image + stack + heap); COW fork
// copies the logical count even while physical frames are shared, exec resets to
// the new image, and sbrk adds heap growth. Start tick is systemTicks at
// creation, for "uptime of this process".
private var pCpuTicks = ProcessSlotField<UInt64>()
private var pStartTick = ProcessSlotField<UInt64>()
private var pResPages = ProcessSlotField<Int>()
private var idleTicks: UInt64 = 0
// nanosleep or processWaitForTick deadline (in systemTicks); 0 = not sleeping. A
// sleeping process parks in pBlocked exactly like a futex/waitpid blocker, but only
// sleepers carry a nonzero deadline, so the per-tick wake scan can pick them out without
// disturbing the others.
private var pWakeTick = ProcessSlotField<UInt64>()
private var pHomeCpu = ProcessSlotField<UInt32>()
private var pRunNext = ProcessSlotField<Int32>()
private var pRunQueued = ProcessSlotField<Bool>()
private var pLastDispatchCpu = ProcessSlotField<UInt32>()
private var pDispatchCount = ProcessSlotField<UInt64>()
private var pDispatchCpuMask = ProcessSlotField<UInt64>()
private var pAddressSpaceCpuMask = ProcessSlotField<UInt64>()
// In the slot of a leader: the CPUs its other threads run on. A TLB flush has to reach
// them too. Guarded by the address-space lock.
private var pThreadCpuMask = ProcessSlotField<UInt64>()
private var pSchedulerQuiesced = ProcessSlotField<Bool>()
// QW3: true once a slot has been reparented to the kernel (-1) at RUNTIME because
// its real parent was reaped while it was still live. Distinguishes a runtime
// orphan that nobody will waitpid() (collect it in the scheduler when it exits)
// from a process born top-level with parent -1 (its orchestrator reaps it).
private var pReparentedOrphan = ProcessSlotField<Bool>()

private var processRunQueueHead = [Int32](repeating: noProcessSlot, count: processSchedulerCpuSlots)
private var processRunQueueTail = [Int32](repeating: noProcessSlot, count: processSchedulerCpuSlots)
private var processRunQueueSpinLocks = [SpinLock](repeating: SpinLock("run-queue"),
                                                  count: processSchedulerCpuSlots)
private var processRunQueueEnqueueCount = [UInt64](repeating: 0, count: processSchedulerCpuSlots)
private var processRunQueueDispatchCount = [UInt64](repeating: 0, count: processSchedulerCpuSlots)
private var processDispatchTelemetryCount = [UInt64](repeating: 0, count: processSchedulerCpuSlots)
private var processAddressSpaceActivationCount = [UInt64](repeating: 0, count: processSchedulerCpuSlots)
// True while a CPU's scheduler found nothing to run and sleeps, or is about to. Guarded
// by that CPU's run queue lock. Whoever queues work there clears it and sends the
// reschedule interrupt, so one idle period costs one interrupt and a busy CPU gets none.
private var processCpuIdle = [Bool](repeating: false, count: processSchedulerCpuSlots)
private var processRunQueueCpuCount: UInt32 = 0
private var processSecondarySchedulerRunMask: UInt64 = 0
private var processSecondarySchedulerActiveMask: UInt64 = 0
private var processSecondarySchedulerStopMask: UInt64 = 0

private var lastPairDispatchTelemetryValid = false
private var lastPairDispatchCountA: UInt64 = 0
private var lastPairDispatchCountB: UInt64 = 0
private var lastPairDispatchCpuMaskA: UInt64 = 0
private var lastPairDispatchCpuMaskB: UInt64 = 0
private var lastPairLastDispatchCpuA: UInt32 = unassignedCpu
private var lastPairLastDispatchCpuB: UInt32 = unassignedCpu
private var lastS5bBatchDispatchTelemetryValid = false
private var lastS5bBatchDispatchCountA: UInt64 = 0
private var lastS5bBatchDispatchCountB: UInt64 = 0
private var lastS5bBatchDispatchCountC: UInt64 = 0
private var lastS5bBatchDispatchCpuMaskA: UInt64 = 0
private var lastS5bBatchDispatchCpuMaskB: UInt64 = 0
private var lastS5bBatchDispatchCpuMaskC: UInt64 = 0
private var lastS5bBatchLastDispatchCpuA: UInt32 = unassignedCpu
private var lastS5bBatchLastDispatchCpuB: UInt32 = unassignedCpu
private var lastS5bBatchLastDispatchCpuC: UInt32 = unassignedCpu
private var lastS5cStressTelemetryValid = false
private var lastS5cStressRounds: UInt64 = 0
private var lastS5cStressProcessCount: UInt64 = 0
private var lastS5cStressPrimaryDispatchCount: UInt64 = 0
private var lastS5cStressSecondaryDispatchCount: UInt64 = 0
private var lastS5cStressPrimaryCpuMask: UInt64 = 0
private var lastS5cStressSecondaryCpuMask: UInt64 = 0
private var lastS5cStressSecondaryCpu: UInt32 = unassignedCpu
private var lastS5cStressRunQueueLockAcquireCount: UInt64 = 0
private var lastS5cStressRunQueueLockContentionCount: UInt64 = 0
private var lastS5dFanoutTelemetryValid = false
private var lastS5dFanoutProcessCount: UInt64 = 0
private var lastS5dFanoutSchedulerCpuMask: UInt64 = 0
private var lastS5dFanoutDispatchCpuMask: UInt64 = 0
private var lastS5dFanoutSecondaryCpuMask: UInt64 = 0
private var lastS5dFanoutDispatchCount: UInt64 = 0
private var lastS5dFanoutExactCpuMatchCount: UInt64 = 0
private var s5dFanoutSlots = [Int](repeating: -1, count: processSchedulerCpuSlots)
private var lastS5eThreadFanoutTelemetryValid = false
private var lastS5eThreadCreateCount: UInt64 = 0
private var lastS5eThreadExitCount: UInt64 = 0
private var lastS5eThreadSharedAddressSpaceCount: UInt64 = 0
private var lastS5eThreadHomeCpuMask: UInt64 = 0
private var lastS5eThreadDispatchCpuMask: UInt64 = 0
private var lastS5eThreadSecondaryCpuMask: UInt64 = 0
private var lastS5eThreadDispatchCount: UInt64 = 0
private var lastS5eThreadExactCpuMatchCount: UInt64 = 0
private var lastS5eThreadFutexLockAcquireCount: UInt64 = 0
private var lastS5eThreadFutexLockContentionCount: UInt64 = 0
private var lastS5eThreadTelemetryLockAcquireCount: UInt64 = 0
private var lastS5eThreadTelemetryLockContentionCount: UInt64 = 0
private var s5eThreadPlacementActive = false
private var s5eNextThreadCpu: UInt32 = 1
private var s5eThreadTelemetrySpinLock = SpinLock("thread-telemetry")
private var lastS5fRunAnyTelemetryValid = false
private var lastS5fRunAnyProcessCount: UInt64 = 0
private var lastS5fRunAnySchedulerCpuMask: UInt64 = 0
private var lastS5fRunAnyDispatchCpuMask: UInt64 = 0
private var lastS5fRunAnySecondaryCpuMask: UInt64 = 0
private var lastS5fRunAnyDispatchCount: UInt64 = 0
private var lastS5fRunAnyExactCpuMatchCount: UInt64 = 0
private var lastS5fRunAnyPolicySelectionCount: UInt64 = 0
// Copies that exited with status 0 in the last run-any batch. Lets a caller
// (e.g. the SMPRACE stress demo) confirm every concurrently-placed copy passed
// its own self-check without parsing interleaved concurrent console output.
private var lastS5fRunAnyExitOkCount: UInt64 = 0
private var s5fRunAnyPlacementActive = false
private var s5fNextPlacementCpu: UInt32 = 0
private var s5fRunAnySlots = ProcessSlotField<Int>()

// S5g: permanent default multi-CPU EL0 placement. After the restricted S2h–S5f
// gates prove secondary scheduling is correct, the boot path enables this once
// so ordinary userland (init, threads, LLM workers) is placed run-any across
// online CPUs without reopening a per-demo gate. Single-CPU boots are a no-op
// (only CPU0 is ever selected).
private var processDefaultMultiCpuEl0 = false
private var lastS5gDefaultPlacementTelemetryValid = false
private var lastS5gDefaultPlacementProcessCount: UInt64 = 0
private var lastS5gDefaultPlacementSchedulerCpuMask: UInt64 = 0
private var lastS5gDefaultPlacementDispatchCpuMask: UInt64 = 0
private var lastS5gDefaultPlacementSecondaryCpuMask: UInt64 = 0
private var lastS5gDefaultPlacementDispatchCount: UInt64 = 0
private var lastS5gDefaultPlacementExactCpuMatchCount: UInt64 = 0
private var lastS5gDefaultPlacementPolicySelectionCount: UInt64 = 0
private var s5gDefaultPlacementSlots = ProcessSlotField<Int>()

private var currentProcByCpu = [Int](repeating: -1, count: processSchedulerCpuSlots)
private var lastReapedKilled = false

private func processDefaultSecurityContext() -> ProcessSecurityContext {
    ProcessSecurityContext(principal: 0, session: 0, caps: 0, cell: globalCell,
                           realPrincipal: 0, realSession: 0, realCaps: 0)
}

@inline(__always)
private func processSlotStorageLock() -> UInt64 {
    withUnsafeMutablePointer(to: &processSlotStorageSpinLock) { spinLockAcquire($0) }
}

@inline(__always)
private func processSlotStorageUnlock(_ daif: UInt64) {
    withUnsafeMutablePointer(to: &processSlotStorageSpinLock) { spinLockRelease($0, daif) }
}

/// Called first by every `...Locked` function below: they rely on the caller
/// holding this lock, and a missed lock is a race nothing else would catch.
@inline(__always)
private func processSlotStorageAssertLocked() {
    withUnsafeMutablePointer(to: &processSlotStorageSpinLock) { spinLockAssertHeld($0) }
}

@inline(__always)
private func processAlignUp(_ value: Int, _ alignment: Int) -> Int {
    (value + alignment - 1) & ~(alignment - 1)
}

/// Typed pointer to element `slot` of a per-slot SoA field.
@inline(__always)
private func processSlotElemPtr<T>(_ fieldOffset: Int, _ slot: Int) -> UnsafeMutablePointer<T> {
    let seg = slot >> processSegmentShift
    let off = slot & processSegmentMask
    let base = processSegmentBases[seg]
    return UnsafeMutablePointer<T>(bitPattern: base + UInt(fieldOffset))!.advanced(by: off)
}

/// Typed pointer into a multi-element-per-slot stripe (FileVma rows, name bytes).
@inline(__always)
private func processSlotStripePtr<T>(_ fieldOffset: Int, _ perSlot: Int,
                                     _ index: Int) -> UnsafeMutablePointer<T> {
    let slot = index / perSlot
    let elem = index % perSlot
    let seg = slot >> processSegmentShift
    let off = slot & processSegmentMask
    let base = processSegmentBases[seg]
    let arr = UnsafeMutablePointer<T>(bitPattern: base + UInt(fieldOffset))!
    return arr.advanced(by: off * perSlot + elem)
}

@inline(__always)
private func processContextPointer(_ slot: Int) -> UnsafeMutablePointer<CPUContext> {
    processSlotElemPtr(processOffCtx, slot)
}

private func processEnsureSlotLayout() {
    if processSlotLayoutReady { return }
    let n = processSegmentSlots
    var off = 0
    func place<T>(_ type: T.Type, count: Int) -> Int {
        let align = MemoryLayout<T>.alignment
        let stride = MemoryLayout<T>.stride
        off = processAlignUp(off, align)
        let start = off
        off += stride * count
        return start
    }
    processOffCtx = place(CPUContext.self, count: n)
    processOffState = place(Int32.self, count: n)
    processOffParent = place(Int.self, count: n)
    processOffTtbr0 = place(UInt.self, count: n)
    processOffKstack = place(UInt.self, count: n)
    processOffExit = place(Int.self, count: n)
    processOffKilled = place(Bool.self, count: n)
    processOffThreadFatalSignal = place(Int.self, count: n)
    processOffWait = place(Int.self, count: n)
    processOffBrk = place(UInt.self, count: n)
    processOffMmapTop = place(UInt.self, count: n)
    processOffThreadLeader = place(Int.self, count: n)
    processOffAddressSpaceLock = place(SpinLock.self, count: n)
    processOffFileVmas = place(FileVma.self, count: n * maxFileVmas)
    processOffAnonVmaTables = place(UInt.self, count: n)
    processOffNameLen = place(Int.self, count: n)
    processOffName = place(UInt8.self, count: n * procNameMax)
    processOffSecurity = place(ProcessSecurityContext.self, count: n)
    processOffIsThread = place(Bool.self, count: n)
    processOffSignalFrameActive = place(Bool.self, count: n)
    processOffSignalFrameSP = place(UInt.self, count: n)
    processOffPendingSignals = place(UInt64.self, count: n)
    processOffSignalBlocked = place(UInt64.self, count: n)
    processOffSignalFrameMask = place(UInt64.self, count: n)
    processOffSignalSuspendMask = place(UInt64.self, count: n)
    processOffSignalHandlers = place(UInt.self, count: n * signalCount)
    processOffSignalRestorers = place(UInt.self, count: n * signalCount)
    processOffCpuTicks = place(UInt64.self, count: n)
    processOffStartTick = place(UInt64.self, count: n)
    processOffResPages = place(Int.self, count: n)
    processOffWakeTick = place(UInt64.self, count: n)
    processOffHomeCpu = place(UInt32.self, count: n)
    processOffRunNext = place(Int32.self, count: n)
    processOffRunQueued = place(Bool.self, count: n)
    processOffLastDispatchCpu = place(UInt32.self, count: n)
    processOffDispatchCount = place(UInt64.self, count: n)
    processOffDispatchCpuMask = place(UInt64.self, count: n)
    processOffAddressSpaceCpuMask = place(UInt64.self, count: n)
    processOffThreadCpuMask = place(UInt64.self, count: n)
    processOffSchedulerQuiesced = place(Bool.self, count: n)
    processOffReparentedOrphan = place(Bool.self, count: n)
    processOffS5fRunAnySlots = place(Int.self, count: n)
    processOffS5gDefaultPlacementSlots = place(Int.self, count: n)
    processSegmentBytes = processAlignUp(off, Int(PageAllocator.pageSize))
    processSegmentPages = processSegmentBytes / Int(PageAllocator.pageSize)
    processSlotLayoutReady = true
}

private func processBindFieldFacades() {
    pState.fieldOffset = processOffState
    pParent.fieldOffset = processOffParent
    pTtbr0.fieldOffset = processOffTtbr0
    pKstack.fieldOffset = processOffKstack
    pExit.fieldOffset = processOffExit
    pKilled.fieldOffset = processOffKilled
    pThreadFatalSignal.fieldOffset = processOffThreadFatalSignal
    pWait.fieldOffset = processOffWait
    pBrk.fieldOffset = processOffBrk
    pMmapTop.fieldOffset = processOffMmapTop
    pThreadLeader.fieldOffset = processOffThreadLeader
    pFileVmas.fieldOffset = processOffFileVmas
    pFileVmas.perSlot = maxFileVmas
    pAnonVmaTables.fieldOffset = processOffAnonVmaTables
    pNameLen.fieldOffset = processOffNameLen
    pName.fieldOffset = processOffName
    pName.perSlot = procNameMax
    pSecurity.fieldOffset = processOffSecurity
    pIsThread.fieldOffset = processOffIsThread
    pSignalFrameActive.fieldOffset = processOffSignalFrameActive
    pSignalFrameSP.fieldOffset = processOffSignalFrameSP
    pPendingSignals.fieldOffset = processOffPendingSignals
    pSignalBlocked.fieldOffset = processOffSignalBlocked
    pSignalFrameMask.fieldOffset = processOffSignalFrameMask
    pSignalSuspendMask.fieldOffset = processOffSignalSuspendMask
    pSignalHandlers.fieldOffset = processOffSignalHandlers
    pSignalHandlers.perSlot = signalCount
    pSignalRestorers.fieldOffset = processOffSignalRestorers
    pSignalRestorers.perSlot = signalCount
    pCpuTicks.fieldOffset = processOffCpuTicks
    pStartTick.fieldOffset = processOffStartTick
    pResPages.fieldOffset = processOffResPages
    pWakeTick.fieldOffset = processOffWakeTick
    pHomeCpu.fieldOffset = processOffHomeCpu
    pRunNext.fieldOffset = processOffRunNext
    pRunQueued.fieldOffset = processOffRunQueued
    pLastDispatchCpu.fieldOffset = processOffLastDispatchCpu
    pDispatchCount.fieldOffset = processOffDispatchCount
    pDispatchCpuMask.fieldOffset = processOffDispatchCpuMask
    pAddressSpaceCpuMask.fieldOffset = processOffAddressSpaceCpuMask
    pThreadCpuMask.fieldOffset = processOffThreadCpuMask
    pSchedulerQuiesced.fieldOffset = processOffSchedulerQuiesced
    pReparentedOrphan.fieldOffset = processOffReparentedOrphan
    s5fRunAnySlots.fieldOffset = processOffS5fRunAnySlots
    s5gDefaultPlacementSlots.fieldOffset = processOffS5gDefaultPlacementSlots
}

private func processZeroSegment(_ base: UInt, pages: Int) {
    let words = UnsafeMutablePointer<UInt64>(bitPattern: base)!
    let count = pages * Int(PageAllocator.pageSize / 8)
    var i = 0
    while i < count {
        words[i] = 0
        i += 1
    }
}

private func processInitSegmentSlots(slotBase: Int, count: Int) {
    var i = 0
    while i < count {
        let slot = slotBase + i
        processContextPointer(slot).pointee = CPUContext()
        pState[slot] = pUnused
        pParent[slot] = -1
        pTtbr0[slot] = 0
        pKstack[slot] = 0
        pExit[slot] = 0
        pKilled[slot] = false
        pThreadFatalSignal[slot] = 0
        pWait[slot] = waitNone
        pBrk[slot] = 0
        pMmapTop[slot] = 0
        pThreadLeader[slot] = -1
        processAddressSpaceLockPointer(slot).initialize(to: SpinLock("address-space"))
        pAnonVmaTables[slot] = 0
        pNameLen[slot] = 0
        pSecurity[slot] = processDefaultSecurityContext()
        pIsThread[slot] = false
        pSignalFrameActive[slot] = false
        pSignalFrameSP[slot] = 0
        pPendingSignals[slot] = 0
        pSignalBlocked[slot] = 0
        pSignalFrameMask[slot] = 0
        pSignalSuspendMask[slot] = noSignalMask
        processSignalResetDispositions(slot)
        pCpuTicks[slot] = 0
        pStartTick[slot] = 0
        pResPages[slot] = 0
        pWakeTick[slot] = 0
        pHomeCpu[slot] = unassignedCpu
        pRunNext[slot] = noProcessSlot
        pRunQueued[slot] = false
        pLastDispatchCpu[slot] = unassignedCpu
        pDispatchCount[slot] = 0
        pDispatchCpuMask[slot] = 0
        pAddressSpaceCpuMask[slot] = 0
        pThreadCpuMask[slot] = 0
        pSchedulerQuiesced[slot] = true
        pReparentedOrphan[slot] = false
        s5fRunAnySlots[slot] = -1
        s5gDefaultPlacementSlots[slot] = -1
        var f = 0
        while f < maxFileVmas {
            pFileVmas[slot * maxFileVmas + f] = FileVma()
            f += 1
        }
        var c = 0
        while c < procNameMax {
            pName[slot * procNameMax + c] = 0
            c += 1
        }
        i += 1
    }
}

private func processEnsureSegmentDirectory(minSegments: Int) -> Bool {
    if minSegments <= processSegmentDirCapacity { return true }
    let newDirCap = minSegments < 4 ? 4 : minSegments
    // Directory is tiny (one pointer + page count per segment). Bump-heap growth
    // here is rare and linear in segment count, not quadratic in per-slot tables.
    let baseBytes = MemoryLayout<UInt>.stride * newDirCap
    let pageBytes = MemoryLayout<Int>.stride * newDirCap
    guard let rawBases = swiftos_kernel_alloc(UInt(baseBytes), 16),
          let rawPages = swiftos_kernel_alloc(UInt(pageBytes), 16) else {
        return false
    }
    let nextBases = rawBases.bindMemory(to: UInt.self, capacity: newDirCap)
    let nextPages = rawPages.bindMemory(to: Int.self, capacity: newDirCap)
    var i = 0
    while i < processSegmentDirCapacity {
        nextBases[i] = processSegmentBases[i]
        nextPages[i] = processSegmentPageCounts[i]
        i += 1
    }
    while i < newDirCap {
        nextBases[i] = 0
        nextPages[i] = 0
        i += 1
    }
    processSegmentBases = nextBases
    processSegmentPageCounts = nextPages
    processSegmentDirCapacity = newDirCap
    return true
}

private func processAllocSegment() -> (UInt, Int)? {
    processEnsureSlotLayout()
    let pages = processSegmentPages
    let free = pmmFreeCount()
    if free < pages + processSlotMemoryReserveFrames {
        klog(.info, "process", "slot growth refused: free frames below reserve",
             UInt64(free))
        return nil
    }
    let base = pmmAllocPages(pages)
    if base == 0 {
        klog(.info, "process", "slot growth refused: PMM contiguous alloc failed",
             UInt64(pages))
        return nil
    }
    processZeroSegment(base, pages: pages)
    return (base, pages)
}

private func processFreeSegmentPages(base: UInt, pages: Int) {
    if base == 0 || pages <= 0 { return }
    var pa = base
    var i = 0
    while i < pages {
        pmmFreePage(pa)
        pa += PageAllocator.pageSize
        i += 1
    }
}

/// Publish capacity by appending whole PMM-backed segments. Never copies live
/// slot storage. Caller must hold processSlotStorageLock.
private func processInstallSlotStorageLocked(capacity newCapacity: Int) -> Bool {
    processSlotStorageAssertLocked()
    if newCapacity <= processSlotBackingCapacity { return true }
    processEnsureSlotLayout()
    processBindFieldFacades()

    let neededSegments = (newCapacity + processSegmentSlots - 1) / processSegmentSlots
    if !processEnsureSegmentDirectory(minSegments: neededSegments) { return false }

    while processSegmentCount < neededSegments {
        guard let (base, pages) = processAllocSegment() else { return false }
        let segIndex = processSegmentCount
        processSegmentBases[segIndex] = base
        processSegmentPageCounts[segIndex] = pages
        smpStoreBarrier()
        processSegmentCount = segIndex + 1
        processBindFieldFacades()
        processInitSegmentSlots(slotBase: segIndex * processSegmentSlots,
                                count: processSegmentSlots)
        smpStoreBarrier()
    }

    processSlotBackingCapacity = neededSegments * processSegmentSlots
    smpStoreBarrier()
    return true
}

private func processInstallSlotStorage(capacity newCapacity: Int) -> Bool {
    let daif = processSlotStorageLock()
    defer { processSlotStorageUnlock(daif) }
    return processInstallSlotStorageLocked(capacity: newCapacity)
}

/// Free trailing segments whose slots are all unused and scheduler-quiesced.
/// Capacity is lowered first so new processSlotRange() scanners that take the
/// storage lock stop short of the retiring segment; the lock also excludes any
/// scanner still mid-walk. Hot-path single-slot access only names live slots,
/// which never live in a fully-unused trailing segment.
///
/// Caller must hold processSlotStorageLock (irq-masked). Freeing is deferred
/// only until the lock is held — there is no unlocked free path.
private func processTryShrinkSlotStorageLocked() {
    processSlotStorageAssertLocked()
    while processSegmentCount > 1 {
        let top = processSegmentCount - 1
        let slotBase = top * processSegmentSlots
        var busy = false
        var s = 0
        while s < processSegmentSlots {
            let slot = slotBase + s
            if pState[slot] != pUnused || !pSchedulerQuiesced[slot] {
                busy = true
                break
            }
            s += 1
        }
        if busy { break }

        let newCap = top * processSegmentSlots
        if newCap < kInitialProcessSlots { break }

        processSlotBackingCapacity = newCap
        smpStoreBarrier()

        let base = processSegmentBases[top]
        let pages = processSegmentPageCounts[top]
        processSegmentBases[top] = 0
        processSegmentPageCounts[top] = 0
        processSegmentCount = top
        smpStoreBarrier()
        processFreeSegmentPages(base: base, pages: pages)
    }
}

private func processNextSlotCapacity() -> Int {
    let current = processSlotCapacity()
    return current <= 0 ? kInitialProcessSlots : current + processSlotGrowChunk
}

func processInit() {
    let n = MemoryLayout<CPUContext>.stride
    let cpuCount = smpMaxCpuCount()
    guard processInstallSlotStorage(capacity: kInitialProcessSlots),
          futexEnsureWaiterCapacity(kInitialProcessSlots),
          let s = swiftos_kernel_alloc(UInt(n) * UInt(cpuCount), 16) else {
        kpanic("process context allocation failed")
    }
    schedCtx = s.bindMemory(to: CPUContext.self, capacity: Int(cpuCount))
    schedCtxCpuCount = cpuCount
    processRunQueueCpuCount = cpuCount
    processAtomicStore(&processSecondarySchedulerRunMask, 0)
    processAtomicStore(&processSecondarySchedulerActiveMask, 0)
    processAtomicStore(&processSecondarySchedulerStopMask, 0)
    var cpu: UInt32 = 0
    while cpu < cpuCount {
        schedCtx[Int(cpu)] = CPUContext()
        processRunQueueHead[Int(cpu)] = noProcessSlot
        processRunQueueTail[Int(cpu)] = noProcessSlot
        withUnsafeMutablePointer(to: &processRunQueueSpinLocks[Int(cpu)]) { spinLockReset($0) }
        processRunQueueEnqueueCount[Int(cpu)] = 0
        processRunQueueDispatchCount[Int(cpu)] = 0
        processCpuIdle[Int(cpu)] = false
        processDispatchTelemetryCount[Int(cpu)] = 0
        processAddressSpaceActivationCount[Int(cpu)] = 0
        let context = UInt(bitPattern: schedCtx.advanced(by: Int(cpu)))
        if !smpSetProcessSchedulerContextForCpu(cpu, context) ||
           !smpSetProcessRunQueueForCpu(cpu, head: noProcessSlot, tail: noProcessSlot) {
            kpanic("process scheduler per-CPU publication failed")
        }
        cpu += 1
    }
    let initDaif = processSlotStorageLock()
    for i in processSlotRange() {
        pState[i] = pUnused
        pHomeCpu[i] = unassignedCpu
        pRunNext[i] = noProcessSlot
        pRunQueued[i] = false
        pLastDispatchCpu[i] = unassignedCpu
        pDispatchCount[i] = 0
        pDispatchCpuMask[i] = 0
        pAddressSpaceCpuMask[i] = 0
        pThreadCpuMask[i] = 0
        pSchedulerQuiesced[i] = true
        pReparentedOrphan[i] = false
        pSignalFrameActive[i] = false
        pSignalFrameSP[i] = 0
        pPendingSignals[i] = 0
        pSignalBlocked[i] = 0
        pSignalFrameMask[i] = 0
        pSignalSuspendMask[i] = noSignalMask
    }
    processSlotStorageUnlock(initDaif)
    for cpuSlot in 0..<processSchedulerCpuSlots {
        currentProcByCpu[cpuSlot] = -1
    }
    lastPairDispatchTelemetryValid = false
    lastPairDispatchCountA = 0
    lastPairDispatchCountB = 0
    lastPairDispatchCpuMaskA = 0
    lastPairDispatchCpuMaskB = 0
    lastPairLastDispatchCpuA = unassignedCpu
    lastPairLastDispatchCpuB = unassignedCpu
    lastS5bBatchDispatchTelemetryValid = false
    lastS5bBatchDispatchCountA = 0
    lastS5bBatchDispatchCountB = 0
    lastS5bBatchDispatchCountC = 0
    lastS5bBatchDispatchCpuMaskA = 0
    lastS5bBatchDispatchCpuMaskB = 0
    lastS5bBatchDispatchCpuMaskC = 0
    lastS5bBatchLastDispatchCpuA = unassignedCpu
    lastS5bBatchLastDispatchCpuB = unassignedCpu
    lastS5bBatchLastDispatchCpuC = unassignedCpu
    lastS5cStressTelemetryValid = false
    lastS5cStressRounds = 0
    lastS5cStressProcessCount = 0
    lastS5cStressPrimaryDispatchCount = 0
    lastS5cStressSecondaryDispatchCount = 0
    lastS5cStressPrimaryCpuMask = 0
    lastS5cStressSecondaryCpuMask = 0
    lastS5cStressSecondaryCpu = unassignedCpu
    lastS5cStressRunQueueLockAcquireCount = 0
    lastS5cStressRunQueueLockContentionCount = 0
    lastS5dFanoutTelemetryValid = false
    lastS5dFanoutProcessCount = 0
    lastS5dFanoutSchedulerCpuMask = 0
    lastS5dFanoutDispatchCpuMask = 0
    lastS5dFanoutSecondaryCpuMask = 0
    lastS5dFanoutDispatchCount = 0
    lastS5dFanoutExactCpuMatchCount = 0
    for cpuSlot in 0..<processSchedulerCpuSlots {
        s5dFanoutSlots[cpuSlot] = -1
    }
    resetLastS5eThreadFanoutTelemetry()
    withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockReset($0) }
    resetLastS5fRunAnyTelemetry()
    processDefaultMultiCpuEl0 = false
    resetLastS5gDefaultPlacementTelemetry()
}

private func processAtomicLoad(_ value: inout UInt64) -> UInt64 {
    withUnsafeMutablePointer(to: &value) { smpAtomicLoad($0) }
}

private func processAtomicStore(_ value: inout UInt64, _ newValue: UInt64) {
    withUnsafeMutablePointer(to: &value) { smpAtomicStore($0, newValue) }
}

private func processRunQueueLock(_ cpu: UInt32) -> UInt64 {
    if !processValidSchedulerCpu(cpu) {
        kpanic("invalid EL0 run queue lock CPU")
    }
    return withUnsafeMutablePointer(to: &processRunQueueSpinLocks[Int(cpu)]) { spinLockAcquire($0) }
}

private func processRunQueueUnlock(_ cpu: UInt32, _ daif: UInt64) {
    if !processValidSchedulerCpu(cpu) {
        kpanic("invalid EL0 run queue unlock CPU")
    }
    withUnsafeMutablePointer(to: &processRunQueueSpinLocks[Int(cpu)]) { spinLockRelease($0, daif) }
}

private func processRunQueueLockAcquireTotal() -> UInt64 {
    var total: UInt64 = 0
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        total &+= withUnsafeMutablePointer(to: &processRunQueueSpinLocks[Int(cpu)]) { spinLockAcquireCount($0) }
        cpu += 1
    }
    return total
}

private func processRunQueueLockContentionTotal() -> UInt64 {
    var total: UInt64 = 0
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        total &+= withUnsafeMutablePointer(to: &processRunQueueSpinLocks[Int(cpu)]) { spinLockContentionCount($0) }
        cpu += 1
    }
    return total
}

@inline(__always)
private func processS5eThreadTelemetryLock() -> UInt64 {
    withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockAcquire($0) }
}

@inline(__always)
private func processS5eThreadTelemetryUnlock(_ daif: UInt64) {
    withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockRelease($0, daif) }
}

private func processS5eThreadTelemetryLockAcquireCount() -> UInt64 {
    withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockAcquireCount($0) }
}

private func processS5eThreadTelemetryLockContentionCount() -> UInt64 {
    withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockContentionCount($0) }
}

private func processCpuBit(_ cpu: UInt32) -> UInt64 {
    if cpu >= 64 { return 0 }
    return UInt64(1) << Int(cpu)
}

private func processCurrentCpuIndex() -> Int {
    let cpu = currentCpuId()
    if cpu >= UInt32(processSchedulerCpuSlots) {
        kpanic("invalid process CPU index")
    }
    return Int(cpu)
}

private func currentProcessSlot() -> Int {
    currentProcByCpu[processCurrentCpuIndex()]
}

private func clearSignalFrameState(_ slot: Int) {
    if !processSlotValid(slot) { return }
    pSignalFrameActive[slot] = false
    pSignalFrameSP[slot] = 0
}

// --- per-process pending signals (HC36) ---------------------------------------
// Storage lives here (next to the rest of the per-slot process state and the
// process-slot boundary); signal.swift drives policy through these.

/// Mark `sig` pending for process `slot`. No-op for an invalid slot or signo.
func processSignalMarkPending(_ slot: Int, _ sig: Int) {
    guard processSlotValid(slot), signalIsValid(sig) else { return }
    processSignalUpdatePending(slot) { $0 | (UInt64(1) << UInt64(sig)) }
}

/// Clear the pending bit for `sig` on process `slot`.
func processSignalClearPending(_ slot: Int, _ sig: Int) {
    guard processSlotValid(slot), signalIsValid(sig) else { return }
    processSignalUpdatePending(slot) { $0 & ~(UInt64(1) << UInt64(sig)) }
}

/// True if `sig` is pending for process `slot`.
func processSignalIsPending(_ slot: Int, _ sig: Int) -> Bool {
    guard processSlotValid(slot), signalIsValid(sig) else { return false }
    return (processSignalPendingBits(slot) & (UInt64(1) << UInt64(sig))) != 0
}

/// True if any signal is pending for process `slot`, blocked or not.
func processSignalHasPending(_ slot: Int) -> Bool {
    guard processSlotValid(slot) else { return false }
    return processSignalPendingBits(slot) != 0
}

/// Drop all pending signals for `slot` (fork child / fresh or reaped slot).
/// The same for every thread that shares its handlers with `slot`.
func processSignalClearPendingInGroup(of slot: Int, _ sig: Int) {
    let leader = processMemLeader(slot)
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused && processMemLeader(i) == leader {
        processSignalClearPending(i, sig)
    }
    processSlotStorageUnlock(daif)
}

func processSignalClearAllPending(_ slot: Int) {
    guard processSlotValid(slot) else { return }
    processSignalUpdatePending(slot) { _ in 0 }
}

private func processSignalPendingBits(_ slot: Int) -> UInt64 {
    smpAtomicLoad(processSlotElemPtr(processOffPendingSignals, slot))
}

@inline(__always)
private func processSignalUpdatePending(_ slot: Int, _ change: (UInt64) -> UInt64) {
    let word: UnsafeMutablePointer<UInt64> = processSlotElemPtr(processOffPendingSignals, slot)
    var old = smpAtomicLoad(word)
    while !smpAtomicCompareExchange(word, expected: &old, desired: change(old)) {}
}

// --- signal masks --------------------------------------------------------------

func processSignalIsBlocked(_ slot: Int, _ sig: Int) -> Bool {
    guard processSlotValid(slot), signalIsValid(sig) else { return false }
    return processSignalBlockedBits(slot) & (UInt64(1) << UInt64(sig)) != 0
}

/// The pending signals of `slot` that its mask lets through.
func processSignalUnblockedBits(_ slot: Int) -> UInt64 {
    guard processSlotValid(slot) else { return 0 }
    return processSignalPendingBits(slot) & ~processSignalBlockedBits(slot)
}

private func processSignalBlockedBits(_ slot: Int) -> UInt64 {
    smpAtomicLoad(processSlotElemPtr(processOffSignalBlocked, slot))
}

private func processSignalSetBlockedBits(_ slot: Int, _ mask: UInt64) {
    smpAtomicStore(processSlotElemPtr(processOffSignalBlocked, slot), mask & signalBlockableMask)
}

/// A new process or thread starts with the mask of the one that made it. `creator`
/// is -1 for a process started by the kernel.
private func processSignalInheritMask(from creator: Int, to slot: Int) {
    processSignalSetBlockedBits(slot, creator >= 0 ? processSignalBlockedBits(creator) : 0)
    pSignalSuspendMask[slot] = noSignalMask
}

/// sigprocmask: change the mask of the running thread and return the old one. A
/// signal this unblocks is delivered on the way out of the syscall.
func processSignalChangeMask(how: Int, set: UInt64) -> Int {
    let me = currentProcessSlot()
    guard me >= 0 else { return Errno.invalid.code }
    let old = processSignalBlockedBits(me)
    switch how {
    case 0: processSignalSetBlockedBits(me, set)        // SIG_SETMASK
    case 1: processSignalSetBlockedBits(me, old | set)  // SIG_BLOCK
    case 2: processSignalSetBlockedBits(me, old & ~set) // SIG_UNBLOCK
    default: return Errno.invalid.code
    }
    return Int(old)
}

/// sigsuspend: put `mask` in place and sleep until a signal it lets through has
/// something to do. The mask is changed before the first check, so a signal that
/// was already waiting ends the sleep at once. One that arrives between the check
/// and the switch is not lost either: the tick wakes a blocked process for as long
/// as such a signal is pending. The old mask comes back after the signal has been
/// delivered (processSignalEndSuspend), or it would block that very signal again.
func processSignalSuspend(_ mask: UInt64) -> Int {
    let me = currentProcessSlot()
    guard me >= 0 else { return Errno.invalid.code }
    pSignalSuspendMask[me] = processSignalBlockedBits(me)
    processSignalSetBlockedBits(me, mask)
    while !signalPendingForCurrent() {
        pState[me] = pBlocked
        yieldToScheduler()
    }
    return Errno.intr.code
}

/// The way out of sigsuspend when no handler was entered. With a handler, the old
/// mask is in pSignalFrameMask by now and comes back in sigreturn.
func processSignalEndSuspend(_ slot: Int) {
    if pSignalSuspendMask[slot] == noSignalMask { return }
    processSignalSetBlockedBits(slot, pSignalSuspendMask[slot])
    pSignalSuspendMask[slot] = noSignalMask
}

// --- per-process signal dispositions ------------------------------------------

func processSignalHandler(_ slot: Int, _ sig: Int) -> UInt {
    guard processSlotValid(slot), signalIsValid(sig) else { return SIG_DFL }
    return pSignalHandlers[processMemLeader(slot) * signalCount + sig]
}

func processSignalRestorer(_ slot: Int, _ sig: Int) -> UInt {
    guard processSlotValid(slot), signalIsValid(sig) else { return 0 }
    smpLoadBarrier() // the caller has just read the handler; see processSignalSetHandler
    return pSignalRestorers[processMemLeader(slot) * signalCount + sig]
}

func processSignalSetHandler(_ slot: Int, _ sig: Int, _ handler: UInt, _ restorer: UInt) {
    guard processSlotValid(slot), signalIsValid(sig) else { return }
    let i = processMemLeader(slot) * signalCount + sig
    // Another thread may be taking this signal right now. The restorer goes first
    // and is never cleared, so whichever handler that thread reads has one.
    if handler != SIG_DFL && handler != SIG_IGN {
        pSignalRestorers[i] = restorer
        smpStoreBarrier()
    }
    pSignalHandlers[i] = handler
}

private func processSignalResetDispositions(_ slot: Int) {
    for sig in 0..<signalCount {
        pSignalHandlers[slot * signalCount + sig] = SIG_DFL
        pSignalRestorers[slot * signalCount + sig] = 0
    }
}

/// fork: the child starts with the dispositions of its parent.
private func processSignalCopyDispositions(from parent: Int, to child: Int) {
    let src = processMemLeader(parent) * signalCount
    for sig in 0..<signalCount {
        pSignalHandlers[child * signalCount + sig] = pSignalHandlers[src + sig]
        smpLoadBarrier() // as in processSignalRestorer
        pSignalRestorers[child * signalCount + sig] = pSignalRestorers[src + sig]
    }
}

/// exec and spawn: handlers belong to the old image and go back to the default,
/// ignored signals stay ignored. The shell relies on the second half to keep a
/// job started with `&` out of reach of Ctrl-C.
private func processSignalInheritIgnored(from old: Int, to slot: Int) {
    let src = processMemLeader(old) * signalCount
    for sig in 0..<signalCount {
        let ignored = pSignalHandlers[src + sig] == SIG_IGN
        pSignalHandlers[slot * signalCount + sig] = ignored ? SIG_IGN : SIG_DFL
        pSignalRestorers[slot * signalCount + sig] = 0
    }
}

/// True while `slot` runs a signal handler that has not returned yet. `userSP` is
/// its stack pointer. A handler left with longjmp never calls sigreturn, but the
/// stack is then back above the signal frame, so that case counts as finished.
func processSignalHandlerRunning(_ slot: Int, userSP: UInt) -> Bool {
    pSignalFrameActive[slot] && userSP <= pSignalFrameSP[slot]
}

/// Forget the signal frame of a handler that was left with longjmp. Called on every
/// return to user mode, so that the program can later use the stack below the old
/// frame without looking as if the handler were still running.
func processSignalForgetLeftHandler(_ slot: Int, userSP: UInt) {
    if pSignalFrameActive[slot] && userSP > pSignalFrameSP[slot] { clearSignalFrameState(slot) }
}

/// The user stack pointer of the running process, from the trap frame its current
/// syscall was entered with (always the first thing on its kernel stack).
func processCurrentSyscallUserSP() -> UInt {
    let me = currentProcessSlot()
    guard me >= 0, pKstack[me] != 0 else { return 0 }
    let top = pKstack[me] + UInt(kernelStackPages) * PageAllocator.pageSize
    let frame = UnsafePointer<UInt>(bitPattern: top - UInt(trapFrameBytes))!
    return frame[trapFrameSPIndex]
}

/// Raise `sig` in the process `root` and in everything below it in the process
/// tree. Each process then decides by its own disposition: the shell has a
/// handler, a foreground command dies, a background job ignores SIGINT. Threads
/// are skipped, since a signal is addressed to the process.
func processSignalTree(_ root: Int, _ sig: Int) {
    let daif = processSlotStorageLock()
    defer { processSlotStorageUnlock(daif) }
    for slot in processSlotRange() {
        if pState[slot] == pUnused || pState[slot] == pZombie || pIsThread[slot] { continue }
        var ancestor = slot
        var depth = 0
        while ancestor != root && processSlotValid(ancestor) && depth < processSlotCapacity() {
            ancestor = pParent[ancestor]
            depth += 1
        }
        if ancestor == root { signalRaiseSlot(slot, sig) }
    }
}

private func setCurrentProcessSlot(_ slot: Int) {
    currentProcByCpu[processCurrentCpuIndex()] = slot
    smpSetCurrentProcessForCurrentCpu(Int32(slot))
}

private func processSecondaryRunMask() -> UInt64 {
    processAtomicLoad(&processSecondarySchedulerRunMask)
}

private func processSecondaryActiveMask() -> UInt64 {
    processAtomicLoad(&processSecondarySchedulerActiveMask)
}

private func processSecondaryStopMask() -> UInt64 {
    processAtomicLoad(&processSecondarySchedulerStopMask)
}

private func processCpuCanSchedule(_ cpu: UInt32) -> Bool {
    if cpu == 0 { return processValidSchedulerCpu(cpu) }
    if !processValidSchedulerCpu(cpu) { return false }
    return (processSecondaryRunMask() & processCpuBit(cpu)) != 0
}

private func processFirstSecondarySchedulerCpu() -> UInt32 {
    let primary = currentCpuId()
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        if cpu != primary &&
           processValidSchedulerCpu(cpu) &&
           smpCpuOnline(cpu) &&
           smpPerCpuTimerTicks(cpu) != 0 {
            return cpu
        }
        cpu += 1
    }
    return unassignedCpu
}

private func processWaitForSecondaryActive(_ cpu: UInt32, active: Bool) -> Bool {
    let bit = processCpuBit(cpu)
    let start = read_cntpct_el0()
    var timeout = read_cntfrq_el0() * 2
    if timeout == 0 { timeout = 100_000_000 }
    while read_cntpct_el0() &- start < timeout {
        let isActive = (processSecondaryActiveMask() & bit) != 0
        if isActive == active { return true }
        if active {
            _ = gicSendSoftwareGeneratedInterruptToCpu(smpIpiInterruptId, cpu)
        }
        cpu_sev()
    }
    return false
}

private func processStartSecondaryScheduler(cpu: UInt32) {
    if cpu == 0 || !processValidSchedulerCpu(cpu) { return }
    let bit = processCpuBit(cpu)
    processAtomicStore(&processSecondarySchedulerStopMask, processSecondaryStopMask() & ~bit)
    processAtomicStore(&processSecondarySchedulerRunMask, processSecondaryRunMask() | bit)
    smpStoreBarrier()
    cpu_sev()
    if !processWaitForSecondaryActive(cpu, active: true) {
        kpanic("secondary EL0 scheduler did not start")
    }
}

private func processStopSecondaryScheduler(cpu: UInt32) {
    if cpu == 0 || !processValidSchedulerCpu(cpu) { return }
    let bit = processCpuBit(cpu)
    processAtomicStore(&processSecondarySchedulerStopMask, processSecondaryStopMask() | bit)
    smpStoreBarrier()
    cpu_sev()
    if !processWaitForSecondaryActive(cpu, active: false) {
        kpanic("secondary EL0 scheduler did not stop")
    }
    processAtomicStore(&processSecondarySchedulerRunMask, processSecondaryRunMask() & ~bit)
    processAtomicStore(&processSecondarySchedulerStopMask, processSecondaryStopMask() & ~bit)
}

func processSecondarySchedulerActiveForCurrentCpu() -> Bool {
    let cpu = currentCpuId()
    if cpu == 0 || !processValidSchedulerCpu(cpu) { return false }
    return (processSecondaryActiveMask() & processCpuBit(cpu)) != 0
}

func processSecondarySchedulerCanTickForCurrentCpu() -> Bool {
    let cpu = currentCpuId()
    if cpu == 0 || !processValidSchedulerCpu(cpu) { return false }
    let bit = processCpuBit(cpu)
    if (processSecondaryActiveMask() & bit) == 0 { return false }
    if (processSecondaryRunMask() & bit) == 0 { return false }
    if (processSecondaryStopMask() & bit) != 0 { return false }
    return true
}

func processSecondarySchedulerService() {
    let cpu = currentCpuId()
    if cpu == 0 || !processValidSchedulerCpu(cpu) { return }
    let bit = processCpuBit(cpu)
    if (processSecondaryRunMask() & bit) == 0 { return }

    processAtomicStore(&processSecondarySchedulerActiveMask, processSecondaryActiveMask() | bit)
    smpStoreBarrier()
    schedule(until: { (processSecondaryStopMask() & bit) != 0 })
    processAtomicStore(&processSecondarySchedulerActiveMask, processSecondaryActiveMask() & ~bit)
    smpStoreBarrier()
}

private func processSchedulerCpuIndex() -> Int {
    let cpu = currentCpuId()
    if cpu >= schedCtxCpuCount || !processCpuCanSchedule(cpu) {
        kpanic("EL0 process scheduler entered on inactive CPU")
    }
    return Int(cpu)
}

private func schedulerContextForCurrentCpu() -> UnsafeMutableRawPointer {
    UnsafeMutableRawPointer(schedCtx.advanced(by: processSchedulerCpuIndex()))
}

private func schedulerContextAddressForCpu(_ cpu: UInt32) -> UInt {
    if cpu >= schedCtxCpuCount { return 0 }
    return UInt(bitPattern: schedCtx.advanced(by: Int(cpu)))
}

func processSchedulerContextSelfTest() -> Bool {
    if schedCtx == nil { return false }
    if MemoryLayout<CPUContext>.stride != 104 { return false }
    if schedCtxCpuCount != smpMaxCpuCount() { return false }
    if processRunQueueCpuCount != schedCtxCpuCount { return false }
    if processSchedulerCpuSlots != Int(smpMaxCpuCount()) { return false }
    if currentCpuId() >= schedCtxCpuCount { return false }
    if (UInt(bitPattern: schedCtx) & 0xF) != 0 { return false }
    if !smpPerCpuProcessSchedulerContextReady(currentCpuId()) { return false }
    if smpPerCpuEl0SwitchCount(currentCpuId()) != 0 { return false }

    var cpu: UInt32 = 0
    while cpu < schedCtxCpuCount {
        let ctx = schedCtx[Int(cpu)]
        if ctx.x19 != 0 || ctx.x20 != 0 || ctx.x21 != 0 || ctx.x22 != 0 ||
           ctx.x23 != 0 || ctx.x24 != 0 || ctx.x25 != 0 || ctx.x26 != 0 ||
           ctx.x27 != 0 || ctx.x28 != 0 || ctx.fp != 0 || ctx.lr != 0 ||
           ctx.sp != 0 {
            return false
        }
        if smpPerCpuProcessSchedulerContext(cpu) != schedulerContextAddressForCpu(cpu) {
            return false
        }
        if !smpPerCpuProcessRunQueueIdle(cpu) { return false }
        cpu += 1
    }
    return true
}

private func processValidSchedulerCpu(_ cpu: UInt32) -> Bool {
    cpu < processRunQueueCpuCount && cpu < UInt32(processSchedulerCpuSlots)
}

private func processSecondaryEl0GateEnabled() -> Bool {
    processSecondaryRunMask() != 0
}

private func processSecondaryEl0GateAllowsCpu(_ cpu: UInt32) -> Bool {
    processCpuCanSchedule(cpu)
}

private func processMirrorRunQueueForCpu(_ cpu: UInt32) {
    let idx = Int(cpu)
    _ = smpSetProcessRunQueueForCpu(cpu, head: processRunQueueHead[idx],
                                    tail: processRunQueueTail[idx])
}

private func processHomeCpuForNewReadySlot(_ slot: Int) -> UInt32 {
    if !processSlotValid(slot) { return unassignedCpu }
    // S5f boot demos force run-any for top-level processes while their gate is
    // open. After S5g, secondary schedulers stay online permanently, but only
    // *threads* (shared-address-space workers: LLM matmul pool, pthread, etc.)
    // default to run-any. Top-level processes stay on CPU0, where the UART
    // interrupt and the tick that wakes sleepers arrive.
    if s5fRunAnyPlacementActive {
        return processNextS5fRunAnyHomeCpu()
    }
    if processDefaultMultiCpuEl0 && pIsThread[slot] {
        return processNextS5fRunAnyHomeCpu()
    }
    return 0
}

private func clearProcessSchedulerSlot(_ slot: Int) {
    if !processSlotValid(slot) { return }
    pHomeCpu[slot] = unassignedCpu
    pRunNext[slot] = noProcessSlot
    pRunQueued[slot] = false
    pLastDispatchCpu[slot] = unassignedCpu
    pDispatchCount[slot] = 0
    pDispatchCpuMask[slot] = 0
    pAddressSpaceCpuMask[slot] = 0
    pThreadCpuMask[slot] = 0
}

private func removeProcessFromRunQueue(_ slot: Int) {
    if !processSlotValid(slot) || !pRunQueued[slot] { return }
    let cpu = pHomeCpu[slot]
    if !processValidSchedulerCpu(cpu) {
        kpanic("invalid EL0 process run queue removal CPU")
    }

    let idx = Int(cpu)
    let daif = processRunQueueLock(cpu)
    var prev = noProcessSlot
    var cur = processRunQueueHead[idx]
    while cur != noProcessSlot {
        if cur == Int32(slot) {
            let next = pRunNext[slot]
            if prev == noProcessSlot {
                processRunQueueHead[idx] = next
            } else {
                pRunNext[Int(prev)] = next
            }
            if processRunQueueTail[idx] == Int32(slot) {
                processRunQueueTail[idx] = prev
            }
            pRunNext[slot] = noProcessSlot
            pRunQueued[slot] = false
            processMirrorRunQueueForCpu(cpu)
            processRunQueueUnlock(cpu, daif)
            return
        }
        prev = cur
        cur = pRunNext[Int(cur)]
    }
    processRunQueueUnlock(cpu, daif)
    kpanic("queued EL0 process missing from run queue")
}

private func recordProcessDispatch(_ slot: Int, on cpu: UInt32) {
    if !processSlotValid(slot) || !processValidSchedulerCpu(cpu) {
        kpanic("invalid EL0 process dispatch telemetry target")
    }
    if !processCpuCanSchedule(cpu) {
        kpanic("EL0 process dispatched on inactive CPU")
    }
    if pHomeCpu[slot] != cpu {
        kpanic("EL0 process dispatch CPU mismatch")
    }
    pLastDispatchCpu[slot] = cpu
    pDispatchCount[slot] &+= 1
    pDispatchCpuMask[slot] |= UInt64(1) << Int(cpu)
    processDispatchTelemetryCount[Int(cpu)] &+= 1
}

private func recordProcessAddressSpaceActivation(_ slot: Int, on cpu: UInt32) {
    if !processSlotValid(slot) || !processValidSchedulerCpu(cpu) || pTtbr0[slot] == 0 {
        kpanic("invalid address-space CPU mask target")
    }
    if !processCpuCanSchedule(cpu) {
        kpanic("address space activated on inactive CPU")
    }
    if pHomeCpu[slot] != cpu || pLastDispatchCpu[slot] != cpu {
        kpanic("address-space CPU mask dispatch mismatch")
    }
    pAddressSpaceCpuMask[slot] |= UInt64(1) << Int(cpu)
    processAddressSpaceActivationCount[Int(cpu)] &+= 1
}

/// Every CPU whose TLB may hold entries of the address space that `slot` uses: those
/// its process ran on, and those its threads run on.
private func processAddressSpaceActiveCpuMaskForSlot(_ slot: Int) -> UInt64 {
    let currentMask = addressSpaceCurrentCpuTlbMask()
    if !processSlotValid(slot) { return currentMask }

    let leader = processMemLeader(slot)
    var mask = pAddressSpaceCpuMask[leader] | pThreadCpuMask[leader]
    if leader == processMemLeader(currentProcessSlot()) {
        mask |= currentMask
    }
    return mask == 0 ? currentMask : mask
}

func processCurrentAddressSpaceActiveCpuMask() -> UInt64 {
    let current = currentProcessSlot()
    if current < 0 { return addressSpaceCurrentCpuTlbMask() }
    return processAddressSpaceActiveCpuMaskForSlot(current)
}

private func captureLastPairDispatchTelemetry(_ a: Int, _ b: Int) {
    if !processSlotValid(a) || !processSlotValid(b) {
        lastPairDispatchTelemetryValid = false
        return
    }
    lastPairDispatchCountA = pDispatchCount[a]
    lastPairDispatchCountB = pDispatchCount[b]
    lastPairDispatchCpuMaskA = pDispatchCpuMask[a]
    lastPairDispatchCpuMaskB = pDispatchCpuMask[b]
    lastPairLastDispatchCpuA = pLastDispatchCpu[a]
    lastPairLastDispatchCpuB = pLastDispatchCpu[b]
    lastPairDispatchTelemetryValid = true
}

private func captureLastS5bBatchDispatchTelemetry(_ a: Int, _ b: Int, _ c: Int) {
    if !processSlotValid(a) || !processSlotValid(b) || !processSlotValid(c) {
        lastS5bBatchDispatchTelemetryValid = false
        return
    }
    lastS5bBatchDispatchCountA = pDispatchCount[a]
    lastS5bBatchDispatchCountB = pDispatchCount[b]
    lastS5bBatchDispatchCountC = pDispatchCount[c]
    lastS5bBatchDispatchCpuMaskA = pDispatchCpuMask[a]
    lastS5bBatchDispatchCpuMaskB = pDispatchCpuMask[b]
    lastS5bBatchDispatchCpuMaskC = pDispatchCpuMask[c]
    lastS5bBatchLastDispatchCpuA = pLastDispatchCpu[a]
    lastS5bBatchLastDispatchCpuB = pLastDispatchCpu[b]
    lastS5bBatchLastDispatchCpuC = pLastDispatchCpu[c]
    lastS5bBatchDispatchTelemetryValid = true
}

private func captureLastS5cPlacementStressTelemetry(rounds: UInt64, processCount: UInt64,
                                                    primaryDispatchCount: UInt64,
                                                    secondaryDispatchCount: UInt64,
                                                    primaryCpuMask: UInt64,
                                                    secondaryCpuMask: UInt64,
                                                    secondaryCpu: UInt32) {
    lastS5cStressRounds = rounds
    lastS5cStressProcessCount = processCount
    lastS5cStressPrimaryDispatchCount = primaryDispatchCount
    lastS5cStressSecondaryDispatchCount = secondaryDispatchCount
    lastS5cStressPrimaryCpuMask = primaryCpuMask
    lastS5cStressSecondaryCpuMask = secondaryCpuMask
    lastS5cStressSecondaryCpu = secondaryCpu
    lastS5cStressRunQueueLockAcquireCount = processRunQueueLockAcquireTotal()
    lastS5cStressRunQueueLockContentionCount = processRunQueueLockContentionTotal()
    lastS5cStressTelemetryValid = true
}

private func captureLastS5dFanoutTelemetry(processCount: UInt64,
                                           schedulerCpuMask: UInt64,
                                           dispatchCpuMask: UInt64,
                                           secondaryCpuMask: UInt64,
                                           dispatchCount: UInt64,
                                           exactCpuMatchCount: UInt64) {
    lastS5dFanoutProcessCount = processCount
    lastS5dFanoutSchedulerCpuMask = schedulerCpuMask
    lastS5dFanoutDispatchCpuMask = dispatchCpuMask
    lastS5dFanoutSecondaryCpuMask = secondaryCpuMask
    lastS5dFanoutDispatchCount = dispatchCount
    lastS5dFanoutExactCpuMatchCount = exactCpuMatchCount
    lastS5dFanoutTelemetryValid = true
}

private func resetLastS5eThreadFanoutTelemetry() {
    lastS5eThreadFanoutTelemetryValid = false
    lastS5eThreadCreateCount = 0
    lastS5eThreadExitCount = 0
    lastS5eThreadSharedAddressSpaceCount = 0
    lastS5eThreadHomeCpuMask = 0
    lastS5eThreadDispatchCpuMask = 0
    lastS5eThreadSecondaryCpuMask = 0
    lastS5eThreadDispatchCount = 0
    lastS5eThreadExactCpuMatchCount = 0
    lastS5eThreadFutexLockAcquireCount = 0
    lastS5eThreadFutexLockContentionCount = 0
    lastS5eThreadTelemetryLockAcquireCount = 0
    lastS5eThreadTelemetryLockContentionCount = 0
    s5eThreadPlacementActive = false
    s5eNextThreadCpu = 1
}

private func processNextS5eThreadHomeCpu() -> UInt32 {
    let primary = currentCpuId()
    let runMask = processSecondaryRunMask()
    if runMask == 0 { return primary }

    var start = s5eNextThreadCpu
    if start == 0 || start >= processRunQueueCpuCount { start = 1 }
    var offset: UInt32 = 0
    while offset < processRunQueueCpuCount {
        var cpu = start + offset
        if cpu >= processRunQueueCpuCount { cpu = 1 + (cpu - processRunQueueCpuCount) }
        if cpu != primary &&
           processValidSchedulerCpu(cpu) &&
           (runMask & processCpuBit(cpu)) != 0 &&
           smpCpuOnline(cpu) &&
           smpPerCpuTimerTicks(cpu) != 0 {
            s5eNextThreadCpu = cpu + 1
            if s5eNextThreadCpu >= processRunQueueCpuCount { s5eNextThreadCpu = 1 }
            return cpu
        }
        offset += 1
    }
    return primary
}

private func recordS5eThreadCreate(creator: Int, slot: Int, homeCpu: UInt32) {
    if !s5eThreadPlacementActive { return }
    let daif = processS5eThreadTelemetryLock()
    lastS5eThreadCreateCount &+= 1
    if processSlotValid(creator) &&
       processSlotValid(slot) &&
       pTtbr0[slot] == pTtbr0[creator] {
        lastS5eThreadSharedAddressSpaceCount &+= 1
    }
    lastS5eThreadHomeCpuMask |= processCpuBit(homeCpu)
    if homeCpu != 0 && homeCpu != unassignedCpu {
        lastS5eThreadSecondaryCpuMask |= processCpuBit(homeCpu)
    }
    processS5eThreadTelemetryUnlock(daif)
}

private func recordS5eThreadExit(_ slot: Int) {
    if !s5eThreadPlacementActive || !processSlotValid(slot) { return }
    let daif = processS5eThreadTelemetryLock()
    let home = pHomeCpu[slot]
    let homeMask = processCpuBit(home)
    lastS5eThreadExitCount &+= 1
    lastS5eThreadDispatchCpuMask |= pDispatchCpuMask[slot]
    lastS5eThreadDispatchCount &+= pDispatchCount[slot]
    if home != 0 && home != unassignedCpu {
        lastS5eThreadSecondaryCpuMask |= homeMask
    }
    if pDispatchCpuMask[slot] == homeMask && pDispatchCount[slot] != 0 {
        lastS5eThreadExactCpuMatchCount &+= 1
    }
    processS5eThreadTelemetryUnlock(daif)
}

private func captureLastS5eThreadFanoutTelemetry() {
    let daif = processS5eThreadTelemetryLock()
    lastS5eThreadFutexLockAcquireCount = futexS5eLockAcquireCount()
    lastS5eThreadFutexLockContentionCount = futexS5eLockContentionCount()
    lastS5eThreadTelemetryLockAcquireCount = processS5eThreadTelemetryLockAcquireCount()
    lastS5eThreadTelemetryLockContentionCount = processS5eThreadTelemetryLockContentionCount()
    lastS5eThreadFanoutTelemetryValid = true
    processS5eThreadTelemetryUnlock(daif)
}

private func s5eThreadFanoutWorkersExited() -> Bool {
    let daif = processS5eThreadTelemetryLock()
    let created = lastS5eThreadCreateCount
    let exited = lastS5eThreadExitCount
    processS5eThreadTelemetryUnlock(daif)
    return created >= 2 && exited >= created
}

private func resetLastS5fRunAnyTelemetry() {
    lastS5fRunAnyTelemetryValid = false
    lastS5fRunAnyProcessCount = 0
    lastS5fRunAnySchedulerCpuMask = 0
    lastS5fRunAnyDispatchCpuMask = 0
    lastS5fRunAnySecondaryCpuMask = 0
    lastS5fRunAnyDispatchCount = 0
    lastS5fRunAnyExactCpuMatchCount = 0
    lastS5fRunAnyPolicySelectionCount = 0
    lastS5fRunAnyExitOkCount = 0
    s5fRunAnyPlacementActive = false
    s5fNextPlacementCpu = 0
    let daif = processSlotStorageLock()
    for slot in processSlotRange() {
        s5fRunAnySlots[slot] = -1
    }
    processSlotStorageUnlock(daif)
}

private func processNextS5fRunAnyHomeCpu() -> UInt32 {
    let primary = currentCpuId()
    var schedulerMask = processCpuBit(primary) | processSecondaryRunMask()
    if schedulerMask == 0 { schedulerMask = processCpuBit(primary) }

    var start = s5fNextPlacementCpu
    if start >= processRunQueueCpuCount { start = 0 }
    var offset: UInt32 = 0
    while offset < processRunQueueCpuCount {
        var cpu = start + offset
        if cpu >= processRunQueueCpuCount { cpu -= processRunQueueCpuCount }
        let bit = processCpuBit(cpu)
        if (schedulerMask & bit) != 0 &&
           processValidSchedulerCpu(cpu) &&
           cpu < platform.cpuCount &&
           (cpu == primary || (smpCpuOnline(cpu) && smpPerCpuTimerTicks(cpu) != 0)) {
            s5fNextPlacementCpu = cpu + 1
            if s5fNextPlacementCpu >= processRunQueueCpuCount { s5fNextPlacementCpu = 0 }
            lastS5fRunAnyPolicySelectionCount &+= 1
            return cpu
        }
        offset += 1
    }

    lastS5fRunAnyPolicySelectionCount &+= 1
    return primary
}

private func captureLastS5fRunAnyTelemetry(processCount: UInt64,
                                           schedulerCpuMask: UInt64,
                                           dispatchCpuMask: UInt64,
                                           secondaryCpuMask: UInt64,
                                           dispatchCount: UInt64,
                                           exactCpuMatchCount: UInt64) {
    lastS5fRunAnyProcessCount = processCount
    lastS5fRunAnySchedulerCpuMask = schedulerCpuMask
    lastS5fRunAnyDispatchCpuMask = dispatchCpuMask
    lastS5fRunAnySecondaryCpuMask = secondaryCpuMask
    lastS5fRunAnyDispatchCount = dispatchCount
    lastS5fRunAnyExactCpuMatchCount = exactCpuMatchCount
    lastS5fRunAnyTelemetryValid = true
}

/// Queue `slot` to run on `cpu`. With `onlyIfBlocked` this does nothing unless the slot
/// is still blocked. The check is made under the run queue lock, so when two wakers meet
/// (FUTEX_WAKE and the tick's signal scan), the second cannot queue a process that the
/// first one has woken and that may be running already.
private func markProcessReady(_ slot: Int, cpu: UInt32, onlyIfBlocked: Bool = false) {
    if !processSlotValid(slot) || !processValidSchedulerCpu(cpu) {
        kpanic("invalid EL0 process run queue target")
    }
    if !processCpuCanSchedule(cpu) {
        kpanic("EL0 process scheduled on inactive CPU")
    }

    let idx = Int(cpu)
    let daif = processRunQueueLock(cpu)
    if onlyIfBlocked && pState[slot] != pBlocked {
        processRunQueueUnlock(cpu, daif)
        return
    }
    pState[slot] = pReady
    pHomeCpu[slot] = cpu
    if pRunQueued[slot] {
        processRunQueueUnlock(cpu, daif)
        return
    }

    let tail = processRunQueueTail[idx]
    pRunNext[slot] = noProcessSlot
    if tail == noProcessSlot {
        processRunQueueHead[idx] = Int32(slot)
    } else if processSlotValid(Int(tail)) {
        pRunNext[Int(tail)] = Int32(slot)
    } else {
        processRunQueueUnlock(cpu, daif)
        kpanic("EL0 process run queue tail corrupted")
    }
    processRunQueueTail[idx] = Int32(slot)
    pRunQueued[slot] = true
    processRunQueueEnqueueCount[idx] &+= 1
    processMirrorRunQueueForCpu(cpu)
    let wasIdle = processCpuIdle[idx]
    processCpuIdle[idx] = false
    processRunQueueUnlock(cpu, daif)

    if wasIdle && cpu != currentCpuId() {
        // The idle loop sleeps in `wfi`, which `cpu_sev()` does not end.
        _ = gicSendSoftwareGeneratedInterruptToCpu(smpRescheduleInterruptId, cpu)
    }
}

private func markProcessReadyOnHomeCpu(_ slot: Int, onlyIfBlocked: Bool = false) {
    if !processSlotValid(slot) { return }
    let home = pHomeCpu[slot] == unassignedCpu ? processHomeCpuForNewReadySlot(slot) : pHomeCpu[slot]
    markProcessReady(slot, cpu: home, onlyIfBlocked: onlyIfBlocked)
}

/// Make a blocked slot ready. Does nothing if another waker was faster.
private func wakeBlockedProcess(_ slot: Int) {
    if !processSlotValid(slot) || pState[slot] != pBlocked { return }
    markProcessReadyOnHomeCpu(slot, onlyIfBlocked: true)
}

private func pickReady() -> Int {
    let cpu = UInt32(processSchedulerCpuIndex())
    if !processValidSchedulerCpu(cpu) { return -1 }
    let idx = Int(cpu)
    let daif = processRunQueueLock(cpu)
    let head = processRunQueueHead[idx]
    if head == noProcessSlot {
        processCpuIdle[idx] = true
        processRunQueueUnlock(cpu, daif)
        return -1
    }
    processCpuIdle[idx] = false

    let slot = Int(head)
    processRunQueueHead[idx] = pRunNext[slot]
    if processRunQueueHead[idx] == noProcessSlot {
        processRunQueueTail[idx] = noProcessSlot
    }
    pRunNext[slot] = noProcessSlot
    pRunQueued[slot] = false
    processRunQueueDispatchCount[idx] &+= 1
    processMirrorRunQueueForCpu(cpu)

    let corrupted = pState[slot] != pReady || pHomeCpu[slot] != cpu
    processRunQueueUnlock(cpu, daif)

    if corrupted {
        kpanic("EL0 process run queue corrupted")
    }
    return slot
}

func processRunQueueScaffoldSelfTest() -> Bool {
    if processRunQueueCpuCount != smpMaxCpuCount() { return false }
    if processSchedulerCpuSlots != Int(smpMaxCpuCount()) { return false }
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) { return false }
    if smpPerCpuProcessRunQueueHead(primary) != noProcessSlot { return false }
    if smpPerCpuProcessRunQueueTail(primary) != noProcessSlot { return false }
    if !smpPerCpuProcessRunQueueIdle(primary) { return false }

    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if processRunQueueHead[idx] != noProcessSlot { return false }
        if processRunQueueTail[idx] != noProcessSlot { return false }
        if processRunQueueEnqueueCount[idx] != 0 { return false }
        if processRunQueueDispatchCount[idx] != 0 { return false }
        cpu += 1
    }
    return true
}

func processDormantSchedulerCpusSelfTest() -> Bool {
    if processRunQueueCpuCount != smpMaxCpuCount() { return false }
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if smpPerCpuProcessSchedulerContext(cpu) != schedulerContextAddressForCpu(cpu) {
            return false
        }
        if !smpPerCpuProcessRunQueueIdle(cpu) { return false }
        if processRunQueueEnqueueCount[idx] != 0 { return false }
        if processRunQueueDispatchCount[idx] != 0 { return false }
        cpu += 1
    }
    return true
}

func processDispatchTelemetrySelfTest() -> Bool {
    if processRunQueueCpuCount != smpMaxCpuCount() { return false }
    if processSchedulerCpuSlots != Int(smpMaxCpuCount()) { return false }
    if lastPairDispatchTelemetryValid { return false }
    if lastPairDispatchCountA != 0 || lastPairDispatchCountB != 0 { return false }
    if lastPairDispatchCpuMaskA != 0 || lastPairDispatchCpuMaskB != 0 { return false }
    if lastPairLastDispatchCpuA != unassignedCpu { return false }
    if lastPairLastDispatchCpuB != unassignedCpu { return false }
    if lastS5bBatchDispatchTelemetryValid { return false }
    if lastS5bBatchDispatchCountA != 0 ||
       lastS5bBatchDispatchCountB != 0 ||
       lastS5bBatchDispatchCountC != 0 {
        return false
    }
    if lastS5bBatchDispatchCpuMaskA != 0 ||
       lastS5bBatchDispatchCpuMaskB != 0 ||
       lastS5bBatchDispatchCpuMaskC != 0 {
        return false
    }
    if lastS5bBatchLastDispatchCpuA != unassignedCpu ||
       lastS5bBatchLastDispatchCpuB != unassignedCpu ||
       lastS5bBatchLastDispatchCpuC != unassignedCpu {
        return false
    }
    if lastS5cStressTelemetryValid { return false }
    if lastS5cStressRounds != 0 || lastS5cStressProcessCount != 0 {
        return false
    }
    if lastS5cStressPrimaryDispatchCount != 0 ||
       lastS5cStressSecondaryDispatchCount != 0 {
        return false
    }
    if lastS5cStressPrimaryCpuMask != 0 ||
       lastS5cStressSecondaryCpuMask != 0 {
        return false
    }
    if lastS5cStressSecondaryCpu != unassignedCpu {
        return false
    }
    if lastS5dFanoutTelemetryValid { return false }
    if lastS5dFanoutProcessCount != 0 ||
       lastS5dFanoutSchedulerCpuMask != 0 ||
       lastS5dFanoutDispatchCpuMask != 0 ||
       lastS5dFanoutSecondaryCpuMask != 0 ||
       lastS5dFanoutDispatchCount != 0 ||
       lastS5dFanoutExactCpuMatchCount != 0 {
        return false
    }
    for slot in 0..<processSchedulerCpuSlots {
        if s5dFanoutSlots[slot] != -1 { return false }
    }
    if lastS5eThreadFanoutTelemetryValid { return false }
    if lastS5eThreadCreateCount != 0 ||
       lastS5eThreadExitCount != 0 ||
       lastS5eThreadSharedAddressSpaceCount != 0 ||
       lastS5eThreadHomeCpuMask != 0 ||
       lastS5eThreadDispatchCpuMask != 0 ||
       lastS5eThreadSecondaryCpuMask != 0 ||
       lastS5eThreadDispatchCount != 0 ||
       lastS5eThreadExactCpuMatchCount != 0 ||
       lastS5eThreadFutexLockAcquireCount != 0 ||
       lastS5eThreadFutexLockContentionCount != 0 ||
       lastS5eThreadTelemetryLockAcquireCount != 0 ||
       lastS5eThreadTelemetryLockContentionCount != 0 {
        return false
    }
    if s5eThreadPlacementActive || s5eNextThreadCpu != 1 {
        return false
    }
    if withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockIsLocked($0) } ||
       withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockAcquireCount($0) } != 0 ||
       withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockContentionCount($0) } != 0 {
        return false
    }
    if lastS5fRunAnyTelemetryValid { return false }
    if lastS5fRunAnyProcessCount != 0 ||
       lastS5fRunAnySchedulerCpuMask != 0 ||
       lastS5fRunAnyDispatchCpuMask != 0 ||
       lastS5fRunAnySecondaryCpuMask != 0 ||
       lastS5fRunAnyDispatchCount != 0 ||
       lastS5fRunAnyExactCpuMatchCount != 0 ||
       lastS5fRunAnyPolicySelectionCount != 0 {
        return false
    }
    if s5fRunAnyPlacementActive || s5fNextPlacementCpu != 0 {
        return false
    }
    let daif = processSlotStorageLock()
    for slot in processSlotRange() {
        if s5fRunAnySlots[slot] != -1 {
            processSlotStorageUnlock(daif)
            return false
        }
    }
    for slot in processSlotRange() {
        if pLastDispatchCpu[slot] != unassignedCpu ||
           pDispatchCount[slot] != 0 ||
           pDispatchCpuMask[slot] != 0 {
            processSlotStorageUnlock(daif)
            return false
        }
    }
    processSlotStorageUnlock(daif)
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if processDispatchTelemetryCount[idx] != 0 { return false }
        if smpPerCpuEl0SwitchCount(cpu) != 0 { return false }
        cpu += 1
    }
    return true
}

func processSecondaryEl0GateSelfTest() -> Bool {
    if processSecondaryEl0GateEnabled() { return false }
    if processRunQueueCpuCount != smpMaxCpuCount() { return false }
    if !processSecondaryEl0GateAllowsCpu(0) { return false }
    if processSecondaryEl0GateAllowsCpu(smpMaxCpuCount()) { return false }
    if processHomeCpuForNewReadySlot(-1) != unassignedCpu { return false }
    if processHomeCpuForNewReadySlot(processSlotCapacity()) != unassignedCpu { return false }

    var cpu: UInt32 = 1
    while cpu < processRunQueueCpuCount {
        if processSecondaryEl0GateAllowsCpu(cpu) { return false }
        cpu += 1
    }
    let daif = processSlotStorageLock()
    for slot in processSlotRange() {
        if processHomeCpuForNewReadySlot(slot) != 0 {
            processSlotStorageUnlock(daif)
            return false
        }
    }
    processSlotStorageUnlock(daif)
    return true
}

func processSecondaryEl0GateHeldSelfTest() -> Bool {
    if !processSecondaryEl0GateSelfTest() { return false }
    if processSecondaryRunMask() != 0 { return false }
    if processSecondaryActiveMask() != 0 { return false }
    if processSecondaryStopMask() != 0 { return false }

    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if processRunQueueHead[idx] != noProcessSlot { return false }
        if processRunQueueTail[idx] != noProcessSlot { return false }
        if !smpPerCpuProcessRunQueueIdle(cpu) { return false }
        cpu += 1
    }
    return true
}

func processAddressSpaceCpuMaskSelfTest() -> Bool {
    if processRunQueueCpuCount != smpMaxCpuCount() { return false }
    if processSchedulerCpuSlots != Int(smpMaxCpuCount()) { return false }
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        if processAddressSpaceActivationCount[Int(cpu)] != 0 { return false }
        cpu += 1
    }
    let daif = processSlotStorageLock()
    for slot in processSlotRange() {
        if pAddressSpaceCpuMask[slot] != 0 {
            processSlotStorageUnlock(daif)
            return false
        }
    }
    processSlotStorageUnlock(daif)
    return true
}

func processAddressSpaceCpuMaskPostRunSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) { return false }

    var sawPrimaryActivation = false
    var sawSecondaryActivation = false
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if processAddressSpaceActivationCount[idx] != processDispatchTelemetryCount[idx] {
            return false
        }
        if cpu >= platform.cpuCount && processAddressSpaceActivationCount[idx] != 0 {
            return false
        }
        if cpu == primary {
            sawPrimaryActivation = processAddressSpaceActivationCount[idx] != 0
        } else if processAddressSpaceActivationCount[idx] != 0 {
            sawSecondaryActivation = true
            if smpPerCpuEl0SwitchCount(cpu) == 0 { return false }
        }
        cpu += 1
    }
    if !sawPrimaryActivation { return false }
    if platform.cpuCount > 1 && !sawSecondaryActivation { return false }

    let daif = processSlotStorageLock()
    for slot in processSlotRange() {
        if pState[slot] == pUnused {
            if pAddressSpaceCpuMask[slot] != 0 {
                processSlotStorageUnlock(daif)
                return false
            }
        } else if (pAddressSpaceCpuMask[slot] & ~pDispatchCpuMask[slot]) != 0 {
            processSlotStorageUnlock(daif)
            return false
        }
    }
    processSlotStorageUnlock(daif)
    return true
}

func processCoprocPairDispatchTelemetrySelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) { return false }
    if !lastPairDispatchTelemetryValid { return false }
    if lastPairDispatchCountA == 0 || lastPairDispatchCountB == 0 { return false }
    let primaryMask = UInt64(1) << Int(primary)
    let secondary = processFirstSecondarySchedulerCpu()
    if secondary == unassignedCpu {
        if lastPairLastDispatchCpuA != primary { return false }
        if lastPairLastDispatchCpuB != primary { return false }
        if lastPairDispatchCpuMaskA != primaryMask { return false }
        if lastPairDispatchCpuMaskB != primaryMask { return false }
    } else {
        let secondaryMask = UInt64(1) << Int(secondary)
        let combined = lastPairDispatchCpuMaskA | lastPairDispatchCpuMaskB
        if (combined & primaryMask) == 0 { return false }
        if (combined & secondaryMask) == 0 { return false }
        if lastPairDispatchCpuMaskA == lastPairDispatchCpuMaskB { return false }
        if lastPairLastDispatchCpuA != primary && lastPairLastDispatchCpuA != secondary {
            return false
        }
        if lastPairLastDispatchCpuB != primary && lastPairLastDispatchCpuB != secondary {
            return false
        }
        if processDispatchTelemetryCount[Int(secondary)] == 0 { return false }
        if smpPerCpuEl0SwitchCount(secondary) == 0 { return false }
        if (processSecondaryRunMask() & secondaryMask) != 0 { return false }
        if (processSecondaryActiveMask() & secondaryMask) != 0 { return false }
    }
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        if platform.cpuCount == 1 || cpu >= platform.cpuCount {
            if cpu != primary {
                if processDispatchTelemetryCount[Int(cpu)] != 0 { return false }
                if smpPerCpuEl0SwitchCount(cpu) != 0 { return false }
            }
        }
        cpu += 1
    }
    return true
}

private func processS5bPlacementTelemetryFail(_ code: UInt64) -> Bool {
    uartPuts("S5b placement telemetry fail ")
    uartPutUInt(code)
    uartPuts("\n")
    return false
}

func processS5bPlacementTelemetrySelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) {
        return processS5bPlacementTelemetryFail(1)
    }
    if !lastS5bBatchDispatchTelemetryValid {
        return processS5bPlacementTelemetryFail(2)
    }
    if lastS5bBatchDispatchCountA == 0 ||
       lastS5bBatchDispatchCountB == 0 ||
       lastS5bBatchDispatchCountC == 0 {
        return processS5bPlacementTelemetryFail(3)
    }

    let primaryMask = processCpuBit(primary)
    let secondary = processFirstSecondarySchedulerCpu()
    if secondary == unassignedCpu {
        if lastS5bBatchLastDispatchCpuA != primary ||
           lastS5bBatchLastDispatchCpuB != primary ||
           lastS5bBatchLastDispatchCpuC != primary {
            return processS5bPlacementTelemetryFail(4)
        }
        if lastS5bBatchDispatchCpuMaskA != primaryMask ||
           lastS5bBatchDispatchCpuMaskB != primaryMask ||
           lastS5bBatchDispatchCpuMaskC != primaryMask {
            return processS5bPlacementTelemetryFail(5)
        }
    } else {
        let secondaryMask = lastS5bBatchDispatchCpuMaskB
        if secondaryMask == 0 || (secondaryMask & primaryMask) != 0 {
            return processS5bPlacementTelemetryFail(6)
        }
        var batchSecondary = unassignedCpu
        var cpu: UInt32 = 0
        while cpu < processRunQueueCpuCount {
            if secondaryMask == processCpuBit(cpu) {
                batchSecondary = cpu
                break
            }
            cpu += 1
        }
        if batchSecondary == unassignedCpu ||
           !processValidSchedulerCpu(batchSecondary) ||
           !smpCpuOnline(batchSecondary) {
            return processS5bPlacementTelemetryFail(7)
        }
        if lastS5bBatchLastDispatchCpuA != primary {
            return processS5bPlacementTelemetryFail(8)
        }
        if lastS5bBatchDispatchCpuMaskA != primaryMask {
            return processS5bPlacementTelemetryFail(9)
        }
        if lastS5bBatchDispatchCpuMaskB != secondaryMask {
            return processS5bPlacementTelemetryFail(10)
        }
        if lastS5bBatchDispatchCpuMaskC != primaryMask {
            return processS5bPlacementTelemetryFail(11)
        }
        if processRunQueueEnqueueCount[Int(batchSecondary)] == 0 {
            return processS5bPlacementTelemetryFail(12)
        }
        if processRunQueueDispatchCount[Int(batchSecondary)] == 0 {
            return processS5bPlacementTelemetryFail(13)
        }
        if processDispatchTelemetryCount[Int(batchSecondary)] <
           lastS5bBatchDispatchCountB {
            return processS5bPlacementTelemetryFail(14)
        }
        if smpPerCpuEl0SwitchCount(batchSecondary) == 0 {
            return processS5bPlacementTelemetryFail(15)
        }
        if (processSecondaryRunMask() & secondaryMask) != 0 {
            return processS5bPlacementTelemetryFail(16)
        }
        if (processSecondaryActiveMask() & secondaryMask) != 0 {
            return processS5bPlacementTelemetryFail(17)
        }
    }

    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if processRunQueueHead[idx] != noProcessSlot {
            return processS5bPlacementTelemetryFail(18)
        }
        if processRunQueueTail[idx] != noProcessSlot {
            return processS5bPlacementTelemetryFail(19)
        }
        if !smpPerCpuProcessRunQueueIdle(cpu) {
            return processS5bPlacementTelemetryFail(20)
        }
        if cpu >= platform.cpuCount && processDispatchTelemetryCount[idx] != 0 {
            return processS5bPlacementTelemetryFail(21)
        }
        cpu += 1
    }
    return true
}

private func processS5cPlacementStressFail(_ code: UInt64) -> Bool {
    uartPuts("S5c placement stress fail ")
    uartPutUInt(code)
    uartPuts("\n")
    return false
}

func processS5cPlacementStressSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) {
        return processS5cPlacementStressFail(1)
    }
    if !lastS5cStressTelemetryValid {
        return processS5cPlacementStressFail(2)
    }
    if lastS5cStressRounds != s5cPlacementStressRounds {
        return processS5cPlacementStressFail(3)
    }
    let expectedProcessCount =
        (s5cPlacementStressRounds * 2) + s5cPlacementStressCpu0TailCount
    if lastS5cStressProcessCount != expectedProcessCount {
        return processS5cPlacementStressFail(4)
    }
    if lastS5cStressPrimaryDispatchCount == 0 ||
       lastS5cStressSecondaryDispatchCount == 0 {
        return processS5cPlacementStressFail(5)
    }

    let primaryMask = processCpuBit(primary)
    if lastS5cStressPrimaryCpuMask != primaryMask {
        return processS5cPlacementStressFail(6)
    }

    let secondary = processFirstSecondarySchedulerCpu()
    if secondary == unassignedCpu {
        if lastS5cStressSecondaryCpu != primary {
            return processS5cPlacementStressFail(7)
        }
        if lastS5cStressSecondaryCpuMask != primaryMask {
            return processS5cPlacementStressFail(8)
        }
    } else {
        if lastS5cStressSecondaryCpu == primary ||
           lastS5cStressSecondaryCpu == unassignedCpu {
            return processS5cPlacementStressFail(9)
        }
        if !processValidSchedulerCpu(lastS5cStressSecondaryCpu) ||
           !smpCpuOnline(lastS5cStressSecondaryCpu) {
            return processS5cPlacementStressFail(10)
        }
        let secondaryMask = processCpuBit(lastS5cStressSecondaryCpu)
        if lastS5cStressSecondaryCpuMask != secondaryMask {
            return processS5cPlacementStressFail(11)
        }
        let secondaryIdx = Int(lastS5cStressSecondaryCpu)
        if processRunQueueEnqueueCount[secondaryIdx] < s5cPlacementStressRounds {
            return processS5cPlacementStressFail(12)
        }
        if processRunQueueDispatchCount[secondaryIdx] <
           lastS5cStressSecondaryDispatchCount {
            return processS5cPlacementStressFail(13)
        }
        if processDispatchTelemetryCount[secondaryIdx] <
           lastS5cStressSecondaryDispatchCount {
            return processS5cPlacementStressFail(14)
        }
        if smpPerCpuEl0SwitchCount(lastS5cStressSecondaryCpu) == 0 {
            return processS5cPlacementStressFail(15)
        }
        if (processSecondaryRunMask() & secondaryMask) != 0 {
            return processS5cPlacementStressFail(16)
        }
        if (processSecondaryActiveMask() & secondaryMask) != 0 {
            return processS5cPlacementStressFail(17)
        }
    }

    if lastS5cStressRunQueueLockAcquireCount == 0 {
        return processS5cPlacementStressFail(18)
    }

    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if withUnsafeMutablePointer(to: &processRunQueueSpinLocks[idx], { spinLockIsLocked($0) }) {
            return processS5cPlacementStressFail(19)
        }
        if processRunQueueHead[idx] != noProcessSlot {
            return processS5cPlacementStressFail(20)
        }
        if processRunQueueTail[idx] != noProcessSlot {
            return processS5cPlacementStressFail(21)
        }
        if !smpPerCpuProcessRunQueueIdle(cpu) {
            return processS5cPlacementStressFail(22)
        }
        if cpu >= platform.cpuCount && processDispatchTelemetryCount[idx] != 0 {
            return processS5cPlacementStressFail(23)
        }
        cpu += 1
    }
    return true
}

private func processS5dFanoutFail(_ code: UInt64) -> Bool {
    uartPuts("S5d fanout fail ")
    uartPutUInt(code)
    uartPuts("\n")
    return false
}

func processS5dFanoutSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) {
        return processS5dFanoutFail(1)
    }
    if !lastS5dFanoutTelemetryValid {
        return processS5dFanoutFail(2)
    }
    let primaryMask = processCpuBit(primary)
    if (lastS5dFanoutSchedulerCpuMask & primaryMask) == 0 {
        return processS5dFanoutFail(3)
    }
    if lastS5dFanoutDispatchCpuMask != lastS5dFanoutSchedulerCpuMask {
        return processS5dFanoutFail(4)
    }
    if lastS5dFanoutExactCpuMatchCount != lastS5dFanoutProcessCount {
        return processS5dFanoutFail(5)
    }
    if lastS5dFanoutDispatchCount < lastS5dFanoutProcessCount {
        return processS5dFanoutFail(6)
    }
    if platform.cpuCount > 1 {
        if lastS5dFanoutSecondaryCpuMask == 0 {
            return processS5dFanoutFail(7)
        }
        if (lastS5dFanoutSecondaryCpuMask & primaryMask) != 0 {
            return processS5dFanoutFail(8)
        }
    } else if lastS5dFanoutSecondaryCpuMask != 0 {
        return processS5dFanoutFail(9)
    }

    var expectedCount: UInt64 = 0
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let bit = processCpuBit(cpu)
        if (lastS5dFanoutSchedulerCpuMask & bit) != 0 {
            expectedCount &+= 1
            if cpu >= platform.cpuCount || !processValidSchedulerCpu(cpu) {
                return processS5dFanoutFail(10)
            }
            if cpu != primary && !smpCpuOnline(cpu) {
                return processS5dFanoutFail(11)
            }
            if processDispatchTelemetryCount[Int(cpu)] == 0 {
                return processS5dFanoutFail(12)
            }
            if smpPerCpuEl0SwitchCount(cpu) == 0 {
                return processS5dFanoutFail(13)
            }
        }
        cpu += 1
    }
    if expectedCount != lastS5dFanoutProcessCount {
        return processS5dFanoutFail(14)
    }

    if (processSecondaryRunMask() & lastS5dFanoutSecondaryCpuMask) != 0 {
        return processS5dFanoutFail(15)
    }
    if (processSecondaryActiveMask() & lastS5dFanoutSecondaryCpuMask) != 0 {
        return processS5dFanoutFail(16)
    }
    if (processSecondaryStopMask() & lastS5dFanoutSecondaryCpuMask) != 0 {
        return processS5dFanoutFail(17)
    }

    cpu = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if withUnsafeMutablePointer(to: &processRunQueueSpinLocks[idx], { spinLockIsLocked($0) }) {
            return processS5dFanoutFail(18)
        }
        if processRunQueueHead[idx] != noProcessSlot {
            return processS5dFanoutFail(19)
        }
        if processRunQueueTail[idx] != noProcessSlot {
            return processS5dFanoutFail(20)
        }
        if !smpPerCpuProcessRunQueueIdle(cpu) {
            return processS5dFanoutFail(21)
        }
        if cpu >= platform.cpuCount && processDispatchTelemetryCount[idx] != 0 {
            return processS5dFanoutFail(22)
        }
        cpu += 1
    }
    return true
}

private func processS5eThreadFanoutFail(_ code: UInt64) -> Bool {
    uartPuts("S5e thread fanout fail ")
    uartPutUInt(code)
    uartPuts("\n")
    return false
}

func processS5eThreadFanoutSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) {
        return processS5eThreadFanoutFail(1)
    }
    if !lastS5eThreadFanoutTelemetryValid {
        return processS5eThreadFanoutFail(2)
    }
    if s5eThreadPlacementActive {
        return processS5eThreadFanoutFail(3)
    }
    if lastS5eThreadCreateCount != 2 ||
       lastS5eThreadExitCount != 2 ||
       lastS5eThreadSharedAddressSpaceCount != 2 {
        return processS5eThreadFanoutFail(4)
    }
    if lastS5eThreadDispatchCount < lastS5eThreadExitCount {
        return processS5eThreadFanoutFail(5)
    }
    if lastS5eThreadDispatchCpuMask == 0 ||
       lastS5eThreadHomeCpuMask == 0 ||
       lastS5eThreadDispatchCpuMask != lastS5eThreadHomeCpuMask {
        return processS5eThreadFanoutFail(6)
    }
    if lastS5eThreadExactCpuMatchCount != lastS5eThreadExitCount {
        return processS5eThreadFanoutFail(7)
    }
    if lastS5eThreadFutexLockAcquireCount == 0 ||
       !futexS5eLockBoundaryHeldSelfTest() ||
       !futexS5eWaitTableIdleSelfTest() {
        return processS5eThreadFanoutFail(8)
    }
    if lastS5eThreadTelemetryLockAcquireCount == 0 ||
       withUnsafeMutablePointer(to: &s5eThreadTelemetrySpinLock) { spinLockIsLocked($0) } {
        return processS5eThreadFanoutFail(9)
    }

    let primaryMask = processCpuBit(primary)
    if platform.cpuCount > 1 {
        if lastS5eThreadSecondaryCpuMask == 0 {
            return processS5eThreadFanoutFail(10)
        }
        if (lastS5eThreadSecondaryCpuMask & primaryMask) != 0 {
            return processS5eThreadFanoutFail(11)
        }
        if (lastS5eThreadDispatchCpuMask & lastS5eThreadSecondaryCpuMask) !=
           lastS5eThreadSecondaryCpuMask {
            return processS5eThreadFanoutFail(12)
        }
    } else if lastS5eThreadSecondaryCpuMask != 0 ||
              lastS5eThreadDispatchCpuMask != primaryMask {
        return processS5eThreadFanoutFail(13)
    }

    if (processSecondaryRunMask() & lastS5eThreadSecondaryCpuMask) != 0 {
        return processS5eThreadFanoutFail(14)
    }
    if (processSecondaryActiveMask() & lastS5eThreadSecondaryCpuMask) != 0 {
        return processS5eThreadFanoutFail(15)
    }
    if (processSecondaryStopMask() & lastS5eThreadSecondaryCpuMask) != 0 {
        return processS5eThreadFanoutFail(16)
    }

    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        let bit = processCpuBit(cpu)
        if withUnsafeMutablePointer(to: &processRunQueueSpinLocks[idx], { spinLockIsLocked($0) }) {
            return processS5eThreadFanoutFail(17)
        }
        if processRunQueueHead[idx] != noProcessSlot ||
           processRunQueueTail[idx] != noProcessSlot ||
           !smpPerCpuProcessRunQueueIdle(cpu) {
            return processS5eThreadFanoutFail(18)
        }
        if (lastS5eThreadDispatchCpuMask & bit) != 0 {
            if cpu >= platform.cpuCount || !processValidSchedulerCpu(cpu) {
                return processS5eThreadFanoutFail(19)
            }
            if cpu != primary && !smpCpuOnline(cpu) {
                return processS5eThreadFanoutFail(20)
            }
            if processDispatchTelemetryCount[idx] == 0 ||
               smpPerCpuEl0SwitchCount(cpu) == 0 {
                return processS5eThreadFanoutFail(21)
            }
        } else if cpu >= platform.cpuCount && processDispatchTelemetryCount[idx] != 0 {
            return processS5eThreadFanoutFail(22)
        }
        cpu += 1
    }
    return true
}

private func processS5fRunAnyPlacementFail(_ code: UInt64) -> Bool {
    uartPuts("S5f run-any placement fail ")
    uartPutUInt(code)
    uartPuts("\n")
    return false
}

func processS5fRunAnyPlacementSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) {
        return processS5fRunAnyPlacementFail(1)
    }
    if !lastS5fRunAnyTelemetryValid {
        return processS5fRunAnyPlacementFail(2)
    }
    if s5fRunAnyPlacementActive {
        return processS5fRunAnyPlacementFail(3)
    }
    if lastS5fRunAnyProcessCount == 0 ||
       lastS5fRunAnyPolicySelectionCount != lastS5fRunAnyProcessCount {
        return processS5fRunAnyPlacementFail(4)
    }
    let primaryMask = processCpuBit(primary)
    if (lastS5fRunAnySchedulerCpuMask & primaryMask) == 0 {
        return processS5fRunAnyPlacementFail(5)
    }
    if lastS5fRunAnyDispatchCpuMask != lastS5fRunAnySchedulerCpuMask {
        return processS5fRunAnyPlacementFail(6)
    }
    if lastS5fRunAnyExactCpuMatchCount != lastS5fRunAnyProcessCount {
        return processS5fRunAnyPlacementFail(7)
    }
    if lastS5fRunAnyDispatchCount < lastS5fRunAnyProcessCount {
        return processS5fRunAnyPlacementFail(8)
    }
    if platform.cpuCount > 1 {
        if lastS5fRunAnySecondaryCpuMask == 0 {
            return processS5fRunAnyPlacementFail(9)
        }
        if (lastS5fRunAnySecondaryCpuMask & primaryMask) != 0 {
            return processS5fRunAnyPlacementFail(10)
        }
        if (lastS5fRunAnySchedulerCpuMask & ~primaryMask) != lastS5fRunAnySecondaryCpuMask {
            return processS5fRunAnyPlacementFail(11)
        }
    } else if lastS5fRunAnySecondaryCpuMask != 0 ||
              lastS5fRunAnyDispatchCpuMask != primaryMask {
        return processS5fRunAnyPlacementFail(12)
    }

    if (processSecondaryRunMask() & lastS5fRunAnySecondaryCpuMask) != 0 {
        return processS5fRunAnyPlacementFail(13)
    }
    if (processSecondaryActiveMask() & lastS5fRunAnySecondaryCpuMask) != 0 {
        return processS5fRunAnyPlacementFail(14)
    }
    if (processSecondaryStopMask() & lastS5fRunAnySecondaryCpuMask) != 0 {
        return processS5fRunAnyPlacementFail(15)
    }

    var expectedCount: UInt64 = 0
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        let bit = processCpuBit(cpu)
        if withUnsafeMutablePointer(to: &processRunQueueSpinLocks[idx], { spinLockIsLocked($0) }) {
            return processS5fRunAnyPlacementFail(16)
        }
        if processRunQueueHead[idx] != noProcessSlot ||
           processRunQueueTail[idx] != noProcessSlot ||
           !smpPerCpuProcessRunQueueIdle(cpu) {
            return processS5fRunAnyPlacementFail(17)
        }
        if (lastS5fRunAnySchedulerCpuMask & bit) != 0 {
            expectedCount &+= 1
            if cpu >= platform.cpuCount || !processValidSchedulerCpu(cpu) {
                return processS5fRunAnyPlacementFail(18)
            }
            if cpu != primary && !smpCpuOnline(cpu) {
                return processS5fRunAnyPlacementFail(19)
            }
            if processDispatchTelemetryCount[idx] == 0 ||
               smpPerCpuEl0SwitchCount(cpu) == 0 {
                return processS5fRunAnyPlacementFail(20)
            }
        } else if cpu >= platform.cpuCount && processDispatchTelemetryCount[idx] != 0 {
            return processS5fRunAnyPlacementFail(21)
        }
        cpu += 1
    }
    if expectedCount == 0 || expectedCount > lastS5fRunAnyProcessCount {
        return processS5fRunAnyPlacementFail(22)
    }
    return true
}

func processMultiCpuSchedulerPostRunSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) { return false }
    if processRunQueueEnqueueCount[Int(primary)] == 0 { return false }
    if processRunQueueDispatchCount[Int(primary)] == 0 { return false }
    if processDispatchTelemetryCount[Int(primary)] == 0 { return false }
    if processDispatchTelemetryCount[Int(primary)] != smpPerCpuEl0SwitchCount(primary) {
        return false
    }
    if processSecondaryRunMask() != 0 { return false }
    if processSecondaryActiveMask() != 0 { return false }

    var sawSecondaryDispatch = false
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if processRunQueueHead[idx] != noProcessSlot { return false }
        if processRunQueueTail[idx] != noProcessSlot { return false }
        if !smpPerCpuProcessRunQueueIdle(cpu) { return false }
        if cpu != primary && processDispatchTelemetryCount[idx] != 0 {
            sawSecondaryDispatch = true
            if smpPerCpuEl0SwitchCount(cpu) == 0 { return false }
        }
        cpu += 1
    }
    return platform.cpuCount > 1 ? sawSecondaryDispatch : true
}

func processRunQueueNoSecondaryExecutionSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) { return false }
    if processRunQueueEnqueueCount[Int(primary)] == 0 { return false }
    if processRunQueueDispatchCount[Int(primary)] == 0 { return false }
    if smpPerCpuProcessRunQueueHead(primary) != noProcessSlot { return false }
    if smpPerCpuProcessRunQueueTail(primary) != noProcessSlot { return false }

    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if processRunQueueHead[idx] != noProcessSlot { return false }
        if processRunQueueTail[idx] != noProcessSlot { return false }
        if cpu != primary {
            if processRunQueueEnqueueCount[idx] != 0 { return false }
            if processRunQueueDispatchCount[idx] != 0 { return false }
            if !smpPerCpuProcessRunQueueIdle(cpu) { return false }
        }
        cpu += 1
    }
    return true
}

func processAddressSpaceTlbFlushFacadeSelfTest() -> Bool {
    if !addressSpaceTlbFlushFacadeSelfTest() { return false }
    return processCurrentAddressSpaceActiveCpuMask() == addressSpaceCurrentCpuTlbMask()
}

func processAddressSpaceTlbFlushPostRunSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) { return false }
    let daif = processSlotStorageLock()
    for slot in processSlotRange() {
        if pState[slot] == pUnused { continue }
        if (pAddressSpaceCpuMask[slot] & ~processAddressSpaceActiveCpuMaskForSlot(slot)) != 0 {
            processSlotStorageUnlock(daif)
            return false
        }
    }
    processSlotStorageUnlock(daif)
    return processAddressSpaceCpuMaskPostRunSelfTest()
}

func processNoSecondarySchedulerDispatchSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) { return false }
    if processRunQueueEnqueueCount[Int(primary)] == 0 { return false }
    if processRunQueueDispatchCount[Int(primary)] == 0 { return false }

    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if smpPerCpuProcessSchedulerContext(cpu) != schedulerContextAddressForCpu(cpu) {
            return false
        }
        if cpu != primary {
            if !smpPerCpuProcessRunQueueIdle(cpu) { return false }
            if processRunQueueEnqueueCount[idx] != 0 { return false }
            if processRunQueueDispatchCount[idx] != 0 { return false }
            if smpPerCpuEl0SwitchCount(cpu) != 0 { return false }
        }
        cpu += 1
    }
    return true
}

func processDispatchTelemetryNoSecondarySelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) { return false }

    let primaryIdx = Int(primary)
    if processDispatchTelemetryCount[primaryIdx] == 0 { return false }
    if processDispatchTelemetryCount[primaryIdx] != smpPerCpuEl0SwitchCount(primary) {
        return false
    }
    if processDispatchTelemetryCount[primaryIdx] != processRunQueueDispatchCount[primaryIdx] {
        return false
    }

    let daif = processSlotStorageLock()
    for slot in processSlotRange() {
        if pDispatchCount[slot] == 0 {
            if pLastDispatchCpu[slot] != unassignedCpu || pDispatchCpuMask[slot] != 0 {
                processSlotStorageUnlock(daif)
                return false
            }
            continue
        }
        if pLastDispatchCpu[slot] != primary ||
           pHomeCpu[slot] != primary ||
           pDispatchCpuMask[slot] != (UInt64(1) << Int(primary)) {
            processSlotStorageUnlock(daif)
            return false
        }
    }
    processSlotStorageUnlock(daif)

    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        if cpu != primary {
            if processDispatchTelemetryCount[idx] != 0 { return false }
            if processRunQueueDispatchCount[idx] != 0 { return false }
            if smpPerCpuEl0SwitchCount(cpu) != 0 { return false }
        }
        cpu += 1
    }
    return true
}

func processIsActive() -> Bool { currentProcessSlot() >= 0 }
func processLastKilledBySignal() -> Bool { lastReapedKilled }
func processCurrentAddressSpace() -> UInt {
    let current = currentProcessSlot()
    return current >= 0 ? pTtbr0[current] : 0
}
func processCurrentSlot() -> Int { currentProcessSlot() }

/// Pack argv into a kernel buffer as NUL-separated strings ("a\0b\0c\0").
/// Returns (buffer address, total length, argc). Heap-allocated: the caller
/// may release it with swiftos_kernel_free once the process is created.
func packArgs(_ args: [StaticString]) -> (UInt, UInt, Int) {
    var total = 0
    for a in args { total += a.utf8CodeUnitCount + 1 }
    guard let raw = swiftos_kernel_alloc(UInt(total), 16) else { return (0, 0, 0) }
    let buf = raw.bindMemory(to: UInt8.self, capacity: total)
    var off = 0
    for a in args {
        a.withUTF8Buffer { b in for c in b { buf[off] = c; off += 1 } }
        buf[off] = 0
        off += 1
    }
    return (UInt(bitPattern: raw), UInt(total), args.count)
}

/// Claim a free slot for the caller, who either makes it ready or gives it back with
/// releaseSlot. Returns -1 if there is none.
///
/// Until it is ready, a claimed slot looks like one whose last user has not left its CPU
/// yet: unused, but not quiesced. So nobody else can claim it, the table does not shrink
/// below it, and scans for live processes skip it.
private func allocSlot() -> Int {
    let daif = processSlotStorageLock()
    let free = claimFreeSlotLocked()
    processSlotStorageUnlock(daif)
    if free >= 0 { return free }

    let newCapacity = processNextSlotCapacity()
    // VFS/futex tables still grow on the kernel heap (small, once per capacity
    // step). Do that outside the process storage lock to preserve lock order
    // (never hold process storage while taking vfs/futex locks).
    if !vfsEnsureProcessCapacity(newCapacity) { return -1 }
    if !futexEnsureWaiterCapacity(newCapacity) { return -1 }
    // Claim before the lock is dropped, or a reap could shrink the table again.
    let growDaif = processSlotStorageLock()
    defer { processSlotStorageUnlock(growDaif) }
    return processInstallSlotStorageLocked(capacity: newCapacity) ? claimFreeSlotLocked() : -1
}

private func claimFreeSlotLocked() -> Int {
    processSlotStorageAssertLocked()
    for i in processSlotRange() where pState[i] == pUnused && pSchedulerQuiesced[i] {
        pSchedulerQuiesced[i] = false
        // What the last user left here must not make the slot count as a thread or a
        // child of some process while the new one is being set up.
        pIsThread[i] = false
        pThreadLeader[i] = -1
        pParent[i] = -1
        return i
    }
    return -1
}

/// Give back a claimed slot that did not become a process or a thread.
private func releaseSlot(_ slot: Int) {
    let daif = processSlotStorageLock()
    pSchedulerQuiesced[slot] = true
    processSlotStorageUnlock(daif)
}

private func setProcessName(slot: Int, packed: UInt, argc: Int) {
    if !processSlotValid(slot) { return }
    let base = slot * procNameMax
    for i in 0..<procNameMax { pName[base + i] = 0 }
    pNameLen[slot] = 0

    guard argc > 0, packed != 0, let src = UnsafePointer<UInt8>(bitPattern: packed) else {
        pName[base] = 0x3F // "?"
        pNameLen[slot] = 1
        return
    }

    var n = 0
    while n < procNameMax - 1 && src[n] != 0 {
        pName[base + n] = src[n]
        n += 1
    }
    if n == 0 {
        pName[base] = 0x3F
        pNameLen[slot] = 1
    } else {
        pNameLen[slot] = n
    }
}

private func copyProcessName(from parent: Int, to child: Int) {
    if !processSlotValid(parent) || !processSlotValid(child) { return }
    let src = parent * procNameMax
    let dst = child * procNameMax
    for i in 0..<procNameMax { pName[dst + i] = pName[src + i] }
    pNameLen[child] = pNameLen[parent]
}

private func setProcessSecurity(slot: Int, parent: Int) {
    if !processSlotValid(slot) { return }
    if processSlotValid(parent) {
        pSecurity[slot] = pSecurity[parent]
        return
    }
    pSecurity[slot] = securityBootContext()
}

private func copyProcessSecurity(from parent: Int, to child: Int) {
    if !processSlotValid(parent) || !processSlotValid(child) { return }
    pSecurity[child] = pSecurity[parent] // whole context, including the Cell tag
}

private func buildUserEntryStack(_ ttbr0: UInt, packed: UInt, packedLen: UInt,
                                 argc: Int, envPacked: UInt = 0,
                                 envPackedLen: UInt = 0, envc: Int = 0) -> UInt {
    let argvPtr = (packedLen > 0 && argc > 0) ? UnsafePointer<CChar>(bitPattern: packed) : nil
    let envPtr = (envPackedLen > 0 && envc > 0) ? UnsafePointer<CChar>(bitPattern: envPacked) : nil
    if argc > 0 && argvPtr == nil { return 0 }
    if envc > 0 && envPtr == nil { return 0 }

    // Absent argv/envp must still produce a mapped, valid argc=0/envp=NULL
    // process-entry frame instead of an unmapped SP.
    return userStackBuild(ttbr0, userStackTop, argvPtr, packedLen, Int32(argc),
                          envPtr, envPackedLen, Int32(envc))
}

private func freeKernelStackPages(_ base: UInt) {
    if base == 0 { return }
    var pa = base
    for _ in 0..<kernelStackPages {
        pmmFreePage(pa)
        pa += PageAllocator.pageSize
    }
}

// Build a process from an ELF image. Returns its slot, or -1. `inherit` selects
// how the child's handle table is seeded from the parent (C2): `.all` preserves
// fork-inherits-everything behavior; `.stdioOnly` keeps legacy spawn tight; and
// `.explicit` installs only the provided HandleSpec vector.
private func createProcess(_ image: UInt, _ size: UInt, packed: UInt, packedLen: UInt,
                           argc: Int, parent: Int, inherit: HandleInheritance = .all,
                           inheritSpecsVA: UInt = 0, inheritSpecCount: UInt = 0,
                           homeCpu: UInt32 = unassignedCpu) -> Int {
    let slot = allocSlot()
    if slot < 0 { return -1 }
    var created = false
    defer { if !created { releaseSlot(slot) } }

    let ttbr0 = address_space_create()
    if ttbr0 == 0 { return -1 }
    let entry = elfLoad(ttbr0, UnsafeRawPointer(bitPattern: image), size)
    if entry == 0 { address_space_destroy(ttbr0); return -1 }

    var va = userStackTop - UInt(userStackPages) * PageAllocator.pageSize
    while va < userStackTop {
        let pa = pmmAllocZeroedPage()
        if pa == 0 || address_space_map(ttbr0, va, pa, Int32(VM_PERM_USER_DATA)) != 0 {
            if pa != 0 { pmmFreePage(pa) }
            address_space_destroy(ttbr0)
            return -1
        }
        va += PageAllocator.pageSize
    }

    let kstack = pmmAllocPages(kernelStackPages)
    if kstack == 0 { address_space_destroy(ttbr0); return -1 }
    let kstackTop = kstack + UInt(kernelStackPages) * PageAllocator.pageSize

    let userSP = buildUserEntryStack(ttbr0, packed: packed, packedLen: packedLen, argc: argc)
    if userSP == 0 {
        freeKernelStackPages(kstack)
        address_space_destroy(ttbr0)
        return -1
    }

    let ctx = processContextPointer(slot)
    ctx.pointee = CPUContext()
    ctx.pointee.x19 = UInt64(entry)
    ctx.pointee.x20 = UInt64(userSP)
    ctx.pointee.x21 = UInt64(ttbr0)
    ctx.pointee.lr = UInt64(user_thread_launch_addr())
    ctx.pointee.sp = UInt64(kstackTop)

    pParent[slot] = parent
    pTtbr0[slot] = ttbr0
    pKstack[slot] = kstack
    pExit[slot] = 0
    pKilled[slot] = false
    pThreadFatalSignal[slot] = 0
    pWait[slot] = waitNone
    pBrk[slot] = userHeapBase
    pThreadLeader[slot] = slot // a process owns its own address space / mmap arena
    pMmapTop[slot] = userMmapTop
    fileVmasClear(slot)
    anonVmasClear(slot)
    pIsThread[slot] = false
    clearSignalFrameState(slot)
    processSignalClearAllPending(slot)
    processSignalInheritMask(from: parent, to: slot)
    if parent >= 0 {
        processSignalInheritIgnored(from: parent, to: slot)
    } else {
        processSignalResetDispositions(slot)
    }
    // elfLoad (above) recorded the image's mapped page count; stack mapping used
    // the PMM directly, so it is still valid. RES = image + user stack pages.
    pCpuTicks[slot] = 0
    pStartTick[slot] = systemTicks
    pResPages[slot] = Int(elfLastLoadPages()) + userStackPages
    pWakeTick[slot] = 0
    pReparentedOrphan[slot] = false
    clearProcessSchedulerSlot(slot)
    setProcessName(slot: slot, packed: packed, argc: argc)
    setProcessSecurity(slot: slot, parent: parent)
    if !vfsProcessInit(slot: slot, parent: parent, inherit: inherit,
                       specsVA: inheritSpecsVA, specCount: inheritSpecCount) {
        address_space_destroy(ttbr0)
        freeKernelStackPages(kstack)
        pTtbr0[slot] = 0
        pKstack[slot] = 0
        pReparentedOrphan[slot] = false
        pRunNext[slot] = noProcessSlot
        pRunQueued[slot] = false
        fileVmasClear(slot)
        anonVmasClear(slot)
        clearSignalFrameState(slot)
        processSignalClearAllPending(slot)
        return -1
    }
    let targetCpu = homeCpu == unassignedCpu ? processHomeCpuForNewReadySlot(slot) : homeCpu
    created = true
    markProcessReady(slot, cpu: targetCpu)
    return slot
}

private func buildExecImage(_ image: UInt, _ size: UInt, packed: UInt, packedLen: UInt,
                            argc: Int, envPacked: UInt, envPackedLen: UInt,
                            envc: Int) -> (UInt, UInt, UInt) {
    let ttbr0 = address_space_create()
    if ttbr0 == 0 { return (0, 0, 0) }
    let entry = elfLoad(ttbr0, UnsafeRawPointer(bitPattern: image), size)
    if entry == 0 { address_space_destroy(ttbr0); return (0, 0, 0) }

    var va = userStackTop - UInt(userStackPages) * PageAllocator.pageSize
    while va < userStackTop {
        let pa = pmmAllocZeroedPage()
        if pa == 0 || address_space_map(ttbr0, va, pa, Int32(VM_PERM_USER_DATA)) != 0 {
            if pa != 0 { pmmFreePage(pa) }
            address_space_destroy(ttbr0)
            return (0, 0, 0)
        }
        va += PageAllocator.pageSize
    }

    let userSP = buildUserEntryStack(ttbr0, packed: packed, packedLen: packedLen,
                                     argc: argc, envPacked: envPacked,
                                     envPackedLen: envPackedLen, envc: envc)
    if userSP == 0 {
        address_space_destroy(ttbr0)
        return (0, 0, 0)
    }
    return (ttbr0, entry, userSP)
}

// Switch from the current process back into the scheduler. Returns when this
// process is scheduled again.
//
// The switch plus the surrounding currentProc/pState bookkeeping is not atomic.
// If a timer IRQ fired mid-switch it would run processOnTick → yieldToScheduler
// re-entrantly and overwrite the very context being saved/restored, corrupting
// the resumed trap frame (observed as a wild SP/PC panic). So mask IRQs across
// the switch; restore the caller's prior IRQ state once this process is resumed
// — preemptive callers (processOnTick) entered with IRQs already masked, while
// cooperative callers in a blocking syscall entered with them enabled.
private func yieldToScheduler() {
    let current = currentProcessSlot()
    if current < 0 {
        kpanic("yieldToScheduler without current process")
    }
    let daif = irq_save()
    let schedulerContext = schedulerContextForCurrentCpu()
    cpu_switch_context(UnsafeMutableRawPointer(processContextPointer(current)),
                       schedulerContext)
    irq_restore(daif)
}

/// `slot` has ended and nothing runs on its kernel stack any more, so waitpid can
/// collect it from now on. Only now does the parent hear about it: told any earlier,
/// it could look for the child on another CPU, not find it, and sleep for good. The
/// lock closes the same gap on the parent's side (see processWaitpid) and keeps the
/// parent's slot from being reused meanwhile.
private func processLeftCpuForGood(_ slot: Int) {
    let daif = processSlotStorageLock()
    pSchedulerQuiesced[slot] = true
    if pState[slot] == pZombie && pParent[slot] >= 0 {
        if !pIsThread[slot] { signalRaiseSlot(pParent[slot], SIGCHLD) }
        wakeParent(of: slot)
    }
    processSlotStorageUnlock(daif)
}

/// `thread` is about to free its slot. Children it forked belong to its process, so
/// the group leader becomes their parent; otherwise their SIGCHLD would go to
/// whoever gets the slot next. The leader has not heard of one that has already ended.
/// If processKill removed the leader, its slot may belong to another process, and the
/// children go to the kernel.
private func processGiveChildrenToLeader(_ thread: Int) {
    let leader = processMemLeader(thread)
    while true {
        var orphan = -1
        let daif = processSlotStorageLock()
        let sameProcess = pState[leader] != pUnused && pTtbr0[leader] == pTtbr0[thread]
        for i in processSlotRange() where pState[i] != pUnused && pParent[i] == thread {
            if !sameProcess {
                orphan = i
                break
            }
            pParent[i] = leader
            if pState[i] == pZombie && pSchedulerQuiesced[i] {
                signalRaiseSlot(leader, SIGCHLD)
                wakeParent(of: i)
            }
        }
        processSlotStorageUnlock(daif)
        if orphan < 0 { return }
        processOrphanChild(orphan) // takes the lock itself
    }
}

private func wakeParent(of slot: Int) {
    let pp = pParent[slot]
    if pp >= 0 && pState[pp] == pBlocked && (pWait[pp] == slot || pWait[pp] == waitAny) {
        wakeBlockedProcess(pp)
    }
}

/// Reap a zombie slot: return its frames to the PMM and mark the slot unused.
/// The caller must already hold the exit status it needs (this clears nothing
/// but ownership). Safe because a zombie never runs again, so its address space
/// and kernel stack are quiescent; address_space_destroy switches off the
/// doomed TTBR0 first if it happens to be the one currently installed.
private func reapProcess(_ slot: Int) {
    if !processSlotValid(slot) { return }
    if !pSchedulerQuiesced[slot] {
        kpanic("reapProcess before scheduler quiescence")
    }
    if pTtbr0[slot] != 0 {
        address_space_destroy(pTtbr0[slot])
        pTtbr0[slot] = 0
    }
    // LA3: drop the base references of any shared-memory ring channels this
    // process created. address_space_destroy above already dropped this slot's
    // per-mapping references, so frames now free unless a peer still maps them.
    shmRingReapOwner(slot)
    ttyForgetSlot(slot)
    clearSignalFrameState(slot)
    processSignalClearAllPending(slot)
    if pKstack[slot] != 0 {
        var pa = pKstack[slot]
        for _ in 0..<kernelStackPages {
            pmmFreePage(pa)
            pa += PageAllocator.pageSize
        }
        pKstack[slot] = 0
    }
    // QW3: adopt this slot's children. A child that has ALREADY exited and is
    // quiesced is an orphan nobody will ever waitpid() — reap it directly here
    // rather than leak its zombie slot. Re-scan after every reap because reaping
    // a child can reparent (and recursively reap) its own descendants, mutating
    // pParent under us; the scan is bounded by the live-tree depth (<= slot capacity).
    //
    // Find one orphan under the storage lock, then drop the lock before the
    // recursive reap (reapProcess is not re-entrant on the storage lock and may
    // shrink). Reparent similarly holds the lock only for the table walk.
    var collected = true
    while collected {
        collected = false
        var orphan = -1
        let scanDaif = processSlotStorageLock()
        for i in processSlotRange()
        where pParent[i] == slot && pState[i] == pZombie && pSchedulerQuiesced[i] {
            orphan = i
            break
        }
        processSlotStorageUnlock(scanDaif)
        if orphan >= 0 {
            reapProcess(orphan)
            collected = true
        }
    }
    // Any still-live children become kernel orphans. Flag them so a later exit is
    // collected by the in-scheduler reaper (nobody waitpid()s a -1 parent).
    let reparentDaif = processSlotStorageLock()
    for i in processSlotRange() where pParent[i] == slot {
        pParent[i] = -1
        pReparentedOrphan[i] = true
    }
    // The state comes last and under the lock: from then on another CPU can claim the
    // slot, and nothing here may write to it any more.
    clearProcessSchedulerSlot(slot)
    pReparentedOrphan[slot] = false
    pState[slot] = pUnused
    // Return trailing empty segment pages to the PMM so a fork-bomb high-water
    // mark does not permanently pin kernel memory.
    processTryShrinkSlotStorageLocked()
    processSlotStorageUnlock(reparentDaif)
}

// Run the scheduler until `until()` is satisfied (e.g. a target is a zombie).
//
// The loop runs with IRQs masked so a timer tick can never preempt a switch-in
// (currentProc/pState are already updated for the target, but the switch is not
// yet complete). A process re-enables IRQs itself once it truly runs (eret to
// EL0, or irq_restore in yieldToScheduler). Only the idle wait briefly unmasks.
private func schedule(until done: () -> Bool) {
    let daif = irq_save()
    while !done() {
        let s = pickReady()
        if s < 0 {
            // Nothing runnable yet: sleep until an interrupt, then unmask so it can be
            // serviced (and possibly make something ready), and re-mask. Safe because
            // currentProc == -1 here — processOnTick is a no-op and no switch is
            // in flight.
            //
            // `wfi` runs with IRQs masked: a pending interrupt ends it all the same.
            // Unmasked, a reschedule interrupt could be taken just before the `wfi`,
            // which would then sleep on although work is queued.
            wfi()
            enable_irq()
            isb()
            disable_irq()
            continue
        }
        setCurrentProcessSlot(s)
        pState[s] = pRunning
        pSchedulerQuiesced[s] = false
        let cpu = UInt32(processSchedulerCpuIndex())
        recordProcessDispatch(s, on: cpu)
        // cpu_switch_context swaps registers only — install the process's
        // address space so its EL0 user VAs resolve when it eret's.
        address_space_switch(pTtbr0[s])
        recordProcessAddressSpaceActivation(s, on: cpu)
        smpRecordEl0SwitchForCurrentCpu()
        let schedulerContext = schedulerContextForCurrentCpu()
        cpu_switch_context(schedulerContext,
                           UnsafeMutableRawPointer(processContextPointer(s)))
        address_space_switch(mmu_kernel_ttbr0())
        if pState[s] == pZombie || pState[s] == pUnused { processLeftCpuForGood(s) }
        setCurrentProcessSlot(-1)
        // QW3: collect a runtime-orphaned zombie (reparented to the kernel when
        // its real parent was reaped) that no one will ever waitpid(). This is
        // gated to pReparentedOrphan so it never races an orchestrator that is
        // schedule(until:)-waiting on a top-level zombie it created with parent
        // -1 (those are NOT flagged and are reaped by the orchestrator).
        if pState[s] == pZombie && pSchedulerQuiesced[s]
           && pParent[s] == -1 && pReparentedOrphan[s] {
            reapProcess(s)
        }
    }
    irq_restore(daif)
}

/// Launch an ELF as a top-level process (child of the kernel) and run the
/// scheduler until it exits; reap it and return its exit code. `onStart` runs once
/// the process exists; a kernel that cannot create it panics instead.
func processRunElf(_ image: UInt, _ size: UInt, packed: UInt, packedLen: UInt, argc: Int,
                   onStart: () -> Void = {}) -> Int {
    let slot = createProcess(image, size, packed: packed, packedLen: packedLen, argc: argc, parent: -1)
    if slot < 0 {
        kpanic("createProcess failed")
    }
    onStart()
    schedule(until: { pState[slot] == pZombie && pSchedulerQuiesced[slot] })
    let code = pExit[slot]
    lastReapedKilled = pKilled[slot]
    reapProcess(slot)
    return code
}

/// Kernel-internal observability: number of process slots currently in use
/// (state != pUnused). Used by the QW3 orphan-reap self-test (no ABI surface).
func processLiveSlotCount() -> Int {
    var n = 0
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused { n += 1 }
    processSlotStorageUnlock(daif)
    return n
}

/// QW3 self-test driver: launch `image` as a top-level process (parent -1) that
/// forks a child and exits WITHOUT waiting (orphaning it), reap that parent —
/// which adopts the still-live child to the kernel and flags it an orphan — then
/// drive the scheduler until every user slot is free again, i.e. until the kernel
/// has collected the orphaned child's zombie. Returns false if the parent could
/// not be launched. Hangs (caught by the test driver's timeout) only if the
/// orphan is never collected — exactly the leak this milestone fixes.
func processOrphanReapRound(_ image: UInt, _ size: UInt,
                            packed: UInt, packedLen: UInt, argc: Int) -> Bool {
    let p = createProcess(image, size, packed: packed, packedLen: packedLen,
                          argc: argc, parent: -1)
    if p < 0 { return false }
    schedule(until: { pState[p] == pZombie && pSchedulerQuiesced[p] })
    reapProcess(p)
    schedule(until: { processLiveSlotCount() == 0 })
    return true
}

/// Run two top-level processes concurrently; return when both have exited.
func processRunPair(_ imageA: UInt, _ sizeA: UInt, _ pa: UInt, _ na: UInt, _ ca: Int,
                    _ imageB: UInt, _ sizeB: UInt, _ pb: UInt, _ nb: UInt, _ cb: Int) {
    let secondary = processFirstSecondarySchedulerCpu()
    if secondary != unassignedCpu {
        processStartSecondaryScheduler(cpu: secondary)
    }
    let a = createProcess(imageA, sizeA, packed: pa, packedLen: na, argc: ca,
                          parent: -1, inherit: .all, inheritSpecsVA: 0,
                          inheritSpecCount: 0, homeCpu: 0)
    let bHome = secondary == unassignedCpu ? UInt32(0) : secondary
    let b = createProcess(imageB, sizeB, packed: pb, packedLen: nb, argc: cb,
                          parent: -1, inherit: .all, inheritSpecsVA: 0,
                          inheritSpecCount: 0, homeCpu: bHome)
    if a < 0 || b < 0 {
        kpanic("createProcess (pair) failed")
    }
    schedule(until: { pState[a] == pZombie && pSchedulerQuiesced[a] &&
                      pState[b] == pZombie && pSchedulerQuiesced[b] })
    if secondary != unassignedCpu {
        processStopSecondaryScheduler(cpu: secondary)
    }
    captureLastPairDispatchTelemetry(a, b)
    reapProcess(a)
    reapProcess(b)
}

/// Run a bounded S5b placement batch under the restricted secondary EL0 gate.
func processRunS5bPlacementBatch(_ image: UInt, _ size: UInt,
                                 _ pa: UInt, _ na: UInt, _ ca: Int,
                                 _ pb: UInt, _ nb: UInt, _ cb: Int,
                                 _ pc: UInt, _ nc: UInt, _ cc: Int) {
    let secondary = processFirstSecondarySchedulerCpu()
    if secondary != unassignedCpu {
        processStartSecondaryScheduler(cpu: secondary)
    }
    let a = createProcess(image, size, packed: pa, packedLen: na, argc: ca,
                          parent: -1, inherit: .all, inheritSpecsVA: 0,
                          inheritSpecCount: 0, homeCpu: 0)
    let secondaryHome = secondary == unassignedCpu ? UInt32(0) : secondary
    let b = createProcess(image, size, packed: pb, packedLen: nb, argc: cb,
                          parent: -1, inherit: .all, inheritSpecsVA: 0,
                          inheritSpecCount: 0, homeCpu: secondaryHome)
    if a < 0 || b < 0 {
        kpanic("createProcess (S5b placement batch) failed")
    }
    schedule(until: { pState[a] == pZombie && pSchedulerQuiesced[a] &&
                      pState[b] == pZombie && pSchedulerQuiesced[b] })
    if secondary != unassignedCpu {
        processStopSecondaryScheduler(cpu: secondary)
    }
    let cHome: UInt32 = 0
    let c = createProcess(image, size, packed: pc, packedLen: nc, argc: cc,
                          parent: -1, inherit: .all, inheritSpecsVA: 0,
                          inheritSpecCount: 0, homeCpu: cHome)
    if c < 0 {
        kpanic("createProcess (S5b placement batch tail) failed")
    }
    schedule(until: { pState[c] == pZombie && pSchedulerQuiesced[c] })
    smpLoadBarrier()
    captureLastS5bBatchDispatchTelemetry(a, b, c)
    reapProcess(a)
    reapProcess(b)
    reapProcess(c)
}

/// Run repeated independent EL0 placement rounds through the restricted gate.
func processRunS5cPlacementStress(_ image: UInt, _ size: UInt,
                                  _ primaryPacked: UInt, _ primaryPackedLen: UInt, _ primaryArgc: Int,
                                  _ secondaryPacked: UInt, _ secondaryPackedLen: UInt, _ secondaryArgc: Int,
                                  _ tailPacked: UInt, _ tailPackedLen: UInt, _ tailArgc: Int) {
    let primary = currentCpuId()
    let secondary = processFirstSecondarySchedulerCpu()
    let secondaryHome = secondary == unassignedCpu ? primary : secondary

    if secondary != unassignedCpu {
        processStartSecondaryScheduler(cpu: secondary)
    }

    var rounds: UInt64 = 0
    var processCount: UInt64 = 0
    var primaryDispatchCount: UInt64 = 0
    var secondaryDispatchCount: UInt64 = 0
    var primaryCpuMask: UInt64 = 0
    var secondaryCpuMask: UInt64 = 0

    while rounds < s5cPlacementStressRounds {
        let a = createProcess(image, size, packed: primaryPacked,
                              packedLen: primaryPackedLen, argc: primaryArgc,
                              parent: -1, inherit: .all, inheritSpecsVA: 0,
                              inheritSpecCount: 0, homeCpu: primary)
        let b = createProcess(image, size, packed: secondaryPacked,
                              packedLen: secondaryPackedLen, argc: secondaryArgc,
                              parent: -1, inherit: .all, inheritSpecsVA: 0,
                              inheritSpecCount: 0, homeCpu: secondaryHome)
        if a < 0 || b < 0 {
            kpanic("createProcess (S5c placement stress) failed")
        }

        schedule(until: { pState[a] == pZombie && pSchedulerQuiesced[a] &&
                          pState[b] == pZombie && pSchedulerQuiesced[b] })
        smpLoadBarrier()
        primaryDispatchCount &+= pDispatchCount[a]
        secondaryDispatchCount &+= pDispatchCount[b]
        primaryCpuMask |= pDispatchCpuMask[a]
        secondaryCpuMask |= pDispatchCpuMask[b]
        processCount &+= 2
        reapProcess(a)
        reapProcess(b)
        rounds &+= 1
    }

    if secondary != unassignedCpu {
        processStopSecondaryScheduler(cpu: secondary)
    }

    var tails: UInt64 = 0
    while tails < s5cPlacementStressCpu0TailCount {
        let c = createProcess(image, size, packed: tailPacked,
                              packedLen: tailPackedLen, argc: tailArgc,
                              parent: -1, inherit: .all, inheritSpecsVA: 0,
                              inheritSpecCount: 0, homeCpu: primary)
        if c < 0 {
            kpanic("createProcess (S5c placement stress tail) failed")
        }
        schedule(until: { pState[c] == pZombie && pSchedulerQuiesced[c] })
        smpLoadBarrier()
        primaryDispatchCount &+= pDispatchCount[c]
        primaryCpuMask |= pDispatchCpuMask[c]
        processCount &+= 1
        reapProcess(c)
        tails &+= 1
    }

    captureLastS5cPlacementStressTelemetry(
        rounds: rounds,
        processCount: processCount,
        primaryDispatchCount: primaryDispatchCount,
        secondaryDispatchCount: secondaryDispatchCount,
        primaryCpuMask: primaryCpuMask,
        secondaryCpuMask: secondaryCpuMask,
        secondaryCpu: secondaryHome)
}

/// Run one independent EL0 process on each available scheduler CPU.
func processRunS5dFanout(_ image: UInt, _ size: UInt,
                         _ packed: UInt, _ packedLen: UInt, _ argc: Int) {
    let primary = currentCpuId()
    var idx = 0
    while idx < processSchedulerCpuSlots {
        s5dFanoutSlots[idx] = -1
        idx += 1
    }

    var startedSecondaryMask: UInt64 = 0
    var schedulerCpuMask = processCpuBit(primary)
    var processCount = 0

    let primarySlot = createProcess(image, size, packed: packed, packedLen: packedLen,
                                    argc: argc, parent: -1, inherit: .all,
                                    inheritSpecsVA: 0, inheritSpecCount: 0,
                                    homeCpu: primary)
    if primarySlot < 0 {
        kpanic("createProcess (S5d fanout primary) failed")
    }
    s5dFanoutSlots[processCount] = primarySlot
    processCount += 1

    var cpu: UInt32 = 1
    while cpu < processRunQueueCpuCount &&
          cpu < platform.cpuCount &&
          processCount < processSchedulerCpuSlots {
        if processValidSchedulerCpu(cpu) &&
           smpCpuOnline(cpu) &&
           smpPerCpuTimerTicks(cpu) != 0 {
            processStartSecondaryScheduler(cpu: cpu)
            let bit = processCpuBit(cpu)
            startedSecondaryMask |= bit
            schedulerCpuMask |= bit

            let slot = createProcess(image, size, packed: packed, packedLen: packedLen,
                                     argc: argc, parent: -1, inherit: .all,
                                     inheritSpecsVA: 0, inheritSpecCount: 0,
                                     homeCpu: cpu)
            if slot < 0 {
                kpanic("createProcess (S5d fanout secondary) failed")
            }
            s5dFanoutSlots[processCount] = slot
            processCount += 1
        }
        cpu += 1
    }

    schedule(until: {
        var slotIndex = 0
        while slotIndex < processCount {
            let slot = s5dFanoutSlots[slotIndex]
            if slot < 0 ||
               pState[slot] != pZombie ||
               !pSchedulerQuiesced[slot] {
                return false
            }
            slotIndex += 1
        }
        return true
    })

    cpu = 1
    while cpu < processRunQueueCpuCount && cpu < platform.cpuCount {
        let bit = processCpuBit(cpu)
        if (startedSecondaryMask & bit) != 0 {
            processStopSecondaryScheduler(cpu: cpu)
        }
        cpu += 1
    }

    smpLoadBarrier()
    var dispatchCpuMask: UInt64 = 0
    var secondaryCpuMask: UInt64 = 0
    var dispatchCount: UInt64 = 0
    var exactCpuMatchCount: UInt64 = 0
    idx = 0
    while idx < processCount {
        let slot = s5dFanoutSlots[idx]
        let home = pHomeCpu[slot]
        let homeMask = processCpuBit(home)
        if home != primary {
            secondaryCpuMask |= homeMask
        }
        dispatchCpuMask |= pDispatchCpuMask[slot]
        dispatchCount &+= pDispatchCount[slot]
        if pDispatchCpuMask[slot] == homeMask && pDispatchCount[slot] != 0 {
            exactCpuMatchCount &+= 1
        }
        idx += 1
    }
    captureLastS5dFanoutTelemetry(
        processCount: UInt64(processCount),
        schedulerCpuMask: schedulerCpuMask,
        dispatchCpuMask: dispatchCpuMask,
        secondaryCpuMask: secondaryCpuMask,
        dispatchCount: dispatchCount,
        exactCpuMatchCount: exactCpuMatchCount)

    idx = 0
    while idx < processCount {
        reapProcess(s5dFanoutSlots[idx])
        s5dFanoutSlots[idx] = -1
        idx += 1
    }
}

/// Run the native thread/futex demo while S5e places created threads on
/// secondary scheduler CPUs that share the same TTBR0 as the creator.
func processRunS5eThreadFanout(_ image: UInt, _ size: UInt,
                               _ packed: UInt, _ packedLen: UInt, _ argc: Int) -> Int {
    let primary = currentCpuId()
    var startedSecondaryMask: UInt64 = 0
    resetLastS5eThreadFanoutTelemetry()

    var cpu: UInt32 = 1
    while cpu < processRunQueueCpuCount && cpu < platform.cpuCount {
        if processValidSchedulerCpu(cpu) &&
           smpCpuOnline(cpu) &&
           smpPerCpuTimerTicks(cpu) != 0 {
            processStartSecondaryScheduler(cpu: cpu)
            startedSecondaryMask |= processCpuBit(cpu)
        }
        cpu += 1
    }

    s5eThreadPlacementActive = true
    let slot = createProcess(image, size, packed: packed, packedLen: packedLen,
                             argc: argc, parent: -1, inherit: .all,
                             inheritSpecsVA: 0, inheritSpecCount: 0,
                             homeCpu: primary)
    if slot < 0 {
        kpanic("createProcess (S5e thread fanout) failed")
    }

    schedule(until: { pState[slot] == pZombie && pSchedulerQuiesced[slot] })
    let code = pExit[slot]
    if code == 0 {
        // The parent observes worker completion through a futex before a worker
        // necessarily reaches SYS_exit and records S5e telemetry.
        schedule(until: { s5eThreadFanoutWorkersExited() })
    }

    cpu = 1
    while cpu < processRunQueueCpuCount && cpu < platform.cpuCount {
        let bit = processCpuBit(cpu)
        if (startedSecondaryMask & bit) != 0 {
            processStopSecondaryScheduler(cpu: cpu)
        }
        cpu += 1
    }

    smpLoadBarrier()
    s5eThreadPlacementActive = false
    captureLastS5eThreadFanoutTelemetry()
    lastReapedKilled = pKilled[slot]
    reapProcess(slot)
    return code
}

/// Exercise the default "run anywhere" placement policy under the restricted
/// S2h gate by creating a batch without explicit home CPUs.
func processRunS5fRunAnyPlacement(_ image: UInt, _ size: UInt,
                                  _ packed: UInt, _ packedLen: UInt, _ argc: Int) {
    let primary = currentCpuId()
    resetLastS5fRunAnyTelemetry()

    var startedSecondaryMask: UInt64 = 0
    var schedulerCpuMask = processCpuBit(primary)
    var cpu: UInt32 = 1
    while cpu < processRunQueueCpuCount && cpu < platform.cpuCount {
        if processValidSchedulerCpu(cpu) &&
           smpCpuOnline(cpu) &&
           smpPerCpuTimerTicks(cpu) != 0 {
            processStartSecondaryScheduler(cpu: cpu)
            let bit = processCpuBit(cpu)
            startedSecondaryMask |= bit
            schedulerCpuMask |= bit
        }
        cpu += 1
    }

    var processCount = Int(platform.cpuCount) + 2
    if processCount > processSlotCapacity() { processCount = processSlotCapacity() }
    if processCount < 1 { processCount = 1 }
    s5fRunAnyPlacementActive = true
    s5fNextPlacementCpu = primary

    var idx = 0
    while idx < processCount {
        let slot = createProcess(image, size, packed: packed, packedLen: packedLen,
                                 argc: argc, parent: -1, inherit: .all,
                                 inheritSpecsVA: 0, inheritSpecCount: 0,
                                 homeCpu: unassignedCpu)
        if slot < 0 {
            kpanic("createProcess (S5f run-any placement) failed")
        }
        s5fRunAnySlots[idx] = slot
        idx += 1
    }
    s5fRunAnyPlacementActive = false

    schedule(until: {
        var slotIndex = 0
        while slotIndex < processCount {
            let slot = s5fRunAnySlots[slotIndex]
            if slot < 0 ||
               pState[slot] != pZombie ||
               !pSchedulerQuiesced[slot] {
                return false
            }
            slotIndex += 1
        }
        return true
    })

    cpu = 1
    while cpu < processRunQueueCpuCount && cpu < platform.cpuCount {
        let bit = processCpuBit(cpu)
        if (startedSecondaryMask & bit) != 0 {
            processStopSecondaryScheduler(cpu: cpu)
        }
        cpu += 1
    }

    smpLoadBarrier()
    var dispatchCpuMask: UInt64 = 0
    var secondaryCpuMask: UInt64 = 0
    var dispatchCount: UInt64 = 0
    var exactCpuMatchCount: UInt64 = 0
    idx = 0
    while idx < processCount {
        let slot = s5fRunAnySlots[idx]
        let home = pHomeCpu[slot]
        let homeMask = processCpuBit(home)
        if home != primary {
            secondaryCpuMask |= homeMask
        }
        dispatchCpuMask |= pDispatchCpuMask[slot]
        dispatchCount &+= pDispatchCount[slot]
        if pDispatchCpuMask[slot] == homeMask && pDispatchCount[slot] != 0 {
            exactCpuMatchCount &+= 1
        }
        idx += 1
    }
    captureLastS5fRunAnyTelemetry(
        processCount: UInt64(processCount),
        schedulerCpuMask: schedulerCpuMask,
        dispatchCpuMask: dispatchCpuMask,
        secondaryCpuMask: secondaryCpuMask,
        dispatchCount: dispatchCount,
        exactCpuMatchCount: exactCpuMatchCount)

    var exitOkCount: UInt64 = 0
    idx = 0
    while idx < processCount {
        let slot = s5fRunAnySlots[idx]
        if slot >= 0 && pExit[slot] == 0 {
            exitOkCount &+= 1
        }
        reapProcess(slot)
        s5fRunAnySlots[idx] = -1
        idx += 1
    }
    lastS5fRunAnyExitOkCount = exitOkCount
}

func processLastS5fRunAnyExitOkCount() -> UInt64 { lastS5fRunAnyExitOkCount }
func processLastS5fRunAnyProcessCount() -> UInt64 { lastS5fRunAnyProcessCount }

/// S5g: permanently enable multi-CPU EL0. Starts every online secondary that
/// already has a timer heartbeat, then makes run-any the default placement for
/// new ready processes/threads. Idempotent. Returns the number of CPUs that can
/// schedule EL0 after enable (at least 1). Call only after the restricted S2h–S5f
/// demos have closed their temporary secondary run masks.
@discardableResult
func processEnableDefaultMultiCpuEl0() -> UInt32 {
    if processDefaultMultiCpuEl0 {
        var count: UInt32 = 1
        var cpu: UInt32 = 1
        while cpu < processRunQueueCpuCount && cpu < platform.cpuCount {
            if processCpuCanSchedule(cpu) { count &+= 1 }
            cpu += 1
        }
        return count
    }

    let primary = currentCpuId()
    var schedulerCount: UInt32 = 1
    var cpu: UInt32 = 1
    while cpu < processRunQueueCpuCount && cpu < platform.cpuCount {
        if processValidSchedulerCpu(cpu) &&
           smpCpuOnline(cpu) &&
           smpPerCpuTimerTicks(cpu) != 0 {
            processStartSecondaryScheduler(cpu: cpu)
            schedulerCount &+= 1
        }
        cpu += 1
    }
    s5fNextPlacementCpu = primary
    processDefaultMultiCpuEl0 = true
    smpStoreBarrier()
    return schedulerCount
}

func processDefaultMultiCpuEl0Enabled() -> Bool { processDefaultMultiCpuEl0 }

private func resetLastS5gDefaultPlacementTelemetry() {
    lastS5gDefaultPlacementTelemetryValid = false
    lastS5gDefaultPlacementProcessCount = 0
    lastS5gDefaultPlacementSchedulerCpuMask = 0
    lastS5gDefaultPlacementDispatchCpuMask = 0
    lastS5gDefaultPlacementSecondaryCpuMask = 0
    lastS5gDefaultPlacementDispatchCount = 0
    lastS5gDefaultPlacementExactCpuMatchCount = 0
    lastS5gDefaultPlacementPolicySelectionCount = 0
    let daif = processSlotStorageLock()
    for slot in processSlotRange() {
        s5gDefaultPlacementSlots[slot] = -1
    }
    processSlotStorageUnlock(daif)
}

/// S5g acceptance: secondary schedulers are permanently online; briefly open
/// the process-level run-any gate to place a coproc batch across CPUs (proving
/// secondaries still schedule EL0), then leave secondaries online for thread
/// workers. Permanent default placement remains threads-only so console/login
/// stay on CPU0.
func processRunS5gDefaultPlacementCheck(_ image: UInt, _ size: UInt,
                                        _ packed: UInt, _ packedLen: UInt, _ argc: Int) {
    let primary = currentCpuId()
    resetLastS5gDefaultPlacementTelemetry()
    if !processDefaultMultiCpuEl0 {
        kpanic("S5g default placement check requires processEnableDefaultMultiCpuEl0")
    }

    var schedulerCpuMask = processCpuBit(primary)
    var cpu: UInt32 = 1
    while cpu < processRunQueueCpuCount && cpu < platform.cpuCount {
        if processCpuCanSchedule(cpu) {
            schedulerCpuMask |= processCpuBit(cpu)
        }
        cpu += 1
    }

    // Policy selections are counted only while we create; snapshot the baseline
    // so the self-test can attribute selections to this check alone.
    let policyBaseline = lastS5fRunAnyPolicySelectionCount

    var processCount = Int(platform.cpuCount) + 2
    if processCount > processSlotCapacity() { processCount = processSlotCapacity() }
    if processCount < 1 { processCount = 1 }

    // Temporary process-level run-any over permanently-online secondaries.
    s5fRunAnyPlacementActive = true
    s5fNextPlacementCpu = primary
    var idx = 0
    while idx < processCount {
        let slot = createProcess(image, size, packed: packed, packedLen: packedLen,
                                 argc: argc, parent: -1, inherit: .all,
                                 inheritSpecsVA: 0, inheritSpecCount: 0,
                                 homeCpu: unassignedCpu)
        if slot < 0 {
            s5fRunAnyPlacementActive = false
            kpanic("createProcess (S5g default placement) failed")
        }
        s5gDefaultPlacementSlots[idx] = slot
        idx += 1
    }
    s5fRunAnyPlacementActive = false

    schedule(until: {
        var slotIndex = 0
        while slotIndex < processCount {
            let slot = s5gDefaultPlacementSlots[slotIndex]
            if slot < 0 ||
               pState[slot] != pZombie ||
               !pSchedulerQuiesced[slot] {
                return false
            }
            slotIndex += 1
        }
        return true
    })

    smpLoadBarrier()
    var dispatchCpuMask: UInt64 = 0
    var secondaryCpuMask: UInt64 = 0
    var dispatchCount: UInt64 = 0
    var exactCpuMatchCount: UInt64 = 0
    idx = 0
    while idx < processCount {
        let slot = s5gDefaultPlacementSlots[idx]
        let home = pHomeCpu[slot]
        let homeMask = processCpuBit(home)
        if home != primary {
            secondaryCpuMask |= homeMask
        }
        dispatchCpuMask |= pDispatchCpuMask[slot]
        dispatchCount &+= pDispatchCount[slot]
        if pDispatchCpuMask[slot] == homeMask && pDispatchCount[slot] != 0 {
            exactCpuMatchCount &+= 1
        }
        idx += 1
    }

    lastS5gDefaultPlacementProcessCount = UInt64(processCount)
    lastS5gDefaultPlacementSchedulerCpuMask = schedulerCpuMask
    lastS5gDefaultPlacementDispatchCpuMask = dispatchCpuMask
    lastS5gDefaultPlacementSecondaryCpuMask = secondaryCpuMask
    lastS5gDefaultPlacementDispatchCount = dispatchCount
    lastS5gDefaultPlacementExactCpuMatchCount = exactCpuMatchCount
    lastS5gDefaultPlacementPolicySelectionCount =
        lastS5fRunAnyPolicySelectionCount &- policyBaseline
    lastS5gDefaultPlacementTelemetryValid = true

    idx = 0
    while idx < processCount {
        let slot = s5gDefaultPlacementSlots[idx]
        if slot >= 0 { reapProcess(slot) }
        s5gDefaultPlacementSlots[idx] = -1
        idx += 1
    }
}

private func processS5gDefaultPlacementFail(_ code: UInt64) -> Bool {
    uartPuts("S5g default placement fail ")
    uartPutUInt(code)
    uartPuts("\n")
    return false
}

/// S5g self-test: permanent default multi-CPU is on, secondaries stay online,
/// and the default-placement check (no s5f gate flag) covered the scheduler set.
func processS5gDefaultPlacementSelfTest() -> Bool {
    let primary = currentCpuId()
    if primary != 0 || !processValidSchedulerCpu(primary) {
        return processS5gDefaultPlacementFail(1)
    }
    if !processDefaultMultiCpuEl0 {
        return processS5gDefaultPlacementFail(2)
    }
    if !lastS5gDefaultPlacementTelemetryValid {
        return processS5gDefaultPlacementFail(3)
    }
    if lastS5gDefaultPlacementProcessCount == 0 ||
       lastS5gDefaultPlacementPolicySelectionCount != lastS5gDefaultPlacementProcessCount {
        return processS5gDefaultPlacementFail(4)
    }
    let primaryMask = processCpuBit(primary)
    if (lastS5gDefaultPlacementSchedulerCpuMask & primaryMask) == 0 {
        return processS5gDefaultPlacementFail(5)
    }
    if lastS5gDefaultPlacementDispatchCpuMask != lastS5gDefaultPlacementSchedulerCpuMask {
        return processS5gDefaultPlacementFail(6)
    }
    if lastS5gDefaultPlacementExactCpuMatchCount != lastS5gDefaultPlacementProcessCount {
        return processS5gDefaultPlacementFail(7)
    }
    if lastS5gDefaultPlacementDispatchCount < lastS5gDefaultPlacementProcessCount {
        return processS5gDefaultPlacementFail(8)
    }
    if platform.cpuCount > 1 {
        if lastS5gDefaultPlacementSecondaryCpuMask == 0 {
            return processS5gDefaultPlacementFail(9)
        }
        if (lastS5gDefaultPlacementSecondaryCpuMask & primaryMask) != 0 {
            return processS5gDefaultPlacementFail(10)
        }
        // Secondaries must remain online after the check (permanent ungate).
        if (processSecondaryRunMask() & lastS5gDefaultPlacementSecondaryCpuMask) !=
           lastS5gDefaultPlacementSecondaryCpuMask {
            return processS5gDefaultPlacementFail(11)
        }
        if (processSecondaryActiveMask() & lastS5gDefaultPlacementSecondaryCpuMask) !=
           lastS5gDefaultPlacementSecondaryCpuMask {
            return processS5gDefaultPlacementFail(12)
        }
    } else if lastS5gDefaultPlacementSecondaryCpuMask != 0 ||
              lastS5gDefaultPlacementDispatchCpuMask != primaryMask {
        return processS5gDefaultPlacementFail(13)
    }

    var expectedCount: UInt64 = 0
    var cpu: UInt32 = 0
    while cpu < processRunQueueCpuCount {
        let idx = Int(cpu)
        let bit = processCpuBit(cpu)
        // The secondaries are live here, unlike in the S5c-S5f checks, and an idle
        // one takes its queue lock on every tick. Only a lock that stays held is wrong.
        if !withUnsafeMutablePointer(to: &processRunQueueSpinLocks[idx], { spinLockSeenFree($0) }) {
            return processS5gDefaultPlacementFail(14)
        }
        if processRunQueueHead[idx] != noProcessSlot ||
           processRunQueueTail[idx] != noProcessSlot ||
           !smpPerCpuProcessRunQueueIdle(cpu) {
            return processS5gDefaultPlacementFail(15)
        }
        if (lastS5gDefaultPlacementSchedulerCpuMask & bit) != 0 {
            expectedCount &+= 1
            if cpu >= platform.cpuCount || !processValidSchedulerCpu(cpu) {
                return processS5gDefaultPlacementFail(16)
            }
            if cpu != primary && (!smpCpuOnline(cpu) || !processCpuCanSchedule(cpu)) {
                return processS5gDefaultPlacementFail(17)
            }
        } else if cpu >= platform.cpuCount && processDispatchTelemetryCount[idx] != 0 {
            return processS5gDefaultPlacementFail(18)
        }
        cpu += 1
    }
    if expectedCount == 0 || expectedCount > lastS5gDefaultPlacementProcessCount {
        return processS5gDefaultPlacementFail(19)
    }
    return true
}

/// The parent of `child` will not reap it. Whoever sees it exit has to: the scheduler
/// if it is still running, this call if it has just finished.
private func processOrphanChild(_ child: Int) {
    let daif = processSlotStorageLock()
    let exited = pState[child] == pZombie && pSchedulerQuiesced[child]
    if !exited {
        pParent[child] = -1
        pReparentedOrphan[child] = true
    }
    processSlotStorageUnlock(daif)
    if exited { reapProcess(child) }
}

private func processSpawnChildWithInheritance(_ image: UInt, _ size: UInt, packed: UInt,
                                              packedLen: UInt, argc: Int,
                                              inherit: HandleInheritance,
                                              specsVA: UInt = 0, specCount: UInt = 0,
                                              setuid: Bool = false, setuidOwner: UInt32 = 0) -> Int {
    let parent = currentProcessSlot()
    guard parent >= 0 else { return Errno.invalid.code }
    let valid = vfsValidateHandleInheritance(parent: parent, inherit: inherit,
                                             specsVA: specsVA, specCount: specCount)
    if valid < 0 { return valid }
    let child = createProcess(image, size, packed: packed, packedLen: packedLen, argc: argc,
                              parent: parent, inherit: inherit,
                              inheritSpecsVA: specsVA, inheritSpecCount: specCount)
    if child < 0 { return Errno.again.code } // EAGAIN
    // setuid-on-exec for the spawn path: the child inherited the parent's context
    // in createProcess; elevate it to the file owner with the invoker preserved
    // as the real identity (mirrors the execve path in processExec).
    if setuid {
        pSecurity[child] = securityApplySetuid(pSecurity[child], owner: setuidOwner)
    }
    // A signal for the parent wakes it early. It has to keep waiting: only the
    // parent can reap this child, and the signal is delivered on the way out. The
    // exception is a thread whose process is being terminated: that waits for the
    // thread, so the child is left to the kernel instead.
    while true {
        // Checking and going to sleep are one step under the lock, as in waitpid.
        let daif = processSlotStorageLock()
        let ended = pState[child] == pZombie && pSchedulerQuiesced[child]
        let sleep = !ended && !processSignalIsPending(parent, SIGKILL)
        pWait[parent] = sleep ? child : waitNone
        if sleep { pState[parent] = pBlocked }
        processSlotStorageUnlock(daif)
        if ended { break }
        if !sleep {
            processOrphanChild(child)
            return Errno.intr.code
        }
        yieldToScheduler() // scheduler runs the child; we resume once it exits
    }
    let code = pExit[child]
    reapProcess(child)
    return code
}

/// spawn(path) child: create it with stdio only, block until it exits, return its exit status.
func processSpawnChild(_ image: UInt, _ size: UInt, packed: UInt, packedLen: UInt, argc: Int,
                       setuid: Bool = false, setuidOwner: UInt32 = 0) -> Int {
    return processSpawnChildWithInheritance(image, size, packed: packed, packedLen: packedLen,
                                            argc: argc, inherit: .stdioOnly,
                                            setuid: setuid, setuidOwner: setuidOwner)
}

/// spawn_handles(path) child: start from an empty handle table and inherit exactly
/// the caller-provided HandleSpec vector.
func processSpawnChildWithHandles(_ image: UInt, _ size: UInt, packed: UInt, packedLen: UInt,
                                  argc: Int, specsVA: UInt, specCount: UInt,
                                  setuid: Bool = false, setuidOwner: UInt32 = 0) -> Int {
    return processSpawnChildWithInheritance(image, size, packed: packed, packedLen: packedLen,
                                            argc: argc, inherit: .explicit,
                                            specsVA: specsVA, specCount: specCount,
                                            setuid: setuid, setuidOwner: setuidOwner)
}

/// spawn_handles_async(path) child (LA1): like processSpawnChildWithHandles but
/// it does NOT block the caller or reap the child — createProcess already marks
/// the child runnable, so we just return its pid immediately. A persistent
/// supervisor uses this to keep running (driving the child over IPC, then
/// reaping it with waitpid) instead of blocking inside the spawn.
func processSpawnChildWithHandlesAsync(_ image: UInt, _ size: UInt, packed: UInt, packedLen: UInt,
                                       argc: Int, specsVA: UInt, specCount: UInt,
                                       setuid: Bool = false, setuidOwner: UInt32 = 0) -> Int {
    let parent = currentProcessSlot()
    guard parent >= 0 else { return Errno.invalid.code }
    let valid = vfsValidateHandleInheritance(parent: parent, inherit: .explicit,
                                             specsVA: specsVA, specCount: specCount)
    if valid < 0 { return valid }
    let child = createProcess(image, size, packed: packed, packedLen: packedLen, argc: argc,
                              parent: parent, inherit: .explicit,
                              inheritSpecsVA: specsVA, inheritSpecCount: specCount)
    if child < 0 { return Errno.again.code } // EAGAIN
    if setuid {
        pSecurity[child] = securityApplySetuid(pSecurity[child], owner: setuidOwner)
    }
    return child + 1 // pid (mirrors processCurrentPid / processWaitpid's slot+1 convention)
}

/// C6b: spawn a child INTO a target cell. Like processSpawnChildWithHandlesAsync
/// (explicit handle inheritance, non-blocking, returns the child pid), but after the
/// child inherits the parent's security context it is RE-TAGGED into `cellRaw` so
/// every page/handle/CPU-tick it accrues charges to that CellId's accounting domain
/// instead of the parent's (globalCell). The caller already proved authority by
/// holding the cell control handle (vfsCellResolveForSpawn in the syscall layer);
/// this function trusts the validated raw. setuid-on-cell-spawn is intentionally not
/// offered — a cell launch is an explicit, non-elevating supervisor action.
func processSpawnIntoCellAsync(_ cellRaw: UInt32, _ image: UInt, _ size: UInt,
                               packed: UInt, packedLen: UInt, argc: Int,
                               specsVA: UInt, specCount: UInt) -> Int {
    let parent = currentProcessSlot()
    guard parent >= 0 else { return Errno.invalid.code }
    let valid = vfsValidateHandleInheritance(parent: parent, inherit: .explicit,
                                             specsVA: specsVA, specCount: specCount)
    if valid < 0 { return valid }
    // C6d: hard resident-page cap. Refuse a new member once the cell's aggregate
    // resident pages have reached the ceiling. This is a pre-allocation guard (the
    // child is never created), so it has no teardown path and no SMP teardown race;
    // the ceiling is soft to within one member's footprint.
    let cap = vfsCellPageCap(cellRaw: cellRaw)
    if cap > 0 && processCellResidentPages(cellRaw) >= cap { return Errno.noMem.code } // ENOMEM
    let child = createProcess(image, size, packed: packed, packedLen: packedLen, argc: argc,
                              parent: parent, inherit: .explicit,
                              inheritSpecsVA: specsVA, inheritSpecCount: specCount)
    if child < 0 { return Errno.again.code } // EAGAIN
    var childSec = pSecurity[child]
    childSec.cell = CellId(raw: cellRaw)
    pSecurity[child] = childSec
    // C6c: confine the child to the cell's VFS namespace root (no-op for an
    // unconfined cell). Done after createProcess seeded the child's inherited VFS
    // state, so this overrides the inherited (unconfined) root.
    vfsApplyCellNamespace(slot: child, cellRaw: cellRaw)
    return child + 1 // pid (slot+1 convention)
}

func processCurrentPid() -> Int {
    let current = currentProcessSlot()
    return current >= 0 ? current + 1 : 0
}

func processYieldForIO() {
    let current = currentProcessSlot()
    if current < 0 { return }
    markProcessReadyOnHomeCpu(current)
    yieldToScheduler()
}

/// Sleep inside a blocking syscall until the next tick or console input. For waits that
/// no other process ends: a socket (the NIC is polled) and the console. The caller checks
/// its condition again afterwards, in a loop.
///
/// The process really blocks. Executing `wfi` here instead would keep it the running
/// process, and everything else on this CPU would stand still until the next tick.
func processWaitForTick() {
    let me = currentProcessSlot()
    if me < 0 { wfi(); return } // kernel code during boot
    pWakeTick[me] = systemTicks + 1
    pState[me] = pBlocked
    yieldToScheduler()
    pWakeTick[me] = 0
}

/// Console input has arrived (called from the IRQ handler after the EOI): end every
/// one-tick sleep now, so that a reader does not notice its input a tick late.
func processOnConsoleInput() {
    let daif = processSlotStorageLock()
    for i in processSlotRange()
    where pState[i] == pBlocked && pWakeTick[i] != 0 && pWakeTick[i] <= systemTicks + 1 {
        wakeBlockedProcess(i)
    }
    processSlotStorageUnlock(daif)
}

/// fork(): COW-clone the current process. The child gets a cloned address space
/// whose user pages initially share frames with the parent, plus a copy of the
/// parent's trap frame with x0=0, so it "returns from fork()" into EL0 at the
/// same point seeing 0; the parent gets the child pid.
func processFork(_ frame: UnsafeMutablePointer<UInt>) -> Int {
    let parent = currentProcessSlot()
    guard parent >= 0 else { return Errno.again.code }
    let child = allocSlot()
    if child < 0 { return Errno.again.code } // EAGAIN
    var created = false
    defer { if !created { releaseSlot(child) } }

    // The page tables and what describes them have to be copied in one go, and from the
    // leader: a thread that forks has only stale copies of the break and the VMAs.
    let leader = processMemLeader(parent)
    let memDaif = processAddressSpaceLock(leader)
    var childTtbr0: UInt = 0
    if anonVmasCopy(child, leader) {
        childTtbr0 = addressSpaceCloneForActiveCpuMask(pTtbr0[leader],
                                                       processAddressSpaceActiveCpuMaskForSlot(leader))
    }
    // The COW clone preserves every mapped user page (including mmap'd regions),
    // so the child inherits the parent's mmap cursor verbatim.
    pBrk[child] = pBrk[leader]
    pMmapTop[child] = pMmapTop[leader]
    fileVmasCopy(child, leader)
    let residentPages = pResPages[leader]
    processAddressSpaceUnlock(leader, memDaif)
    if childTtbr0 == 0 { return Errno.noMem.code } // ENOMEM

    let kstack = pmmAllocPages(kernelStackPages)
    if kstack == 0 { address_space_destroy(childTtbr0); return Errno.noMem.code }
    let kstackTop = kstack + UInt(kernelStackPages) * PageAllocator.pageSize

    // Copy the parent's full lower-EL trap frame, including FP/SIMD state, to
    // the top of the child kstack.
    let childFrameAddr = kstackTop - UInt(trapFrameBytes)
    let childFrame = UnsafeMutablePointer<UInt>(bitPattern: childFrameAddr)!
    for i in 0..<trapFrameWords { childFrame[i] = frame[i] }
    childFrame[0] = 0 // child's fork() returns 0

    let ctx = processContextPointer(child)
    ctx.pointee = CPUContext()
    ctx.pointee.sp = UInt64(childFrameAddr)
    ctx.pointee.lr = UInt64(trap_return_addr())

    pParent[child] = parent
    pTtbr0[child] = childTtbr0
    pKstack[child] = kstack
    pExit[child] = 0
    pKilled[child] = false
    pThreadFatalSignal[child] = 0
    pWait[child] = waitNone
    pThreadLeader[child] = child // fork creates a new address space: own arena
    pIsThread[child] = false
    clearSignalFrameState(child)
    processSignalClearAllPending(child) // POSIX: pending signals are not inherited
    processSignalInheritMask(from: parent, to: child)
    processSignalCopyDispositions(from: parent, to: child)
    pCpuTicks[child] = 0
    pStartTick[child] = systemTicks
    // The clone preserves the logical mapped footprint; physical frames are copied
    // lazily on write.
    pResPages[child] = residentPages
    pWakeTick[child] = 0
    pReparentedOrphan[child] = false
    copyProcessName(from: parent, to: child)
    copyProcessSecurity(from: parent, to: child)
    if !vfsProcessInit(slot: child, parent: parent) {
        address_space_destroy(childTtbr0)
        freeKernelStackPages(kstack)
        pTtbr0[child] = 0
        pKstack[child] = 0
        pReparentedOrphan[child] = false
        pRunNext[child] = noProcessSlot
        pRunQueued[child] = false
        fileVmasClear(child)
        anonVmasClear(child)
        clearSignalFrameState(child)
        processSignalClearAllPending(child)
        return Errno.noMem.code
    }
    created = true
    markProcessReadyOnHomeCpu(child)
    return child + 1 // pid
}

/// thread_create(entryVA, argVA, stackTopVA): spawn a new EL0 thread that SHARES
/// the current process's address space (same TTBR0, hence the same code, data,
/// and heap), runs `entry(arg)` on the caller-supplied user stack, and is
/// schedulable alongside its siblings. This is "fork without copying the address
/// space", plus an explicit entry point and stack — the kernel primitive a
/// userland threading runtime is built on. Returns the new thread's pid, or a
/// negative errno. The shared address space is never torn down here; it outlives
/// every thread (page reclamation is a global follow-up, as for processes).
func processThreadCreate(entryVA: UInt, argVA: UInt, stackTopVA: UInt) -> Int {
    let creator = currentProcessSlot()
    guard creator >= 0 else { return Errno.invalid.code } // EINVAL: no active process
    // The entry PC and the top of the thread's stack must be valid user VAs in
    // the (shared) address space; reject obvious garbage early.
    if userReadableBuffer(entryVA, 4) == nil { return Errno.fault.code } // EFAULT
    // The stack grows down from stackTopVA; require the word just below the top
    // to be a writable user VA in the shared space.
    if stackTopVA < 16 || userWritableBuffer(stackTopVA - 16, 16) == nil { return Errno.fault.code }

    let slot = allocSlot()
    if slot < 0 { return Errno.again.code } // EAGAIN: process table full
    var created = false
    defer { if !created { releaseSlot(slot) } }
    if !anonVmasCopy(slot, creator) { return Errno.noMem.code }

    let kstack = pmmAllocPages(kernelStackPages)
    if kstack == 0 { return Errno.noMem.code } // ENOMEM
    let kstackTop = kstack + UInt(kernelStackPages) * PageAllocator.pageSize

    // Craft a first-run context that lands in user_thread_launch_arg, which
    // installs the shared TTBR0 and eret's to entry(arg) on the given stack.
    let ctx = processContextPointer(slot)
    ctx.pointee = CPUContext()
    ctx.pointee.x19 = UInt64(entryVA)             // entry PC
    ctx.pointee.x20 = UInt64(stackTopVA)          // SP_EL0
    ctx.pointee.x21 = UInt64(pTtbr0[creator])     // shared address space
    ctx.pointee.x22 = UInt64(argVA)               // entry argument (x0)
    ctx.pointee.lr = UInt64(user_thread_launch_arg_addr())
    ctx.pointee.sp = UInt64(kstackTop)

    // Parent is the creator's parent so the thread is a sibling, not a child:
    // it must not be reapable by the creator's waitpid (threads join via futex).
    pParent[slot] = pParent[creator]
    pTtbr0[slot] = pTtbr0[creator] // SHARED — not a clone
    pExit[slot] = 0
    pKilled[slot] = false
    pThreadFatalSignal[slot] = 0
    pWait[slot] = waitNone
    pBrk[slot] = pBrk[creator]
    // A thread SHARES the creator's address space, so it must share ONE mmap
    // arena: point at the creator's group leader. Memory syscalls resolve through
    // processMemLeader(), so threads carve from a single cursor under an IRQ-off
    // critical section. (A per-thread copy handed out overlapping regions in the
    // shared TTBR0 → memory corruption / intermittent V8-init SIGSEGV.) The
    // per-slot copies below are vestigial for a thread — every access routes to
    // the leader — but harmless; kept to avoid disturbing the fork path.
    pThreadLeader[slot] = processMemLeader(creator)
    pMmapTop[slot] = pMmapTop[creator]
    fileVmasCopy(slot, creator)
    pIsThread[slot] = true
    clearSignalFrameState(slot)
    processSignalClearAllPending(slot)
    processSignalInheritMask(from: creator, to: slot)
    pWakeTick[slot] = 0
    pReparentedOrphan[slot] = false
    pHomeCpu[slot] = unassignedCpu
    pRunNext[slot] = noProcessSlot
    pRunQueued[slot] = false
    pLastDispatchCpu[slot] = unassignedCpu
    pDispatchCount[slot] = 0
    pDispatchCpuMask[slot] = 0
    pAddressSpaceCpuMask[slot] = 0
    pThreadCpuMask[slot] = 0
    copyProcessName(from: creator, to: slot)
    copyProcessSecurity(from: creator, to: slot)
    // rt-a: a thread SHARES the creator's fd table, cwd, and confinement (POSIX
    // threads share descriptors). vfsThreadAttach aliases this slot to the
    // creator's VFS group instead of snapshotting a private copy — so an fd one
    // thread opens (e.g. libuv's async-wake eventfd) is visible to all of them.
    // A private snapshot diverged: a wakeup written by one thread never reached
    // the fd another polled, deadlocking multithreaded runtimes (node -e).
    vfsThreadAttach(slot: slot, leader: creator)
    let home: UInt32
    if s5eThreadPlacementActive {
        home = processNextS5eThreadHomeCpu()
        recordS5eThreadCreate(creator: creator, slot: slot, homeCpu: home)
    } else if processDefaultMultiCpuEl0 {
        // S5g: fan worker threads across permanently-online secondaries so
        // multi-thread pools (LM2 matmul) can use every core. Explicit S5e
        // placement above still wins for the boot demo.
        home = processNextS5fRunAnyHomeCpu()
    } else {
        home = processHomeCpuForNewReadySlot(slot)
    }
    // Before the thread can run: from here on, every page-table change flushes that CPU.
    // The lock lets a change that did not see the bit finish first. The thread then finds
    // the new entries, because the switch to it empties the TLB of its CPU.
    let leader = pThreadLeader[slot]
    let memDaif = processAddressSpaceLock(leader)
    pThreadCpuMask[leader] |= UInt64(1) << UInt64(home)
    processAddressSpaceUnlock(leader, memDaif)
    created = true
    markProcessReady(slot, cpu: home)
    return slot + 1 // thread id (a pid in the shared table)
}

/// FUTEX_WAIT backend: block the current thread until a FUTEX_WAKE marks it
/// ready again. Mirrors processYieldForIO but parks in pBlocked (it must not be
/// rescheduled until explicitly woken). Returns once rescheduled.
func processPrepareBlockOnFutex() -> Bool {
    let me = currentProcessSlot()
    if me < 0 { return false }
    pState[me] = pBlocked
    return true
}

func processYieldAfterPreparedFutexBlock() {
    yieldToScheduler()
}

/// FUTEX_WAKE backend: mark a futex-blocked thread runnable again.
func processWakeFromFutex(_ slot: Int) {
    wakeBlockedProcess(slot)
}

/// nanosleep(seconds, nanos): block the current process until at least the
/// requested time has elapsed, yielding the CPU meanwhile. The deadline is
/// recorded in systemTicks and the per-tick wake scan (processOnTick) marks the
/// process ready once it passes. Resolution is one timer tick (1/timerHz s), so
/// a sub-tick request still parks for one tick. Returns 0, or -EINTR when a
/// signal ended the sleep early.
func processNanosleep(seconds: UInt, nanos: UInt) -> Int {
    let me = currentProcessSlot()
    guard me >= 0 else { return Errno.invalid.code } // EINVAL: no active process
    let hz = UInt64(timerHz)
    var ticks = UInt64(seconds) &* hz &+ (UInt64(nanos) &* hz) / 1_000_000_000
    if ticks == 0 {
        if seconds == 0 && nanos == 0 { return 0 } // nothing requested
        ticks = 1 // round a sub-tick request up to one tick (≥ one yield)
    }
    let deadline = systemTicks + ticks
    var result = 0
    while systemTicks < deadline {
        if signalPendingForCurrent() { result = Errno.intr.code; break }
        pWakeTick[me] = deadline
        pState[me] = pBlocked
        yieldToScheduler()
    }
    pWakeTick[me] = 0
    return result
}

/// waitpid option: return 0 instead of blocking. The other options are ignored;
/// WUNTRACED asks for stopped children, and processes here do not stop.
private let waitNoHang: UInt32 = 1

/// waitpid(pid, *status, opts): reap a (matching) zombie child, blocking until
/// one is available. Returns the child pid, 0 if WNOHANG is set and no matching
/// child has exited, -10 (ECHILD) if there is no such child, or -4 (EINTR) when a
/// signal arrives first.
func processWaitpid(_ pid: Int, _ statusVA: UInt, _ options: UInt32) -> Int {
    let parent = currentProcessSlot()
    guard parent >= 0 else { return Errno.child.code }
    if statusVA != 0 && userWritableBuffer(statusVA, 4) == nil { return Errno.invalid.code }
    let wantSlot = pid > 0 ? pid - 1 : waitAny

    while true {
        var found = -1
        var live = 0
        // Storage lock only for the table walk — never across reap or yield
        // (reapProcess takes the same lock; yield re-enters the scheduler).
        let scanDaif = processSlotStorageLock()
        for i in processSlotRange() where pState[i] != pUnused && pParent[i] == parent {
            if wantSlot != waitAny && i != wantSlot { continue }
            live += 1
            if pState[i] == pZombie && pSchedulerQuiesced[i] { found = i; break }
        }
        // Go to sleep under the same lock, or a child that ends right after the
        // scan would find nobody to wake.
        let sleep = found < 0 && live > 0 && options & waitNoHang == 0 && !signalPendingForCurrent()
        pWait[parent] = sleep ? wantSlot : waitNone
        if sleep { pState[parent] = pBlocked }
        processSlotStorageUnlock(scanDaif)
        if found >= 0 {
            let code = pExit[found]
            let killed = pKilled[found]
            reapProcess(found)
            if statusVA != 0, let sp = userWritableBuffer(statusVA, 4) {
                // WEXITSTATUS = (s >> 8) & 0xff; signal in low 7 bits.
                let s: Int32 = killed ? Int32(code - 128) : Int32((code & 0xff) << 8)
                UnsafeMutableRawPointer(sp).storeBytes(of: s, as: Int32.self)
            }
            return found + 1
        }
        if live == 0 { return Errno.child.code } // ECHILD
        if options & waitNoHang != 0 { return 0 }
        if !sleep { return Errno.intr.code }
        yieldToScheduler()
    }
}

/// POSIX-shaped kill(pid, sig) subset for process lifecycle control.
///
/// Supported now: positive PIDs, signal 0 existence probes, and default/ignored
/// termination signals. Current-process custom handlers are delivered on syscall
/// return through a kernel-built user signal frame and a userspace sigreturn
/// trampoline. A signal another process catches or blocks is only marked pending
/// there. Process groups are future work.
func processInstallSignalFrame(sig: Int, handler: UInt, restorer: UInt,
                               frame: UnsafeMutablePointer<UInt>) -> Bool {
    let me = currentProcessSlot()
    if !processSlotValid(me) { return false }
    if processSignalHandlerRunning(me, userSP: frame[trapFrameSPIndex]) { return false }
    if handler == SIG_DFL || handler == SIG_IGN || restorer == 0 { return false }

    let oldSP = frame[trapFrameSPIndex]
    if oldSP < UInt(signalFrameBytes) { return false }
    let newSP = (oldSP - UInt(signalFrameBytes)) & ~UInt(15)
    guard let dst = userWritableBuffer(newSP, UInt(signalFrameBytes)) else { return false }

    let words = UnsafeMutableRawPointer(dst).bindMemory(to: UInt.self,
                                                        capacity: signalFrameWords)
    words[0] = signalFrameMagic
    words[1] = UInt(sig)
    var i = 0
    while i < trapFrameWords {
        words[signalFrameHeaderWords + i] = frame[i]
        i += 1
    }

    pSignalFrameActive[me] = true
    pSignalFrameSP[me] = newSP
    let suspended = pSignalSuspendMask[me]
    pSignalFrameMask[me] = suspended == noSignalMask ? processSignalBlockedBits(me) : suspended
    pSignalSuspendMask[me] = noSignalMask

    frame[0] = UInt(sig)               // handler(int signo)
    frame[30] = restorer               // LR: userspace sigreturn trampoline
    frame[trapFrameSPIndex] = newSP
    frame[trapFrameELRIndex] = handler
    frame[trapFrameSPSRIndex] = 0
    return true
}

/// sigreturn: load the registers saved by processInstallSignalFrame back into the
/// trap frame. They were in user memory, so the process may have changed them.
/// Anything it could not set at EL0 by itself is replaced or refused here.
func processSignalReturn(_ frame: UnsafeMutablePointer<UInt>) {
    let me = currentProcessSlot()
    guard processSlotValid(me) && pSignalFrameActive[me] else {
        processTerminateBySignal(SIGSEGV)
    }

    let sp = pSignalFrameSP[me]
    guard let src = userReadableBuffer(sp, UInt(signalFrameBytes)) else {
        processTerminateBySignal(SIGSEGV)
    }
    let words = UnsafeRawPointer(src).bindMemory(to: UInt.self,
                                                 capacity: signalFrameWords)
    guard words[0] == signalFrameMagic else {
        processTerminateBySignal(SIGSEGV)
    }

    var i = 0
    while i < trapFrameWords {
        frame[i] = words[signalFrameHeaderWords + i]
        i += 1
    }
    // Check the kernel's copy: another thread can still write to the user's one.
    frame[trapFrameSPSRIndex] = userModeSPSR(frame[trapFrameSPSRIndex])
    guard userAddressIsValid(frame[trapFrameELRIndex]),
          userStackPointerIsValid(frame[trapFrameSPIndex]) else {
        processTerminateBySignal(SIGSEGV)
    }
    processSignalSetBlockedBits(me, pSignalFrameMask[me])
    clearSignalFrameState(me)
}

func processKill(_ pid: Int, _ sig: Int) -> Int {
    if !signalIsValid(sig) && sig != 0 { return Errno.invalid.code } // EINVAL
    if pid <= 0 { return Errno.invalid.code } // process groups are not modeled yet
    var slot = pid - 1
    if !processSlotValid(slot) || pState[slot] == pUnused { return Errno.srch.code } // ESRCH
    if sig == 0 { return 0 }

    // Blocked, ignored or caught: the target handles it in its own context. A slot is
    // only given away under the lock, so the signal cannot reach a later owner of it.
    let daif = processSlotStorageLock()
    if pState[slot] == pUnused {
        processSlotStorageUnlock(daif)
        return Errno.srch.code
    }
    let handler = processSignalHandler(slot, sig)
    let caught = handler != SIG_DFL && processSignalRestorer(slot, sig) != 0
    if caught || signalIsIgnored(sig, by: handler) || processSignalIsBlocked(slot, sig) {
        signalRaiseSlot(slot, sig)
        processSlotStorageUnlock(daif)
        return 0
    }
    if pState[slot] == pZombie {
        processSlotStorageUnlock(daif)
        return 0
    }
    // Everything else ends the whole process, and the id of a thread stands for it.
    //
    // The parent frees the address space as soon as the leader is a zombie, but the
    // other threads may be running in it. So the leader has to end the process itself:
    // it stops them first.
    slot = processMemLeader(slot)
    let ownProcess = slot == processMemLeader(currentProcessSlot())
    let hasThreads = !ownProcess && processHasLiveThreadsLocked(slot)
    if hasThreads { processKillByLeaderLocked(slot, sig) }
    processSlotStorageUnlock(daif)
    if ownProcess { processTerminateBySignal(sig) }
    if hasThreads { return 0 }

    if pState[slot] == pZombie { return 0 }
    if pState[slot] == pRunning { return Errno.busy.code } // avoid remote-CPU teardown

    if pRunQueued[slot] {
        removeProcessFromRunQueue(slot)
    }
    vfsProcessCloseAll(slot: slot)
    futexForgetSlot(slot)
    ipcForgetSlot(slot)  // QW2: drop any endpoint waiter record for this slot
    replyPortForgetSlot(slot)  // QW1: reclaim any reply port this caller parked on
    pWait[slot] = waitNone
    pWakeTick[slot] = 0
    pExit[slot] = 128 + sig
    pKilled[slot] = true
    pState[slot] = pZombie
    processLeftCpuForGood(slot)
    return 0
}

/// execve(path, argv, envp): replace the current process image and return from
/// this syscall directly into the new EL0 entry point, with argv/envp copied
/// onto the new user stack. The caller must be the main thread: the parent waits for
/// its slot, and the new image keeps its pid. The other threads end.
func processExec(image: UInt, size: UInt, packed: UInt, packedLen: UInt,
                 argc: Int, envPacked: UInt, envPackedLen: UInt, envc: Int,
                 setuid: Bool = false, setuidOwner: UInt32 = 0,
                 frame: UnsafeMutablePointer<UInt>) -> Int {
    let me = currentProcessSlot()
    guard me >= 0 else { return Errno.invalid.code }

    let (ttbr0, entry, userSP) = buildExecImage(image, size, packed: packed,
                                                packedLen: packedLen, argc: argc,
                                                envPacked: envPacked,
                                                envPackedLen: envPackedLen,
                                                envc: envc)
    if ttbr0 == 0 { return Errno.noMem.code } // ENOMEM / invalid image during bring-up
    // Read it now: other processes may load an image while this one waits below.
    let residentPages = Int(elfLastLoadPages()) + userStackPages

    // From here on exec cannot fail. The other threads run in the old address space, so
    // they have to end before it is freed.
    processStopSiblingThreads(me)

    // The old image is fully replaced; reclaim its frames once we are no longer
    // running on its tables. The kernel stack is reused across exec, so it is
    // not freed here — only the address space.
    let oldTtbr0 = pTtbr0[me]
    pTtbr0[me] = ttbr0
    processSignalInheritIgnored(from: me, to: me)
    pThreadLeader[me] = me // exec installs a fresh address space: own arena
    pBrk[me] = userHeapBase
    pMmapTop[me] = userMmapTop // fresh image: empty mmap arena
    fileVmasClear(me)
    anonVmasClear(me)
    // Pending signals stay pending and blocked ones stay blocked (POSIX): a Ctrl-C
    // pressed while the command is still being loaded must stop it.
    clearSignalFrameState(me)
    // New image replaces the resident set (old pages are dropped with the old
    // address space); accumulated CPU time and the start tick survive the exec.
    pResPages[me] = residentPages
    // POSIX: close-on-exec descriptors are dropped across exec. ash relocates
    // its saved fds above 10 with F_DUPFD_CLOEXEC and relies on this.
    vfsCloseCloexec(slot: me)
    // Identity across exec: a setuid base-image binary elevates the effective
    // identity to the file owner (full root authority) while preserving the
    // invoker as the real identity; an ordinary exec keeps the current identity
    // and re-establishes real==effective.
    if setuid {
        pSecurity[me] = securityApplySetuid(pSecurity[me], owner: setuidOwner)
    } else {
        pSecurity[me] = securitySyncRealToEffective(pSecurity[me])
    }
    setProcessName(slot: me, packed: packed, argc: argc)
    frame[trapFrameSPIndex] = userSP
    frame[trapFrameELRIndex] = entry
    frame[trapFrameSPSRIndex] = 0
    // Fresh ELF entry runs crt0, which builds TLS and sets tpidr_el0; avoid
    // restoring a stale sibling TLS base from an uninitialized trap-frame slot.
    frame[trapFrameTPIDRIndex] = 0
    address_space_switch(ttbr0)
    address_space_destroy(oldTtbr0) // now on the new space; old tables are dead
    return 0
}

/// SYS_psinfo: copy fixed-size process records into a caller-provided buffer.
/// Record layout (32 bytes): pid:u32, ppid:u32, state:u32, name[20].
func processSnapshot(buffer: UInt, capacity: UInt) -> Int {
    // Buffer sizing may use a slightly stale capacity; the locked walk below is
    // the authority for which slots are still mapped.
    let sizingCap = processSlotCapacity()
    let writable = capacity > UInt(sizingCap) ? sizingCap : Int(capacity)
    var dst: UnsafeMutableRawPointer? = nil
    if writable > 0 {
        guard let b = userWritableBuffer(buffer, UInt(writable * psInfoRecordSize)) else {
            return Errno.invalid.code
        }
        dst = UnsafeMutableRawPointer(b)
    }
    var total = 0
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused {
        if total < writable, let raw = dst {
            let rec = raw.advanced(by: total * psInfoRecordSize)
            let ppid = pParent[i] >= 0 ? UInt32(pParent[i] + 1) : UInt32(0)
            rec.storeBytes(of: UInt32(i + 1), toByteOffset: 0, as: UInt32.self)
            rec.storeBytes(of: ppid, toByteOffset: 4, as: UInt32.self)
            rec.storeBytes(of: UInt32(bitPattern: pState[i]), toByteOffset: 8, as: UInt32.self)

            let nameDst = rec.advanced(by: 12).assumingMemoryBound(to: UInt8.self)
            var j = 0
            let nameBase = i * procNameMax
            while j < 20 {
                nameDst[j] = j < pNameLen[i] ? pName[nameBase + j] : 0
                j += 1
            }
        }
        total += 1
    }
    processSlotStorageUnlock(daif)
    return total
}

/// SYS_procstat: copy richer fixed-size process records for /bin/top.
/// Record layout (56 bytes, naturally aligned): pid:u32, ppid:u32, state:u32,
/// principal:u32, cpuTicks:u64, startTick:u64, resBytes:u64, name[16].
func processStatSnapshot(buffer: UInt, capacity: UInt) -> Int {
    let sizingCap = processSlotCapacity()
    let writable = capacity > UInt(sizingCap) ? sizingCap : Int(capacity)
    var dst: UnsafeMutableRawPointer? = nil
    if writable > 0 {
        guard let b = userWritableBuffer(buffer, UInt(writable * procStatRecordSize)) else {
            return Errno.invalid.code
        }
        dst = UnsafeMutableRawPointer(b)
    }
    var total = 0
    let frameBytes = UInt64(PageAllocator.pageSize)
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused {
        if total < writable, let raw = dst {
            let rec = raw.advanced(by: total * procStatRecordSize)
            let ppid = pParent[i] >= 0 ? UInt32(pParent[i] + 1) : UInt32(0)
            rec.storeBytes(of: UInt32(i + 1), toByteOffset: 0, as: UInt32.self)
            rec.storeBytes(of: ppid, toByteOffset: 4, as: UInt32.self)
            rec.storeBytes(of: UInt32(bitPattern: pState[i]), toByteOffset: 8, as: UInt32.self)
            rec.storeBytes(of: pSecurity[i].principal, toByteOffset: 12, as: UInt32.self)
            rec.storeBytes(of: pCpuTicks[i], toByteOffset: 16, as: UInt64.self)
            rec.storeBytes(of: pStartTick[i], toByteOffset: 24, as: UInt64.self)
            rec.storeBytes(of: UInt64(pResPages[i]) * frameBytes, toByteOffset: 32, as: UInt64.self)

            let nameDst = rec.advanced(by: 40).assumingMemoryBound(to: UInt8.self)
            var j = 0
            let nameBase = i * procNameMax
            while j < 16 {
                nameDst[j] = j < pNameLen[i] ? pName[nameBase + j] : 0
                j += 1
            }
        }
        total += 1
    }
    processSlotStorageUnlock(daif)
    return total
}

/// SYS_cell_stat (C6a): aggregate the live resource usage of a single CellId
/// domain. The kernel keeps no separate per-cell counter table — a Cell is a
/// userland composition, and the per-process counters (pResPages / pCpuTicks /
/// the handle table) are the single source of truth (docs/CAPABILITIES.md §5).
/// We aggregate on demand by scanning the bounded process table and summing the
/// processes whose CellId tag matches, so there is zero per-op accounting cost
/// and a reaped process (slot back to pUnused) drops out of the total for free.
///
/// Record layout (32 bytes, naturally aligned): cell:u32, processes:u32,
/// residentPages:u64, cpuTicks:u64, handles:u32, reserved:u32. Returns the live
/// process count in the cell (>= 0), or a negative errno. Gated on
/// capProcessInspect — reading another domain's resource usage is inspection
/// authority.
func processCellStat(cell rawCell: UInt32, buffer: UInt, capacity: UInt) -> Int {
    if (processCurrentCaps() & capProcessInspect) == 0 { return Errno.perm.code }
    if capacity < UInt(cellStatRecordSize) { return Errno.invalid.code }
    guard let dst = userWritableBuffer(buffer, UInt(cellStatRecordSize)) else {
        return Errno.invalid.code
    }
    var processes: UInt32 = 0
    var residentPages: UInt64 = 0
    var cpuTicks: UInt64 = 0
    var handles: UInt32 = 0
    // vfsHandleCount does not take vfsLock (reads a slot's fd table only), so
    // nesting it under the storage lock is safe and preserves lock order.
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused && pSecurity[i].cell.raw == rawCell {
        processes += 1
        residentPages &+= UInt64(pResPages[i])
        cpuTicks &+= pCpuTicks[i]
        handles &+= UInt32(truncatingIfNeeded: vfsHandleCount(slot: i))
    }
    processSlotStorageUnlock(daif)
    let raw = UnsafeMutableRawPointer(dst)
    raw.storeBytes(of: rawCell, toByteOffset: 0, as: UInt32.self)
    raw.storeBytes(of: processes, toByteOffset: 4, as: UInt32.self)
    raw.storeBytes(of: residentPages, toByteOffset: 8, as: UInt64.self)
    raw.storeBytes(of: cpuTicks, toByteOffset: 16, as: UInt64.self)
    raw.storeBytes(of: handles, toByteOffset: 24, as: UInt32.self)
    raw.storeBytes(of: UInt32(0), toByteOffset: 28, as: UInt32.self)
    return Int(processes)
}

/// C6d: aggregate resident pages charged to a cell — the cap check's input. A
/// bounded scan keyed on the CellId tag, like processCellStat (no per-cell counter).
func processCellResidentPages(_ cellRaw: UInt32) -> Int {
    var pages = 0
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused && pSecurity[i].cell.raw == cellRaw {
        pages += pResPages[i]
    }
    processSlotStorageUnlock(daif)
    return pages
}

/// C7a: intra-member resident-page cap guard. C6d enforces a cell's `pageCap`
/// only at spawn-into-cell time (refuse a NEW member past the ceiling), so a single
/// member could still grow its own heap/mmap past the cap. This guard is consulted
/// at every per-process resident-page GROWTH site (sbrk, anon mmap/mprotect commit,
/// shared-frame map) so a capped cell's *aggregate* resident pages can never exceed
/// its cap, no matter which member grows. Returns true if committing `addPages` more
/// resident pages to process `slot` keeps the cell at or under its cap.
///
/// The common case pays almost nothing: a member of globalCell (the default tag)
/// short-circuits on a single integer compare — no vfsLock, no aggregate scan. Only
/// a member of an explicitly capped cell takes the lock + bounded scan, on the slow
/// memory-growth path where the cost is already dwarfed by page allocation.
///
/// `cap` comes from processCellPageCap, which takes the vfs lock and so has to be
/// called before the address-space lock is taken.
private func processCellGrowthAllowed(_ slot: Int, addPages: Int, cap: Int) -> Bool {
    if addPages <= 0 || cap <= 0 { return true }
    return processCellResidentPages(pSecurity[slot].cell.raw) + addPages <= cap
}

/// The page cap of the cell that process `slot` belongs to, or 0 for none.
private func processCellPageCap(_ slot: Int) -> Int {
    let cellRaw = pSecurity[slot].cell.raw
    if cellRaw == globalCell.raw { return 0 }      // common case: no lock, no scan
    return vfsCellPageCap(cellRaw: cellRaw)
}

/// C7b: the CellId raw tag of a process slot (globalCell.raw for an unknown/dead
/// slot). The VFS handle-cap guard uses this to find the cell a handle-allocating
/// process belongs to. VFS process index == kernel process slot (see processCellStat).
func processCellRawForSlot(_ slot: Int) -> UInt32 {
    if !processSlotValid(slot) { return globalCell.raw }
    return pSecurity[slot].cell.raw
}

/// C7b: aggregate the in-use handles charged to a cell — the handle-cap check's
/// input. A bounded scan keyed on the CellId tag (like processCellResidentPages),
/// summing each member's per-process handle count. No per-cell counter table.
func processCellHandleCount(_ cellRaw: UInt32) -> Int {
    var n = 0
    // May run nested under vfsLock (cell handle-cap checks). Storage lock is
    // always the inner lock relative to vfsLock; never reverse that order.
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused && pSecurity[i].cell.raw == cellRaw {
        n += vfsHandleCount(slot: i)
    }
    processSlotStorageUnlock(daif)
    return n
}

/// C6d: count the live processes tagged with a cell. cell_destroy uses this to
/// refuse teardown while any member is still running (EBUSY).
func processCellLiveCount(_ cellRaw: UInt32) -> Int {
    var n = 0
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused && pSecurity[i].cell.raw == cellRaw { n += 1 }
    processSlotStorageUnlock(daif)
    return n
}

/// SYS_cell_pids (C6d): enumerate the pids of a cell's live members so a userland
/// supervisor can walk + tear down the job tree. Writes up to `capacity` pids (u32
/// each) to `buffer`; returns the live member count (which may exceed the number
/// written if the buffer was too small), or a negative errno. Authority is by the
/// control handle (resolved by the syscall layer); this trusts the validated raw.
func processCellPids(_ cellRaw: UInt32, buffer: UInt, capacity: UInt) -> Int {
    let sizingCap = processSlotCapacity()
    let writable = capacity > UInt(sizingCap) ? sizingCap : Int(capacity)
    var dst: UnsafeMutableRawPointer? = nil
    if writable > 0 {
        guard let b = userWritableBuffer(buffer, UInt(writable * 4)) else { return Errno.invalid.code }
        dst = UnsafeMutableRawPointer(b)
    }
    var total = 0
    let daif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused && pSecurity[i].cell.raw == cellRaw {
        if total < writable, let raw = dst {
            raw.storeBytes(of: UInt32(i + 1), toByteOffset: total * 4, as: UInt32.self) // pid = slot+1
        }
        total += 1
    }
    processSlotStorageUnlock(daif)
    return total
}

private func sysInfoCpuCount() -> UInt32 {
    var count = platform.cpuCount
    if count == 0 { count = 1 }
    let max = smpMaxCpuCount()
    if count > max { count = max }
    if count > UInt32(sysInfoCpuMax) { count = UInt32(sysInfoCpuMax) }
    return count
}

/// SYS_sysinfo: copy a system-wide stats blob for /bin/top.
/// Legacy layout (64 bytes, naturally aligned): uptimeTicks:u64, idleTicks:u64,
/// memTotal:u64, memFree:u64, kernelImage:u64, kernelHeap:u64, hz:u32,
/// procTotal:u32, procRunning:u32, reserved:u32. Passing a nonzero capacity at
/// least sysInfoSize appends cpuCount:u32, cpuCapacity:u32, per-CPU timer ticks,
/// and per-CPU idle ticks.
func processSysInfo(buffer: UInt, capacity: UInt) -> Int {
    let requested = capacity == 0 ? UInt(sysInfoLegacySize) : capacity
    if requested < UInt(sysInfoLegacySize) { return Errno.invalid.code }
    let writeSize = requested >= UInt(sysInfoSize) ? sysInfoSize : sysInfoLegacySize
    guard let dst = userWritableBuffer(buffer, UInt(writeSize)) else { return Errno.invalid.code }
    let raw = UnsafeMutableRawPointer(dst)

    var total = 0
    var running = 0
    let scanDaif = processSlotStorageLock()
    for i in processSlotRange() where pState[i] != pUnused {
        total += 1
        if pState[i] == pRunning || pState[i] == pReady { running += 1 }
    }
    processSlotStorageUnlock(scanDaif)

    let frameBytes = UInt64(PageAllocator.pageSize)
    let memFree = UInt64(pmmFreeCount()) * frameBytes
    let memTotal = UInt64(platform.ramSize)
    // The kernel statically occupies [ramBase + kernelLoadOffset .. __image_end):
    // code + data + bss + boot stack + early heap reservation.
    let imageBytes = UInt64(swiftos_image_end() - (platform.ramBase + kernelLoadOffset))
    let heapBytes = UInt64(swiftos_kernel_heap_used_bytes())
    let cpuCount = sysInfoCpuCount()

    raw.storeBytes(of: systemTicks, toByteOffset: 0, as: UInt64.self)
    raw.storeBytes(of: idleTicks, toByteOffset: 8, as: UInt64.self)
    raw.storeBytes(of: memTotal, toByteOffset: 16, as: UInt64.self)
    raw.storeBytes(of: memFree, toByteOffset: 24, as: UInt64.self)
    raw.storeBytes(of: imageBytes, toByteOffset: 32, as: UInt64.self)
    raw.storeBytes(of: heapBytes, toByteOffset: 40, as: UInt64.self)
    raw.storeBytes(of: timerHz, toByteOffset: 48, as: UInt32.self)
    raw.storeBytes(of: UInt32(total), toByteOffset: 52, as: UInt32.self)
    raw.storeBytes(of: UInt32(running), toByteOffset: 56, as: UInt32.self)
    raw.storeBytes(of: UInt32(0), toByteOffset: 60, as: UInt32.self)

    if writeSize >= sysInfoSize {
        raw.storeBytes(of: cpuCount, toByteOffset: 64, as: UInt32.self)
        raw.storeBytes(of: UInt32(sysInfoCpuMax), toByteOffset: 68, as: UInt32.self)
        var cpu = 0
        while cpu < sysInfoCpuMax {
            let cpuId = UInt32(cpu)
            let ticks = cpuId < cpuCount ? smpPerCpuTimerTicks(cpuId) : 0
            let idle = cpuId < cpuCount ? smpPerCpuIdleTicks(cpuId) : 0
            raw.storeBytes(of: ticks, toByteOffset: 72 + (cpu * 8), as: UInt64.self)
            raw.storeBytes(of: idle, toByteOffset: 72 + (sysInfoCpuMax * 8) + (cpu * 8), as: UInt64.self)
            cpu += 1
        }
    }
    return 0
}

/// SYS_security_info: copy the current process security context.
/// Record layout (16 bytes): principal:u32, session:u32, caps:u64.
/// The capability mask of the running process (M13). Used by the VFS to check
/// file access against the process's principal context. The kernel itself
/// (no active process) is fully privileged.
func processCurrentCaps() -> UInt64 {
    let current = currentProcessSlot()
    return current >= 0 ? pSecurity[current].caps : ~UInt64(0)
}

/// The principal id of the running process (M13c). Used by the VFS to stamp the
/// owner on tmpfs nodes it creates. The kernel itself (no active process) acts
/// as the boot/root principal 1.
func processCurrentPrincipal() -> UInt32 {
    let current = currentProcessSlot()
    return current >= 0 ? pSecurity[current].principal : 1
}

func processSecurityInfo(buffer: UInt) -> Int {
    let me = currentProcessSlot()
    guard me >= 0 else { return Errno.invalid.code }
    guard let dst = userWritableBuffer(buffer, 16) else { return Errno.invalid.code }
    let raw = UnsafeMutableRawPointer(dst)
    raw.storeBytes(of: pSecurity[me].principal, toByteOffset: 0, as: UInt32.self)
    raw.storeBytes(of: pSecurity[me].session, toByteOffset: 4, as: UInt32.self)
    raw.storeBytes(of: pSecurity[me].caps, toByteOffset: 8, as: UInt64.self)
    return 0
}

/// SYS_security_info_ex: copy the current process's effective AND real security
/// identity. Record layout (32 bytes): principal:u32, session:u32, caps:u64,
/// real_principal:u32, real_session:u32, real_caps:u64. `/bin/sudo` uses the
/// real identity to learn the invoker while running setuid-root.
func processSecurityInfoEx(buffer: UInt) -> Int {
    let me = currentProcessSlot()
    guard me >= 0 else { return Errno.invalid.code }
    guard let dst = userWritableBuffer(buffer, 32) else { return Errno.invalid.code }
    let raw = UnsafeMutableRawPointer(dst)
    raw.storeBytes(of: pSecurity[me].principal, toByteOffset: 0, as: UInt32.self)
    raw.storeBytes(of: pSecurity[me].session, toByteOffset: 4, as: UInt32.self)
    raw.storeBytes(of: pSecurity[me].caps, toByteOffset: 8, as: UInt64.self)
    raw.storeBytes(of: pSecurity[me].realPrincipal, toByteOffset: 16, as: UInt32.self)
    raw.storeBytes(of: pSecurity[me].realSession, toByteOffset: 20, as: UInt32.self)
    raw.storeBytes(of: pSecurity[me].realCaps, toByteOffset: 24, as: UInt64.self)
    return 0
}

/// SYS_login: replace the current process's security context after the caller
/// has authenticated a principal (M12b). Privileged: only a process holding
/// capConsole (the boot/login context) may do this, so an ordinary program
/// cannot grant itself a principal or capabilities. The new context is
/// inherited across the subsequent execve into the user's shell.
func processLogin(principal: UInt32, session: UInt32, caps: UInt64) -> Int {
    let me = currentProcessSlot()
    guard me >= 0 else { return Errno.invalid.code }            // EINVAL
    if (pSecurity[me].caps & capConsole) == 0 { return Errno.perm.code } // EPERM
    var loginSec = pSecurity[me]
    loginSec.principal = principal
    loginSec.session = session
    loginSec.caps = caps
    pSecurity[me] = loginSec
    return 0
}

/// Timer preemption hook (called from the IRQ handler after the GIC EOI).
/// `fromEL0` is true when the timer interrupted user code, false at EL1.
func processOnTick(fromEL0: Bool) {
    let cpu = currentCpuId()
    if !processCpuCanSchedule(cpu) {
        kpanic("processOnTick entered on inactive scheduler CPU")
    }

    // Wake any sleepers whose deadline has passed. Runs first and unconditionally
    // (even when no process is current during the scheduler's idle wfi) so a sleep
    // resumes promptly on an otherwise idle system. Only nanosleep and
    // processWaitForTick blockers carry a nonzero pWakeTick. A blocked process with a
    // pending signal is woken too, whatever it waits for: every blocking path re-checks
    // its condition and returns -EINTR. Doing it here, and not where the signal is raised, also
    // covers a process that was just about to block at that moment.
    if cpu == 0 {
        let slotDaif = processSlotStorageLock()
        for i in processSlotRange() where pState[i] == pBlocked {
            if pWakeTick[i] != 0 && systemTicks >= pWakeTick[i] {
                pWakeTick[i] = 0
                wakeBlockedProcess(i)
            } else if signalHasDeliverable(i) {
                wakeBlockedProcess(i)
            }
        }
        processSlotStorageUnlock(slotDaif)
    }

    // CPU accounting for /bin/top. Charge a tick as *user* time to the running
    // process only when the timer interrupted EL0 (it was executing user code);
    // EL1 ticks — the scheduler's idle wfi, and a process inside a syscall —
    // count as idle. So a process sleeping on input shows ~0% CPU and an idle system
    // shows ~100% idle, while a CPU-bound EL0 loop shows ~100%. (Kernel "system" time is bucketed into idle; a
    // separate sy% would need to tell syscall work from the idle loop.)
    let current = currentProcessSlot()
    if fromEL0 && current >= 0 {
        pCpuTicks[current] &+= 1
    } else {
        if cpu == 0 {
            idleTicks &+= 1
            smpRecordIdleTickForCurrentCpu()
        }
    }
    if current >= 0 && pState[current] == pRunning {
        markProcessReadyOnHomeCpu(current)
        yieldToScheduler()
    }
}

/// SYS_exit: zombify the current process, wake a waiting parent, leave the CPU.
/// When the main thread exits, the other threads end with it. When another thread
/// does, only that thread ends.
func processExit(_ code: Int) -> Never {
    let me = currentProcessSlot()
    if !pIsThread[me] { processStopSiblingThreads(me) }
    vfsProcessCloseAll(slot: me)
    // rt-a: a thread has no waitpid joiner (siblings join via futex), so it must
    // not linger as an unreapable zombie — free its slot directly. The shared
    // address space stays mapped for the surviving threads. Drop any stale futex
    // wait record first so a later wake cannot resurrect a reused slot.
    if pIsThread[me] {
        recordS5eThreadExit(me)
        futexForgetSlot(me)
        ipcForgetSlot(me)  // QW2: drop any endpoint waiter record for this slot
        replyPortForgetSlot(me)  // QW1: reclaim any reply port this thread parked on
        processGiveChildrenToLeader(me)
        pState[me] = pUnused
        clearProcessSchedulerSlot(me)
        yieldToScheduler()
        while true { wfi() }
    }
    pExit[me] = code
    pKilled[me] = false
    pState[me] = pZombie
    yieldToScheduler() // the scheduler tells the parent
    while true { wfi() }
}

/// True while the process led by `leader` has a thread besides the leader that may
/// still run.
private func processHasLiveThreadsLocked(_ leader: Int) -> Bool {
    processSlotStorageAssertLocked()
    for i in processSlotRange()
    where i != leader && pIsThread[i] && pThreadLeader[i] == leader {
        if pSchedulerQuiesced[i] && (pState[i] == pUnused || pState[i] == pZombie) { continue }
        return true
    }
    return false
}

/// Have `leader` end its process with the fatal signal `sig` as soon as it returns to
/// user mode. If it is blocked, the next tick wakes it, see processOnTick.
private func processKillByLeaderLocked(_ leader: Int, _ sig: Int) {
    processSlotStorageAssertLocked()
    if pThreadFatalSignal[leader] == 0 { pThreadFatalSignal[leader] = sig }
    processSignalMarkPending(leader, SIGKILL)
}

/// Stop every other thread of the process led by `leader` and wait until none of
/// them runs any more. Reaping the leader frees the address space they share, and a
/// worker may be computing in it on another CPU right now.
private func processStopSiblingThreads(_ leader: Int) {
    while true {
        var running = false
        let daif = processSlotStorageLock()
        for i in processSlotRange()
        where i != leader && pIsThread[i] && pThreadLeader[i] == leader {
            if pSchedulerQuiesced[i] && (pState[i] == pUnused || pState[i] == pZombie) { continue }
            processSignalMarkPending(i, SIGKILL)
            running = true
        }
        processSlotStorageUnlock(daif)
        if !running { return }
        // Yielding in a loop with IRQs masked would keep out the very timer tick that
        // wakes blocked threads.
        processWaitForTick()
    }
}

func processCurrentIsThread() -> Bool {
    let me = currentProcessSlot()
    return me >= 0 && pIsThread[me]
}

/// The signal the current process has to die of when SIGKILL is pending for it: the
/// one that killed one of its threads, or SIGKILL itself.
func processPendingFatalSignal() -> Int {
    let sig = pThreadFatalSignal[currentProcessSlot()]
    return sig != 0 ? sig : SIGKILL
}

/// Fatal-signal termination of the current process (status 128+signo). In a thread
/// it ends the whole process: the others may be waiting for this thread or for a lock
/// it holds. The leader does it, because the parent waits for the leader's slot.
func processTerminateBySignal(_ sig: Int) -> Never {
    let me = currentProcessSlot()
    if pIsThread[me] {
        let leader = pThreadLeader[me]
        let daif = processSlotStorageLock()
        // A leader outlives its threads, unless processKill removed it. Its slot may
        // then belong to another process, which must not die for this thread.
        if processSlotValid(leader) && pState[leader] != pUnused && pState[leader] != pZombie
            && pTtbr0[leader] == pTtbr0[me] {
            processKillByLeaderLocked(leader, sig)
        }
        processSlotStorageUnlock(daif)
        processExit(0)
    }
    processStopSiblingThreads(me)
    vfsProcessCloseAll(slot: me)
    pExit[me] = 128 + sig
    pKilled[me] = true
    pState[me] = pZombie
    yieldToScheduler() // the scheduler tells the parent
    while true { wfi() }
}

/// sbrk(incr): move the end of the current process's heap, mapping pages from the
/// PMM as it grows. A shrink only lowers the break. The pages above it stay
/// mapped, stay charged to the process, and are zeroed and used again by the next
/// grow, so the heap never holds more than its peak. A shrink does not unmap: a
/// sibling thread on another CPU may still have the page in its TLB, and malloc
/// trims far too often to pay for a shootdown each time.
func processSbrk(_ incr: Int) -> UInt {
    let fail = UInt(bitPattern: -1)
    let me = processMemLeader(currentProcessSlot())
    guard me >= 0 else { return fail }
    let cap = processCellPageCap(me)
    let daif = processAddressSpaceLock(me)
    defer { processAddressSpaceUnlock(me, daif) }
    let old = pBrk[me]
    if incr == 0 { return old }

    let (sum, overflow) = Int(bitPattern: old).addingReportingOverflow(incr)
    if overflow { return fail }
    let newBreak = UInt(bitPattern: sum)
    if newBreak < userHeapBase { return fail }
    if newBreak > userMmapFloor { return fail } // heap stops below the mmap arena

    let mask = PageAllocator.pageSize - 1
    let oldTop = (old + mask) & ~mask
    let newTop = (newBreak + mask) & ~mask
    if newTop > oldTop {
        // C7a: refuse a heap grow that would push this member's cell over its cap.
        // Pages left over from an earlier shrink are already charged.
        let pages = (newTop - oldTop) / PageAllocator.pageSize
        let missing = Int(pages) - mappedPageCount(pTtbr0[me], oldTop, pages)
        if !processCellGrowthAllowed(me, addPages: missing, cap: cap) { return fail }
        let activeMask = processAddressSpaceActiveCpuMaskForSlot(me)
        var va = oldTop
        // Leftover pages run up without a gap from the break, so from the first
        // missing page on, every page is new and a failed grow gives it back.
        var firstNew = newTop
        while va < newTop {
            var ok = false
            if address_space_translate(pTtbr0[me], va) != 0 {
                ok = addressSpaceZeroPageForActiveCpuMask(pTtbr0[me], va, activeMask)
            } else {
                if firstNew == newTop { firstNew = va }
                let pa = pmmAllocZeroedPage()
                if pa != 0 {
                    ok = addressSpaceMapForActiveCpuMask(pTtbr0[me], va, pa, Int32(VM_PERM_USER_DATA), activeMask) == 0
                    if !ok { pmmFreePage(pa) }
                }
            }
            if !ok {
                if firstNew < va {
                    _ = addressSpaceMunmapForActiveCpuMask(pTtbr0[me], firstNew,
                                                           (va - firstNew) / PageAllocator.pageSize,
                                                           activeMask)
                }
                return fail
            }
            va += PageAllocator.pageSize
        }
        pResPages[me] += missing
    }
    pBrk[me] = newBreak
    return old
}

// --- Track B: anonymous mmap / munmap / mprotect ----------------------------
// The return convention mirrors raw-syscall mmap: a success is the base VA, a
// failure is a small negative errno encoded as UInt (in [-4095, -1]); the
// userland bridge converts that to MAP_FAILED + errno. munmap/mprotect return 0
// or a negative errno (Int) and route through the normal errno path.

private func roundUpPages(_ len: UInt) -> UInt {
    let mask = PageAllocator.pageSize - 1
    return ((len + mask) & ~mask) / PageAllocator.pageSize
}

private let MAP_FIXED: Int32 = 0x10
private let MAP_FIXED_NOREPLACE: Int32 = 0x100000

private func mappedPageCount(_ ttbr0: UInt, _ addr: UInt, _ pages: UInt) -> Int {
    var live = 0
    var i: UInt = 0
    while i < pages {
        if address_space_translate(ttbr0, addr + i * PageAllocator.pageSize) != 0 { live += 1 }
        i += 1
    }
    return live
}

/// mmap(addr, len, prot, flags): reserve `len` (rounded up to whole pages) in
/// the anonymous mmap arena and return its base VA. Without MAP_FIXED, SwiftOS
/// ignores addr as a hint and carves a fresh descending region. MAP_FIXED can
/// replace pages only inside an existing anonymous reservation; this is enough
/// for V8-style reserve-PROT_NONE, fixed-commit, guard-page flows without
/// introducing arbitrary sparse user mappings yet. MAP_FIXED_NOREPLACE reports
/// EEXIST when the target overlaps an existing reservation or live mapping.
/// PROT_NONE reserves VA only; other valid mappings allocate zero-filled memory.
/// PROT_WRITE|PROT_EXEC is rejected with EINVAL. Errors are returned as a
/// negative errno encoded in the UInt result.
func processMmap(_ addr: UInt, _ len: UInt, _ prot: Int32, _ flags: Int32) -> UInt {
    func err(_ e: Int) -> UInt { UInt(bitPattern: e) }
    let me = processMemLeader(currentProcessSlot())
    guard me >= 0 else { return err(-22) } // EINVAL
    let cap = processCellPageCap(me)
    let daif = processAddressSpaceLock(me)
    defer { processAddressSpaceUnlock(me, daif) }
    if len == 0 { return err(-22) }
    // W^X up front (also enforced in protPageDesc for committed pages).
    if (prot & PROT_WRITE) != 0 && (prot & PROT_EXEC) != 0 { return err(-22) }

    let pages = roundUpPages(len)
    let bytes = pages * PageAllocator.pageSize

    let fixed = (flags & (MAP_FIXED | MAP_FIXED_NOREPLACE)) != 0
    if fixed {
        if addr == 0 || (addr & (PageAllocator.pageSize - 1)) != 0 { return err(-22) }
        if addr < userMmapFloor || addr >= userMmapTop { return err(-22) }
        if addr > userMmapTop - bytes { return err(-22) }
        if prot != PROT_NONE && (prot & (PROT_READ | PROT_WRITE | PROT_EXEC)) == 0 { return err(-22) }

        if (flags & MAP_FIXED_NOREPLACE) != 0 {
            if anonVmaOverlaps(me, addr, pages) || mappedPageCount(pTtbr0[me], addr, pages) > 0 {
                return err(-17) // EEXIST
            }
            return err(-22) // SwiftOS does not create sparse fixed reservations yet.
        }

        if !anonVmaContains(me, addr, pages) { return err(-22) }
        let live = mappedPageCount(pTtbr0[me], addr, pages)
        // C7a: a fixed commit that re-protects PROT_NONE pages grows the resident
        // set by (pages - live); refuse if that would push the cell over its cap.
        if prot != PROT_NONE && !processCellGrowthAllowed(me, addPages: Int(pages) - live, cap: cap) {
            return err(-12) // ENOMEM
        }
        let unmapRc = addressSpaceMunmapForActiveCpuMask(pTtbr0[me],
                                                         addr,
                                                         pages,
                                                         processAddressSpaceActiveCpuMaskForSlot(me))
        if unmapRc != 0 { return err(Int(unmapRc)) }
        pResPages[me] -= live
        if prot == PROT_NONE { return addr }

        let mapRc = addressSpaceMmapForActiveCpuMask(pTtbr0[me],
                                                     addr,
                                                     pages,
                                                     prot,
                                                     processAddressSpaceActiveCpuMaskForSlot(me))
        if mapRc != 0 { return err(Int(mapRc)) }
        pResPages[me] += Int(pages)
        return addr
    }

    // Carve the region just below the cursor, growing down. Guard against
    // underflow and against running into the stack region.
    if pMmapTop[me] < userMmapFloor + bytes { return err(-12) } // ENOMEM: arena full
    let base = pMmapTop[me] - bytes

    if !anonVmaAdd(me, base, pages) { return err(-12) }
    if prot == PROT_NONE {
        pMmapTop[me] = base
        return base
    }
    if (prot & (PROT_READ | PROT_WRITE | PROT_EXEC)) == 0 {
        anonVmasDeactivateOverlap(me, base, pages)
        return err(-22)
    }

    // C7a: refuse a committing mmap that would push this member's cell over its cap.
    if !processCellGrowthAllowed(me, addPages: Int(pages), cap: cap) {
        anonVmasDeactivateOverlap(me, base, pages)
        return err(-12) // ENOMEM
    }

    let rc = addressSpaceMmapForActiveCpuMask(pTtbr0[me],
                                              base,
                                              pages,
                                              prot,
                                              processAddressSpaceActiveCpuMaskForSlot(me))
    if rc != 0 {
        anonVmasDeactivateOverlap(me, base, pages)
        return err(Int(rc))
    }
    pMmapTop[me] = base
    pResPages[me] += Int(pages)
    return base
}

/// I2: file-backed read-only mmap (demand-paged). Reserve [0, len) of the
/// disk-backed file open on `fd` in the descending mmap arena and record its
/// backing, but map NO frames now — pages fault in lazily on first access
/// (processHandleFileFault), so resident memory grows only with pages actually
/// touched. Returns the base VA, or a negative errno encoded in the UInt result.
/// (NOTE: munmap of a lazily-reserved region is not yet wired to deactivate its
/// VMA; the model-serving path maps once and exits, which is covered.)
func processMmapFile(_ fd: Int, _ len: UInt, _ prot: Int32) -> UInt {
    func err(_ e: Int) -> UInt { UInt(bitPattern: e) }
    let me = processMemLeader(currentProcessSlot())
    guard me >= 0 else { return err(-22) } // EINVAL
    if len == 0 { return err(-22) }
    // Read-only file views only for now (model weights); write/exec is future work.
    if prot != PROT_READ { return err(-22) }
    let (ok, diskImage, diskOff, dataLen) = vfsFileExtent(fd: fd)
    if !ok { return err(-13) } // EACCES: not a readable disk-backed file
    let mapLen = len > UInt(dataLen) ? UInt(dataLen) : len
    if mapLen == 0 { return err(-22) }
    let pages = roundUpPages(mapLen)
    let bytes = pages * PageAllocator.pageSize
    let daif = processAddressSpaceLock(me)
    defer { processAddressSpaceUnlock(me, daif) }
    if pMmapTop[me] < userMmapFloor + bytes { return err(-12) } // ENOMEM: arena full
    let base = pMmapTop[me] - bytes
    if !fileVmaAdd(me, base, pages, diskImage, UInt(diskOff), mapLen, prot) { return err(-12) }
    pMmapTop[me] = base
    return base
}

/// LA3: map `pages` physically-contiguous, channel-owned frames starting at
/// `basePA` read/write into the CURRENT process's descending mmap arena. Each
/// frame's PMM reference count is bumped first, so process teardown
/// (address_space_destroy / munmap -> releaseUserFrame -> pmm_frame_release) only
/// DROPS a reference; the shmring channel table holds the base reference and
/// frees the frames itself (kernel/ipc/shmring_chan.swift). Returns the base user
/// VA, or a negative errno encoded in the UInt.
///
/// A process that maps a ring and THEN forks does not share it with the child:
/// addressSpaceClone COW-marks writable leaves, so the child gets a private copy
/// on first write. Each process maps the channel by id independently — the
/// create-then-map-by-id model the syscall ABI is built around.
func processMapSharedFrames(_ basePA: UInt, _ pages: UInt) -> UInt {
    func err(_ e: Int) -> UInt { UInt(bitPattern: e) }
    let me = processMemLeader(currentProcessSlot())
    guard me >= 0 else { return err(-22) }       // EINVAL
    if pages == 0 { return err(-22) }
    let bytes = pages * PageAllocator.pageSize
    let cap = processCellPageCap(me)
    let daif = processAddressSpaceLock(me)
    defer { processAddressSpaceUnlock(me, daif) }
    if pMmapTop[me] < userMmapFloor + bytes { return err(-12) }  // ENOMEM: arena full
    // C7a: mapping a shared ring grows this member's resident set by `pages`; refuse
    // if that would push the cell over its cap (before any frame is referenced).
    if !processCellGrowthAllowed(me, addPages: Int(pages), cap: cap) { return err(-12) }
    let base = pMmapTop[me] - bytes
    let activeMask = processAddressSpaceActiveCpuMaskForSlot(me)
    var i: UInt = 0
    while i < pages {
        let va = base + i * PageAllocator.pageSize
        let pa = basePA + i * PageAllocator.pageSize
        pmmFrameRef(pa)   // this process now shares the channel-owned frame
        if addressSpaceMapForActiveCpuMask(pTtbr0[me], va, pa,
                                           Int32(VM_PERM_USER_DATA), activeMask) != 0 {
            pmmFrameRelease(pa)   // undo the ref for the page we failed to link
            if i > 0 {
                // Roll back the pages already linked: munmap drops each frame's
                // ref (the table's base ref persists), so nothing is freed early.
                _ = addressSpaceMunmapForActiveCpuMask(pTtbr0[me], base, i, activeMask)
                pResPages[me] -= Int(i)
            }
            return err(-12)
        }
        i += 1
    }
    pMmapTop[me] = base
    pResPages[me] += Int(pages)
    return base
}

/// LA2: map a claimed device's MMIO window into the caller, gated on the grant's
/// `.map` right. Resolves `fd` to its window via vfsDeviceMmioWindow (which does
/// the rights/flags checks under vfsLock), carves a VA region from the same
/// descending mmap cursor anonymous mmap uses — so munmap and process teardown
/// already reclaim it — and links the pages Device-nGnRE with NO PMM frames
/// (addressSpaceMapDeviceForActiveCpuMask). `lenHint` is clamped to the window
/// length (0 means "the whole window"). Because the virtio-mmio transport stride
/// is sub-page (0x200), the window base need not be page-aligned: we map the
/// 4 KiB page(s) covering [base, base+len) and return a VA pointing at the exact
/// register base (page VA + intra-page offset), like an mmap of a device offset.
/// Returns the base VA, or a negative errno encoded in the UInt (like processMmap).
func processDeviceMmap(_ fd: Int, _ lenHint: UInt) -> UInt {
    func err(_ e: Int) -> UInt { UInt(bitPattern: e) }
    let me = processMemLeader(currentProcessSlot())
    guard me >= 0 else { return err(-22) } // EINVAL
    let w = vfsDeviceMmioWindow(fd: fd)
    if w.err != 0 { return err(w.err) }
    if w.len == 0 { return err(-22) }
    let pageSize = PageAllocator.pageSize
    let want = (lenHint == 0 || lenHint > w.len) ? w.len : lenHint
    if want == 0 { return err(-22) }

    let pageBase = w.base & ~(pageSize - 1)
    let pageOffset = w.base - pageBase
    let pages = roundUpPages(pageOffset + want)
    let bytes = pages * pageSize
    let daif = processAddressSpaceLock(me)
    defer { processAddressSpaceUnlock(me, daif) }
    if pMmapTop[me] < userMmapFloor + bytes { return err(-12) } // ENOMEM: arena full
    let base = pMmapTop[me] - bytes
    if !anonVmaAdd(me, base, pages) { return err(-12) }

    let rc = addressSpaceMapDeviceForActiveCpuMask(pTtbr0[me],
                                                   base,
                                                   pageBase,
                                                   pages,
                                                   processAddressSpaceActiveCpuMaskForSlot(me))
    if rc != 0 {
        anonVmasDeactivateOverlap(me, base, pages)
        return err(Int(rc))
    }
    pMmapTop[me] = base
    // Account the mapped pages so munmap's symmetric decrement stays balanced.
    // These are device pages, not RAM; munmap/teardown "free" them via a PMM
    // range-guarded no-op, never returning MMIO to the frame allocator.
    pResPages[me] += Int(pages)
    return base + pageOffset
}

/// C5i: resolve a userland virtual address to its physical address, for a userland
/// device driver programming DMA/virtqueue registers (which take physical addresses).
/// Gated on `handleFd` naming a mappable device grant this process owns: we reuse
/// vfsDeviceMmioWindow, which validates `.device` kind + `.map` right under vfsLock,
/// so only an actual device owner can resolve PAs (it cannot translate arbitrary
/// memory without first holding hardware-mapping authority). Returns the physical
/// address (>= RAM base), or a negative errno encoded in the UInt (like processMmap).
func processVirtToPhys(_ va: UInt, _ handleFd: Int) -> UInt {
    func err(_ e: Int) -> UInt { UInt(bitPattern: e) }
    let me = currentProcessSlot()
    guard me >= 0 else { return err(-22) } // EINVAL
    // Authority gate: caller must hold a mappable device grant on handleFd.
    let w = vfsDeviceMmioWindow(fd: handleFd)
    if w.err != 0 { return err(w.err) }
    let pa = addressSpaceTranslate(pTtbr0[me], va)
    if pa == 0 { return err(-22) } // EINVAL: the VA is not mapped
    return pa
}

/// I2b: service a translation fault on a page of a lazily-reserved file-backed region.
/// Returns true if the page is mapped now, whether by this call or by a sibling thread
/// that got there first: the access is then simply retried. If it was not allowed (a
/// write to a read-only page), the retry raises a permission fault, which must not be
/// passed here. False means a real fault.
func processHandleFileFault(_ faultVA: UInt) -> Bool {
    if !userAddressIsValid(faultVA) { return false }
    // Resolve to the group leader: a thread faulting on the shared address space
    // must consult the leader's file VMAs.
    let me = processMemLeader(currentProcessSlot())
    guard me >= 0 else { return false }
    let pageSize = PageAllocator.pageSize
    let pageVA = faultVA & ~(pageSize - 1)

    // IRQs stay masked for the one polled 4 KiB read of the fill.
    let daif = processAddressSpaceLock(me)
    // Not only file pages: an mmap(MAP_FIXED) of a sibling unmaps the old page and maps
    // the new one under the lock, and the access may have hit the gap between the two.
    var fill = FilePageFill.present
    if address_space_translate(pTtbr0[me], pageVA) == 0 {
        fill = processFillFilePageLocked(me, pageVA)
        if fill == .filled { pResPages[me] += 1 }
    }
    processAddressSpaceUnlock(me, daif)

    if fill == .filled {
        let before = withUnsafeMutablePointer(to: &fileDemandFaults) { smpAtomicFetchAdd($0, 1) }
        if before == 0 { klog(.info, "vm", "demand-paged file mmap active") }
    }
    return fill != .failed
}

/// Read and map the page of the file region that covers `pageVA`, if there is one.
private func processFillFilePageLocked(_ me: Int, _ pageVA: UInt) -> FilePageFill {
    spinLockAssertHeld(processAddressSpaceLockPointer(me))
    let pageSize = PageAllocator.pageSize
    for i in 0..<maxFileVmas {
        let v = pFileVmas[me * maxFileVmas + i]
        if !v.active { continue }
        if pageVA < v.base || pageVA >= v.base + v.pages * pageSize { continue }
        let contentStart = pageVA - v.base
        let remaining = v.fileLen > contentStart ? v.fileLen - contentStart : 0
        let contentLen = remaining < pageSize ? remaining : pageSize
        return addressSpaceFillFilePage(pTtbr0[me], pageVA, v.diskImage,
                                        v.diskOffset + contentStart, contentLen, v.prot)
    }
    return .failed
}

/// munmap(addr, len): unmap and free `len` (rounded up) bytes at `addr`. addr
/// must be page-aligned and lie in the mmap arena. Returns 0 or a negative errno.
func processMunmap(_ addr: UInt, _ len: UInt) -> Int {
    let me = processMemLeader(currentProcessSlot())
    guard me >= 0 else { return Errno.invalid.code }
    let daif = processAddressSpaceLock(me)
    defer { processAddressSpaceUnlock(me, daif) }
    if len == 0 { return Errno.invalid.code }
    if (addr & (PageAllocator.pageSize - 1)) != 0 { return Errno.invalid.code } // EINVAL: unaligned
    let pages = roundUpPages(len)
    let bytes = pages * PageAllocator.pageSize
    // Must sit wholly inside the arena [pMmapTop, userMmapTop).
    if addr < pMmapTop[me] || addr >= userMmapTop { return Errno.invalid.code }
    if addr > userMmapTop - bytes { return Errno.invalid.code } // range would overrun the arena top

    // Count live pages before freeing so resident accounting stays correct
    // (munmap of a hole is allowed and frees nothing there).
    var live = 0
    var i: UInt = 0
    while i < pages {
        if address_space_translate(pTtbr0[me], addr + i * PageAllocator.pageSize) != 0 { live += 1 }
        i += 1
    }
    let rc = addressSpaceMunmapForActiveCpuMask(pTtbr0[me],
                                                addr,
                                                pages,
                                                processAddressSpaceActiveCpuMaskForSlot(me))
    if rc != 0 { return Int(rc) }
    pResPages[me] -= live
    // I6: a lazily-reserved file VMA must not survive its munmap — the cursor
    // reclaim below can hand the same VA range to a future mmap, and a stale
    // VMA would demand-fill the new mapping from the OLD file's disk extent.
    // Any overlap deactivates the whole file VMA (and frees its slot). A partial
    // munmap therefore drops demand paging for the VMA's remaining pages:
    // already-materialized ones stay mapped, untouched ones become fatal on
    // access — acceptable for the map-whole/unmap-whole file pattern, and
    // documented here until a file-VMA split is needed.
    for vi in 0..<maxFileVmas {
        let idx = me * maxFileVmas + vi
        if !pFileVmas[idx].active { continue }
        let vBase = pFileVmas[idx].base
        let vEnd = vBase + pFileVmas[idx].pages * PageAllocator.pageSize
        if addr < vEnd && addr + bytes > vBase { pFileVmas[idx] = FileVma() }
    }
    // Anon VMAs split on partial munmap: V8's aligned allocator over-allocates
    // then trims the unaligned ends, and the aligned middle must stay tracked so
    // a later mprotect(commit) can demand-fill it. (Whole-VMA deactivation here
    // was the intermittent cppgc/Oilpan "out of memory" — the committed middle
    // had no VMA to back it.)
    anonVmasUnmapRange(me, addr, pages)
    // Cursor reclaim: if the freed region sat at the bottom of the arena, hand
    // the VA space back so a later mmap can reuse it. (Interior holes are left
    // as gaps — a free-list is a follow-up; the JIT pattern maps once.)
    if addr == pMmapTop[me] { pMmapTop[me] += bytes }
    return 0
}

/// mprotect(addr, len, prot): change protection on an existing mapping. addr
/// must be page-aligned and in the mmap arena. Inside an anonymous reservation,
/// missing pages are committed on demand for non-PROT_NONE protections, and
/// PROT_NONE decommits live pages while preserving VA. PROT_WRITE|PROT_EXEC
/// (W^X) is rejected. This is the JIT lever: reserve PROT_NONE, commit RW,
/// write code, then flip the region to RX. Returns 0 or errno.
func processMprotect(_ addr: UInt, _ len: UInt, _ prot: Int32) -> Int {
    let me = processMemLeader(currentProcessSlot())
    guard me >= 0 else { return Errno.invalid.code }
    let cap = processCellPageCap(me)
    let daif = processAddressSpaceLock(me)
    defer { processAddressSpaceUnlock(me, daif) }
    if len == 0 { return Errno.invalid.code }
    if (addr & (PageAllocator.pageSize - 1)) != 0 { return Errno.invalid.code }
    let pages = roundUpPages(len)
    let bytes = pages * PageAllocator.pageSize
    if addr < pMmapTop[me] || addr >= userMmapTop { return Errno.invalid.code }
    if addr > userMmapTop - bytes { return Errno.invalid.code }

    if prot == PROT_NONE {
        if !anonVmaContains(me, addr, pages) { return Errno.noMem.code }
        var live = 0
        var i: UInt = 0
        while i < pages {
            if address_space_translate(pTtbr0[me], addr + i * PageAllocator.pageSize) != 0 { live += 1 }
            i += 1
        }
        let rc = addressSpaceMunmapForActiveCpuMask(pTtbr0[me],
                                                    addr,
                                                    pages,
                                                    processAddressSpaceActiveCpuMaskForSlot(me))
        if rc != 0 { return Int(rc) }
        pResPages[me] -= live
        return 0
    }

    // W^X invariant enforced HERE (syscall entry) as well as in protPageDesc.
    if (prot & PROT_WRITE) != 0 && (prot & PROT_EXEC) != 0 { return Errno.invalid.code } // EINVAL
    if (prot & (PROT_READ | PROT_WRITE | PROT_EXEC)) == 0 { return Errno.invalid.code }

    if anonVmaContains(me, addr, pages) {
        // C7a: a commit (PROT_NONE -> mapped) grows the resident set by however many
        // pages in the range are not yet backed; refuse up front if that would push
        // this member's cell over its cap, so the commit is all-or-nothing.
        var toCommit = 0
        var j: UInt = 0
        while j < pages {
            if address_space_translate(pTtbr0[me], addr + j * PageAllocator.pageSize) == 0 { toCommit += 1 }
            j += 1
        }
        if !processCellGrowthAllowed(me, addPages: toCommit, cap: cap) { return Errno.noMem.code }
        var committed = 0
        var i: UInt = 0
        while i < pages {
            let cur = addr + i * PageAllocator.pageSize
            if address_space_translate(pTtbr0[me], cur) == 0 {
                let rc = addressSpaceMmapForActiveCpuMask(pTtbr0[me],
                                                          cur,
                                                          1,
                                                          prot,
                                                          processAddressSpaceActiveCpuMaskForSlot(me))
                if rc != 0 { return Int(rc) }
                committed += 1
            }
            i += 1
        }
        pResPages[me] += committed
    }

    return Int(addressSpaceMprotectForActiveCpuMask(pTtbr0[me],
                                                    addr,
                                                    pages,
                                                    prot,
                                                    processAddressSpaceActiveCpuMaskForSlot(me)))
}
