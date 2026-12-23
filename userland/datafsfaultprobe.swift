// SPDX-License-Identifier: Apache-2.0
// datafsfaultprobe.swift — guest side of datafs-write-error-test.
//
//   datafsfaultprobe seed    create the files on healthy disks
//   datafsfaultprobe check   repeat file operations while QEMU fails chosen sectors
//
// The three volumes are named after what is broken on them in the `check` boot;
// tests/datafs_write_error_test.sh has the matching sector numbers. Each step
// prints `DFE: <step> rc=<n> want=<n> ok|BAD`, and the run ends with
// `DFE: <verb> done bad=<n>`.

private let oWrOnly: Int32 = 1
private let oCreat: Int32 = 0x40
private let oTrunc: Int32 = 0x80
private let eIO = -5
private let eNoEntry = -2
private let block = 4096

private var bad = 0

private func putInt(_ value: Int) {
    if value < 0 { swiftos_putc(0x2D) }
    var n = value.magnitude
    var divisor: UInt = 1
    while n / divisor >= 10 { divisor *= 10 }
    while divisor > 0 {
        swiftos_putc(UInt8(0x30 + n / divisor))
        n %= divisor
        divisor /= 10
    }
}

private func put(_ s: StaticString) {
    s.withUTF8Buffer { b in for c in b { swiftos_putc(c) } }
}

private func expect(_ step: StaticString, _ rc: Int, _ want: Int) {
    put("DFE: "); put(step)
    put(" rc="); putInt(rc)
    put(" want="); putInt(want)
    if rc == want { put(" ok\n") } else { put(" BAD\n"); bad += 1 }
}

private func cstr(_ s: StaticString) -> UnsafePointer<CChar> {
    UnsafeRawPointer(s.utf8Start).assumingMemoryBound(to: CChar.self) // literals end in NUL
}

// open() reduced to 0 or the errno, for steps that only care whether it worked.
private func tryOpen(_ path: StaticString, _ flags: Int32) -> Int {
    let fd = swiftos_open(cstr(path), flags)
    if fd < 0 { return Int(fd) }
    _ = swiftos_close(fd)
    return 0
}

// Write `count` bytes at `offset`; returns write()'s result.
private func writeAt(_ path: StaticString, _ flags: Int32, _ offset: Int, _ count: Int) -> Int {
    let fd = swiftos_open(cstr(path), flags)
    if fd < 0 { return Int(fd) }
    if offset > 0 { _ = swiftos_lseek(fd, offset, 0) }
    let buf = [UInt8](repeating: 0x61, count: count)
    let rc = buf.withUnsafeBytes { swiftos_write(fd, $0.baseAddress!, UInt(count)) }
    _ = swiftos_close(fd)
    return rc
}

private func truncate(_ path: StaticString, _ length: Int) -> Int {
    let fd = swiftos_open(cstr(path), oWrOnly)
    if fd < 0 { return Int(fd) }
    let rc = swiftos_ftruncate(fd, length)
    _ = swiftos_close(fd)
    return Int(rc)
}

private func size(_ path: StaticString) -> Int {
    let fd = swiftos_open(cstr(path), 0)
    if fd < 0 { return Int(fd) }
    let end = swiftos_lseek(fd, 0, 2)
    _ = swiftos_close(fd)
    return end
}

// How many of the 5 bytes at `offset` are not zero, or an errno; 5 if any is missing.
private func nonZero(_ path: StaticString, _ offset: Int) -> Int {
    let fd = swiftos_open(cstr(path), 0)
    if fd < 0 { return Int(fd) }
    _ = swiftos_lseek(fd, offset, 0)
    var buf = [UInt8](repeating: 0xFF, count: 5)
    let rc = buf.withUnsafeMutableBytes { swiftos_read(fd, $0.baseAddress!, 5) }
    _ = swiftos_close(fd)
    if rc < 0 { return Int(rc) }
    var n = 0
    for b in buf where b != 0 { n += 1 }
    return n
}

// Unlink a file while it is open; returns the results of unlink() and close().
private func unlinkOpen(_ path: StaticString) -> (unlink: Int, close: Int) {
    let fd = swiftos_open(cstr(path), oWrOnly)
    if fd < 0 { return (Int(fd), Int(fd)) }
    let rc = Int(swiftos_unlink(cstr(path)))
    return (rc, Int(swiftos_close(fd)))
}

private func fsync(_ path: StaticString) -> Int {
    let fd = swiftos_open(cstr(path), oWrOnly)
    if fd < 0 { return Int(fd) }
    let rc = swiftos_fsync(fd)
    _ = swiftos_close(fd)
    return Int(rc)
}

private func seed() {
    let create = oWrOnly | oCreat
    expect("seed bitmap/f1", writeAt("/mnt/bitmap/f1", create, 0, 5), 5)
    expect("seed bitmap/f2", writeAt("/mnt/bitmap/f2", create, 0, 3 * block), 3 * block)
    expect("seed bitmap/f3", writeAt("/mnt/bitmap/f3", create, 0, 5), 5)
    // Six files take inodes 1-6: 1-3 share a healthy sector with the root, 4-6 are
    // in the sector that will fail, together with inode 7, the next free one.
    expect("seed inode/f1", writeAt("/mnt/inode/f1", create, 0, 5), 5)
    expect("seed inode/f2", writeAt("/mnt/inode/f2", create, 0, 5), 5)
    expect("seed inode/f3", writeAt("/mnt/inode/f3", create, 0, 5), 5)
    expect("seed inode/f4", writeAt("/mnt/inode/f4", create, 0, 5), 5)
    expect("seed inode/f5", writeAt("/mnt/inode/f5", create, 0, 5), 5)
    expect("seed inode/f6", writeAt("/mnt/inode/f6", create, 0, 5), 5)
    expect("seed flush/f1", writeAt("/mnt/flush/f1", create, 0, 5), 5)
    expect("seed fsync", fsync("/mnt/flush/f1"), 0)
    expect("seed sync", Int(swiftos_sync()), 0)
}

private func check() {
    // The block bitmap cannot be written.
    expect("bitmap: write needing a block", writeAt("/mnt/bitmap/f1", oWrOnly, block, 5), eIO)
    expect("bitmap: size after it", size("/mnt/bitmap/f1"), 5)
    expect("bitmap: overwrite in place", writeAt("/mnt/bitmap/f1", oWrOnly, 0, 5), 5)
    expect("bitmap: first write of a new file", writeAt("/mnt/bitmap/new", oWrOnly | oCreat, 0, 5), eIO)
    expect("bitmap: truncate freeing blocks", truncate("/mnt/bitmap/f2", 0), eIO)
    expect("bitmap: size after it", size("/mnt/bitmap/f2"), 0)
    expect("bitmap: unlink", Int(swiftos_unlink(cstr("/mnt/bitmap/f1"))), eIO)
    expect("bitmap: name after it", tryOpen("/mnt/bitmap/f1", 0), eNoEntry)
    // An open file frees its blocks on the last close, so close() reports that.
    let deleted = unlinkOpen("/mnt/bitmap/f3")
    expect("bitmap: unlink an open file", deleted.unlink, 0)
    expect("bitmap: its last close", deleted.close, eIO)
    expect("bitmap: name after it", tryOpen("/mnt/bitmap/f3", 0), eNoEntry)

    // Zeroing one free data block fails, once.
    expect("zero: write needing that block", writeAt("/mnt/inode/f1", oWrOnly, block, 5), eIO)
    expect("zero: same write again", writeAt("/mnt/inode/f1", oWrOnly, block, 5), 5)

    // The inodes of f4, f5, f6 and the next new file cannot be written.
    expect("inode: append", writeAt("/mnt/inode/f4", oWrOnly, 5, 5), eIO)
    expect("inode: size after it", size("/mnt/inode/f4"), 5)
    expect("inode: truncate", truncate("/mnt/inode/f4", 0), eIO)
    expect("inode: size after it", size("/mnt/inode/f4"), 5)
    expect("inode: open with O_TRUNC", tryOpen("/mnt/inode/f5", oWrOnly | oTrunc), eIO)
    expect("inode: rename", Int(swiftos_rename(cstr("/mnt/inode/f5"), cstr("/mnt/inode/g5"))), eIO)
    expect("inode: old name after it", tryOpen("/mnt/inode/f5", 0), 0)
    expect("inode: rename over a file",
           Int(swiftos_rename(cstr("/mnt/inode/f2"), cstr("/mnt/inode/f6"))), eIO)
    expect("inode: target after it", size("/mnt/inode/f6"), 5)
    expect("inode: unlink", Int(swiftos_unlink(cstr("/mnt/inode/f6"))), eIO)
    expect("inode: name after it", tryOpen("/mnt/inode/f6", 0), 0)
    let kept = unlinkOpen("/mnt/inode/f6")
    expect("inode: unlink an open file", kept.unlink, eIO)
    expect("inode: its last close", kept.close, 0)
    expect("inode: file after it", size("/mnt/inode/f6"), 5)
    expect("inode: create", tryOpen("/mnt/inode/new", oWrOnly | oCreat), eIO)
    expect("inode: mkdir", Int(swiftos_mkdir(cstr("/mnt/inode/dir"))), eIO)
    expect("inode: healthy file still writes", writeAt("/mnt/inode/f3", oWrOnly, 5, 5), 5)
    expect("inode: fsync of a working cache", fsync("/mnt/inode/f3"), 0)

    // Storing f1's size fails twice, after the data was written. Those bytes must
    // not come back when the file grows over them.
    expect("grow: append", writeAt("/mnt/flush/f1", oWrOnly, 5, 5), eIO)
    expect("grow: longer append", writeAt("/mnt/flush/f1", oWrOnly, 5, 15), eIO)
    expect("grow: size after them", size("/mnt/flush/f1"), 5)
    expect("grow: ftruncate to 10", truncate("/mnt/flush/f1", 10), 0)
    expect("grow: stale bytes in it", nonZero("/mnt/flush/f1", 5), 0)
    expect("grow: write past the end", writeAt("/mnt/flush/f1", oWrOnly, 15, 5), 5)
    expect("grow: stale bytes before it", nonZero("/mnt/flush/f1", 10), 0)

    // One bitmap write fails, then the bitmap works again; flushes never do.
    expect("once: write needing a block", writeAt("/mnt/flush/f1", oWrOnly, block, 5), eIO)
    expect("once: same write again", writeAt("/mnt/flush/f1", oWrOnly, block, 5), 5)
    expect("flush: fsync", fsync("/mnt/flush/f1"), eIO)
    expect("flush: sync", Int(swiftos_sync()), eIO)
    expect("flush: unmount", Int(swiftos_unmount(cstr("/mnt/flush"))), eIO)
    expect("flush: gone after it", tryOpen("/mnt/flush/f1", 0), eNoEntry)
    expect("sync without that volume", Int(swiftos_sync()), 0)
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    guard let argv = argv, argc == 2, let verb = argv[1] else {
        put("usage: datafsfaultprobe seed|check\n")
        return 2
    }
    let seeding = verb[0] == 0x73 // 's'
    if seeding { seed(); put("DFE: seed") } else { check(); put("DFE: check") }
    put(" done bad="); putInt(bad); put("\n")
    return bad == 0 ? 0 : 1
}
