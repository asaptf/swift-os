// SPDX-License-Identifier: Apache-2.0
// datafsunlinkprobe.swift — guest side of datafs-unlink-open-test.
//
//   datafsunlinkprobe run    use files on /data after their names are gone
//   datafsunlinkprobe hold   keep deleted files open until the machine is cut off
//   datafsunlinkprobe after  check the files at the next boot
//
// Each case opens a file, removes its name, creates another file (which gets the
// first free inode) and then uses the old descriptor. The new file must not change
// and the old one must keep its contents. Each step prints
// `DUP: <step> rc=<n> want=<n> ok|BAD`, and a verb ends with `DUP: <verb> bad=<n>` and
// then `DUP: <verb> end`, so that whoever waits for the end sees the whole count.

private let oRdOnly: Int32 = 0
private let oCreateRW: Int32 = 2 | 0x40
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
    put("DUP: "); put(step)
    put(" rc="); putInt(rc)
    put(" want="); putInt(want)
    if rc == want { put(" ok\n") } else { put(" BAD\n"); bad += 1 }
}

private func cstr(_ s: StaticString) -> UnsafePointer<CChar> {
    UnsafeRawPointer(s.utf8Start).assumingMemoryBound(to: CChar.self) // literals end in NUL
}

private func ascii(_ c: Unicode.Scalar) -> UInt8 { UInt8(c.value) }

// Write `count` copies of `c` at `offset`; returns write()'s result.
private func fill(_ fd: Int32, _ c: Unicode.Scalar, _ count: Int, at offset: Int = 0) -> Int {
    _ = swiftos_lseek(fd, offset, 0)
    let buf = [UInt8](repeating: ascii(c), count: count)
    return buf.withUnsafeBytes { swiftos_write(fd, $0.baseAddress!, UInt(count)) }
}

// The file's length if every byte is `c`, else -1 - (offset of the first other byte).
private func onlyHolds(_ fd: Int32, _ c: Unicode.Scalar) -> Int {
    _ = swiftos_lseek(fd, 0, 0)
    var buf = [UInt8](repeating: 0, count: 512)
    var total = 0
    while true {
        let n = buf.withUnsafeMutableBytes { swiftos_read(fd, $0.baseAddress!, 512) }
        if n <= 0 { return total }
        for i in 0..<n where buf[i] != ascii(c) { return -1 - (total + i) }
        total += n
    }
}

private func create(_ path: StaticString, _ c: Unicode.Scalar, _ count: Int) -> Int32 {
    let fd = swiftos_open(cstr(path), oCreateRW)
    if fd < 0 || fill(fd, c, count) != count { put("DUP: cannot create "); put(path); put(" BAD\n"); bad += 1 }
    return fd
}

private func createClosed(_ path: StaticString, _ c: Unicode.Scalar, _ count: Int) {
    _ = swiftos_close(create(path, c, count))
}

private func contents(_ path: StaticString, _ c: Unicode.Scalar) -> Int {
    let fd = swiftos_open(cstr(path), oRdOnly)
    if fd < 0 { return Int(fd) }
    let rc = onlyHolds(fd, c)
    _ = swiftos_close(fd)
    return rc
}

private func unlink(_ path: StaticString) -> Int { Int(swiftos_unlink(cstr(path))) }

private func unlinked() {
    let a = create("/data/a", "A", 5)
    expect("unlink: rc", unlink("/data/a"), 0)
    expect("unlink: name", contents("/data/a", "A"), eNoEntry)
    createClosed("/data/b", "B", 5)
    expect("unlink: old file is readable", onlyHolds(a, "A"), 5)
    expect("unlink: old file is writable", fill(a, "a", 2 * block), 2 * block)
    expect("unlink: new file after that write", contents("/data/b", "B"), 5)
    expect("unlink: old file after it", onlyHolds(a, "a"), 2 * block)
    expect("unlink: ftruncate the old file", Int(swiftos_ftruncate(a, 0)), 0)
    expect("unlink: new file after that", contents("/data/b", "B"), 5)
    expect("unlink: fsync the old file", Int(swiftos_fsync(a)), 0)
    // datafs files cannot be mapped, so no mapping can outlive the descriptors.
    expect("unlink: mmap is refused", Int(swiftos_mmap_file(create("/data/m", "M", 5), 5, 1)), 0)
    expect("unlink: close", Int(swiftos_close(a)), 0)
    expect("unlink: new file after close", contents("/data/b", "B"), 5)
}

// Two open() calls and a dup-like copy: only the last close may free the file.
private func openedTwice() {
    let first = create("/data/twice", "T", 5)
    let second = swiftos_open(cstr("/data/twice"), 2)
    expect("twice: unlink", unlink("/data/twice"), 0)
    expect("twice: first close", Int(swiftos_close(first)), 0)
    createClosed("/data/twice", "U", 5) // the same name, a different file
    expect("twice: write through the second", fill(second, "t", 9), 9)
    expect("twice: new file", contents("/data/twice", "U"), 5)
    expect("twice: old file", onlyHolds(second, "t"), 9)
    expect("twice: last close", Int(swiftos_close(second)), 0)
    expect("twice: new file after it", contents("/data/twice", "U"), 5)
}

private func replaced() {
    let old = create("/data/target", "O", 5)
    createClosed("/data/source", "S", 5)
    expect("rename: rc", Int(swiftos_rename(cstr("/data/source"), cstr("/data/target"))), 0)
    createClosed("/data/after", "N", 5)
    expect("rename: write to the replaced file", fill(old, "o", 9), 9)
    expect("rename: target", contents("/data/target", "S"), 5)
    expect("rename: file created after", contents("/data/after", "N"), 5)
    expect("rename: replaced file", onlyHolds(old, "o"), 9)
    expect("rename: close", Int(swiftos_close(old)), 0)
}

// Returns true in the forked child, which must then exit with status `bad`.
private func inherited() -> Bool {
    var toChild: [Int32] = [-1, -1]
    _ = toChild.withUnsafeMutableBufferPointer { swiftos_pipe($0.baseAddress!) }
    let fd = create("/data/forked", "F", 5)
    let pid = swiftos_fork()
    if pid == 0 {
        // Wait until the parent has closed its copy and created another file. This
        // copy is then the last one; exiting closes it.
        var go: UInt8 = 0
        _ = swiftos_read(toChild[0], &go, 1)
        bad = fill(fd, "f", 9) == 9 && onlyHolds(fd, "f") == 9 ? 0 : 1
        return true
    }
    expect("fork: unlink", unlink("/data/forked"), 0)
    expect("fork: parent's close", Int(swiftos_close(fd)), 0)
    createClosed("/data/forknew", "N", 5)
    var go: UInt8 = 1
    _ = swiftos_write(toChild[1], &go, 1)
    var status: Int32 = -1
    _ = swiftos_waitpid(pid, &status)
    expect("fork: child used the old file", Int(status), 0)
    expect("fork: new file", contents("/data/forknew", "N"), 5)
    _ = swiftos_close(toChild[0]); _ = swiftos_close(toChild[1])
    return false
}

// The only descriptor is inside an IPC message when the name goes away.
private func passed() {
    var ends: [Int32] = [-1, -1]
    _ = ends.withUnsafeMutableBufferPointer { swiftos_endpoint_create($0.baseAddress!) }
    let fd = create("/data/sent", "S", 5)
    var byte: UInt8 = 0
    expect("ipc: send the descriptor", swiftos_ipc_send(ends[0], &byte, 1, fd), 0)
    expect("ipc: unlink", unlink("/data/sent"), 0)
    createClosed("/data/sentnew", "N", 5)
    var got: Int32 = -1
    _ = swiftos_ipc_recv(ends[1], &byte, 1, &got)
    expect("ipc: write through the received one", fill(got, "s", 9), 9)
    expect("ipc: new file", contents("/data/sentnew", "N"), 5)
    expect("ipc: old file", onlyHolds(got, "s"), 9)
    expect("ipc: close", Int(swiftos_close(got)), 0)
    _ = swiftos_close(ends[0]); _ = swiftos_close(ends[1])
}

// Leave two deleted files open, with data, index blocks and synced to the disk.
private func hold() {
    let a = create("/data/held1", "H", 5)
    let b = create("/data/held2", "H", 3 * block)
    createClosed("/data/kept", "K", 5)
    if unlink("/data/held1") != 0 || unlink("/data/held2") != 0 || swiftos_fsync(b) != 0 { bad += 1 }
    if onlyHolds(a, "H") != 5 || onlyHolds(b, "H") != 3 * block { bad += 1 }
}

// The files deleted while open are gone, all the others are intact.
private func after() {
    expect("after: first held file", contents("/data/held1", "H"), eNoEntry)
    expect("after: second held file", contents("/data/held2", "H"), eNoEntry)
    expect("after: file created while they were open", contents("/data/kept", "K"), 5)
    expect("after: file created after an unlink", contents("/data/b", "B"), 5)
    expect("after: renamed file", contents("/data/target", "S"), 5)
}

private func finish(_ verb: StaticString) {
    put("DUP: "); put(verb); put(" bad="); putInt(bad)
    put("\nDUP: "); put(verb); put(" end\n")
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    guard let argv = argv, argc == 2, let verb = argv[1] else {
        put("usage: datafsunlinkprobe run|hold|after\n")
        return 2
    }
    if verb[0] == 0x68 { // 'h'
        hold()
        finish("hold")
        while true { swiftos_nanosleep(60, 0) }
    }
    if verb[0] == 0x61 { // 'a'
        after()
        finish("after")
        return bad == 0 ? 0 : 1
    }
    unlinked()
    openedTwice()
    replaced()
    if inherited() { return bad == 0 ? 0 : 1 }
    passed()
    finish("run")
    return bad == 0 ? 0 : 1
}
