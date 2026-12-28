#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# sysinfo_test.sh — the layout and the counters of the sysinfo syscall.
#
# Runs /bin/sysinfoprobe (see userland/sysinfoprobe.swift), which calls the kernel with
# every kind of buffer size and compares the CPU count with the one QEMU was given.
# SMP_CPUS selects it (default 1).

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run "sysinfoprobe $GUEST_CPUS"
guest_expect "sysinfoprobe: OK"
guest_pass "sysinfo respects the buffer size and counts every CPU"
