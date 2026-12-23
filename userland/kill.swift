// SPDX-License-Identifier: Apache-2.0
// kill.swift — send a signal to processes (swift-os).
//
// Usage: kill [-SIGNAL] PID...
//
// SIGNAL is a number (0 only asks whether the process may be signalled) or a name
// with or without SIG; the default is TERM. The kernel decides who may signal whom,
// see processSignalPermission in kernel/user/process.swift. Exits with 1 if a signal
// could not be sent.
//
// STOP, TSTP and CONT have no names here: processes do not stop on swift-os, and the
// default action of these signals would end the target.

private typealias Bytes = UnsafePointer<CChar>

/// `text` as a decimal number, or -1. Limited to nine digits, so it cannot overflow.
private func parseNumber(_ text: Bytes) -> Int32 {
    var value: Int32 = 0
    var i = 0
    while text[i] != 0 {
        let c = UInt8(bitPattern: text[i])
        if c < 0x30 || c > 0x39 || i == 9 { return -1 }
        value = value * 10 + Int32(c - 0x30)
        i += 1
    }
    return i == 0 ? -1 : value
}

private func equals(_ text: Bytes, _ name: StaticString) -> Bool {
    let n = name.utf8Start
    var i = 0
    while i < name.utf8CodeUnitCount {
        if UInt8(bitPattern: text[i]) != n[i] { return false }
        i += 1
    }
    return text[i] == 0
}

/// The number of a signal given by number or name, or -1. The numbers are newlib's.
private func parseSignal(_ text: Bytes) -> Int32 {
    let number = parseNumber(text)
    if number >= 0 { return number }
    let sig = text[0] == 0x53 && text[1] == 0x49 && text[2] == 0x47 // "SIG"
    let name = sig ? text + 3 : text
    if equals(name, "HUP") { return 1 }
    if equals(name, "INT") { return 2 }
    if equals(name, "QUIT") { return 3 }
    if equals(name, "ABRT") { return 6 }
    if equals(name, "KILL") { return 9 }
    if equals(name, "ALRM") { return 14 }
    if equals(name, "TERM") { return 15 }
    if equals(name, "USR1") { return 30 }
    if equals(name, "USR2") { return 31 }
    return -1
}

private func complain(_ subject: Bytes, _ problem: StaticString) {
    swiftos_puts("kill: ")
    swiftos_puts(subject)
    problem.withUTF8Buffer { b in _ = swiftos_write(1, b.baseAddress, UInt(b.count)) }
}

private func usage() -> Int32 {
    swiftos_puts("usage: kill [-SIGNAL] PID...\n")
    return 2
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    guard let argv = argv else { return usage() }
    var next = 1
    var sig: Int32 = 15
    if argc > 1, let option = argv[1], option[0] == 0x2D { // "-"
        sig = parseSignal(option + 1)
        if sig < 0 {
            complain(option, ": unknown signal\n")
            return 2
        }
        next = 2
    }
    if next >= Int(argc) { return usage() }

    var status: Int32 = 0
    while next < Int(argc), let arg = argv[next] {
        next += 1
        let pid = parseNumber(arg)
        if pid <= 0 {
            complain(arg, ": not a process id\n")
            status = 1
            continue
        }
        switch swiftos_kill(pid, sig) {
        case 0: continue
        case -1: complain(arg, ": permission denied\n")
        case -3: complain(arg, ": no such process\n")
        case -22: complain(arg, ": invalid signal\n")
        default: complain(arg, ": cannot be signalled\n")
        }
        status = 1
    }
    return status
}
