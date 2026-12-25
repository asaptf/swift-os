#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c5_mmio_grant_test.sh - C5h: real MMIO authority reaches the supervised userland
# driver service.
#
# Boots the base image with a virtio-input window present (-device
# virtio-keyboard-device). The LA1 supervisor (/bin/svc-supervisor) claims the now
# mappable virtio-input.0 grant and transfers it over IPC to the restartable driver
# service (/bin/svc-input). The service maps the MMIO window via sys_device_mmap and
# reads the virtio identification registers through the userland mapping, proving the
# metadata-only -> hardware-authority transition end to end. This test asserts the
# C5h marker plus the surrounding LA1 lifecycle, and forbids any failure/panic
# marker. Runs under -smp 4 by default (like the other C5 tests).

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
  "svc-input: device grant accepted gen 2" \
  "svc-input: MMIO 0x" \
  "mapped from userland, MAGIC verified" \
  "svc-supervisor: OK: persistent supervisor + Swift userland service over name-registry grant"
guest_forbid \
  "svc-input: device info mismatch" \
  "svc-input: device_mmap failed" \
  "svc-input: MMIO magic mismatch" \
  "svc-input: MMIO device-id mismatch" \
  "svc-supervisor: device info mismatch" \
  "svc-supervisor: device claim failed" \
  "svc-supervisor: device grant send failed" \
  "svc-supervisor: device ack mismatch" \
  "svc-supervisor: generation failed"
guest_pass "C5h userland MMIO authority grant verified"
