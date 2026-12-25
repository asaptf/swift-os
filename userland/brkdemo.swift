// SPDX-License-Identifier: Apache-2.0
// brkdemo.swift — M8c(1) heap demo: exercise the sbrk syscall.
//
// Validates that the kernel grows the process heap on demand (mapping pages from
// the PMM), including across a page boundary, and that memory given back and taken
// again is not lost: malloc trims and regrows the heap all the time. It must read
// as zero, also when a forked child still shares the old pages. The kernel's
// reclaim self-test runs this program and counts free frames.
//
// With an argument it asks for more heap than a small machine has, and checks that
// the refused request left the memory free.
//
// Nothing here may allocate: the Swift allocator uses the same break. That is why
// messages are plain literals; choosing one with ?: would build a String.

private let sbrkFail = UInt(bitPattern: -1)
private let pageBytes = 4096
private var inForkedChild = false

private func bytes(_ address: UInt) -> UnsafeMutablePointer<UInt8> {
    UnsafeMutablePointer<UInt8>(bitPattern: address)!
}

private func readWrite() -> Bool {
    let first = swiftos_sbrk(100)
    if first == sbrkFail { return false }
    for i in 0..<100 { bytes(first)[i] = UInt8(i) }
    for i in 0..<100 where bytes(first)[i] != UInt8(i) { return false }

    // Grow well past a page boundary and touch every byte.
    let second = swiftos_sbrk(8192)
    if second == sbrkFail { return false }
    for i in 0..<8192 { bytes(second)[i] = 0x5A }
    return bytes(second)[0] == 0x5A && bytes(second)[8191] == 0x5A
}

/// Grow by `count` bytes, check the memory reads as zero, dirty it, shrink back.
private func growShrink(_ count: Int) -> Bool {
    let start = swiftos_sbrk(count)
    if start == sbrkFail { return false }
    for i in stride(from: 0, to: count, by: 512) {
        if bytes(start)[i] != 0 { return false }
        bytes(start)[i] = 0xA5
    }
    return swiftos_sbrk(-count) == start + UInt(count) && swiftos_sbrk(0) == start
}

private func shrinkRegrow() -> Bool {
    // Round the break up to a page so each cycle owns whole pages.
    let tail = Int(swiftos_sbrk(0) % UInt(pageBytes))
    if tail != 0 && swiftos_sbrk(pageBytes - tail) == sbrkFail { return false }
    for _ in 0..<16 where !growShrink(16 * pageBytes) { return false }

    // After fork the pages are shared: the child's regrow must not zero ours.
    let shared = swiftos_sbrk(8192)
    if shared == sbrkFail { return false }
    bytes(shared)[0] = 0x77
    bytes(shared)[8191] = 0x77
    let pid = swiftos_fork()
    if pid == 0 {
        inForkedChild = true
        return swiftos_sbrk(-8192) != sbrkFail && growShrink(8192)
    }
    var status: Int32 = -1
    if pid < 0 || swiftos_waitpid(pid, &status) != pid || status != 0 { return false }
    if bytes(shared)[0] != 0x77 || bytes(shared)[8191] != 0x77 { return false }

    // Increments that overflow the address must fail, not trap the kernel.
    return swiftos_sbrk(Int.max) == sbrkFail && swiftos_sbrk(Int.min) == sbrkFail
}

/// Call after a refused sbrk: the break must not have moved, and the pages taken
/// on the way must be free again.
private func refusalLeftMemoryFree(_ old: UInt) -> Bool {
    let probe = UInt(16 << 20)
    let map = swiftos_mmap(probe, 3) // PROT_READ | PROT_WRITE
    if map == sbrkFail { return false }
    return swiftos_munmap(map, probe) == 0 && swiftos_sbrk(0) == old
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = argv; _ = envp
    if argc > 1 {
        let old = swiftos_sbrk(0)
        if swiftos_sbrk(1 << 30) != sbrkFail {
            swiftos_puts("brkdemo: refused grow not tested, 1 GiB was available\n")
            return 0
        }
        if refusalLeftMemoryFree(old) {
            swiftos_puts("brkdemo: refused grow OK\n")
            return 0
        }
        swiftos_puts("brkdemo: refused grow FAIL\n")
        return 1
    }
    if !readWrite() {
        swiftos_puts("brkdemo: FAIL\n")
        return 1
    }
    swiftos_puts("brkdemo: heap read/write OK\n")
    let cycles = shrinkRegrow()
    if inForkedChild { return cycles ? 0 : 1 }
    if !cycles {
        swiftos_puts("brkdemo: shrink FAIL\n")
        return 1
    }
    swiftos_puts("brkdemo: shrink and regrow OK\n")
    return 0
}
