// SPDX-License-Identifier: Apache-2.0
// tmpfsdemo.swift — deleted tmpfs files give their memory back, but not too early.
//
//   tmpfsdemo         create, grow, replace and delete files and directories, and use
//                     them while they are deleted but still held
//   tmpfsdemo slots   create and delete more directories than the node table holds
//
// The kernel's reclaim self-test runs the first form and compares the live kernel heap
// bytes before and after, so everything created here must be gone at exit. Each held
// object is followed by new ones, which take over its node if it was freed too early.
// Everything happens in /tmp/tmpfsdemo, which must not exist yet.

private let oRdOnly: Int32 = 0
private let oCreateRW: Int32 = 2 | 0x40
private let eNoEntry = -2
private let block = 4096

private var failures = 0

private func put(_ s: StaticString) {
    s.withUTF8Buffer { b in for c in b { swiftos_putc(c) } }
}

private func check(_ step: StaticString, _ ok: Bool) {
    if ok { return }
    failures += 1
    put("tmpfsdemo: FAIL "); put(step); put("\n")
}

private func cstr(_ s: StaticString) -> UnsafePointer<CChar> {
    UnsafeRawPointer(s.utf8Start).assumingMemoryBound(to: CChar.self) // literals end in NUL
}

private func unlink(_ path: StaticString) -> Bool { swiftos_unlink(cstr(path)) == 0 }
private func mkdir(_ path: StaticString) -> Bool { swiftos_mkdir(cstr(path)) == 0 }
private func rmdir(_ path: StaticString) -> Bool { swiftos_rmdir(cstr(path)) == 0 }
private func rename(_ from: StaticString, _ to: StaticString) -> Bool {
    swiftos_rename(cstr(from), cstr(to)) == 0
}

/// Write `count` copies of `c` from the start of the file.
private func fill(_ fd: Int32, _ c: UInt8, _ count: Int) -> Bool {
    _ = swiftos_lseek(fd, 0, 0)
    return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { buf in
        for i in 0..<512 { buf[i] = c }
        var done = 0
        while done < count {
            let want = min(512, count - done)
            if swiftos_write(fd, buf.baseAddress!, UInt(want)) != want { return false }
            done += want
        }
        return true
    }
}

/// Whether the file is exactly `count` copies of `c`.
private func holds(_ fd: Int32, _ c: UInt8, _ count: Int) -> Bool {
    _ = swiftos_lseek(fd, 0, 0)
    return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { buf in
        var total = 0
        while true {
            let n = swiftos_read(fd, buf.baseAddress!, 512)
            if n <= 0 { return n == 0 && total == count }
            for i in 0..<n where buf[i] != c { return false }
            total += n
        }
    }
}

private func create(_ path: StaticString, _ c: UInt8, _ count: Int) -> Int32 {
    let fd = swiftos_open(cstr(path), oCreateRW)
    check("create", fd >= 0 && fill(fd, c, count))
    return fd
}

private func createClosed(_ path: StaticString, _ c: UInt8, _ count: Int) {
    _ = swiftos_close(create(path, c, count))
}

private func contents(_ path: StaticString, _ c: UInt8, _ count: Int) -> Bool {
    let fd = swiftos_open(cstr(path), oRdOnly)
    if fd < 0 { return false }
    let ok = holds(fd, c, count)
    _ = swiftos_close(fd)
    return ok
}

private func createAndDelete() {
    for _ in 0..<32 {
        createClosed("/tmp/tmpfsdemo/loop", 0x41, 5)
        check("unlink", unlink("/tmp/tmpfsdemo/loop"))
    }
    // Growth copies the file into a larger buffer several times.
    let fd = create("/tmp/tmpfsdemo/grow", 0x47, 5 * block)
    check("grow: contents", holds(fd, 0x47, 5 * block))
    _ = swiftos_close(fd)
    check("grow: unlink", unlink("/tmp/tmpfsdemo/grow"))
}

private func deletedWhileOpen() {
    let first = create("/tmp/tmpfsdemo/open", 0x4F, 5)
    let second = swiftos_open(cstr("/tmp/tmpfsdemo/open"), 2)
    check("open: unlink", unlink("/tmp/tmpfsdemo/open"))
    check("open: name is gone", Int(swiftos_open(cstr("/tmp/tmpfsdemo/open"), oRdOnly)) == eNoEntry)
    check("open: first close", swiftos_close(first) == 0)
    createClosed("/tmp/tmpfsdemo/new", 0x4E, 5)
    check("open: old file is readable", holds(second, 0x4F, 5))
    check("open: old file can grow", fill(second, 0x6F, 2 * block) && holds(second, 0x6F, 2 * block))
    check("open: new file", contents("/tmp/tmpfsdemo/new", 0x4E, 5))
    check("open: last close", swiftos_close(second) == 0)
    check("open: new file after it", contents("/tmp/tmpfsdemo/new", 0x4E, 5))
    check("open: cleanup", unlink("/tmp/tmpfsdemo/new"))
}

private func replaced() {
    let old = create("/tmp/tmpfsdemo/target", 0x4F, 5)
    createClosed("/tmp/tmpfsdemo/source", 0x53, 5)
    check("rename", rename("/tmp/tmpfsdemo/source", "/tmp/tmpfsdemo/target"))
    createClosed("/tmp/tmpfsdemo/new", 0x4E, 5)
    check("rename: replaced file", fill(old, 0x6F, 9) && holds(old, 0x6F, 9))
    check("rename: target", contents("/tmp/tmpfsdemo/target", 0x53, 5))
    check("rename: file created after", contents("/tmp/tmpfsdemo/new", 0x4E, 5))
    _ = swiftos_close(old)
    check("rename: target after close", contents("/tmp/tmpfsdemo/target", 0x53, 5))
    check("rename: cleanup", unlink("/tmp/tmpfsdemo/target") && unlink("/tmp/tmpfsdemo/new"))
}

/// "dir/." names the directory itself, which must not be replaced by its own new child.
private func renamedOntoItself() {
    check("dot: create", mkdir("/tmp/tmpfsdemo/from") && mkdir("/tmp/tmpfsdemo/to"))
    check("dot: refused", !rename("/tmp/tmpfsdemo/from", "/tmp/tmpfsdemo/to/."))
    check("dot-dot: refused", !rename("/tmp/tmpfsdemo/from", "/tmp/tmpfsdemo/to/.."))
    makeOthers()
    check("dot: both are still there", rmdir("/tmp/tmpfsdemo/from") && rmdir("/tmp/tmpfsdemo/to"))
    removeOthers()
}

/// Returns true in the forked child, which must exit with status `failures`.
private func inherited() -> Bool {
    let fd = create("/tmp/tmpfsdemo/fork", 0x46, 5)
    check("fork: unlink", unlink("/tmp/tmpfsdemo/fork"))
    let pid = swiftos_fork()
    if pid == 0 {
        // The parent waits for this, so it is not the last descriptor.
        _ = swiftos_close(fd)
        createClosed("/tmp/tmpfsdemo/forknew", 0x4E, 5)
        return true
    }
    var status: Int32 = -1
    check("fork: child", swiftos_waitpid(pid, &status) == pid && status == 0)
    check("fork: old file", holds(fd, 0x46, 5))
    check("fork: new file", contents("/tmp/tmpfsdemo/forknew", 0x4E, 5))
    _ = swiftos_close(fd)
    check("fork: cleanup", unlink("/tmp/tmpfsdemo/forknew"))
    return false
}

private func cwdIs(_ path: StaticString) -> Bool {
    withUnsafeTemporaryAllocation(of: CChar.self, capacity: 128) { buf in
        let len = swiftos_getcwd(buf.baseAddress!, 128)
        if len != path.utf8CodeUnitCount { return false }
        for i in 0..<Int(len) where UInt8(bitPattern: buf[i]) != path.utf8Start[i] { return false }
        return true
    }
}

private func makeOthers() {
    check("dirs: create others", mkdir("/tmp/tmpfsdemo/one") && mkdir("/tmp/tmpfsdemo/two") && mkdir("/tmp/tmpfsdemo/three"))
}

private func removeOthers() {
    check("dirs: remove others", rmdir("/tmp/tmpfsdemo/one") && rmdir("/tmp/tmpfsdemo/two") && rmdir("/tmp/tmpfsdemo/three"))
}

/// A removed directory lives on as a cwd, and so does its removed parent.
private func removedCwd() {
    check("cwd: create", mkdir("/tmp/tmpfsdemo/dir") && mkdir("/tmp/tmpfsdemo/dir/inner"))
    check("cwd: chdir", swiftos_chdir(cstr("/tmp/tmpfsdemo/dir/inner")) == 0)
    check("cwd: remove", rmdir("/tmp/tmpfsdemo/dir/inner") && rmdir("/tmp/tmpfsdemo/dir"))
    makeOthers()
    check("cwd: keeps its path", cwdIs("/tmp/tmpfsdemo/dir/inner"))
    check("cwd: nothing can be created there", swiftos_open(cstr("file"), oCreateRW) < 0)
    check("cwd: up", swiftos_chdir(cstr("..")) == 0 && cwdIs("/tmp/tmpfsdemo/dir"))
    check("cwd: leave", swiftos_chdir(cstr("/")) == 0)
    removeOthers()
}

/// A deleted open file, with the directories above it removed as well.
private func removedAbove() {
    check("above: create", mkdir("/tmp/tmpfsdemo/dir") && mkdir("/tmp/tmpfsdemo/dir/inner"))
    let fd = create("/tmp/tmpfsdemo/dir/inner/file", 0x49, 5)
    check("above: remove", unlink("/tmp/tmpfsdemo/dir/inner/file") && rmdir("/tmp/tmpfsdemo/dir/inner") && rmdir("/tmp/tmpfsdemo/dir"))
    makeOthers()
    check("above: open file", fill(fd, 0x69, 9) && holds(fd, 0x69, 9))
    removeOthers()
    _ = swiftos_close(fd)
}

/// The node table has 6144 entries. Directories have no data buffer, so running out of
/// entries cannot be confused with running out of memory.
private func outlastNodeTable() -> Bool {
    for _ in 0..<6200 where !(mkdir("/tmp/tmpfsdemo/slot") && rmdir("/tmp/tmpfsdemo/slot")) { return false }
    return true
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = argv; _ = envp
    if !mkdir("/tmp/tmpfsdemo") {
        put("tmpfsdemo: FAIL cannot create /tmp/tmpfsdemo\n")
        return 1
    }
    if argc > 1 {
        let reused = outlastNodeTable()
        _ = rmdir("/tmp/tmpfsdemo")
        if reused { put("tmpfsdemo: node slots are reused OK\n") } else { put("tmpfsdemo: FAIL node table filled up\n") }
        return reused ? 0 : 1
    }
    createAndDelete()
    deletedWhileOpen()
    replaced()
    renamedOntoItself()
    if inherited() { return failures == 0 ? 0 : 1 }
    removedCwd()
    removedAbove()
    check("cleanup", rmdir("/tmp/tmpfsdemo"))
    if failures == 0 { put("tmpfsdemo: deleted files OK\n") }
    return failures == 0 ? 0 : 1
}
