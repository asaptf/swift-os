#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c6_cell_namespace_test.sh - C6c: per-cell namespace root (VFS confinement by cell).
#
# Logs in as root and lets /bin/cellnsprobe create a cell rooted at /www and launch
# /bin/cellnschild into it. The child must resolve a file inside the cell root
# (index.html via the cell-rooted cwd) but be refused a path outside it (/etc/motd)
# and the global root ("/"); the default cell (globalCell) stays unconfined. The
# probe prints "C6c OK" only when the child exits cleanly. Single-core by default;
# the Makefile target also runs it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cellnsprobe

guest_expect \
  "C6c probe: default cell unconfined (/etc/motd readable)" \
  "C6c probe: created cell=" \
  "CELLNS: own root readable (index.html)" \
  "CELLNS: escape blocked (/etc/motd denied)" \
  "CELLNS: global root unreachable (/ denied)" \
  "C6c OK: cell namespace root confined the child; default cell unconfined"
guest_forbid "C6c FAIL:" "CELLNS FAIL:"
guest_pass "C6c per-cell namespace root confined the cell child (escape denied), default cell unconfined"
