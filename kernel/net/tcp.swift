// SPDX-License-Identifier: Apache-2.0
// tcp.swift — sans-IO TCP connection state machine.
//
// Pure protocol logic: a `TCPConnection` value consumes parsed inbound segment
// fields (+ payload + a monotonic `now` tick) and emits outbound segment
// *descriptors* into a small fixed queue the caller drains; it performs no I/O
// and holds no kernel state. socket.swift wires it to sockets and the driver (turning
// each descriptor into bytes via tcpWriteHeader + ipWriteHeader + ethWriteHeader
// and transmitting); tests/net_test.swift drives it with crafted segments.
//
// Scope (minimal but real): passive + active open, in-order data with cumulative
// ACK, a send buffer with single-timer RTO retransmit, a fixed window, the full
// close handshake, and RST. Out of scope: out-of-order reassembly
// (we drop + re-ACK), delayed ACK, Nagle, congestion control, SACK, timestamps.

let tcpMinHeaderLen = 20
let ipProtoTCP: UInt8 = 6

let tcpFlagFIN: UInt8 = 0x01
let tcpFlagSYN: UInt8 = 0x02
let tcpFlagRST: UInt8 = 0x04
let tcpFlagPSH: UInt8 = 0x08
let tcpFlagACK: UInt8 = 0x10

// --- segment bytes (parse/build), mirroring udp.swift ----------------------
@inline(__always) func tcpSrcPort(_ p: UnsafeRawPointer) -> UInt16 { be16(p, 0) }
@inline(__always) func tcpDstPort(_ p: UnsafeRawPointer) -> UInt16 { be16(p, 2) }
@inline(__always) func tcpSeq(_ p: UnsafeRawPointer) -> UInt32 { be32(p, 4) }
@inline(__always) func tcpAck(_ p: UnsafeRawPointer) -> UInt32 { be32(p, 8) }
@inline(__always) func tcpDataOffset(_ p: UnsafeRawPointer) -> Int { Int(b8(p, 12) >> 4) * 4 }
@inline(__always) func tcpFlags(_ p: UnsafeRawPointer) -> UInt8 { b8(p, 13) }
@inline(__always) func tcpWindow(_ p: UnsafeRawPointer) -> UInt16 { be16(p, 14) }

/// TCP checksum over the IPv4 pseudo-header + the `segLen` bytes at `seg`
/// (whose checksum field must be zero). Same folding as udpChecksum.
func tcpChecksum(src: IPv4, dst: IPv4, seg: UnsafeRawPointer, segLen: Int) -> UInt16 {
    var acc: UInt32 = 0
    acc = sumWord(acc, UInt16(src >> 16)); acc = sumWord(acc, UInt16(src & 0xFFFF))
    acc = sumWord(acc, UInt16(dst >> 16)); acc = sumWord(acc, UInt16(dst & 0xFFFF))
    acc = sumWord(acc, UInt16(ipProtoTCP))
    acc = sumWord(acc, UInt16(segLen))
    acc = sumBytes(acc, seg, segLen)
    return foldChecksum(acc)
}

func tcpChecksumValid(src: IPv4, dst: IPv4, seg: UnsafeRawPointer, segLen: Int) -> Bool {
    var acc: UInt32 = 0
    acc = sumWord(acc, UInt16(src >> 16)); acc = sumWord(acc, UInt16(src & 0xFFFF))
    acc = sumWord(acc, UInt16(dst >> 16)); acc = sumWord(acc, UInt16(dst & 0xFFFF))
    acc = sumWord(acc, UInt16(ipProtoTCP))
    acc = sumWord(acc, UInt16(segLen))
    acc = sumBytes(acc, seg, segLen)
    return foldChecksum(acc) == 0
}

/// Write a 20-byte TCP header (no options) + payload checksum at `p`. The caller
/// places `payloadLen` bytes after the header; `src`/`dst` feed the pseudo-header.
func tcpWriteHeader(_ p: UnsafeMutableRawPointer, srcPort: UInt16, dstPort: UInt16,
                    seq: UInt32, ack: UInt32, flags: UInt8, window: UInt16,
                    src: IPv4, dst: IPv4, payloadLen: Int) {
    be16set(p, 0, srcPort)
    be16set(p, 2, dstPort)
    be32set(p, 4, seq)
    be32set(p, 8, ack)
    b8set(p, 12, 5 << 4)        // data offset 5 words (20 bytes), no options
    b8set(p, 13, flags)
    be16set(p, 14, window)
    be16set(p, 16, 0)           // checksum zeroed before computing
    be16set(p, 18, 0)           // urgent pointer
    be16set(p, 16, tcpChecksum(src: src, dst: dst, seg: p, segLen: tcpMinHeaderLen + payloadLen))
}

// --- ephemeral local-port allocator (net-rob) ------------------------------
// Pure rotating allocator over the IANA dynamic range. The socket layer keeps
// the live cursor and supplies an `inUse` predicate over its bind table; kept
// here (sans-IO) so the host net_test can unit-check it without the kernel-only
// socket.swift.
let ephemeralPortLow: UInt16 = 49152
let ephemeralPortHigh: UInt16 = 65535

/// Pick the next free local port in [low, high], skipping any port for which
/// `inUse` is true. Advances `cursor` (wrapping within the range) so successive
/// calls rotate and rarely re-issue a just-used port.
func nextEphemeralPort(cursor: inout UInt16, inUse: (UInt16) -> Bool) -> UInt16 {
    let span = Int(ephemeralPortHigh - ephemeralPortLow) + 1
    var tries = 0
    while tries < span {
        let candidate = cursor
        cursor = candidate == ephemeralPortHigh ? ephemeralPortLow : candidate + 1
        if !inUse(candidate) { return candidate }
        tries += 1
    }
    return cursor   // every port busy (impossible with the socket table << span)
}

// --- sequence-number arithmetic (wraparound-safe, RFC 1982) ----------------
@inline(__always) func seqLT(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) < 0 }
@inline(__always) func seqLEQ(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) <= 0 }
@inline(__always) func seqGT(_ a: UInt32, _ b: UInt32) -> Bool { seqLT(b, a) }
@inline(__always) func seqGEQ(_ a: UInt32, _ b: UInt32) -> Bool { seqLEQ(b, a) }

// --- connection ------------------------------------------------------------
enum TCPState {
    case closed, listen, synSent, synRcvd, established
    case finWait1, finWait2, closing, timeWait, closeWait, lastAck
}

/// What processing one event produced (OR-accumulated by the caller).
struct TCPEvent {
    var established = false
    var dataAvailable = false
    var peerClosed = false
    var closed = false
    var reset = false
}

/// A segment the engine wants transmitted. `payloadOff` is relative to snd.una
/// (an index into the live send buffer); payloadLen 0 means a pure control/ACK.
struct TCPSegmentOut {
    var flags: UInt8 = 0
    var seq: UInt32 = 0
    var ack: UInt32 = 0
    var window: UInt16 = 0
    var payloadOff = 0
    var payloadLen = 0
}

// Send buffer bounds how much data can be in flight before an ACK frees space.
// At 2 KiB a 31 KiB page drained in ~16 RTT-gated windows (~0.6 s on a 40 ms
// link); 16 KiB lets a whole small page stream without stalling on ACKs.
private let tcpSndCap = 16384
private let tcpRcvCap = 4096          // request headers; GET bodies are tiny
private let tcpSegMax = 1024          // max payload bytes per emitted segment
private let tcpOutCap = 16            // segments queued per drain (16 * 1024 = 16 KiB)
private let tcpRtoTicks: UInt64 = 100 // ~1s at 100 Hz
private let tcpTimeWaitTicks: UInt64 = 50
private let tcpMaxRetries = 6
// Bounds on a connection whose application has closed it (`detach`): how long it
// may keep trying to deliver what is still owed, and how long it then waits for
// the peer to close its side. ~60 s and ~10 s at 100 Hz.
let tcpDetachedMaxTicks: UInt64 = 6000
let tcpDetachedFinWaitTicks: UInt64 = 1000
private let tcpISS: UInt32 = 0x1000   // fixed, so that host tests are deterministic; the kernel seeds its own from the RTC

struct TCPConnection {
    private(set) var state: TCPState = .closed
    var localPort: UInt16 = 0
    var remotePort: UInt16 = 0
    var remoteIP: IPv4 = 0

    // Send sequence space. Buffered data covers [sndUna, sndUna + sndCount);
    // sndNxt is the next seq to transmit; a queued FIN sits at sndUna+sndCount.
    private var sndUna: UInt32 = 0
    private var sndNxt: UInt32 = 0
    private var sndWnd: UInt16 = 0xFFFF
    private var iss: UInt32 = 0
    private var openISS: UInt32 = tcpISS   // ISS to use on open (the kernel seeds it from the RTC)
    private var finQueued = false
    private var finSeq: UInt32 = 0
    private var finAckedNow = false

    // Receive sequence space.
    private var rcvNxt: UInt32 = 0
    private var irs: UInt32 = 0

    private var sndBuf = [UInt8](repeating: 0, count: tcpSndCap)
    private var sndCount = 0
    private var rcvBuf = [UInt8](repeating: 0, count: tcpRcvCap)
    private var rcvCount = 0

    private var rtoActive = false
    private var rtoDeadline: UInt64 = 0
    private var retries = 0
    private var timeWaitDeadline: UInt64 = 0

    // Set once the application closed its descriptor (`detach`).
    private(set) var detached = false
    private var detachDeadline: UInt64 = 0
    private var discardedInput = false

    private var out = [TCPSegmentOut](repeating: TCPSegmentOut(), count: tcpOutCap)
    private(set) var outCount = 0

    mutating func reset() {
        state = .closed
        localPort = 0
        remotePort = 0
        remoteIP = 0
        sndUna = 0
        sndNxt = 0
        sndWnd = 0xFFFF
        iss = 0
        openISS = tcpISS
        finQueued = false
        finSeq = 0
        finAckedNow = false
        rcvNxt = 0
        irs = 0
        sndCount = 0
        rcvCount = 0
        rtoActive = false
        rtoDeadline = 0
        retries = 0
        timeWaitDeadline = 0
        detached = false
        detachDeadline = 0
        discardedInput = false
        outCount = 0
    }

    // ---- output queue accessors (drained by the caller) ----
    func outSegment(_ i: Int) -> TCPSegmentOut { out[i] }
    func availableBytes() -> Int { rcvCount }
    func sendSpace() -> Int { tcpSndCap - sndCount }
    func writeOpen() -> Bool { state == .established || state == .closeWait }
    func canAcceptSend() -> Bool { writeOpen() && sendSpace() > 0 }
    /// The peer has acknowledged everything we sent, our FIN included.
    func fullyDelivered() -> Bool { state == .finWait2 || state == .timeWait || state == .closed }
    /// A SYN that starts a new connection on this 4-tuple rather than repeating
    /// ours, so a peer reusing its port is not held up by a detached remnant.
    func supersededBy(synSeq: UInt32) -> Bool { detached && synSeq != irs }
    func segmentPayloadByte(_ seg: TCPSegmentOut, _ i: Int) -> UInt8 { sndBuf[seg.payloadOff + i] }
    /// Copy a segment's payload out of the (private) send buffer into `dst`.
    func copySegmentPayload(_ seg: TCPSegmentOut, to dst: UnsafeMutableRawPointer) {
        var i = 0
        while i < seg.payloadLen {
            dst.storeBytes(of: sndBuf[seg.payloadOff + i], toByteOffset: i, as: UInt8.self)
            i += 1
        }
    }
    mutating func clearOut() { outCount = 0 }

    private mutating func emit(flags: UInt8, seq: UInt32, payloadOff: Int = 0, payloadLen: Int = 0) {
        if outCount >= tcpOutCap { return }
        out[outCount] = TCPSegmentOut(flags: flags, seq: seq, ack: rcvNxt,
                                      window: UInt16(rcvSpace()), payloadOff: payloadOff,
                                      payloadLen: payloadLen)
        outCount += 1
    }

    private func rcvSpace() -> Int { tcpRcvCap - rcvCount }
    private mutating func armRTO(_ now: UInt64) { rtoActive = true; rtoDeadline = now &+ tcpRtoTicks; retries = 0 }

    // ---- opens ----
    mutating func passiveOpen(localPort: UInt16, iss: UInt32 = tcpISS) {
        self.localPort = localPort
        self.openISS = iss
        state = .listen
    }

    mutating func activeOpen(localPort: UInt16, remoteIP: IPv4, remotePort: UInt16,
                             now: UInt64, iss issArg: UInt32 = tcpISS) {
        self.localPort = localPort
        self.remoteIP = remoteIP
        self.remotePort = remotePort
        iss = issArg; sndUna = iss; sndNxt = iss &+ 1
        state = .synSent
        emit(flags: tcpFlagSYN, seq: iss)
        armRTO(now)
    }

    // ---- application I/O ----
    /// Queue up to `len` bytes to send and emit as much as the window allows. `fill`
    /// puts them in the send buffer: it gets the free space and its size, and returns
    /// how many bytes it wrote. Returns the number of bytes accepted.
    mutating func appSend(_ len: Int, now: UInt64, fill: (UnsafeMutableRawPointer, Int) -> Int) -> Int {
        guard state == .established || state == .closeWait else { return 0 }
        let space = tcpSndCap - sndCount
        let room = len > space ? space : len
        let used = sndCount
        let n = room > 0 ? sndBuf.withUnsafeMutableBytes { fill($0.baseAddress! + used, room) } : 0
        sndCount += n
        pumpSend(now: now)
        return n
    }

    /// Begin closing: send a FIN once buffered data is flushed.
    mutating func appClose(now: UInt64) {
        switch state {
        case .established:
            queueFIN(now: now); state = .finWait1
        case .closeWait:
            queueFIN(now: now); state = .lastAck
        default:
            break
        }
    }

    /// The application closed its descriptor: nobody will read or write again.
    /// Closes our side and, if the peer still has to be told or sent something,
    /// returns true: the caller must then keep the connection, feeding it segments
    /// and `tick`s until it reaches CLOSED, which takes at most
    /// `tcpDetachedMaxTicks`. Returns false when there is nothing left to finish.
    mutating func detach(now: UInt64) -> Bool {
        rcvCount = 0                    // unread input; reopens the window as well
        appClose(now: now)
        switch state {
        case .finWait1, .finWait2, .closing, .timeWait, .lastAck:
            detached = true
            detachDeadline = now &+ tcpDetachedMaxTicks
            return true
        default:
            return false                // no handshake yet, or already torn down
        }
    }

    /// Abort: queue a RST for a peer that knows this connection, then go CLOSED.
    /// Used when nobody will finish the connection (its listener closed before
    /// accepting it, or a detached one ran out of time), so the peer gets an
    /// answer instead of a silent hang.
    mutating func abort() {
        if state != .closed && state != .listen {
            emit(flags: tcpFlagRST | tcpFlagACK, seq: sndNxt)
            // A peer only obeys a RST at exactly the sequence it expects next.
            // That is sndUna rather than sndNxt if what we sent since was lost.
            if state != .synRcvd && state != .synSent && sndUna != sndNxt {
                emit(flags: tcpFlagRST | tcpFlagACK, seq: sndUna)
            }
        }
        state = .closed
        rtoActive = false
        sndCount = 0
        finQueued = false
    }

    /// Pass up to `cap` delivered in-order bytes to `take`, which returns how many it
    /// copied. Those are consumed. Returns the count.
    /// With `peek`, the bytes are copied but NOT consumed (MSG_PEEK) — a later
    /// read returns the same bytes. nginx's `listen ssl` peeks the first byte to
    /// detect TLS, so peek support is required for the HTTPS server.
    mutating func read(_ cap: Int, peek: Bool = false, take: (UnsafeRawPointer, Int) -> Int) -> Int {
        let ready = rcvCount > cap ? cap : rcvCount
        if ready <= 0 { return 0 }
        let n = rcvBuf.withUnsafeBytes { take($0.baseAddress!, ready) }
        if peek { return n }
        // Shift the remainder to the front.
        var j = n
        while j < rcvCount { rcvBuf[j - n] = rcvBuf[j]; j += 1 }
        rcvCount -= n
        return n
    }

    mutating func advertiseReadWindow() {
        switch state {
        case .established, .finWait1, .finWait2, .closeWait:
            emit(flags: tcpFlagACK, seq: sndNxt)
        default:
            break
        }
    }

    private mutating func queueFIN(now: UInt64) {
        if finQueued { return }
        finQueued = true
        finSeq = sndUna &+ UInt32(sndCount)
        pumpSend(now: now)
    }

    /// Transmit unsent buffered data within the window, then a queued FIN once all
    /// data is out. What does not fit now goes out when an ACK or a window update
    /// calls this again; the timer covers an update that gets lost.
    private mutating func pumpSend(now: UInt64) {
        let dataEnd = sndUna &+ UInt32(sndCount)            // first seq past buffered data
        let limit = sndUna &+ UInt32(sndWnd)                // peer's advertised window edge
        while seqLT(sndNxt, dataEnd) && outCount < tcpOutCap {
            if !seqLT(sndNxt, limit) { break }              // window full
            let off = Int(sndNxt &- sndUna)
            var chunk = sndCount - off
            if chunk > tcpSegMax { chunk = tcpSegMax }
            let windowRoom = Int(limit &- sndNxt)
            if chunk > windowRoom { chunk = windowRoom }
            if chunk <= 0 { break }
            emit(flags: tcpFlagPSH | tcpFlagACK, seq: sndNxt, payloadOff: off, payloadLen: chunk)
            sndNxt = sndNxt &+ UInt32(chunk)
        }
        if finQueued && sndNxt == finSeq && outCount < tcpOutCap {
            emit(flags: tcpFlagFIN | tcpFlagACK, seq: finSeq)
            sndNxt = finSeq &+ 1
        }
        if !rtoActive && (sndCount > 0 || seqLT(sndUna, sndNxt)) { armRTO(now) }
    }

    // ---- RTO ----
    mutating func tick(now: UInt64) {
        if state == .timeWait && now >= timeWaitDeadline {
            state = .closed
            return
        }
        if detached && state != .closed && now >= detachDeadline {
            // A peer that has everything we sent only failed to close its side, so
            // it is dropped quietly: a RST could cost it data it has yet to read.
            // Anyone else must learn that the stream was cut short.
            if fullyDelivered() && !discardedInput { state = .closed } else { abort() }
            return
        }
        if !rtoActive || now < rtoDeadline { return }
        retries += 1
        if retries > tcpMaxRetries {
            abort()
            return
        }
        rtoDeadline = now &+ tcpRtoTicks
        // Retransmit the oldest unacknowledged item.
        if state == .synSent {
            emit(flags: tcpFlagSYN, seq: iss)
        } else if state == .synRcvd {
            emit(flags: tcpFlagSYN | tcpFlagACK, seq: iss)
        } else if sndCount > 0 {
            var chunk = sndCount
            if chunk > tcpSegMax { chunk = tcpSegMax }
            // Stay inside the peer's window; one byte probes a closed one.
            let room = sndWnd == 0 ? 1 : Int(sndWnd)
            if chunk > room { chunk = room }
            emit(flags: tcpFlagPSH | tcpFlagACK, seq: sndUna, payloadOff: 0, payloadLen: chunk)
            let end = sndUna &+ UInt32(chunk)
            if seqLT(sndNxt, end) { sndNxt = end }
        } else if finQueued && seqLT(sndUna, finSeq &+ 1) {
            emit(flags: tcpFlagFIN | tcpFlagACK, seq: finSeq)
            sndNxt = finSeq &+ 1
        }
    }

    // ---- the core: process one inbound segment ----
    mutating func onSegment(flags: UInt8, seq: UInt32, ack: UInt32, window: UInt16,
                            payload: UnsafeRawPointer?, payloadLen: Int, now: UInt64) -> TCPEvent {
        var ev = TCPEvent()
        finAckedNow = false
        let isSYN = (flags & tcpFlagSYN) != 0
        let isACK = (flags & tcpFlagACK) != 0
        let isFIN = (flags & tcpFlagFIN) != 0
        let isRST = (flags & tcpFlagRST) != 0

        if state == .closed { return ev }

        // A RST tears the connection down from ANY non-LISTEN state (SYN_SENT,
        // SYN_RCVD, ESTABLISHED, the FIN_WAIT/CLOSING/CLOSE_WAIT/LAST_ACK close
        // states, even TIME_WAIT): stop all timers, flag both reset and closed,
        // and drop any queued output so the caller emits nothing in reply.
        if isRST {
            if state != .listen {
                state = .closed
                rtoActive = false
                outCount = 0
                ev.reset = true
                ev.closed = true
            }
            return ev
        }

        if state == .listen {
            if isSYN && !isACK {
                irs = seq; rcvNxt = seq &+ 1
                iss = openISS; sndUna = iss; sndNxt = iss &+ 1
                state = .synRcvd
                emit(flags: tcpFlagSYN | tcpFlagACK, seq: iss)
                armRTO(now)
            }
            return ev
        }

        if state == .synSent {
            if isSYN && isACK && ack == sndNxt {
                irs = seq; rcvNxt = seq &+ 1
                sndUna = ack; rtoActive = false
                sndWnd = window
                state = .established
                emit(flags: tcpFlagACK, seq: sndNxt)
                ev.established = true
            }
            return ev
        }

        // Passive-open completion: the ACK of our SYN (which consumed one
        // sequence number) moves us to ESTABLISHED. Fall through so a piggybacked
        // payload/FIN on the same segment is still processed.
        if state == .synRcvd {
            guard isACK && seqGEQ(ack, iss &+ 1) else { return ev }
            sndUna = iss &+ 1
            state = .established
            rtoActive = false
            ev.established = true
        }

        // A SYN on a connection that is already synchronized: the peer never got
        // the last ACK of the handshake and repeats its SYN-ACK. It stays stuck
        // until we answer, which our own data would do, but a client waiting for
        // the server to speak first has none. A peer that restarted and opens anew
        // on the same ports learns from the same ACK that it has to reset us first.
        if isSYN {
            emit(flags: tcpFlagACK, seq: sndNxt)
            return ev
        }

        // States with an established sequence space.
        let wasDelivered = fullyDelivered()
        let wasUna = sndUna
        if isACK { processAck(ack: ack, now: now, ev: &ev) }
        if sndWnd == 0 && window > 0 && sndUna == wasUna && seqLT(sndUna, sndNxt) {
            // A closed window reopened: whatever was sent into it, a probe byte at
            // least, was refused. Send it again now instead of leaving a gap. This
            // is not progress yet, so the retries already used still count.
            sndNxt = sndUna
            rtoDeadline = now &+ tcpRtoTicks
        }
        sndWnd = window
        if detached && !wasDelivered && fullyDelivered() {
            let limit = now &+ tcpDetachedFinWaitTicks
            if limit < detachDeadline { detachDeadline = limit }
        }

        // Accept in-order payload (states where the peer may still send data).
        if payloadLen > 0 && (state == .established || state == .finWait1 || state == .finWait2) {
            if detached {
                // Nobody will read it. Acknowledge it anyway: a RST now could
                // destroy a response the peer has not read yet. If the peer keeps
                // its side open to the deadline, `tick` answers with a RST.
                if seq == rcvNxt {
                    rcvNxt = rcvNxt &+ UInt32(payloadLen)
                    discardedInput = true
                }
            } else if seq == rcvNxt && rcvSpace() > 0, let payload {
                let n = payloadLen > rcvSpace() ? rcvSpace() : payloadLen
                var i = 0
                while i < n { rcvBuf[rcvCount + i] = payload.load(fromByteOffset: i, as: UInt8.self); i += 1 }
                rcvCount += n
                rcvNxt = rcvNxt &+ UInt32(n)
                ev.dataAvailable = true
            }
            emit(flags: tcpFlagACK, seq: sndNxt)   // ACK (cumulative; re-ACK on old/out-of-order)
        }

        // Peer FIN: consumes the sequence number after its data.
        if isFIN {
            let finAt = seq &+ UInt32(payloadLen)
            if seqLEQ(finAt, rcvNxt) {            // we have everything up to the FIN
                rcvNxt = finAt &+ 1
                ev.peerClosed = true
                emit(flags: tcpFlagACK, seq: sndNxt)
                switch state {
                case .established: state = .closeWait
                case .finWait1:    state = finAckedNow ? .timeWait : .closing
                case .finWait2:    state = .timeWait
                default: break
                }
                if state == .timeWait { timeWaitDeadline = now &+ tcpTimeWaitTicks }
            }
        }

        // The ACK freed window or buffer space: send what was held back.
        if sndCount > 0 || finQueued { pumpSend(now: now) }

        if state == .closed { ev.closed = true }
        return ev
    }

    /// Advance snd.una on a valid ACK, freeing acked send bytes and driving the
    /// FIN/close state transitions.
    private mutating func processAck(ack: UInt32, now: UInt64, ev: inout TCPEvent) {
        // Only what has been sent can be acknowledged: an ACK past that must not
        // discard buffered data the peer never saw.
        guard seqGT(ack, sndUna) && seqLEQ(ack, sndNxt) else { return }

        let delta = Int(ack &- sndUna)
        let dataAcked = delta > sndCount ? sndCount : delta
        if dataAcked > 0 {
            var j = dataAcked
            while j < sndCount { sndBuf[j - dataAcked] = sndBuf[j]; j += 1 }
            sndCount -= dataAcked
        }
        if finQueued && seqGEQ(ack, finSeq &+ 1) { finAckedNow = true }
        sndUna = ack

        // Stop or restart the retransmit timer.
        if seqGEQ(sndUna, sndNxt) && sndCount == 0 && !(finQueued && !finAckedNow) {
            rtoActive = false
        } else {
            armRTO(now)
        }

        switch state {
        case .finWait1: if finAckedNow { state = .finWait2 }
        case .closing:  if finAckedNow { state = .timeWait; timeWaitDeadline = now &+ tcpTimeWaitTicks }
        case .lastAck:  if finAckedNow { state = .closed; rtoActive = false; ev.closed = true }
        default: break
        }
    }
}
