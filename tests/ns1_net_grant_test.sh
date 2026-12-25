#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ns1_net_grant_test.sh - NS1: virtio-net MMIO grant reaches userland, alongside the
# live in-kernel net stack.
#
# First step of network serviceization. Boots the base image with a virtio-net
# device (slirp) under -smp 4. The capConsole boot probe (/bin/netmmapprobe) claims
# the mappable virtio-net.0 grant, sys_device_mmap's the transport window, and reads
# the device identity + config MAC through the mapping. Asserts:
#   * the userland probe mapped the NIC and read the MAC + verified DEVID
#     (netmmapprobe: OK marker with the QEMU slirp default MAC 52:54:00:12:34:56);
#   * the in-kernel net stack is UNDISTURBED — it still brings the NIC up and gets
#     an ICMP echo reply through slirp (coexistence: the grant is map-only and the
#     probe reads read-only registers).
# Forbids any panic or probe failure marker.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SMP_CPUS="${SMP_CPUS:-4}"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot -netdev user,id=n0 -device virtio-net-device,netdev=n0
guest_login root
guest_run /bin/netmmapprobe

guest_expect \
  "net: virtio-net up, MAC 52:54:00:12:34:56" \
  "netmmapprobe: OK: virtio-net MMIO mapped from userland, MAC 52:54:00:12:34:56, DEVID verified" \
  "net: ICMP echo reply from 10.0.2.2"
guest_forbid \
  "netmmapprobe: net grant not usable" \
  "netmmapprobe: device_mmap failed" \
  "netmmapprobe: MMIO magic mismatch" \
  "netmmapprobe: MMIO device-id mismatch" \
  "netmmapprobe: no virtio-net device"
guest_pass "NS1 virtio-net MMIO grant reached userland alongside the live net stack"
