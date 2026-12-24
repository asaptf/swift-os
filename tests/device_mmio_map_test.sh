#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# device_mmio_map_test.sh - LA2 device-MMIO-map authority end to end.
#
# Boots with a virtio-input window present. /bin/devicemmapprobe, run as root (a
# capConsole principal), claims the mappable grant, sys_device_mmap's the window
# Device-nGnRE, and reads the virtio identification registers through it. The same
# program is then run by the restricted guest user. This test asserts:
#   * a capConsole principal that claims a mappable device gets a `.map` grant
#     and device_mmap returns a valid pointer (DEVMMAP-CLAIM-OK + a live mapping);
#   * reading a known device register through the mapping returns the expected
#     virtio magic + device-id (DEVMMAP-MAGIC-OK / DEVMMAP-DEVID-OK);
#   * a grant on a deviceFlagNoMmioGrant device is refused with EACCES
#     (DEVMMAP-NOMMIO-REFUSED-OK err=-13);
#   * a non-capConsole principal (the interactive `guest` login) cannot claim or
#     map the device at all (DEVMMAP-CLAIM-DENY-OK err=-13).
# Runs single-core by default; the Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot -device virtio-keyboard-device
guest_login root
guest_release_input_device
guest_run /bin/devicemmapprobe
guest_expect \
  "DEVMMAP-CLAIM-OK" \
  "DEVMMAP-MAGIC-OK" \
  "DEVMMAP-DEVID-OK" \
  "DEVMMAP-NOMMIO-REFUSED-OK err=-13" \
  "DEVMMAP OK: device MMIO map authority enforced"

guest_switch_user guest
guest_expect "session: principal=3 session=3 caps=2"
guest_status /bin/devicemmapprobe
guest_expect "DEVMMAP-CLAIM-DENY-OK err=-13"

guest_forbid \
  "DEVMMAP-MAGIC-BAD" \
  "DEVMMAP-MAP-FAIL" \
  "DEVMMAP-FLAG-MISSING" \
  "DEVMMAP-LEN-ZERO" \
  "DEVMMAP-CLAIM-FAIL" \
  "DEVMMAP-NOMMIO-LEAK" \
  "DEVMMAP-NO-DEVICE"
guest_pass "LA2 device MMIO map authority enforced end to end"
