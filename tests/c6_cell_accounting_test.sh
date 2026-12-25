#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c6_cell_accounting_test.sh - C6a: per-cell resource accounting domain.
#
# Logs in as root and runs /bin/cellstatprobe, which forks N children in globalCell,
# each blocked on a pipe barrier, and reads SYS_cell_stat around the fork/reap. It
# asserts the aggregate {processes, residentPages, handles} grows by exactly N live
# processes (and that pages + handles grow with them), then that a reaped process's
# charge is reclaimed from the domain. The probe prints "cellstatprobe: OK: ..." only when
# every assertion holds. Single-core by default; the Makefile target also runs it
# under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cellstatprobe

guest_expect \
  "cellstatprobe: baseline" \
  "cellstatprobe: with-children" \
  "cellstatprobe: after-reap" \
  "cellstatprobe: OK: per-cell accounting tracks live processes and reclaims reaped charge"
guest_forbid "cellstatprobe: FAIL:"
guest_pass "C6a per-cell resource accounting tracked live processes and reclaimed reaped charge"
