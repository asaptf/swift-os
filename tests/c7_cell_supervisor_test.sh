#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c7_cell_supervisor_test.sh - C7c: persistent restart/FDIR cell supervisor.
#
# Logs in as root and lets /bin/cell-supervisor exercise the C7c slice: a
# long-running supervisor hosts the demo service /bin/cell-svc inside a cell,
# detects its exit/crash via waitpid, tears the cell down (cell_pids -> reap ->
# cell_destroy), and restarts in a FRESH cell.
#   Phase A: gen 1 comes up (ping->pong), is faulted (the service exits non-zero on
#     "die"), the supervisor detects it and restarts gen 2 in a different CellId, with
#     the faulted generation's accounting reclaimed.
#   Phase B: a service that crashes immediately is restarted up to the bounded cap (3),
#     each generation reclaimed, then the supervisor halts the crash loop.
# The probe prints "C7c OK" only when every step holds. Single-core by default; the
# Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cell-supervisor

guest_expect \
  "C7c probe: gen 1 up, cell=" \
  "C7c probe: gen 1 faulted (detected exit code " \
  "C7c probe: gen 2 up, cell=" \
  "C7c probe: restarted in a fresh CellId" \
  "C7c probe: gen 1 cell reclaimed, accounting reset" \
  "C7c probe: crash-loop attempt 1 reclaimed" \
  "C7c probe: crash-loop attempt 3 reclaimed" \
  "C7c probe: restart cap reached (3), halting crash loop" \
  "C7c OK: supervised restart in a fresh cell, accounting reclaimed, bounded crash loop halted"
guest_forbid "C7c FAIL:"
guest_pass "C7c persistent supervisor restarted the service in a fresh cell + bounded the crash loop"
