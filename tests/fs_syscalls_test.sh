#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# fs_syscalls_test.sh - file and directory syscalls, path confinement, bad arguments.
#
# Logs in as root and runs two programs. /bin/fsdemo lists and reads files, writes
# to tmpfs, then confines itself to a directory and tries to get out. /bin/securitydemo
# passes invalid pointers, descriptors and flags, and expects an error for each.
# Single-core by default; the Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/fsdemo
guest_run /bin/securitydemo

guest_expect \
  "cat /etc/motd: Welcome to swift-os." \
  "cwd2=/etc" \
  "tmp/note: hi-tmpfs" \
  "CONFINE-IN-OK" \
  "CONFINE-OPEN-OUT-OK err=-13" \
  "CONFINE-STAT-OUT-OK err=-13" \
  "CONFINE-WIDEN-OK err=-13" \
  "CONFINE-CREATE-OUT-OK err=-13" \
  "CONFINE-OK" \
  "securitydemo: syscall abuse checks OK"
guest_forbid \
  "CONFINE-SETUP-FAIL" \
  "CONFINE-IN-FAIL" \
  "CONFINE-OPEN-OUT-LEAK" \
  "CONFINE-STAT-OUT-LEAK" \
  "CONFINE-WIDEN-LEAK" \
  "CONFINE-CREATE-OUT-LEAK"
guest_pass "file syscalls, path confinement and syscall abuse checks"
