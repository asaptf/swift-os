// SPDX-License-Identifier: Apache-2.0
// killprobe.swift — checks who may signal whom. Run it as root.
//
//   rules   a process of another principal gets EPERM for every signal and for the
//           probe with 0; the same principal and an administrator may signal; nobody
//           can end init.
//   pty     Ctrl-C on a pseudo-terminal does not reach a foreground process that the
//           writer may not signal.
//   setuid  a user may not signal the /bin/sudo they started: it runs as root.
//   cell    a member of a cell cannot signal anything outside of it, although it runs
//           as root; its supervisor can signal the member.
//
// The guest is a forked child that gives up its identity with login(). Prints
// `killprobe: <MODE>-OK` and exits with 0, or says what went wrong and exits with 1.

private let eperm: Int32 = -1
private let esrch: Int32 = -3
private let sigint: Int32 = 2
private let sigkill: Int32 = 9
private let sigterm: Int32 = 15
private let initPid: Int32 = 1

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
    say("killprobe: FAIL "); say(what)
    say(": got "); putInt(got); say(", expected "); putInt(want); say("\n")
}

private func pause(_ ms: UInt) { swiftos_nanosleep(0, ms * 1_000_000) }

private func become(guest: Bool) {
    let rc = guest ? swiftos_login(3, 3, 2) : swiftos_login(2, 2, 14)
    if rc != 0 { say("killprobe: FAIL login\n"); swiftos_exit(1) }
}

/// Run `body` in a child and return the child's id. The child reports through its
/// exit status.
private func child(_ body: () -> Void) -> Int32 {
    let pid = swiftos_fork()
    if pid < 0 { say("killprobe: FAIL fork\n"); swiftos_exit(1) }
    if pid > 0 { return pid }
    failed = false
    body()
    swiftos_exit(failed ? 1 : 0)
}

private func sleepForever() { while true { swiftos_nanosleep(10, 0) } }

private func waitStatus(_ pid: Int32) -> Int32 {
    var status: Int32 = -1
    return swiftos_waitpid(pid, &status) == pid ? status : -1
}

/// The raw wait status of a process that died of `sig` has the signal in its low bits.
private func expectKilled(_ what: StaticString, _ pid: Int32, by sig: Int32) {
    expect(what, waitStatus(pid), sig)
}

private func expectAllRefused(_ pid: Int32) {
    expect("probe of a foreign process", swiftos_kill(pid, 0), eperm)
    expect("SIGTERM to a foreign process", swiftos_kill(pid, sigterm), eperm)
    expect("SIGKILL to a foreign process", swiftos_kill(pid, sigkill), eperm)
}

// ---- rules -------------------------------------------------------------------

@_cdecl("killprobe_idle_thread")
func idleThread(_ arg: UInt) { sleepForever() }

private func startThread(_ entry: @convention(c) (UInt) -> Void) -> Int32 {
    let size: UInt = 64 * 1024
    let stack = swiftos_mmap(size, SWIFTOS_PROT_READ | SWIFTOS_PROT_WRITE)
    if stack == 0 { return -1 }
    return swiftos_thread_create(UInt(bitPattern: unsafeBitCast(entry, to: UnsafeRawPointer.self)),
                                 0, stack + size)
}

private func rules() {
    let me = Int32(swiftos_getpid())
    let victim = child(sleepForever)
    let ignoring = child { _ = swiftos_ignore_interrupt(1); sleepForever() }
    let thread = startThread(idleThread)
    if thread <= 0 { say("killprobe: FAIL no thread\n"); failed = true }
    pause(50)

    let guest = child {
        become(guest: true)
        expectAllRefused(victim)
        expectAllRefused(me)
        expectAllRefused(thread)
        expectAllRefused(initPid)
        expect("ignored signal to a foreign process", swiftos_kill(ignoring, sigint), eperm)
        expect("a process that does not exist", swiftos_kill(9999, 0), esrch)

        expect("probe of itself", swiftos_kill(Int32(swiftos_getpid()), 0), 0)
        let own = child(sleepForever)
        pause(50)
        expect("probe of the own principal", swiftos_kill(own, 0), 0)
        expect("SIGTERM to the own principal", swiftos_kill(own, sigterm), 0)
        expectKilled("end of the own process", own, by: sigterm)
    }
    expect("the guest's checks", waitStatus(guest), 0)

    expect("the victim is still there", swiftos_kill(victim, 0), 0)
    expect("root to its own principal", swiftos_kill(victim, sigkill), 0)
    expectKilled("end of the victim", victim, by: sigkill)
    _ = swiftos_kill(ignoring, sigkill)
    _ = waitStatus(ignoring)

    let foreign = child { become(guest: true); sleepForever() }
    pause(50)
    expect("administrator to another principal", swiftos_kill(foreign, sigterm), 0)
    expectKilled("end of the guest's process", foreign, by: sigterm)

    expect("probe of init", swiftos_kill(initPid, 0), 0)
    expect("SIGKILL to init", swiftos_kill(initPid, sigkill), eperm)
    expect("SIGTERM to init", swiftos_kill(initPid, sigterm), eperm)
}

// ---- pty ---------------------------------------------------------------------

private func pressCtrlC(_ master: Int32) {
    var etx: UInt8 = 3
    expect("write to the terminal", Int32(swiftos_write(master, &etx, 1)), 1)
}

private func pty() {
    let victim = child(sleepForever)
    var master: Int32 = -1, slave: Int32 = -1
    if swiftos_openpty(&master, &slave) != 0 { say("killprobe: FAIL no terminal\n"); failed = true }
    pause(50)
    // Root may choose the victim, so only the check at the Ctrl-C itself protects it
    // from the guest, who inherits the terminal.
    expect("root chooses the foreground process", swiftos_pty_set_foreground(master, victim), 0)
    let guest = child {
        become(guest: true)
        pressCtrlC(master)
        expect("a foreign foreground process", swiftos_pty_set_foreground(master, victim), eperm)
        let own = child(sleepForever)
        pause(50)
        expect("the own foreground process", swiftos_pty_set_foreground(master, own), 0)
        pressCtrlC(master)
        expectKilled("end of the own process", own, by: sigint)
    }
    expect("the guest's checks", waitStatus(guest), 0)
    pause(50)
    _ = swiftos_kill(victim, sigterm)
    expectKilled("the victim lived until SIGTERM", victim, by: sigterm)
}

// ---- setuid ------------------------------------------------------------------

/// Call `body` with a NULL-terminated argv made of two words.
private func withArgv<R>(_ a: StaticString, _ b: StaticString,
                         _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
    withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<CChar>?.self, capacity: 3) { argv in
        argv[0] = UnsafeMutableRawPointer(mutating: a.utf8Start).assumingMemoryBound(to: CChar.self)
        argv[1] = UnsafeMutableRawPointer(mutating: b.utf8Start).assumingMemoryBound(to: CChar.self)
        argv[2] = nil
        return body(argv.baseAddress!)
    }
}

private func setuid() {
    let user = child {
        become(guest: false)
        _ = swiftos_close(0) // so that the pipe becomes the standard input
        var input: (Int32, Int32) = (-1, -1)
        let rc = withUnsafeMutableBytes(of: &input) {
            swiftos_pipe($0.baseAddress!.assumingMemoryBound(to: Int32.self))
        }
        if rc != 0 || input.0 != 0 { say("killprobe: FAIL no pipe\n"); failed = true; return }
        let sudo = child {
            _ = swiftos_close(input.1)
            _ = withArgv("sudo", "id") { swiftos_execv("/bin/sudo", $0) }
            failed = true
        }
        pause(500) // it waits for the password by now
        expect("SIGKILL to the own sudo", swiftos_kill(sudo, sigkill), eperm)
        _ = swiftos_close(input.1) // end of input: sudo gives up
        expect("sudo ended by itself", waitStatus(sudo), 1 << 8)
    }
    expect("the user's checks", waitStatus(user), 0)
}

// ---- cell --------------------------------------------------------------------

private func parse(_ s: UnsafePointer<CChar>) -> Int32 {
    var v: Int32 = 0
    var i = 0
    while s[i] != 0 { v = v * 10 + Int32(s[i]) - 0x30; i += 1 }
    return v
}

/// Start this program in the cell behind `cell` as `killprobe member PID`.
private func startMember(_ cell: Int32, target: Int32) -> Int32 {
    withUnsafeTemporaryAllocation(of: CChar.self, capacity: 12) { digits -> Int32 in
        var at = 11
        var rest = target
        digits[at] = 0
        repeat { at -= 1; digits[at] = CChar(0x30 + rest % 10); rest /= 10 } while rest > 0
        return withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<CChar>?.self, capacity: 4) { argv -> Int32 in
            withArgv("killprobe", "member") { head in argv[0] = head[0]; argv[1] = head[1] }
            argv[2] = digits.baseAddress! + at
            argv[3] = nil
            return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 4) { stdout -> Int32 in
                stdout[0] = 1; stdout[1] = 1; stdout[2] = 1 << 1; stdout[3] = 0 // fd 1, write only
                return Int32(swiftos_cell_spawn(cell, "/bin/killprobe", argv.baseAddress!,
                                                stdout.baseAddress!, 1))
            }
        }
    }
}

/// Runs in a cell, as root. `target` is outside of it, or 0 to be the target.
private func member(_ target: Int32) {
    if target == 0 { sleepForever() }
    expectAllRefused(target)
    expectAllRefused(initPid)
    let own = child(sleepForever)
    pause(50)
    expect("SIGTERM within the cell", swiftos_kill(own, sigterm), 0)
    expectKilled("end of the member", own, by: sigterm)
}

private func cell() {
    var rawA: UInt32 = 0, rawB: UInt32 = 0
    let a = swiftos_cell_create(nil, 0, 0, &rawA)
    let b = swiftos_cell_create(nil, 0, 0, &rawB)
    if a < 0 || b < 0 { say("killprobe: FAIL no cell\n"); failed = true; return }
    let neighbour = startMember(b, target: 0)
    expect("a member against a neighbour cell", waitStatus(startMember(a, target: neighbour)), 0)
    expect("a member against its supervisor", waitStatus(startMember(a, target: Int32(swiftos_getpid()))), 0)
    expect("the supervisor to a member", swiftos_kill(neighbour, sigterm), 0)
    expectKilled("end of the neighbour", neighbour, by: sigterm)
    expect("cell A is empty", swiftos_cell_destroy(a), 0)
    expect("cell B is empty", swiftos_cell_destroy(b), 0)
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    var name: StaticString = "?"
    switch argc >= 2 ? argv?[1]?[0] ?? 0 : 0 {
    case 0x72: name = "RULES"; rules()
    case 0x70: name = "PTY"; pty()
    case 0x73: name = "SETUID"; setuid()
    case 0x63: name = "CELL"; cell()
    case 0x6D where argc == 3:
        member(parse(argv![2]!))
        return failed ? 1 : 0
    default:
        say("usage: killprobe rules|pty|setuid|cell\n")
        return 2
    }
    say("killprobe: "); say(name); say(failed ? "-FAIL\n" : "-OK\n")
    return failed ? 1 : 0
}
