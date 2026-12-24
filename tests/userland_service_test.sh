#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# userland_service_test.sh - LA1 persistent Swift supervisor + UserlandService
# boot smoke under SMP. Proves: a PID-1-style supervisor publishes a service in
# the in-kernel name registry, resolves it back by lookup, spawns a native Swift
# service over the C2 explicit-handle ABI, restarts it across generations, and
# transfers + reclaims a metadata-only device grant over IPC. Mirrors the
# driver_service_test.sh convention (QEMU -M virt -smp 4 + virtio-keyboard-device).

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
  "svc-supervisor: LA1 supervisor active" \
  "svc-supervisor: registered service in name registry" \
  "svc-supervisor: resolved service endpoint via name lookup" \
  "svc-input: LA1 service ready gen 1" \
  "svc-supervisor: service exited; restarting next generation" \
  "svc-input: LA1 service ready gen 2" \
  "svc-input: device grant accepted gen 2" \
  "svc-supervisor: device grant transferred via IPC" \
  "svc-supervisor: device grant reclaimed" \
  "LA1 OK: persistent supervisor + Swift userland service over name-registry grant"
guest_forbid \
  "svc-input: invalid generation" \
  "svc-input: device handle missing" \
  "svc-input: duplicate device grant" \
  "svc-input: device info failed" \
  "svc-input: device info mismatch" \
  "svc-input: unknown command" \
  "svc-supervisor: endpoint_create failed" \
  "svc-supervisor: name_register failed" \
  "svc-supervisor: name_lookup failed" \
  "svc-supervisor: spawn failed" \
  "svc-supervisor: ready message mismatch" \
  "svc-supervisor: liveness check failed" \
  "svc-supervisor: device claim failed" \
  "svc-supervisor: device info mismatch" \
  "svc-supervisor: device grant send failed" \
  "svc-supervisor: moved device fd still valid" \
  "svc-supervisor: device ack mismatch" \
  "svc-supervisor: stop send failed" \
  "svc-supervisor: service exit mismatch" \
  "svc-supervisor: reclaim claim failed" \
  "svc-supervisor: reclaim info mismatch" \
  "svc-supervisor: restart cap reached; giving up" \
  "svc-supervisor: generation failed"
guest_pass "LA1 persistent Swift supervisor + userland service boot smoke passed"
