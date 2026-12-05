// SPDX-License-Identifier: Apache-2.0
// tcpecho.swift — native Swift `/bin/tcpecho` for swift-os (net-c2 demo).
//
// A one-shot TCP echo server: open a stream socket, bind 5555, listen, accept
// one connection, read a chunk, echo it back, and close. Exercises the net-c
// socket surface (socket/bind/listen/accept + stream read/write) through the
// swiftos_* bridge.
// Pass "6" (or -6) as argv[1] to use AF_INET6 stream socket (dual-stack TCPv6
// listener/accept path).
// Pass "relisten" as argv[1] to first model a service restart: listen, let one
// connection queue up unaccepted, close the listener, then bind/listen the port
// again (the queued connection must be reset, not block the rebind) before the
// normal one-shot echo.
// Drive v4: `nc 127.0.0.1 5555` (hostfwd=tcp::5555-:5555).
// Drive v6: `nc -6` against guest IPv6 (when hostfwd v6 present).

private let listenPort: UInt16 = 5555

private func printUInt(_ v: UInt) {
    if v >= 10 { printUInt(v / 10) }
    swiftos_putc(UInt8(0x30 + (v % 10)))
}

/// Wait (pumping the NIC through poll) until `fd` is readable or `ms` elapse.
private func pollReadable(_ fd: Int32, _ ms: Int) -> Bool {
    withUnsafeTemporaryAllocation(byteCount: 8, alignment: 8) { raw -> Bool in
        let p = raw.baseAddress!
        p.storeBytes(of: fd, toByteOffset: 0, as: Int32.self)
        p.storeBytes(of: Int16(1), toByteOffset: 4, as: Int16.self)   // POLLIN
        p.storeBytes(of: Int16(0), toByteOffset: 6, as: Int16.self)
        if swiftos_poll(p, 1, ms) <= 0 { return false }
        return (p.load(fromByteOffset: 6, as: Int16.self) & 1) != 0
    }
}

/// The "relisten" prelude: a listener that dies with a connection still queued.
private func restartListener() -> Bool {
    let first = swiftos_socket_stream()
    if first < 0 || swiftos_bind(first, listenPort) != 0 || swiftos_listen(first, 1) != 0 {
        swiftos_puts("tcpecho: relisten setup failed\n"); return false
    }
    swiftos_puts("tcpecho: relisten waiting on 5555\n")
    if !pollReadable(first, 60000) {
        swiftos_puts("tcpecho: relisten saw no connection\n"); return false
    }
    swiftos_puts("tcpecho: pending connection queued\n")
    _ = swiftos_close(first)                    // exit without accepting it

    let second = swiftos_socket_stream()
    if second < 0 { swiftos_puts("tcpecho: socket failed\n"); return false }
    if swiftos_bind(second, listenPort) != 0 {
        swiftos_puts("tcpecho: rebind failed\n"); _ = swiftos_close(second); return false
    }
    if swiftos_listen(second, 1) != 0 {
        swiftos_puts("tcpecho: listen failed\n"); _ = swiftos_close(second); return false
    }
    // The queued connection belonged to the closed listener and must be gone.
    if pollReadable(second, 1000) {
        swiftos_puts("tcpecho: stale connection adopted\n"); _ = swiftos_close(second); return false
    }
    swiftos_puts("tcpecho: rebind ok\n")
    _ = swiftos_close(second)
    return true
}

@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    _ = envp

    let useV6: Bool = {
        guard argc >= 2, let av = argv, let a1 = av[1] else { return false }
        let c0 = a1[0]
        return c0 == 0x36 /* '6' */ || (c0 == 0x2D /*'-'*/ && a1[1] == 0x36)
    }()

    let relisten: Bool = {
        guard argc >= 2, let av = argv, let a1 = av[1] else { return false }
        let want: StaticString = "relisten"
        var i = 0
        while i < want.utf8CodeUnitCount {
            if UInt8(bitPattern: a1[i]) != want.utf8Start[i] { return false }
            i += 1
        }
        return a1[i] == 0
    }()
    if relisten && !restartListener() { return 1 }

    let fd = useV6 ? swiftos_socket_stream_ipv6() : swiftos_socket_stream()
    if fd < 0 { swiftos_puts("tcpecho: socket failed\n"); return 1 }
    if swiftos_bind(fd, listenPort) != 0 {
        swiftos_puts("tcpecho: bind failed\n"); _ = swiftos_close(fd); return 1
    }
    if swiftos_listen(fd, 1) != 0 {
        swiftos_puts("tcpecho: listen failed\n"); _ = swiftos_close(fd); return 1
    }
    swiftos_puts(useV6 ? "tcpecho: listening on 5555 (IPv6)\n" : "tcpecho: listening on 5555\n")

    let conn = swiftos_accept(fd)
    if conn < 0 { swiftos_puts("tcpecho: accept failed\n"); _ = swiftos_close(fd); return 1 }

    let n = withUnsafeTemporaryAllocation(byteCount: 2048, alignment: 16) { raw -> Int in
        let r = swiftos_read(conn, raw.baseAddress, UInt(raw.count))
        if r > 0 { _ = swiftos_write(conn, raw.baseAddress, UInt(r)) }   // echo
        return r
    }
    if n >= 0 {
        swiftos_puts("tcpecho: got ")
        printUInt(UInt(n))
        swiftos_puts(" bytes\n")
    } else {
        swiftos_puts("tcpecho: read failed\n")
    }
    _ = swiftos_close(conn)
    _ = swiftos_close(fd)
    return 0
}
