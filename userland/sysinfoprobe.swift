// SPDX-License-Identifier: Apache-2.0
// sysinfoprobe.swift — checks what the sysinfo syscall writes for each buffer size.
//
// `sysinfoprobe CPUS`, with the number of CPUs the machine has. A program built before
// the per-CPU counters existed passes a 64-byte buffer or a capacity of 0, so the kernel
// must never write past byte 64 for it. Prints `sysinfoprobe: OK` and exits with 0, or
// says what is wrong and exits with 1.

private let shortSize = 64
private let fullSize = 200
private let cpuMax = 8
private let filler: UInt8 = 0xA5
private let einval: Int32 = -22

private let buffer = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 8)
private var failed = false

private func say(_ s: StaticString) {
    s.withUTF8Buffer { b in _ = swiftos_write(1, b.baseAddress, UInt(b.count)) }
}

private func putUInt(_ v: UInt) {
    if v >= 10 { putUInt(v / 10) }
    swiftos_putc(UInt8(0x30 + v % 10))
}

private func check(_ holds: Bool, _ what: StaticString, _ detail: UInt) {
    if holds { return }
    failed = true
    say("sysinfoprobe: FAIL "); say(what); say(": "); putUInt(detail); say("\n")
}

private func word32(_ offset: Int) -> UInt32 { buffer.load(fromByteOffset: offset, as: UInt32.self) }
private func word64(_ offset: Int) -> UInt { buffer.load(fromByteOffset: offset, as: UInt.self) }

/// Call sysinfo with `capacity` and check that it writes `size` bytes at most.
private func call(capacity: Int, writes size: Int) {
    for i in 0..<256 { buffer.storeBytes(of: filler, toByteOffset: i, as: UInt8.self) }
    let rc = swiftos_sysinfo_raw(buffer, UInt(capacity))
    check(rc == (size == 0 ? einval : 0), "wrong result for capacity", UInt(capacity))
    for i in size..<256 where buffer.load(fromByteOffset: i, as: UInt8.self) != filler {
        check(false, "wrote past the end for capacity", UInt(capacity))
        return
    }
    if size == 0 { return }
    check(word32(48) > 0, "no tick rate for capacity", UInt(capacity))
    check(word64(16) > 0 && word64(24) <= word64(16), "impossible memory size for capacity", UInt(capacity))
    check(word32(60) == 0, "the reserved word is set for capacity", UInt(capacity))
}

private func cpuTicks(_ cpu: Int) -> UInt { word64(72 + cpu * 8) }
private func cpuIdleTicks(_ cpu: Int) -> UInt { word64(136 + cpu * 8) }

/// Sleep for a second, which must show up as idle ticks on every CPU.
private func checkIdleSecond(cpus: Int) {
    let before = (0..<cpus).map { cpuIdleTicks($0) }
    swiftos_nanosleep(1, 0)
    call(capacity: fullSize, writes: fullSize)
    for cpu in 0..<cpus {
        check(cpuIdleTicks(cpu) - before[cpu] >= UInt(word32(48)) / 2, "an idle second not counted on CPU", UInt(cpu))
    }
}

/// Keep this CPU busy for a second, which must show up as ticks that are not idle.
private func checkCounters(cpus: Int) {
    check(word32(64) == UInt32(cpus), "wrong CPU count", UInt(word32(64)))
    check(word32(68) == UInt32(cpuMax), "wrong CPU capacity", UInt(word32(68)))
    checkIdleSecond(cpus: cpus)
    if failed { return }

    let before = (0..<cpuMax).map { (cpuTicks($0), cpuIdleTicks($0)) }
    let start = word64(0)
    repeat { call(capacity: fullSize, writes: fullSize) } while word64(0) < start + UInt(word32(48)) && !failed

    var busiest: UInt = 0
    for cpu in 0..<cpuMax {
        if cpu >= cpus {
            check(cpuTicks(cpu) == 0 && cpuIdleTicks(cpu) == 0, "counters of a CPU that does not exist", UInt(cpu))
            continue
        }
        let ticks = cpuTicks(cpu) - before[cpu].0
        let idle = cpuIdleTicks(cpu) - before[cpu].1
        check(ticks > 0, "the clock stands still on CPU", UInt(cpu))
        check(idle <= ticks + 1, "more idle ticks than ticks on CPU", UInt(cpu))
        busiest = max(busiest, ticks - min(idle, ticks))
    }
    check(busiest >= UInt(word32(48)) / 2, "a busy second counted as idle, busy ticks", busiest)
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    guard argc == 2, let digits = argv?[1], digits[0] > 0x30, digits[0] <= 0x38, digits[1] == 0 else {
        say("usage: sysinfoprobe CPUS\n")
        return 2
    }
    call(capacity: 0, writes: shortSize)
    call(capacity: shortSize - 1, writes: 0)
    call(capacity: shortSize, writes: shortSize)
    call(capacity: fullSize - 1, writes: shortSize)
    call(capacity: fullSize, writes: fullSize)
    call(capacity: 256, writes: fullSize)
    checkCounters(cpus: Int(digits[0]) - 0x30)
    if failed { return 1 }
    say("sysinfoprobe: OK\n")
    return 0
}
