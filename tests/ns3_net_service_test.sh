#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ns3_net_service_test.sh - NS3: a restartable userland net service relays frames
# over an shmring data plane, driving a secondary NIC from EL0.
#
# Boots with TWO virtio-net (slirp) devices under -smp 4. The supervisor/client
# (/bin/netsvc-demo) creates a full-duplex shmring channel and, for two generations,
# spawns /bin/netsvc (which owns virtio-net.1), hands it an ARP request FRAME over
# ring0; the service transmits it on the NIC and forwards slirp's reply FRAME back
# over ring1, which the client verifies. Asserts:
#   * the service came up and relayed the ARP reply in generation 1;
#   * the service was stopped and a RESTARTED instance recovered in generation 2
#     (kill+restart recovery over the same data plane);
#   * the NS3 success marker; and the primary kernel NIC stays up (ICMP echo).
# Forbids panic / service failure markers.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SMP_CPUS="${SMP_CPUS:-4}"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot -netdev user,id=n0 -device virtio-net-device,netdev=n0 \
  -netdev user,id=n1 -device virtio-net-device,netdev=n1
guest_login root
guest_run /bin/netsvc-demo

guest_expect \
  "net: ICMP echo reply from 10.0.2.2" \
  "netsvc: ready gen 1" \
  "netsvc-demo: gen 1 relayed ARP reply, 10.0.2.2 is at 52:55:0a:00:02:02" \
  "netsvc-demo: service stopped; restarting next generation" \
  "netsvc: ready gen 2" \
  "netsvc-demo: gen 2 relayed ARP reply, 10.0.2.2 is at 52:55:0a:00:02:02" \
  "netsvc-demo: OK: restartable userland net service relayed frames over shmring"
guest_forbid \
  "netsvc-demo: no secondary virtio-net device; skipping" \
  "netsvc-demo: spawn failed" \
  "netsvc-demo: service not ready" \
  "netsvc-demo: no arp reply over shmring" \
  "netsvc-demo: service exit mismatch" \
  "netsvc-demo: shmring create failed" \
  "netsvc: virtio-net init failed" \
  "netsvc: shmring map failed"
guest_pass "NS3 restartable userland net service relayed frames over shmring"
