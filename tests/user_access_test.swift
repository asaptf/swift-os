// SPDX-License-Identifier: Apache-2.0
// user_access_test.swift — host unit test for kernel/user/user_access.swift.
//
// Every syscall that copies to/from EL0 goes through userReadableBuffer/
// userWritableBuffer/userCString. They are the kernel's guard against a user
// process handing in a kernel pointer, an unmapped page, a length that overflows
// va+count, or a range that straddles a mapped→unmapped boundary. In the OS these
// reject paths only fire on a buggy/hostile process, so they are barely exercised.
// This test links the guards against a fake address space and pins every rejection
// (and the few accept cases) so a regression that widens the window or drops an
// overflow check is caught on the host in milliseconds.
//
// The helpers that return a pointer at the user VA never dereference it; the test only
// inspects nil-ness there. UserBuffer copies through fakes of the routines in
// user_copy.S, which stop at a page that is not accessible, as the real ones do.
//
//   compiled as:  swiftc tests/user_access_test.swift kernel/user/user_access.swift kernel/errno.swift

import Foundation

// ---- fakes for the bridges user_access.swift depends on ---------------------

enum PageAllocator { static let pageSize: UInt = 4096 }

var uaMapped: Set<UInt> = []      // page-base VAs that translate succeeds on
var uaWritable: Set<UInt> = []    // page-base VAs that prepare-write succeeds on
var uaTtbr: UInt = 0x1000

func processCurrentAddressSpace() -> UInt { uaTtbr }
func processCurrentAddressSpaceActiveCpuMask() -> UInt64 { 1 }
func processWithCurrentAddressSpaceLocked<T>(_ body: () -> T) -> T {
    uaLockCount += 1
    return body()
}
func address_space_translate(_ ttbr0: UInt, _ va: UInt) -> UInt {
    let pb = va & ~(PageAllocator.pageSize - 1)
    return uaMapped.contains(pb) ? (pb | 0x1) : 0     // any nonzero "PA"
}
func addressSpacePrepareWriteForActiveCpuMask(_ ttbr0: UInt, _ va: UInt, _ mask: UInt64) -> Bool {
    let pb = va & ~(PageAllocator.pageSize - 1)
    if uaWritable.contains(pb) { uaCow.remove(pb) }
    return uaWritable.contains(pb)
}

var uaLockCount = 0               // times the address-space lock was taken
var uaCow: Set<UInt> = []         // writable pages that need prepare-write first
var uaMemory: [UInt: UInt8] = [:] // user memory by VA

func user_copy_in(_ dst: UnsafeMutableRawPointer!, _ src: UInt, _ count: UInt) -> UInt {
    for i in 0..<count {
        if !uaMapped.contains((src + i) & ~(PageAllocator.pageSize - 1)) { return count - i }
        dst.storeBytes(of: uaMemory[src + i] ?? 0, toByteOffset: Int(i), as: UInt8.self)
    }
    return 0
}
func user_copy_out(_ dst: UInt, _ src: UnsafeRawPointer!, _ count: UInt) -> UInt {
    for i in 0..<count {
        let page = (dst + i) & ~(PageAllocator.pageSize - 1)
        if !uaWritable.contains(page) || uaCow.contains(page) { return count - i }
        uaMemory[dst + i] = src.load(fromByteOffset: Int(i), as: UInt8.self)
    }
    return 0
}

// ---- harness ----------------------------------------------------------------

var failures = 0
func check(_ cond: Bool, _ what: String) {
    if cond { print("ok: \(what)") }
    else { failures += 1; FileHandle.standardError.write(Data("FAIL: \(what)\n".utf8)) }
}

let MINVA: UInt = 0x8000_0000
let MAXVA: UInt = 0x4_0000_0000
let PAGE: UInt = 4096

func bytesAt(_ va: UInt, _ count: Int) -> [UInt8] { (0..<UInt(count)).map { uaMemory[va + $0] ?? 0 } }

func testUserBuffer() {
    let pages = [MINVA, MINVA + PAGE, MINVA + 2 * PAGE]
    let start = MINVA + PAGE - 100
    let data = (0..<300).map { UInt8(truncatingIfNeeded: $0) }
    var into = [UInt8](repeating: 0, count: 300)
    uaMapped = Set(pages); uaWritable = Set(pages); uaCow = []; uaMemory = [:]

    check(UserBuffer(readable: 0x4008_0000, 16) == nil, "UserBuffer rejects a kernel address")
    check(UserBuffer(writable: MINVA + 3 * PAGE - 8, 16) == nil, "UserBuffer rejects a range that leaves the mapping")
    guard let user = UserBuffer(writable: start, 300) else { return check(false, "UserBuffer accepts a mapped range") }

    uaLockCount = 0
    check(user.copyOut(0, from: data, 300) == 300 && bytesAt(start, 300) == data, "copyOut across a page boundary")
    check(user.copyIn(0, to: &into, 300) == 300 && into == data, "copyIn across a page boundary")
    check(user.copyOut(300, from: data, 0) == 0, "an empty copy at the end is fine")
    check(uaLockCount == 0, "no lock is taken when nothing faults")

    // fork in another thread: both pages are copy-on-write again.
    uaMemory = [:]; uaCow = Set(pages); uaLockCount = 0
    check(user.copyOut(0, from: data, 300) == 300 && bytesAt(start, 300) == data, "copyOut resumes after copy-on-write")
    check(uaLockCount == 2, "one lock for each page that faulted")

    // munmap or mprotect in another thread: the second page is gone.
    uaMemory = [:]; uaMapped = [MINVA]; uaWritable = [MINVA]
    check(user.copyOut(0, from: data, 300) == 100, "copyOut stops at the page that is gone")
    check(user.copyOut(100, from: data, 200) == 0, "copyOut reports 0 if nothing can be copied")
    check(user.copyIn(0, to: &into, 300) == 100, "copyIn stops at the page that is gone")
    check(user.forEachPiece { _, n in n } == 100, "forEachPiece returns what it passed on")
    check(user.forEachPiece(from: 100) { _, n in n } == Errno.fault.code, "forEachPiece returns EFAULT for nothing")

    // Ring buffers that wrap around.
    uaMapped = Set(pages); uaWritable = Set(pages); uaMemory = [:]
    var ring = [UInt8](0..<10)
    check(user.copyOut(5, fromRing: &ring, capacity: 10, head: 7, 6) == 6
          && bytesAt(start + 5, 6) == [7, 8, 9, 0, 1, 2], "copyOut from a ring that wraps")
    check(user.copyIn(5, toRing: &ring, capacity: 10, tail: 8, 3) == 3
          && ring == [9, 1, 2, 3, 4, 5, 6, 7, 7, 8], "copyIn to a ring that wraps")
    _ = user.copyOut(0, from: data, 300)
    var seen: [UInt8] = []
    let used = user.forEachPiece { bytes, n in
        let take = min(n, 270 - seen.count)
        seen += UnsafeBufferPointer(start: bytes, count: take)
        return take
    }
    check(used == 270 && seen == Array(data[..<270]), "forEachPiece ends when a piece is not used up")
    uaMapped = []; uaWritable = []
}

@main
struct UserAccessTest {
    static func main() {
        uaMapped = []; uaWritable = []

        // ---- reject: kernel / device / out-of-window addresses --------------
        check(userReadableBuffer(0x4008_0000, 16) == nil, "kernel-range VA rejected")
        check(userReadableBuffer(0x0000_1000, 16) == nil, "low/device VA rejected")
        check(userReadableBuffer(MAXVA, 16) == nil, "VA at top of window rejected")
        check(userReadableBuffer(MAXVA + 0x1000, 16) == nil, "VA past window rejected")

        // ---- reject: overflow / oversized length ----------------------------
        check(userReadableBuffer(MINVA, UInt(Int.max) + 1) == nil, "count > Int.max rejected")
        // va+count would run past the window; guarded *before* forming va+count.
        check(userReadableBuffer(MAXVA - 0x10, 0x20) == nil, "range overrunning window rejected")
        check(userReadableBuffer(MAXVA - 0x1000, UInt.max) == nil, "near-UInt.max count rejected")

        // ---- reject: unmapped page ------------------------------------------
        check(userReadableBuffer(MINVA, 16) == nil, "unmapped user page rejected")

        // ---- accept: a fully mapped range -----------------------------------
        uaMapped = [MINVA]
        check(userReadableBuffer(MINVA, 16) != nil, "mapped user page accepted")
        check(userReadableBuffer(MINVA + 0x100, 0x80) != nil, "mapped sub-range accepted")

        // ---- straddling boundary: 2nd page unmapped must reject -------------
        // va in the last 16 bytes of page 0, count spills into page 1.
        let straddleVA = MINVA + PAGE - 16
        uaMapped = [MINVA]                                   // page 1 (MINVA+PAGE) NOT mapped
        check(userReadableBuffer(straddleVA, 0x20) == nil, "range crossing into unmapped page rejected")
        uaMapped = [MINVA, MINVA + PAGE]                     // map both pages
        check(userReadableBuffer(straddleVA, 0x20) != nil, "range crossing two mapped pages accepted")

        // ---- count == 0 is a valid empty buffer (never dereferenced) --------
        check(userReadableBuffer(MINVA, 0) != nil, "zero-length buffer at a VA accepted")
        check(userReadableBuffer(0, 0) != nil, "zero-length buffer at NULL accepted")

        // ---- writable buffer: must resolve the COW/write path ---------------
        uaMapped = [MINVA]; uaWritable = []
        check(userWritableBuffer(MINVA, 16) == nil, "mapped-but-unwritable page rejected for write")
        uaWritable = [MINVA]
        check(userWritableBuffer(MINVA, 16) != nil, "writable page accepted for write")
        check(userWritableBuffer(0x4008_0000, 16) == nil, "kernel-range VA rejected for write")

        testUserBuffer()

        // ---- userCString rejects (return before any dereference) ------------
        check(userCString(0) == nil, "NULL C-string rejected")
        check(userCString(MINVA, maxLen: 0) == nil, "non-positive maxLen rejected")
        check(userCString(0x4008_0000) == nil, "kernel-range C-string rejected")

        // ---- SPSR that sigreturn takes from the user stack ------------------
        check(userModeSPSR(0xA000_0000) == 0xA000_0000, "condition flags kept")
        check(userModeSPSR(0x5) == 0, "EL1h turned into EL0t")
        check(userModeSPSR(0x3C0) == 0, "interrupt masks cleared")
        check(userModeSPSR(0x10) == 0, "AArch32 state cleared")
        check(userModeSPSR(UInt.max) == 0xF000_0000, "every other SPSR bit cleared")

        // ---- single addresses that sigreturn loads into ELR and SP_EL0 ------
        check(!userAddressIsValid(0x4008_0000), "kernel PC rejected")
        check(!userAddressIsValid(MINVA - 4), "PC just below the window rejected")
        check(userAddressIsValid(MINVA), "PC at the bottom of the window accepted")
        check(userAddressIsValid(MAXVA - 4), "PC at the top of the window accepted")
        check(!userAddressIsValid(MAXVA), "PC past the window rejected")
        check(!userStackPointerIsValid(MINVA - 16), "SP below the window rejected")
        check(userStackPointerIsValid(MAXVA), "SP of an empty stack at the window top accepted")
        check(!userStackPointerIsValid(MAXVA + 16), "SP past the window rejected")
        check(!userStackPointerIsValid(UInt.max), "SP at the top of the address space rejected")

        if failures == 0 {
            print("PASS: user_access guards reject kernel/unmapped/overflow/straddling ranges")
            exit(0)
        } else {
            FileHandle.standardError.write(Data("FAIL: \(failures) user_access assertion(s) failed\n".utf8))
            exit(1)
        }
    }
}
