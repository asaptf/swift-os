#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c6_cell_lifecycle_test.sh - C6d: cell lifecycle (resource cap + enumerate + teardown).
#
# Logs in as root and lets /bin/cellcapprobe exercise the full C6d lifecycle: create
# a cell with a hard resident-page cap, spawn members until the cap refuses further
# growth (ENOMEM), enumerate the live members by tag (cell_pids), prove cell_destroy
# is refused while members live (EBUSY), then release the members (pipe barrier
# EOF), reap them, free the CellId (cell_destroy), and prove the CellId is reusable
# + the stale handle is rejected. The probe prints "cellcapprobe: OK" only when every step
# holds. Single-core by default; the Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cellcapprobe

guest_expect \
  "cellcapprobe: created cell=" \
  "cap refused further growth=yes" \
  "cellcapprobe: cell_pids enumerated " \
  "cellcapprobe: destroy refused while members live (EBUSY)" \
  "cellcapprobe: cell destroyed, accounting reclaimed" \
  "cellcapprobe: CellId reusable (re-created cell=" \
  "cellcapprobe: stale handle to destroyed cell rejected" \
  "cellcapprobe: OK: page cap enforced, members enumerated, cell torn down and CellId reclaimed"
guest_forbid "cellcapprobe: FAIL:"
guest_pass "C6d cell resident-page cap enforced, members enumerated + torn down, CellId reclaimed"
