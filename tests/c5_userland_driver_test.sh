#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c5_userland_driver_test.sh - C5i: the virtio-input driver runs entirely in
# userland; the kernel no longer owns the device.
#
# Boots with a virtio-input window (-device virtio-keyboard-device) under -smp 4,
# stops /bin/inputd and runs /bin/svc-supervisor in its place. Asserts:
#   * the kernel SKIPPED its in-kernel polled virtio-input driver (the userland
#     driver service owns the device via the mappable MMIO grant);
#   * the userland driver (/bin/svc-input) negotiated virtio features and brought
#     the event virtqueue ready, in BOTH supervisor generations;
#   * the supervisor killed the driver and a restarted instance recovered, re-
#     mapping and re-initializing the device;
#   * the C5i success marker is emitted.
# Forbids any panic or driver/supervisor failure marker.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SMP_CPUS="${SMP_CPUS:-4}"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot -device virtio-keyboard-device
guest_login root
guest_release_input_device
guest_run /bin/svc-supervisor

guest_expect \
  "virtio-kbd: kernel skipped virtioKbdInit (userland driver owns virtio-input)" \
  "svc-input: virtio features negotiated gen 1" \
  "svc-input: virtio queue ready gen 1" \
  "svc-supervisor: service exited; restarting next generation" \
  "svc-input: virtio features negotiated gen 2" \
  "svc-input: virtio queue ready gen 2" \
  "svc-supervisor: OK: userland virtio-input driver initialized and recovered"
guest_forbid \
  "svc-input: device_mmap failed" \
  "virtio-input: virt_to_phys failed" \
  "virtio-input: ring mmap failed" \
  "virtio-input: FEATURES_OK rejected" \
  "virtio-input: queue unavailable" \
  "svc-input: MMIO magic mismatch" \
  "svc-input: device info mismatch" \
  "svc-supervisor: device claim failed" \
  "svc-supervisor: device ack mismatch" \
  "svc-supervisor: generation failed"
guest_pass "C5i userland virtio-input driver owns the device + recovers"
