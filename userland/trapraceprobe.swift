// SPDX-License-Identifier: Apache-2.0
// trapraceprobe.swift — regression probe for the trap-return interrupt window.
//
// Several children call poll() with a zero timeout in a tight loop for a few
// seconds. That syscall enables IRQs and returns straight through trap_return,
// so timer interrupts keep landing while the kernel restores ELR/SPSR. Before
// trap_return masked interrupts, a hit either killed the child with SIGILL (it
// "returned" to EL0 at a kernel PC) or wedged the CPU in EL1. The parent prints
// "TRAPRACE OK" only if every child exits normally; tests/trap_return_race_test.sh
// asserts on it.
//
// usage: trapraceprobe [seconds] [workers]

private func putUInt(_ value: UInt) {
    if value == 0 { swiftos_putc(0x30); return }
    var digits = [UInt8](repeating: 0, count: 20)
    var n = value
    var count = 0
    while n > 0 {
        digits[count] = UInt8(0x30 + Int(n % 10))
        n /= 10
        count += 1
    }
    while count > 0 {
        count -= 1
        swiftos_putc(digits[count])
    }
}

private func parseArg(_ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                      _ argc: Int32, _ index: Int, _ fallback: UInt) -> UInt {
    guard Int(argc) > index, let p = argv?[index] else { return fallback }
    var v: UInt = 0
    var i = 0
    while p[i] >= 0x30 && p[i] <= 0x39 {
        v = v * 10 + UInt(p[i] - 0x30)
        i += 1
    }
    return (i == 0 || v == 0) ? fallback : v
}

// One pollfd {fd = -1, events = POLLIN}: an ignored entry, so poll() takes the
// full IRQ-enabled path and returns 0 immediately.
private func hammer(seconds: UInt) -> UInt {
    var pfd: (Int32, Int16, Int16) = (-1, 1, 0)
    let end = swiftos_time() + seconds
    var calls: UInt = 0
    while true {
        for _ in 0..<1024 {
            _ = withUnsafeMutablePointer(to: &pfd) { swiftos_poll(UnsafeMutableRawPointer($0), 1, 0) }
        }
        calls += 1024
        if swiftos_time() >= end { return calls }
    }
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp
    let seconds = parseArg(argv, argc, 1, 10)
    let workers = min(parseArg(argv, argc, 2, 4), 16)
    var kids = [Int32](repeating: 0, count: 16)
    for i in 0..<Int(workers) {
        let pid = swiftos_fork()
        if pid < 0 {
            swiftos_puts("TRAPRACE FAIL: fork failed\n")
            return 1
        }
        if pid == 0 {
            _ = hammer(seconds: seconds)
            return 0
        }
        kids[i] = pid
    }
    var bad: UInt = 0
    for i in 0..<Int(workers) {
        var status: Int32 = 0
        if swiftos_waitpid(kids[i], &status) < 0 || status != 0 { bad += 1 }
    }
    if bad != 0 {
        swiftos_puts("TRAPRACE FAIL: ")
        putUInt(bad)
        swiftos_puts(" of ")
        putUInt(workers)
        swiftos_puts(" workers died\n")
        return 1
    }
    swiftos_puts("TRAPRACE OK workers=")
    putUInt(workers)
    swiftos_puts(" seconds=")
    putUInt(seconds)
    swiftos_putc(0x0A)
    return 0
}
