#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# tcp_close_loss_test.sh — closing a TCP socket must not discard data the peer
# has not acknowledged yet, and connections left behind must not pile up.
#
# QEMU's user networking never loses a packet, so the guest's NIC is wired to a
# scripted peer instead (tests/lib/tcp_loss_peer.py over `-netdev socket`).
# /bin/httpd writes a response and closes at once; the peer then loses segments,
# keeps its window small or shut, never ACKs, or never closes its side.
#
#   recovery  lost data, lost FIN, 64-byte window, shut window, the client's
#             own FIN and late data, a client that reuses its port
#   bounds    300 peers that never ACK and 300 that never close (the socket table
#             has 256 slots): the server still answers, and a response still owed
#             to a slow peer survives
#   restart   a server process exits and a new one listens on the same port while
#             the old one's last answer is still being delivered (/bin/tcpecho),
#             and so does a UDP server (/bin/udpecho)
#   connect   the other direction, /bin/tcpget: the SYN is lost, the last ACK of
#             the handshake is lost, the SYN-ACK offers a tiny window
#
# SMP_CPUS / SMP_DTB select the CPU count, as in the other SMP harnesses.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"
KERNEL="${KERNEL:-$ROOT/build/kernel.elf}"
SMP_CPUS="${SMP_CPUS:-1}"
DTB="${SMP_DTB:-$ROOT/build/virt.dtb}"
[[ "$DTB" = /* ]] || DTB="$ROOT/$DTB"
DISK="${DISK:-$ROOT/build/base.img}"
QEMU="${QEMU:-qemu-system-aarch64}"
PEER="$ROOT/tests/lib/tcp_loss_peer.py"

for f in "$KERNEL" "$DTB" "$DISK"; do
  [[ -f "$f" ]] || { echo "FAIL: $f missing (make build base-image)" >&2; exit 2; }
done
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 not found (scripted TCP peer)" >&2; exit 2; }

WORK="$(mktemp -d -t swiftos-tcploss.XXXXXX)"
LOG="$WORK/serial"
mkfifo "$WORK/in" "$WORK/held-in"
QP=""
IDLE=""
HELD=""
CONNECT=""
cleanup() {
  local pid
  for pid in $CONNECT $HELD $IDLE $QP; do kill "$pid" 2>/dev/null || true; done
  [[ -n "$QP" ]] && { sleep 0.2; kill -9 "$QP" 2>/dev/null || true; wait "$QP" 2>/dev/null || true; }
  exec 3>&- 4>&-
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $1" >&2
  echo "--- peer ---" >&2; cat "$WORK"/peer.* >&2 2>/dev/null
  echo "--- serial (last lines) ---" >&2
  sed 's/\r//' "$LOG" 2>/dev/null | grep -v '^httpd: 200' | tail -25 >&2
  exit 1
}

await() {  # await MARKER MAXSEC [COUNT] — until MARKER was printed COUNT times
  local n=0
  while (( n < $2 * 10 )); do
    grep -qaF "panic:" "$LOG" 2>/dev/null && return 1
    (( $(grep -caF "$1" "$LOG" 2>/dev/null) >= ${3:-1} )) && return 0
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

# Two free UDP ports: one end of the wire each.
read -r PEER_PORT GUEST_PORT < <(python3 -c '
import socket
s = [socket.socket(socket.AF_INET, socket.SOCK_DGRAM) for _ in range(2)]
for x in s: x.bind(("127.0.0.1", 0))
print(*(x.getsockname()[1] for x in s))')

python3 "$PEER" "$PEER_PORT" "$GUEST_PORT" idle &   # answers the boot-time ARP and ping
IDLE=$!
"$QEMU" -M virt -cpu cortex-a72 -smp "$SMP_CPUS" -m 256M -nographic -no-reboot \
  -global virtio-mmio.force-legacy=false \
  -device "loader,file=$DTB,addr=0x4FF00000,force-raw=on" \
  -drive "file=$DISK,format=raw,if=none,id=swosbase,readonly=on" \
  -device virtio-blk-device,drive=swosbase \
  -netdev "socket,id=n0,udp=127.0.0.1:$PEER_PORT,localaddr=127.0.0.1:$GUEST_PORT" \
  -device virtio-net-device,netdev=n0 \
  -kernel "$KERNEL" <"$WORK/in" >"$LOG" 2>&1 &
QP=$!
exec 3<>"$WORK/in"

await "M7 tty: type a line then Enter" "$DEMO_BOOT_TIMEOUT" || fail "timed out waiting for tty line prompt"
send_line 'tty-line'
await "M7 tty: running; press Ctrl-C" 40 || fail "timed out waiting for tty Ctrl-C prompt"
printf '\003' >&3
await "swift-os login:" 90 || fail "timed out waiting for login prompt"
send_line 'root'
await "Password:" 90 || fail "timed out waiting for password prompt"
send_line 'swordfish'
await "M12c: shell ready" 120 || fail "root shell did not start"
await_shell_ready "$LOG" 60
kill "$IDLE" 2>/dev/null; wait "$IDLE" 2>/dev/null; IDLE=""

ok=1
python3 "$PEER" "$PEER_PORT" "$GUEST_PORT" occupy >"$WORK/peer.occupy" || fail "sshd took no connection"
send_line '/bin/tcpecho'
await "tcpecho: listening on 5555" 20 || fail "tcpecho never reported listening"
python3 "$PEER" "$PEER_PORT" "$GUEST_PORT" held <"$WORK/held-in" >"$WORK/peer.held" 2>&1 &
HELD=$!
exec 4>"$WORK/held-in"
for _ in $(seq 1 200); do grep -q HELD "$WORK/peer.held" && break; sleep 0.1; done
await "tcpecho: got 203 bytes" 20 || fail "the restart scenario never reached the guest"
send_line '/bin/tcpecho'
if await "tcpecho: listening on 5555" 20 2; then
  echo go >&4
  await "tcpecho: got 6 bytes" 20 || fail "the second tcpecho got no connection"
  send_line '/bin/udpecho'
  await "udpecho: listening" 20 || fail "udpecho could not bind the port"
  echo go >&4
  wait "$HELD" || ok=0
  grep -v HELD "$WORK/peer.held"
else
  echo "FAIL restart: the new server could not listen on its port" >&2; ok=0
fi
HELD=""

python3 "$PEER" "$PEER_PORT" "$GUEST_PORT" connect-lost-syn connect-lost-ack connect-window \
  >"$WORK/peer.connect" 2>&1 &
CONNECT=$!
for _ in $(seq 1 250); do (( $(grep -c LISTEN "$WORK/peer.connect") == 3 )) && break; sleep 0.1; done
n=0
for port in 5601 5602 5603; do
  n=$((n + 1))
  send_line "/bin/tcpget 10.0.2.2 $port"
  for _ in $(seq 1 400); do   # its last line, whatever the outcome
    (( $(grep -caE 'tcpget: (got|no reply|connect failed)' "$LOG") >= n )) && break
    sleep 0.1
  done
done
(( $(grep -caF "tcpget: got 10 bytes: srv-reply" "$LOG") == 3 )) || { echo "FAIL connect: not every /bin/tcpget got its reply" >&2; ok=0; }
wait "$CONNECT" || ok=0
grep -v LISTEN "$WORK/peer.connect"
CONNECT=""

send_line '/bin/httpd'
await "httpd: listening on 8080" 60 || fail "httpd never reported listening"

scenarios() {  # scenarios NAME... — run them against the guest at the same time
  python3 "$PEER" "$PEER_PORT" "$GUEST_PORT" "$@" | tee -a "$WORK/peer.log"
  [[ "${PIPESTATUS[0]}" -eq 0 ]] || ok=0
}

python3 "$PEER" "$PEER_PORT" "$GUEST_PORT" fetch | tee -a "$WORK/peer.log" | grep -q PASS || fail "a plain request without any loss did not work"
scenarios client-fin lost-data lost-fin small-window zero-window port-reuse late-data
scenarios never-close-flood
scenarios never-ack-flood

grep -qa "panic:" "$LOG" && fail "the kernel panicked"
[[ "$ok" -eq 1 ]] || fail "a closed connection lost data or was not bounded, or a lossy handshake failed"
echo "PASS: closed TCP connections finish delivery, stay bounded and survive a restart; lossy handshakes complete (smp=$SMP_CPUS)"
