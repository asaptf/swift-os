#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c7_cell_pagecap_test.sh - C7a: intra-member resident-page cap enforcement.
#
# Logs in as root and lets /bin/cellgrowprobe exercise the C7a slice: create a cell
# with a hard resident-page cap, launch /bin/cellgrower into it, and prove the
# grower cannot grow its OWN heap past the cap. The grower sbrk()s until the kernel
# refuses the grow (the cap bites mid-member, not just at spawn), confirms a fresh
# anon mmap is ALSO refused (cross-path), and the supervisor asserts cell_stat's
# residentPages stays <= cap. An uncapped (global) member — the supervisor itself —
# grows well past the cap pages, proving the guard is a no-op for the common case.
# The probe prints "cellgrowprobe: OK" only when every step holds. Single-core by default; the
# Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cellgrowprobe

guest_expect \
  "cellgrowprobe: created cell=" \
  "CELLGROWER: sbrk refused at the cap" \
  "CELLGROWER: mmap also refused (cross-path)" \
  "cellgrowprobe: cell residentPages within cap (intra-member cap enforced)" \
  "cellgrowprobe: uncapped global member unaffected by the cell cap" \
  "cellgrowprobe: OK: intra-member resident-page cap enforced, uncapped growth unaffected"
guest_forbid "cellgrowprobe: FAIL:" "CELLGROWER FAIL:"
guest_pass "C7a intra-member resident-page cap enforced (sbrk + mmap), uncapped growth unaffected"
