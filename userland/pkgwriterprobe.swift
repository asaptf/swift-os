// SPDX-License-Identifier: Apache-2.0
// pkgwriterprobe.swift — checks that the package store has one writer at a time.
//
// Needs a writable package store and root. A child starts a streamed install and holds
// it, while this process tries to write:
//
//   busy     every other way to write the store gets EAGAIN, and so do the calls that
//            belong to somebody else's stream;
//   aborted  the store is free again after the child gives up its install;
//   killed   and also after the child is killed in the middle of it, as Ctrl-C does to
//            `pkg install`.
//
// Installs nothing. Prints `pkgwriterprobe: OK` and exits with 0, or says what is wrong
// and exits with 1.

private let eagain: Int32 = -11
private let sigkill: Int32 = 9

private var failed = false

private func say(_ s: StaticString) {
    s.withUTF8Buffer { b in _ = swiftos_write(1, b.baseAddress, UInt(b.count)) }
}

private func putInt(_ v: Int32) {
    if v < 0 { swiftos_putc(0x2D) }
    let m = v.magnitude
    if m >= 10 { putInt(Int32(m / 10)) }
    swiftos_putc(UInt8(0x30 + m % 10))
}

private func expect(_ what: StaticString, _ got: Int32, _ want: Int32) {
    if got == want { return }
    failed = true
    say("pkgwriterprobe: FAIL "); say(what)
    say(": got "); putInt(got); say(", expected "); putInt(want); say("\n")
}

private func cString<T>(_ s: StaticString, _ body: (UnsafePointer<CChar>) -> T) -> T {
    s.withUTF8Buffer { b in
        b.baseAddress!.withMemoryRebound(to: CChar.self, capacity: b.count + 1, body)
    }
}

private func beginStream() -> Int32 {
    let hash = [UInt8](repeating: 0, count: 32)
    return cString("writerprobe") { name in
        cString("1.0_1") { version in swiftos_pkg_stream_begin(name, version, 4096, hash) }
    }
}

/// Start a child that begins an install. Returns once it holds the store. The child
/// gives the install up when `release` is closed or written to.
private func startWriter() -> (pid: Int32, release: Int32) {
    var ready: [Int32] = [-1, -1]
    var release: [Int32] = [-1, -1]
    if swiftos_pipe(&ready) != 0 || swiftos_pipe(&release) != 0 {
        say("pkgwriterprobe: FAIL pipe\n"); swiftos_exit(1)
    }
    let pid = swiftos_fork()
    if pid < 0 { say("pkgwriterprobe: FAIL fork\n"); swiftos_exit(1) }
    var byte: UInt8 = 1
    if pid == 0 {
        _ = swiftos_close(ready[0]); _ = swiftos_close(release[1])
        expect("begin in the child", beginStream(), 0)
        if failed { swiftos_exit(1) }
        _ = swiftos_write(ready[1], &byte, 1)
        _ = swiftos_read(release[0], &byte, 1)
        expect("abort by the owner", swiftos_pkg_stream_abort(), 0)
        swiftos_exit(failed ? 1 : 0)
    }
    _ = swiftos_close(ready[1]); _ = swiftos_close(release[0])
    if swiftos_read(ready[0], &byte, 1) != 1 { // the child ended without the store
        _ = swiftos_waitpid(pid, nil)
        swiftos_exit(1)
    }
    _ = swiftos_close(ready[0])
    return (pid, release[1])
}

private func expectStoreIsFree(_ after: StaticString) {
    expect(after, beginStream(), 0)
    expect("abort", swiftos_pkg_stream_abort(), 0)
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    var status: Int32 = 0
    var byte: UInt8 = 0

    var writer = startWriter()
    expect("a second stream", beginStream(), eagain)
    expect("a local install", cString("x") { swiftos_pkg_install(0, $0, $0) }, eagain)
    expect("a removal", cString("x") { swiftos_pkg_remove($0) }, eagain)
    expect("a write to the child's stream", swiftos_pkg_stream_write(&byte, 1), eagain)
    expect("a commit of the child's stream", swiftos_pkg_stream_commit(), eagain)
    expect("an abort of the child's stream", swiftos_pkg_stream_abort(), eagain)
    _ = swiftos_close(writer.release)
    _ = swiftos_waitpid(writer.pid, &status)
    expect("the status of the child", status, 0)
    expectStoreIsFree("begin after an abort")

    writer = startWriter()
    expect("kill", swiftos_kill(writer.pid, sigkill), 0)
    _ = swiftos_waitpid(writer.pid, &status)
    expect("the signal that ended the child", status & 0x7f, sigkill)
    expectStoreIsFree("begin after the writer was killed")
    _ = swiftos_close(writer.release)

    if failed { return 1 }
    say("pkgwriterprobe: OK\n")
    return 0
}
