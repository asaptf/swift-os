#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Scripted TCP client on the guest's Ethernet segment.

QEMU's user networking never loses a packet and always advertises a large
window, so it cannot show what the kernel does with data the peer has not
acknowledged. This program is the other end of `-netdev socket,udp=...`: every
UDP datagram is one Ethernet frame. It answers ARP and ping as 10.0.2.2 and runs
TCP clients that ignore chosen segments, advertise tiny windows, never ACK or
never close. The guest is 10.0.2.15, running /bin/httpd on port 8080 and, for
`held`, /bin/tcpecho and then /bin/udpecho on port 5555. The `connect-*` scenarios
are servers instead: each prints `LISTEN name` and waits for the guest's
/bin/tcpget on its own port (CONNECT_PORTS).

usage: tcp_loss_peer.py PEER_PORT GUEST_PORT SCENARIO [SCENARIO...]

Named scenarios run at the same time and print one `PASS name` or
`FAIL name: reason` line each; the exit status is 0 only if all passed.
`idle` only answers ARP and ping, until it is killed. `held` prints `HELD` once
/bin/tcpecho has closed a connection it still owes data. It then waits for a line on
stdin twice, once a second /bin/tcpecho and once /bin/udpecho is listening on the same
port, checks that each answers, and only then lets the owed data through.
"""

import queue
import socket
import struct
import sys
import threading
import time

PEER_MAC = bytes.fromhex("525500000202")
PEER_IP = bytes([10, 0, 2, 2])
GUEST_IP = bytes([10, 0, 2, 15])
HTTP_PORT = 8080
ECHO_PORT = 5555
SSH_PORT = 22
OCCUPY_PORT = 19999
CONNECT_PORTS = {"connect-lost-syn": 5601, "connect-lost-ack": 5602, "connect-window": 5603}
FIN, SYN, RST, PSH, ACK = 0x01, 0x02, 0x04, 0x08, 0x10
MASK = 0xFFFFFFFF


def checksum(data):
    if len(data) % 2:
        data += b"\0"
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def ahead(a, b):
    """Signed distance from sequence number b to a."""
    return ((a - b + 0x80000000) & MASK) - 0x80000000


class Failure(Exception):
    pass


class Segment:
    def __init__(self, port, seq, ack, flags, window, data):
        self.port = port        # the guest's
        self.seq, self.ack, self.flags = seq, ack, flags
        self.window, self.data = window, data


class Wire:
    def __init__(self, peer_port, guest_port):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
        self.sock.bind(("127.0.0.1", peer_port))
        self.guest = ("127.0.0.1", guest_port)
        self.guest_mac = b"\xff" * 6
        self.clients = {}
        self.datagrams = queue.Queue()
        # A different range per run: the guest may still remember the last one's.
        self.next_port = 20000 + int(time.time() * 10) % 20000
        self.lock = threading.Lock()
        threading.Thread(target=self.receive, daemon=True).start()

    def frame(self, dst, ethertype, payload):
        self.sock.sendto(dst + PEER_MAC + struct.pack("!H", ethertype) + payload, self.guest)

    def send_ip(self, proto, payload):
        header = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(payload), 0, 0, 64, proto, 0,
                             PEER_IP, GUEST_IP)
        header = header[:10] + struct.pack("!H", checksum(header)) + header[12:]
        self.frame(self.guest_mac, 0x0800, header + payload)

    def send_tcp(self, port, server, seq, ack, flags, window, data=b""):
        seg = struct.pack("!HHIIBBHHH", port, server, seq & MASK, ack & MASK, 5 << 4,
                          flags, window, 0, 0) + data
        pseudo = PEER_IP + GUEST_IP + struct.pack("!BBH", 0, 6, len(seg))
        seg = seg[:16] + struct.pack("!H", checksum(pseudo + seg)) + seg[18:]
        self.send_ip(6, seg)

    def send_udp(self, port, server, data):
        self.send_ip(17, struct.pack("!HHHH", port, server, 8 + len(data), 0) + data)

    def ask_mac(self):
        self.frame(b"\xff" * 6, 0x0806, struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1) +
                   PEER_MAC + PEER_IP + b"\0" * 6 + GUEST_IP)

    def receive(self):
        while True:
            try:
                f = self.sock.recv(65536)
            except OSError:
                continue
            if len(f) < 14:
                continue
            ethertype, p = f[12:14], f[14:]
            if ethertype == b"\x08\x06" and len(p) >= 28:
                self.guest_mac = f[6:12]
                if p[6:8] == b"\0\x01" and p[24:28] == PEER_IP:
                    self.frame(f[6:12], 0x0806, p[:6] + b"\0\x02" + PEER_MAC + PEER_IP + p[8:18])
            elif ethertype == b"\x08\0" and len(p) >= 20 and p[16:20] == PEER_IP:
                self.guest_mac = f[6:12]
                size = (p[0] & 15) * 4
                body = p[size:struct.unpack("!H", p[2:4])[0]]
                if p[9] == 1 and body[:1] == b"\x08":
                    reply = b"\0\0\0\0" + body[4:]
                    self.send_ip(1, reply[:2] + struct.pack("!H", checksum(reply)) + reply[4:])
                elif p[9] == 17:
                    self.datagrams.put(body)
                elif p[9] == 6 and len(body) >= 20:
                    pseudo = p[12:20] + struct.pack("!BBH", 0, 6, len(body))
                    client = self.clients.get(struct.unpack("!H", body[2:4])[0])
                    if client is not None and checksum(pseudo + body) == 0:
                        seq, ack = struct.unpack("!II", body[4:12])
                        client.inbox.put(Segment(struct.unpack("!H", body[:2])[0], seq, ack, body[13],
                                                 struct.unpack("!H", body[14:16])[0],
                                                 body[(body[12] >> 4) * 4:]))


class Client:
    """One TCP connection whose ACKs and window the scenario controls."""

    def __init__(self, wire, window=8192, server=HTTP_PORT, port=None):
        self.wire, self.window, self.server = wire, window, server
        self.inbox = queue.Queue()
        with wire.lock:
            self.port = port or wire.next_port
            wire.next_port += port is None
        wire.clients[self.port] = self
        self.seq = 0x51000000 + self.port
        self.start = 0          # guest's first data byte
        self.ack = 0            # next byte we want
        self.chunks = {}        # out-of-order data, keyed by sequence number
        self.fin_at = None      # sequence number of the guest's FIN once seen
        self.body = b""
        self.closed = False     # we have everything, FIN included

    def send(self, flags, data=b""):
        self.wire.send_tcp(self.port, self.server, self.seq, self.ack, flags, self.window, data)
        self.seq = (self.seq + len(data) + (1 if flags & (SYN | FIN) else 0)) & MASK

    def next(self, timeout):
        try:
            return self.inbox.get(timeout=max(timeout, 0.001))
        except queue.Empty:
            return None

    def connect(self, timeout=20):
        first, deadline = self.seq, time.time() + timeout
        while time.time() < deadline:
            self.seq = first
            self.send(SYN)
            seg = self.next(0.5)
            while seg is not None and seg.flags & (SYN | ACK) != (SYN | ACK):
                seg = self.next(0.5)
            if seg is not None:
                self.start = self.ack = (seg.seq + 1) & MASK
                self.send(ACK)
                return self
        raise Failure("the guest did not answer a SYN")

    def request(self, path="/"):
        self.send(PSH | ACK, f"GET {path} HTTP/1.0\r\n\r\n".encode())

    def lose_until_fin(self, timeout=20):
        """Ignore everything up to and including the guest's first FIN."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            seg = self.next(deadline - time.time())
            if seg is not None and seg.flags & RST:
                raise Failure("reset before the guest closed")
            if seg is not None and seg.flags & FIN:
                return seg
        raise Failure("the guest never closed the connection")

    def take(self, seg, reply=True):
        """Accept one segment the way a real receiver with this window does."""
        if seg.flags & RST:
            raise Failure(f"reset after {len(self.body)} bytes")
        if seg.flags & FIN:
            self.fin_at = (seg.seq + len(seg.data)) & MASK
        skip = max(-ahead(seg.seq, self.ack), 0)
        room = self.window - max(ahead(seg.seq, self.ack), 0)
        data = seg.data[skip:][:max(room, 0)]
        if data:
            self.chunks[(seg.seq + skip) & MASK] = data
        while self.ack in self.chunks:
            data = self.chunks.pop(self.ack)
            self.body += data
            self.ack = (self.ack + len(data)) & MASK
        if self.fin_at == self.ack and not self.closed:
            self.ack = (self.ack + 1) & MASK
            self.closed = True
        if reply and (seg.data or seg.flags & FIN):
            self.send(ACK)

    def finish(self, timeout=20):
        """Receive the rest of the response and the FIN, then check it."""
        deadline = time.time() + timeout
        while not self.closed and time.time() < deadline:
            seg = self.next(deadline - time.time())
            if seg is not None:
                self.take(seg)
        head, _, page = self.body.partition(b"\r\n\r\n")
        want = None
        for line in head.split(b"\r\n"):
            if line.lower().startswith(b"content-length:"):
                want = int(line.split(b":")[1])
        if want is None or len(page) != want:
            raise Failure(f"truncated response: {len(self.body)} bytes, FIN seen: {self.closed}")
        if not self.closed:
            raise Failure("whole response received, but no FIN: the client would hang")

    def close(self, timeout=10):
        """Send our FIN and require the guest to acknowledge it."""
        self.send(FIN | ACK)
        deadline = time.time() + timeout
        while time.time() < deadline:
            seg = self.next(deadline - time.time())
            if seg is not None and not seg.flags & RST and seg.ack == self.seq:
                return
        raise Failure("the guest never acknowledged the client's FIN")


def fetch(wire):
    """No loss at all: the control for every other scenario."""
    c = Client(wire).connect()
    c.request()
    c.finish()
    c.send(FIN | ACK)


def client_fin(wire):
    """The guest closed first; the client's own FIN still gets its ACK."""
    c = Client(wire).connect()
    c.request()
    c.finish()
    c.close()


def lost_data(wire):
    """Every segment of the response and the FIN are lost once."""
    c = Client(wire).connect()
    c.request()
    c.lose_until_fin()
    c.finish()
    c.send(FIN | ACK)


def lost_fin(wire):
    """All data arrives and is acknowledged; only the FIN is lost."""
    c = Client(wire).connect()
    c.request()
    fin = None
    while fin is None:
        seg = c.next(20)
        if seg is None:
            raise Failure("the guest never closed the connection")
        if seg.flags & FIN:
            fin = seg
        else:
            c.take(seg)
    if ahead(fin.seq, c.ack) != 0:
        raise Failure("data missing before the FIN")
    c.finish()
    c.send(FIN | ACK)


def small_window(wire):
    """The peer only ever takes 64 bytes at a time."""
    c = Client(wire, window=64).connect()
    c.request()
    c.finish()
    c.send(FIN | ACK)


def zero_window(wire):
    """The window is shut when the guest closes, and opens two seconds later."""
    c = Client(wire, window=0).connect()
    c.request()
    until = time.time() + 2
    while time.time() < until:
        seg = c.next(until - time.time())
        if seg is not None:
            c.take(seg)
    c.window = 8192
    c.send(ACK)
    c.finish()
    c.send(FIN | ACK)


def port_reuse(wire):
    """A client that never closed starts over from the same port at once."""
    first = Client(wire).connect()
    first.request()
    first.finish()
    again = Client(wire, port=first.port)
    again.seq = (first.seq - 5000) & MASK
    again.connect(timeout=4)        # well before the guest gives up on `first`
    again.request()
    again.finish()
    again.send(FIN | ACK)


def late_data(wire):
    """A client still sending after the guest closed is answered, then reset."""
    c = Client(wire).connect()
    c.request()
    c.finish()
    c.send(PSH | ACK, b"x" * 100)
    seg = c.next(5)
    if seg is None or seg.flags & RST or seg.ack != c.seq:
        raise Failure("data sent after the guest closed was not acknowledged")
    deadline = time.time() + 30
    while time.time() < deadline:
        seg = c.next(deadline - time.time())
        if seg is not None and seg.flags & RST:
            return
    raise Failure("a client that never closes was never reset")


class Trickle:
    """Acknowledge one byte a second, unread: enough progress for the guest to keep
    trying, while it still owes the rest."""

    def __init__(self, client):
        self.client, self.done = client, threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)

    def run(self):
        while not self.done.wait(1):
            self.client.ack = (self.client.ack + 1) & MASK
            self.client.body += b"?"
            self.client.send(ACK)

    def __enter__(self):
        self.thread.start()

    def __exit__(self, *_):
        self.done.set()
        self.thread.join()


def flood(wire, count, acknowledge, batch=8):
    """Leave `count` closed connections behind that the peer never finishes."""
    left, clients = count, []
    while left > 0:
        group = [Client(wire).connect() for _ in range(min(batch, left))]
        for c in group:
            c.request()
        for c in group:
            while True:
                seg = c.next(20)
                if seg is None:
                    raise Failure(f"no response with {count - left} connections left behind")
                if acknowledge:
                    c.take(seg)
                if seg.flags & (FIN | RST):
                    break
        clients += group
        left -= len(group)
    return clients


def never_ack_flood(wire):
    """More peers than the socket table holds vanish before acknowledging."""
    flood(wire, 300, acknowledge=False)
    fetch(wire)


def never_close_flood(wire):
    """More peers than the table holds never close their side. A response that is
    still owed survives them: finished connections give up their slots first."""
    owed = Client(wire).connect()
    owed.request()
    owed.lose_until_fin()
    with Trickle(owed):
        clients = flood(wire, 300, acknowledge=True)
    # Only the last few may still be known to the guest: the first ones' slots
    # went to later connections, so nobody answers when they close after all.
    for c in clients[:200]:
        c.send(FIN | ACK)
    time.sleep(1)
    kept = sum(1 for c in clients[:200] if answered(c))
    if kept > 0:
        raise Failure(f"the guest still held {kept} of the 200 oldest closed connections")
    fetch(wire)
    settle(owed, b"</html>")


def answered(c):
    """Whether our FIN was acknowledged by anything received so far."""
    while not c.inbox.empty():
        if c.inbox.get().ack == c.seq:
            return True
    return False


def settle(c, end):
    """Finish a response whose first bytes were acknowledged unread."""
    deadline = time.time() + 30
    while not c.closed and time.time() < deadline:
        seg = c.next(deadline - time.time())
        if seg is not None:
            c.take(seg)
    if not c.closed or end not in c.body:
        raise Failure(f"the response still owed was lost ({len(c.body)} bytes)")
    c.send(FIN | ACK)


def occupy(wire):
    """Take the lowest free socket slot with an idle SSH connection, so that the
    listener started next sits above it; `held` then gives the slot back."""
    Client(wire, server=SSH_PORT, port=OCCUPY_PORT).connect()


def held(wire):
    """The server process exits and is replaced while its answer is still owed."""
    # The connection below now gets a lower slot than any later server socket, so
    # a lookup that wrongly matches it finds it first.
    wire.send_tcp(OCCUPY_PORT, SSH_PORT, 0, 0, RST, 0)
    time.sleep(1)
    message = b"".join(b"%03d " % i for i in range(50)) + b"end"
    c = Client(wire, server=ECHO_PORT).connect()
    c.send(PSH | ACK, message)
    c.lose_until_fin()
    print("HELD", flush=True)
    with Trickle(c):
        sys.stdin.readline()
        fresh = Client(wire, server=ECHO_PORT).connect()
        fresh.send(PSH | ACK, b"second")
        settle(fresh, b"second")
        sys.stdin.readline()
        for _ in range(10):
            wire.send_udp(c.port, ECHO_PORT, b"datagram")
            try:
                if wire.datagrams.get(timeout=1).endswith(b"datagram"):
                    break
            except queue.Empty:
                pass
        else:
            raise Failure("a UDP server on the port got no datagrams")
    settle(c, message[60:])


class Server(Client):
    """The other end of a connection the guest opens with /bin/tcpget."""

    REQUEST = b"GET swos\n"

    def __init__(self, wire, name, window=8192):
        super().__init__(wire, window=window, port=CONNECT_PORTS[name])
        print("LISTEN " + name, flush=True)

    def expect(self, what, wanted, timeout):
        deadline = time.time() + timeout
        while time.time() < deadline:
            seg = self.next(deadline - time.time())
            if seg is not None and seg.flags & RST:
                raise Failure(f"reset while waiting for {what}")
            if seg is not None and wanted(seg):
                return seg
        raise Failure(f"the guest never sent {what}")

    def expect_syn(self, what="a SYN", timeout=60):
        return self.expect(what, lambda s: s.flags == SYN, timeout)

    def answer(self, syn):
        self.server = syn.port
        self.start = self.ack = (syn.seq + 1) & MASK
        self.first = self.seq
        self.send(SYN | ACK)

    def serve(self):
        """Take the whole request, answer it and close; the guest closes too."""
        deadline = time.time() + 20
        while self.body != self.REQUEST:
            seg = self.next(deadline - time.time())
            if seg is None:
                raise Failure(f"incomplete request: {self.body!r}")
            self.take(seg)
        self.send(PSH | FIN | ACK, b"srv-reply\n")
        fin = self.expect("its FIN", lambda s: s.flags & FIN, 10)
        self.ack = (fin.seq + 1) & MASK
        self.send(ACK)


def connect_lost_syn(wire):
    """The guest's first two SYNs are lost."""
    s = Server(wire, "connect-lost-syn")
    first = s.expect_syn()
    for _ in range(2):
        again = s.expect_syn("its SYN again", timeout=5)
        if (again.port, again.seq) != (first.port, first.seq):
            raise Failure("the repeated SYN is not the same one")
    s.answer(again)
    s.serve()


def connect_lost_ack(wire):
    """The ACK that ends the handshake is lost, and so is the first data."""
    s = Server(wire, "connect-lost-ack")
    s.answer(s.expect_syn())
    s.expect("its request", lambda seg: seg.data, 10)
    s.seq = s.first
    s.send(SYN | ACK)
    # A retransmission of the request carries an ACK too, but also data.
    s.expect("an ACK for the repeated SYN-ACK",
             lambda seg: seg.flags == ACK and not seg.data and seg.ack == s.seq, 5)
    s.serve()


def connect_window(wire):
    """The SYN-ACK offers a window smaller than the request."""
    s = Server(wire, "connect-window", window=4)
    s.answer(s.expect_syn())
    seg = s.expect("its request", lambda seg: seg.data, 10)
    if len(seg.data) > s.window:
        raise Failure(f"{len(seg.data)} bytes sent into a window of {s.window}")
    s.take(seg)
    s.serve()


SCENARIOS = {
    "connect-lost-syn": connect_lost_syn,
    "connect-lost-ack": connect_lost_ack,
    "connect-window": connect_window,
    "fetch": fetch,
    "client-fin": client_fin,
    "lost-data": lost_data,
    "lost-fin": lost_fin,
    "small-window": small_window,
    "zero-window": zero_window,
    "port-reuse": port_reuse,
    "late-data": late_data,
    "never-ack-flood": never_ack_flood,
    "never-close-flood": never_close_flood,
    "occupy": occupy,
    "held": held,
}


def main():
    wire = Wire(int(sys.argv[1]), int(sys.argv[2]))
    names = sys.argv[3:]
    if names == ["idle"]:
        while True:
            time.sleep(60)
    deadline = time.time() + 20
    while wire.guest_mac == b"\xff" * 6:
        if time.time() > deadline:
            sys.exit("FAIL peer: the guest does not answer ARP")
        wire.ask_mac()
        time.sleep(0.2)
    results = {}

    def run(name):
        try:
            SCENARIOS[name](wire)
            results[name] = None
        except Failure as e:
            results[name] = str(e)
        verdict = "PASS " + name if results[name] is None else f"FAIL {name}: {results[name]}"
        print(verdict, flush=True)

    threads = [threading.Thread(target=run, args=(n,)) for n in names]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    sys.exit(0 if all(n in results and results[n] is None for n in names) else 1)


main()
