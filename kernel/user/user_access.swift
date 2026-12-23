// SPDX-License-Identifier: Apache-2.0
// user_access.swift — checked EL0 memory access helpers.
//
// Syscalls must not dereference user pointers directly. These helpers first
// reject kernel/device addresses, integer-overflowed ranges, huge lengths, and
// unmapped user pages in the current process address space. Writable buffers
// also resolve COW leaves before returning: kernel copies write through the
// current user VA, so they must not bypass the EL0 write-fault path.
//
// A check is not a promise: another thread of the process can unmap or protect the
// memory right after it. UserBuffer copes with that and is the one to use. The
// functions that return a pointer into user memory do not: the kernel panics if the
// memory goes away before it is done with the pointer.

private let userAccessMinVA: UInt = 0x8000_0000
// Top of the valid user VA window. T0SZ=16 gives a 48-bit TTBR0 space, so this
// is policy, not a hardware limit. Raised to 16 GiB so V8 (Node) can reserve its
// large — mostly virtual, committed on demand — heap/code arenas; the old 768 MiB
// window left only a 128 MiB mmap arena, which V8 intermittently exhausted and
// reported as a fatal OOM. See the user-VA map in kernel/user/process.swift.
private let userAccessMaxVA: UInt = 0x4_0000_0000
private let userAccessPageMask: UInt = PageAllocator.pageSize - 1
let userAccessMaxCString = 4096

/// True if `va` lies in the user window. It need not be mapped.
func userAddressIsValid(_ va: UInt) -> Bool {
    va >= userAccessMinVA && va < userAccessMaxVA
}

/// Like userAddressIsValid, but for a stack pointer: an empty stack at the top of
/// the window points just past it.
func userStackPointerIsValid(_ sp: UInt) -> Bool {
    sp >= userAccessMinVA && sp <= userAccessMaxVA
}

/// The part of a saved SPSR that a process may choose: the condition flags N, Z, C
/// and V. With all other bits zero, eret goes to EL0 on SP_EL0, in AArch64 state and
/// with interrupts enabled.
func userModeSPSR(_ saved: UInt) -> UInt {
    saved & 0xF000_0000
}

private func userRangeMapped(_ va: UInt, _ count: UInt) -> Bool {
    if count == 0 { return true }
    if count > UInt(Int.max) { return false }
    // Bound before forming `va + count`: malformed user pointers must return an
    // errno, not trigger a Swift overflow trap in EL1.
    if va < userAccessMinVA || va >= userAccessMaxVA { return false }
    if count > userAccessMaxVA - va { return false }
    let last = va + count - 1

    let ttbr0 = processCurrentAddressSpace()
    if ttbr0 == 0 { return false }

    var page = va & ~userAccessPageMask
    let lastPage = last & ~userAccessPageMask
    while true {
        if address_space_translate(ttbr0, page) == 0 { return false }
        if page == lastPage { break }
        page += PageAllocator.pageSize
    }
    return true
}

private func userRangeWritable(_ va: UInt, _ count: UInt) -> Bool {
    if count == 0 { return true }
    if count > UInt(Int.max) { return false }
    // Same overflow discipline as userRangeMapped for copyout/COW paths.
    if va < userAccessMinVA || va >= userAccessMaxVA { return false }
    if count > userAccessMaxVA - va { return false }
    let last = va + count - 1

    let ttbr0 = processCurrentAddressSpace()
    if ttbr0 == 0 { return false }

    // Locked, because a COW leaf is replaced here and a sibling thread may be writing
    // to the same page.
    return processWithCurrentAddressSpaceLocked {
        var page = va & ~userAccessPageMask
        let lastPage = last & ~userAccessPageMask
        let activeMask = processCurrentAddressSpaceActiveCpuMask()
        while true {
            if !addressSpacePrepareWriteForActiveCpuMask(ttbr0, page, activeMask) { return false }
            if page == lastPage { break }
            page += PageAllocator.pageSize
        }
        return true
    }
}

/// A range of user memory. It was accessible when it was checked, but may stop being so
/// at any time, so there is no pointer to it: the only way to the bytes is to copy them.
/// It may be kept while the thread sleeps.
///
/// The copy functions return how many bytes they copied. Fewer than asked for means that
/// the process cannot access the next byte any more. They may take the address-space
/// lock, so the caller may hold the vfs or the net lock, but none that comes after it.
struct UserBuffer {
    let address: UInt
    let count: Int

    /// Nil unless the whole range is mapped.
    init?(readable address: UInt, _ count: UInt) {
        guard userRangeMapped(address, count) else { return nil }
        self.address = address
        self.count = Int(count)
    }

    /// Nil unless the process may write to the whole range.
    init?(writable address: UInt, _ count: UInt) {
        guard userRangeWritable(address, count) else { return nil }
        self.address = address
        self.count = Int(count)
    }

    /// Copy `length` bytes of kernel memory to `offset` in the buffer.
    func copyOut(_ offset: Int, from src: UnsafeRawPointer, _ length: Int) -> Int {
        copy(offset, length, writing: true) { done, length in
            length - Int(user_copy_out(address + UInt(offset + done), src + done, UInt(length)))
        }
    }

    /// Copy `length` bytes at `offset` in the buffer to kernel memory.
    func copyIn(_ offset: Int, to dst: UnsafeMutableRawPointer, _ length: Int) -> Int {
        copy(offset, length, writing: false) { done, length in
            length - Int(user_copy_in(dst + done, address + UInt(offset + done), UInt(length)))
        }
    }

    /// Like copyOut, for `length` bytes of a ring buffer that start at `head`.
    func copyOut(_ offset: Int, fromRing ring: UnsafeMutablePointer<UInt8>, capacity: Int,
                 head: Int, _ length: Int) -> Int {
        let first = min(length, capacity - head)
        let copied = copyOut(offset, from: ring + head, first)
        if copied < first || first == length { return copied }
        return copied + copyOut(offset + first, from: ring, length - first)
    }

    /// Like copyIn, to `length` bytes of a ring buffer that start at `tail`.
    func copyIn(_ offset: Int, toRing ring: UnsafeMutablePointer<UInt8>, capacity: Int,
                tail: Int, _ length: Int) -> Int {
        let first = min(length, capacity - tail)
        let copied = copyIn(offset, to: ring + tail, first)
        if copied < first || first == length { return copied }
        return copied + copyIn(offset + first, to: ring, length - first)
    }

    /// Pass the bytes from `start` on to `body` in small pieces of kernel memory. `body`
    /// returns how many it used and ends the loop by using fewer than it got. Returns
    /// the number of bytes used, or EFAULT if there was nothing to pass.
    func forEachPiece(from start: Int = 0, _ body: (UnsafeMutablePointer<UInt8>, Int) -> Int) -> Int {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 256) { piece in
            let bytes = piece.baseAddress!
            var done = start
            while done < count {
                let wanted = min(count - done, piece.count)
                let got = copyIn(done, to: bytes, wanted)
                if got == 0 { return done > start ? done - start : Errno.fault.code }
                let used = body(bytes, got)
                done += used
                if used < got { break }
            }
            return done - start
        }
    }

    /// Run `copyBytes`, which takes a position and a length and stops early when the CPU
    /// refuses an access. That can have a harmless reason: `fork` in another thread has
    /// made the page copy-on-write again. So the rest of that page is copied with the
    /// address space locked. No mapping changes then, and a second refusal is final.
    private func copy(_ offset: Int, _ length: Int, writing: Bool,
                      _ copyBytes: (Int, Int) -> Int) -> Int {
        precondition(offset >= 0 && length >= 0 && length <= count - offset)
        var done = copyBytes(0, length)
        while done < length {
            let va = address + UInt(offset + done)
            let rest = min(length - done, Int(PageAllocator.pageSize - (va & userAccessPageMask)))
            let copied = processWithCurrentAddressSpaceLocked {
                if writing && !addressSpacePrepareWriteForActiveCpuMask(
                    processCurrentAddressSpace(), va & ~userAccessPageMask,
                    processCurrentAddressSpaceActiveCpuMask()) { return 0 }
                return copyBytes(done, rest)
            }
            done += copied
            if copied < rest { break }
            done += copyBytes(done, length - done)
        }
        return done
    }
}

/// Boot self-test: a copy from and to a user address that nothing is mapped at must
/// report all bytes as left, and one between two kernel buffers is not affected.
func userCopyFaultSelfTest() -> Bool {
    withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 64) { bytes in
        bytes.initialize(repeating: 0x5A)
        let start = bytes.baseAddress!
        return user_copy_in(start, userAccessMinVA, 64) == 64
            && user_copy_in(start, userAccessMaxVA - 3, 3) == 3
            && user_copy_out(userAccessMinVA + 1, start, 63) == 63
            && bytes.allSatisfy { $0 == 0x5A }
    }
}

func userReadableBuffer(_ va: UInt, _ count: UInt) -> UnsafePointer<UInt8>? {
    if count == 0 {
        return UnsafePointer<UInt8>(bitPattern: va == 0 ? userAccessMinVA : va)
    }
    guard userRangeMapped(va, count) else { return nil }
    return UnsafePointer<UInt8>(bitPattern: va)
}

func userWritableBuffer(_ va: UInt, _ count: UInt) -> UnsafeMutablePointer<UInt8>? {
    if count == 0 {
        return UnsafeMutablePointer<UInt8>(bitPattern: va == 0 ? userAccessMinVA : va)
    }
    guard userRangeWritable(va, count) else { return nil }
    return UnsafeMutablePointer<UInt8>(bitPattern: va)
}

func userCString(_ va: UInt, maxLen: Int = userAccessMaxCString) -> UnsafePointer<UInt8>? {
    if va == 0 || maxLen <= 0 { return nil }
    var off: UInt = 0
    while off < UInt(maxLen) {
        let cur = va + off
        if !userRangeMapped(cur, 1) { return nil }
        let p = UnsafePointer<UInt8>(bitPattern: cur)!
        if p.pointee == 0 {
            return UnsafePointer<UInt8>(bitPattern: va)
        }
        off += 1
    }
    return nil
}
