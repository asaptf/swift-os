#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ns2_net_driver_test.sh - netdriverprobe: a userland virtio-net driver does real TX/RX on a
# secondary NIC, without disturbing the primary kernel-owned NIC.
#
# Boots with TWO virtio-net (slirp) devices under -smp 4. The in-kernel net driver
# binds the first NIC (primary); the userland driver (/bin/netdriverprobe) claims the
# secondary grant virtio-net.1, brings up the RX/TX virtqueues entirely from EL0
# (resolving ring/buffer physical addresses via virt_to_phys), and performs an ARP
# round-trip against slirp. Asserts:
#   * the primary kernel NIC is unaffected (still gets an ICMP echo reply);
#   * the userland driver came up on virtio-net.1 and completed the ARP round-trip
#     (netdriverprobe: OK: it received slirp's ARP reply, 10.0.2.2 is at 52:55:0a:00:02:02).
# Forbids panic / driver failure markers.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SMP_CPUS="${SMP_CPUS:-4}"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot -netdev user,id=n0 -device virtio-net-device,netdev=n0 \
  -netdev user,id=n1 -device virtio-net-device,netdev=n1
guest_login root
guest_run /bin/netdriverprobe

guest_expect \
  "net: ICMP echo reply from 10.0.2.2" \
  "netdriverprobe: userland virtio-net up on virtio-net.1" \
  "netdriverprobe: OK: userland virtio-net TX/RX — ARP reply, 10.0.2.2 is at 52:55:0a:00:02:02"
guest_forbid \
  "netdriverprobe: net grant not usable" \
  "netdriverprobe: device_mmap failed" \
  "netdriverprobe: queue setup failed" \
  "netdriverprobe: buffer mmap failed" \
  "netdriverprobe: rx virt_to_phys failed" \
  "netdriverprobe: tx virt_to_phys failed" \
  "netdriverprobe: FEATURES_OK rejected" \
  "netdriverprobe: no ARP reply received"
guest_pass "NS2 userland virtio-net driver did TX/RX on a secondary NIC"
