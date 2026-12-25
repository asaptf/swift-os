#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c7_cell_realservice_test.sh - C7d: a real in-tree service (/bin/kv) in a supervised cell.
#
# Logs in as root and lets /bin/cell-kv-supervisor exercise the C7d payoff: it lifts
# the EXISTING real service /bin/kv (the in-memory key-value store) into a cell,
# unchanged — a /tmp namespace root, a restricted handle set (only a stdin pipe + a
# stdout pipe), and page + handle caps — drives a real client round-trip (SET then
# GET returns the stored value), asserts isolation + accounting, then faults the
# service (closes its stdin), detects the exit via waitpid, restarts it in a FRESH
# cell (a different CellId) whose store is empty (GET -> "(nil)", proving a
# genuinely new process), serves another round-trip, and tears the cell down
# cleanly. The probe prints "cell-kv-supervisor: OK" only when every step holds. Single-core by
# default; the Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cell-kv-supervisor

guest_expect \
  "cell-kv-supervisor: gen 1 /bin/kv up in cell=" \
  "cell-kv-supervisor: round-trip OK (GET returned the stored value)" \
  "cell-kv-supervisor: service isolated (handles within cap)" \
  "cell-kv-supervisor: gen 1 exited, supervisor detected it" \
  "cell-kv-supervisor: gen 2 /bin/kv restarted in a fresh cell=" \
  "cell-kv-supervisor: restarted service has fresh state (GET -> (nil))" \
  "cell-kv-supervisor: gen 1 cell reclaimed, accounting reset" \
  "cell-kv-supervisor: gen 2 cell torn down cleanly" \
  "cell-kv-supervisor: OK: a real service (/bin/kv) ran isolated in a supervised cell"
guest_forbid "cell-kv-supervisor: FAIL:"
guest_pass "C7d real service /bin/kv ran isolated + supervised in a cell, restarted fresh, torn down"
