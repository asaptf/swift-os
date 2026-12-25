#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c7_cell_handlecap_test.sh - C7b: per-cell handle cap enforcement.
#
# Logs in as root and lets /bin/cellhandleprobe exercise the C7b slice: create a
# cell with a hard handle cap (folded into cell_create), launch /bin/cellopener into
# it, and prove the opener cannot grow its OWN handle table past the cap. The opener
# open()s files until the kernel refuses with EMFILE (the cap bites mid-member, at
# the handle constructor, not just at spawn); the supervisor asserts cell_stat's
# handles stays <= cap. An uncapped (global) member — the supervisor itself — opens
# well past `cap` handles unaffected, proving the guard is a no-op for the common
# case. The probe prints "cellhandleprobe: OK" only when every step holds. Single-core by
# default; the Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cellhandleprobe

guest_expect \
  "cellhandleprobe: created cell=" \
  "CELLOPENER: open refused at the cap (EMFILE)" \
  "cellhandleprobe: cell handles within cap (intra-member cap enforced)" \
  "cellhandleprobe: uncapped global member unaffected by the cell cap" \
  "cellhandleprobe: OK: per-cell handle cap enforced, uncapped growth unaffected"
guest_forbid "cellhandleprobe: FAIL:" "CELLOPENER FAIL:"
guest_pass "C7b per-cell handle cap enforced (EMFILE), uncapped growth unaffected"
