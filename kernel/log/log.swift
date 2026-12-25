// SPDX-License-Identifier: Apache-2.0
// log.swift — kernel logging.
//
// klog(level, source, message, detail) prints a timestamped, leveled, source-tagged
// record to the UART (and to the framebuffer mirror via uartPutc) and keeps it in a
// ring in memory, together with the pid and principal it came from (pid 0 and
// principal 1 mean the kernel itself). Every panic prints the tail of the ring (see
// panicReboot in kernel/power/power.swift).
//
// Records below the minimum level are dropped (default .info, so debug is quiet), and
// a source can have a minimum of its own; .panic always goes through. `detail` is an
// optional number, 0 = none.
//
// The ring can also be read as key=value lines, without allocation. Live records go
// through one sink switch, so a userland log service can be added there later.
//
// The design favours:
// - value types + StaticString (no allocation, valid for the life of the image);
// - early-boot safety (works before timerInit, before heap, with IRQs masked);
// - a machine-greppable prefix that is also still pleasant on a serial console.

/// Log severity. The numeric order is intentional for potential bitmask or
/// "minimum level" comparisons later.
enum LogLevel: UInt8 {
    case debug = 0
    case info  = 1
    case warn  = 2
    case error = 3
    case panic = 4
}

private let levelChar: StaticString = "DIWEP"

// MARK: - Ring buffer (fixed size, overwrite, StaticString entries)

private let ringCapacity = 256   // keep small and predictable

private struct LogEntry {
    var tick: UInt64
    var level: LogLevel
    var source: StaticString
    var message: StaticString
    var detail: UInt64   // 0 means no structured detail for this entry
    var pid: Int32       // 0 means no current process / kernel context
    var principal: UInt32 // 1 is the boot/root principal
}

// Static global ring. Initialiser materialises a small .data/.bss blob.
// The first klog call comes after the heap is up, so this is fine.
private var ring: [LogEntry] = .init(
    repeating: LogEntry(tick: 0, level: .info, source: "", message: "", detail: 0, pid: 0, principal: 1),
    count: ringCapacity
)
private var ringNext = 0     // next write index
private var ringFull = false // set once we have wrapped at least once
private var ringTotalWritten: UInt64 = 0 // accepted records stored since boot

// Global minimum level. Messages with level < minLogLevel are dropped
// (both from UART and from the ring) unless they are .panic.
// Default .info keeps the early boot "info" lines visible while suppressing
// chatter. Callers can raise/lower at runtime (e.g. from a debug console or
// capability-gated service later).
private var minLogLevel: LogLevel = .info

// Per-source min-level overrides. Kept deliberately small and fixed-size:
// no heap traffic, no dictionaries, exact StaticString byte match.
private let maxSourceOverrides = 8

private struct SourceMin {
    var source: StaticString = ""
    var minLevel: LogLevel = .debug
}

private var sourceMins: [SourceMin] = .init(
    repeating: SourceMin(),
    count: maxSourceOverrides
)
private var sourceMinCount = 0

// The current live sink. Keep this tiny: no protocols/existentials/classes on
// the hot klog path. A userland/IPC sink kind can go behind the same
// switch once the service model exists.
enum LogSinkKind: UInt8 {
    case uart = 0
}

private struct LogSink {
    var kind: LogSinkKind = .uart
}

private var currentLogSink = LogSink()

private func currentLogContext() -> (pid: Int32, principal: UInt32) {
    // The process accessors panic on a CPU they do not know, and a panic logs.
    if currentCpuId() >= smpMaxCpuCount() { return (0, 1) }
    return (Int32(truncatingIfNeeded: processCurrentPid()), processCurrentPrincipal())
}

private func staticStringsEqual(_ a: StaticString, _ b: StaticString) -> Bool {
    a.withUTF8Buffer { ab in
        b.withUTF8Buffer { bb in
            if ab.count != bb.count { return false }
            for i in 0..<ab.count {
                if ab[i] != bb[i] { return false }
            }
            return true
        }
    }
}

private func effectiveMinLevel(for source: StaticString) -> LogLevel {
    for i in 0..<sourceMinCount {
        if staticStringsEqual(sourceMins[i].source, source) {
            return sourceMins[i].minLevel
        }
    }
    return minLogLevel
}

private func ringStore(_ entry: LogEntry) {
    // The caller has already captured the process and security context.
    ring[ringNext] = entry
    ringTotalWritten &+= 1
    ringNext = (ringNext + 1) % ringCapacity
    if ringNext == 0 { ringFull = true }
}

private func ringAvailableCount() -> Int {
    ringFull ? ringCapacity : ringNext
}

private func klogAccepts(_ level: LogLevel, _ source: StaticString) -> Bool {
    level == .panic || level.rawValue >= effectiveMinLevel(for: source).rawValue
}

private func ringStoreContext(_ tick: UInt64, _ level: LogLevel,
                              _ source: StaticString, _ message: StaticString,
                              _ detail: UInt64) {
    let ctx = currentLogContext()
    ringStore(LogEntry(tick: tick, level: level, source: source, message: message,
                       detail: detail, pid: ctx.pid, principal: ctx.principal))
}

private func logSinkWrite(_ sink: LogSink, tick: UInt64, level: LogLevel,
                          source: StaticString, message: StaticString,
                          detail: UInt64) {
    switch sink.kind {
    case .uart:
        uartRenderLogLine(tick: tick, level: level, source: source,
                          message: message, detail: detail)
    }
}

private func uartRenderLogLine(tick: UInt64, level: LogLevel,
                               source: StaticString, message: StaticString,
                               detail: UInt64) {
    uartPutc(0x5B) // [
    uartPutUInt(tick)
    uartPuts("] [")

    let ch = levelChar.withUTF8Buffer { buf in
        buf[Int(level.rawValue)]
    }
    uartPutc(ch)

    uartPuts("] ")
    uartPuts(source)
    uartPuts(": ")
    uartPuts(message)
    if detail != 0 {
        uartPuts(" detail=")
        uartPutUInt(detail)
    }
    uartPuts("\n")
}

func klogCanExportRing(capabilities caps: UInt64) -> Bool {
    (caps & capLogExport) != 0
}

func logRingStatsCapacity() -> UInt64 {
    UInt64(ringCapacity)
}

func logRingStatsAvailable() -> UInt64 {
    UInt64(ringAvailableCount())
}

func logRingStatsTotalWritten() -> UInt64 {
    ringTotalWritten
}

func logRingStatsOverwritten() -> UInt64 {
    let available = logRingStatsAvailable()
    return ringTotalWritten > available ? ringTotalWritten - available : 0
}

/// Dump the most recent `maxCount` entries (or all available) to the UART.
/// Entries are printed oldest-to-newest within the window.
/// Safe to call from panic paths, IRQ-masked code, etc. (only uses uartPuts).
func logDumpRecent(_ maxCount: Int = 32) {
    var n = maxCount
    if n <= 0 { return }

    let available = ringAvailableCount()
    if available == 0 {
        uartPuts("log: ring empty\n")
        return
    }
    if n > available { n = available }

    uartPuts("log: recent ")
    uartPutUInt(UInt64(n))
    uartPuts(" entries (oldest first):\n")

    let oldest = ringFull ? ringNext : 0
    let start = (oldest + available - n) % ringCapacity
    for i in 0..<n {
        let idx = (start + i) % ringCapacity
        let e = ring[idx]

        uartPutc(0x5B) // [
        uartPutUInt(e.tick)
        uartPuts("] [")

        let ch = levelChar.withUTF8Buffer { buf in buf[Int(e.level.rawValue)] }
        uartPutc(ch)

        uartPuts("] ")
        uartPuts(e.source)
        uartPuts(": ")
        uartPuts(e.message)
        if e.detail != 0 {
            uartPuts(" detail=")
            uartPutUInt(e.detail)
        }
        if e.pid != 0 || e.principal != 1 {
            uartPuts(" pid=")
            uartPutUInt(UInt64(UInt32(bitPattern: e.pid)))
            uartPuts(" principal=")
            uartPutUInt(UInt64(e.principal))
        }
        uartPuts("\n")
    }
}

// MARK: - Wire-format serialization

private func appendByte(_ byte: UInt8, into buffer: UnsafeMutablePointer<UInt8>,
                        capacity: Int, offset: inout Int) {
    if offset < capacity {
        buffer[offset] = byte
        offset += 1
    }
}

private func appendStatic(_ string: StaticString, into buffer: UnsafeMutablePointer<UInt8>,
                          capacity: Int, offset: inout Int) {
    string.withUTF8Buffer { bytes in
        for i in 0..<bytes.count {
            if offset >= capacity { break }
            buffer[offset] = bytes[i]
            offset += 1
        }
    }
}

private func appendUInt64(_ value: UInt64, into buffer: UnsafeMutablePointer<UInt8>,
                          capacity: Int, offset: inout Int) {
    if value == 0 {
        appendByte(0x30, into: buffer, capacity: capacity, offset: &offset)
        return
    }

    var divisor: UInt64 = 1
    while value / divisor >= 10 {
        divisor *= 10
    }

    var remaining = value
    while divisor > 0 {
        let digit = UInt8(remaining / divisor)
        appendByte(0x30 + digit, into: buffer, capacity: capacity, offset: &offset)
        remaining %= divisor
        divisor /= 10
    }
}

private func appendQuotedStatic(_ string: StaticString, into buffer: UnsafeMutablePointer<UInt8>,
                                capacity: Int, offset: inout Int) {
    appendByte(0x22, into: buffer, capacity: capacity, offset: &offset) // "
    string.withUTF8Buffer { bytes in
        for i in 0..<bytes.count {
            if offset >= capacity { break }
            let byte = bytes[i]
            if byte == 0x5C { // backslash
                appendByte(0x5C, into: buffer, capacity: capacity, offset: &offset)
                appendByte(0x5C, into: buffer, capacity: capacity, offset: &offset)
            } else if byte == 0x22 { // "
                appendByte(0x5C, into: buffer, capacity: capacity, offset: &offset)
                appendByte(0x22, into: buffer, capacity: capacity, offset: &offset)
            } else {
                appendByte(byte, into: buffer, capacity: capacity, offset: &offset)
            }
        }
    }
    appendByte(0x22, into: buffer, capacity: capacity, offset: &offset)
}

/// Format one log entry as a stable key=value record with no trailing newline.
/// The caller owns the buffer; the formatter never allocates and never writes
/// to UART. Fields:
///   tick=N level=I source=tag msg="text" [detail=N] [pid=N principal=N]
private func logFormatEntry(_ entry: LogEntry, into buffer: UnsafeMutablePointer<UInt8>,
                            capacity: Int) -> Int {
    if capacity <= 0 { return 0 }
    var offset = 0

    appendStatic("tick=", into: buffer, capacity: capacity, offset: &offset)
    appendUInt64(entry.tick, into: buffer, capacity: capacity, offset: &offset)
    appendStatic(" level=", into: buffer, capacity: capacity, offset: &offset)
    let ch = levelChar.withUTF8Buffer { bytes in bytes[Int(entry.level.rawValue)] }
    appendByte(ch, into: buffer, capacity: capacity, offset: &offset)
    appendStatic(" source=", into: buffer, capacity: capacity, offset: &offset)
    appendStatic(entry.source, into: buffer, capacity: capacity, offset: &offset)
    appendStatic(" msg=", into: buffer, capacity: capacity, offset: &offset)
    appendQuotedStatic(entry.message, into: buffer, capacity: capacity, offset: &offset)

    if entry.detail != 0 {
        appendStatic(" detail=", into: buffer, capacity: capacity, offset: &offset)
        appendUInt64(entry.detail, into: buffer, capacity: capacity, offset: &offset)
    }
    if entry.pid != 0 || entry.principal != 1 {
        appendStatic(" pid=", into: buffer, capacity: capacity, offset: &offset)
        appendUInt64(UInt64(UInt32(bitPattern: entry.pid)), into: buffer,
                     capacity: capacity, offset: &offset)
        appendStatic(" principal=", into: buffer, capacity: capacity, offset: &offset)
        appendUInt64(UInt64(entry.principal), into: buffer, capacity: capacity, offset: &offset)
    }

    return offset
}

/// Format up to `maxCount` recent ring entries (oldest first in the selected
/// window) as newline-separated key=value records. Returns bytes written.
func logFormatRecentTail(_ maxCount: Int, into buffer: UnsafeMutablePointer<UInt8>,
                         capacity: Int) -> Int {
    if capacity <= 0 || maxCount <= 0 { return 0 }

    let available = ringAvailableCount()
    if available == 0 { return 0 }

    var count = maxCount
    if count > available { count = available }

    var offset = 0
    let oldest = ringFull ? ringNext : 0
    let start = (oldest + available - count) % ringCapacity
    for i in 0..<count {
        if offset >= capacity { break }
        let idx = (start + i) % ringCapacity
        let written = logFormatEntry(ring[idx], into: buffer.advanced(by: offset),
                                     capacity: capacity - offset)
        offset += written
        appendByte(0x0A, into: buffer, capacity: capacity, offset: &offset)
    }

    return offset
}

// MARK: - Runtime level control

/// Set the global minimum log level. Messages below this are dropped from
/// both the console and the ring (except .panic, which is never dropped).
/// This is the knob that will later be driven by boot options, a privileged
/// debug service, or per-cell policy.
func klogSetMinLevel(_ level: LogLevel) {
    minLogLevel = level
}

/// Current minimum level (for diagnostics / debug dumps).
func klogGetMinLevel() -> LogLevel {
    minLogLevel
}

// MARK: - Per-source level control

/// Set the minimum accepted level for one exact source tag. Re-setting a source
/// replaces the existing override. If the tiny table is full, extra sources are
/// ignored; global filtering still applies to them.
func klogSetSourceMinLevel(_ source: StaticString, _ level: LogLevel) {
    for i in 0..<sourceMinCount {
        if staticStringsEqual(sourceMins[i].source, source) {
            sourceMins[i].minLevel = level
            return
        }
    }
    if sourceMinCount < maxSourceOverrides {
        sourceMins[sourceMinCount] = SourceMin(source: source, minLevel: level)
        sourceMinCount += 1
    }
}

/// Clear all per-source overrides; the global minimum level becomes the only
/// filter again.
func klogClearSourceMinLevels() {
    sourceMinCount = 0
}

/// Record an accepted log event into the in-memory ring without rendering a
/// live UART line. Use this for useful-but-chatty foreground process events
/// where writing to the console would perturb user-visible stdout/prompt tests.
func klogRing(_ level: LogLevel, _ source: StaticString, _ message: StaticString, _ detail: UInt64 = 0) {
    if !klogAccepts(level, source) { return }
    ringStoreContext(timerGetTicks(), level, source, message, detail)
}

/// Emit a log record.
///
/// The output line has the shape:
///   [tick] [L] source: message detail=N\n
/// (when the optional detail payload is non-zero).
///
/// - `tick` is the monotonic value from timerGetTicks() (0 if the timer is not
///   yet initialised — this path is exercised and useful for very early logs).
/// - `L` is a single character from levelChar.
/// - `source` and `message` are emitted verbatim (they are StaticString).
/// - `detail` (optional, default 0) carries a small structured numeric payload
///   (0 means "none"). Callers can use the 4-arg form without breaking any
///   existing 3-arg call sites: `klog(.info, "pmm", "free frames", pmmFreeCount())`.
/// - the in-memory record also captures the current pid/principal context for
///   later dumps.
///
/// This function is safe to call:
/// - before timerInit / schedulerInit / heap;
/// - from IRQ handlers (the underlying uartPut* are polled);
/// - with IRQs masked (no locks are taken).
func klog(_ level: LogLevel, _ source: StaticString, _ message: StaticString, _ detail: UInt64 = 0) {
    // The per-source override wins over the global min level.
    // .panic is never filtered (always want the message + ring tail).
    if !klogAccepts(level, source) { return }

    let tick = timerGetTicks()

    logSinkWrite(currentLogSink, tick: tick, level: level,
                 source: source, message: message, detail: detail)

    // The pid and principal go into the ring entry only, not into the live line.
    ringStoreContext(tick, level, source, message, detail)
}

/// Convenience wrapper for the common "info" level.
func klogInfo(_ source: StaticString, _ message: StaticString) {
    klog(.info, source, message)
}

/// The kernel cannot go on: say why, keep the reason in the log ring, and reboot
/// through `panicReboot`, which also prints the latest log entries. Every fatal
/// check ends here. A caller with more to say than one line (a register dump, a
/// lock's name) prints it itself and calls `panicReboot`.
func kpanic(_ message: StaticString, rebootAfter seconds: UInt64 = panicRebootDelay) -> Never {
    disable_irq()
    uartPuts("panic: ")
    uartPuts(message)
    uartPuts("\n")
    panicReboot(seconds: seconds, reason: message)
}
