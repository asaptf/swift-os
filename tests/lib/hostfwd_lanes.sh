# SPDX-License-Identifier: Apache-2.0
#
# hostfwd_lanes.sh — forward several host ports to one guest TCP port.
#
# Use one lane per simultaneous client. QEMU's user networking (libslirp) calls
# listen(fd, 1) on each forwarded host port. macOS resets a connection that
# arrives while another one is still waiting there for QEMU to accept it, so two
# clients that connect to the same forwarded port at the same moment can lose
# one: curl exits with 7, 55 or 56, and the guest never sees a SYN. With a port
# per client nothing queues on the host, and the guest still gets the SYNs
# together.
#
# Usage:
#   # shellcheck source=tests/lib/hostfwd_lanes.sh
#   source "$ROOT/tests/lib/hostfwd_lanes.sh"
#   -netdev "user,id=n0$(hostfwd_lanes 127.0.0.1 "$PORT" 8 8080)"
#   # client i (0..7) connects to 127.0.0.1:$((PORT + i))

# hostfwd_lanes HOST FIRST_PORT COUNT GUEST_PORT
#   Print ",hostfwd=tcp:HOST:PORT-:GUEST_PORT" for COUNT consecutive host ports.
hostfwd_lanes() {
  local host="$1" port="$2" count="$3" guest="$4" i
  for (( i = 0; i < count; i++ )); do
    printf ',hostfwd=tcp:%s:%d-:%d' "$host" "$((port + i))" "$guest"
  done
}
