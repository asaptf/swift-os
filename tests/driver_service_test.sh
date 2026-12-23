#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# driver_service_test.sh - C5 restartable driver service.
#
# Runs /bin/drvsvcdemo as root: a supervisor starts /bin/drvinputd twice, talks to
# it only over endpoints, hands it an input device grant, and takes the grant back
# when the service stops. With C5_INPUT_DEVICE=1 (the default) the grant is the
# virtio-input window; with 0 there is no such device and the pseudo one is used.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SMP_CPUS="${SMP_CPUS:-4}"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

if [[ "${C5_INPUT_DEVICE:-1}" == "1" ]]; then
  device="virtio-input"
  guest_boot -device virtio-keyboard-device
else
  device="pseudo-input"
  guest_boot
fi
guest_login root
guest_run /bin/drvsvcdemo

guest_expect \
  "drvsvc: C5a supervisor starting" \
  "drvsvc: generation 1 ready" \
  "drvsvc: generation 1 event" \
  "drvsvc: generation 1 stopped" \
  "drvsvc: generation 2 ready" \
  "drvsvc: generation 2 event" \
  "drvsvc: C5c device manifest matched" \
  "drvsvc: C5c discovery exhausted" \
  "drvsvc: C5b device grant claimed" \
  "drvsvc: C5f device grant rights metadata-only" \
  "drvsvc: C5b device grant moved" \
  "drvinputd: C5b device grant accepted" \
  "drvsvc: C5b device busy while service owns grant" \
  "drvsvc: generation 2 stopped" \
  "drvsvc: C5b device grant reclaimed" \
  "C5a OK: restartable driver service recovered over IPC" \
  "C5b OK: opaque device handle transferred and released" \
  "C5e OK: device authority withheld until explicit handoff" \
  "C5f OK: device grant rights stayed metadata-only"
if [[ "$device" == "virtio-input" ]]; then
  guest_expect \
    "drvsvc: C5d virtio-input metadata discovered" \
    "drvsvc: C5c virtio-input grant matched" \
    "drvinputd: C5c virtio-input grant accepted" \
    "drvsvc: C5c virtio-input grant reclaimed" \
    "C5c OK: virtio-input device grant discovered and matched" \
    "C5d OK: virtio input discovery metadata surfaced"
else
  guest_expect "C5c OK: device discovery manifest matched pseudo input"
fi
guest_forbid \
  "drvinputd: missing endpoint args" \
  "drvinputd: invalid generation" \
  "drvinputd: ready send failed" \
  "drvinputd: command receive failed" \
  "drvinputd: event send failed" \
  "drvinputd: device handle missing" \
  "drvinputd: duplicate device grant" \
  "drvinputd: device info failed" \
  "drvinputd: device info mismatch" \
  "drvinputd: device ack send failed" \
  "drvinputd: unknown command" \
  "drvsvc: endpoint_create failed" \
  "drvsvc: fork failed" \
  "drvsvc: exec drvinputd failed" \
  "drvsvc: ready message mismatch" \
  "drvsvc: ping send failed" \
  "drvsvc: event message mismatch" \
  "drvsvc: device discovery failed" \
  "drvsvc: device manifest mismatch" \
  "drvsvc: device discovery exhaustion failed" \
  "drvsvc: device claim failed" \
  "drvsvc: device info mismatch" \
  "drvsvc: device dup unexpectedly succeeded" \
  "drvsvc: device grant send failed" \
  "drvsvc: moved device fd still valid" \
  "drvsvc: device ack mismatch" \
  "drvsvc: busy claim failed" \
  "drvsvc: reclaim claim failed" \
  "drvsvc: reclaim info mismatch" \
  "drvsvc: stop send failed" \
  "drvsvc: service wait failed"
guest_pass "C5 restartable driver service recovered, $device grant moved and reclaimed"
