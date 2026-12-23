#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# procmax_test.sh - process-table capacity/growth.
#
# Logs in as root and runs /bin/procmaxprobe, which forks more than 64 children in
# globalCell, keeps them all blocked on a pipe barrier at once, and then reaps them.
# It proves the old compile-time 64-slot process table is no longer the runtime
# boundary and that grow-and-reap leaks no slot. The probe prints "PROCMAX OK: ..."
# only when every assertion holds. Single-core by default; the Makefile target also
# runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/procmaxprobe

guest_expect \
  "procmax probe: baseline" \
  "procmax probe: forked=" \
  "procmax probe: after-reap" \
  "PROCMAX OK:"
guest_forbid "PROCMAX FAIL:"
guest_pass "process-table storage grows past the old 64-slot cap with no leak"
