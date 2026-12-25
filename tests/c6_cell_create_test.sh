#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c6_cell_create_test.sh - C6b: cell creation + spawn-into-cell.
#
# Logs in as root and lets /bin/cellcreateprobe act as a minimal cell supervisor. It
# refuses a spawn into a fd that is not a cell control handle, creates a cell
# (SYS_cell_create), launches /bin/cellchild into it (SYS_cell_spawn) with a pipe
# barrier, and reads SYS_cell_stat to prove the child is charged to the NEW cell and
# not to globalCell, then reaps it and proves the charge is reclaimed. The probe
# prints "cellcreateprobe: OK: ..." only when every assertion holds. Single-core by default; the
# Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cellcreateprobe

guest_expect \
  "cellcreateprobe: spawn into non-cell fd refused (authority by handle)" \
  "cellcreateprobe: created cell=" \
  "CELLCHILD: alive in cell" \
  "cellcreateprobe: with-child" \
  "cellcreateprobe: after-reap" \
  "cellcreateprobe: OK: cell created, child charged to it (not globalCell), and reclaimed on reap"
guest_forbid "cellcreateprobe: FAIL:"
guest_pass "C6b cell created, child charged to the new cell (not globalCell), reclaimed on reap"
