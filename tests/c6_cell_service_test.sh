#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# c6_cell_service_test.sh - C6e: end-to-end one-service-per-cell.
#
# Logs in as root and lets /bin/cellsvcprobe act as a cell supervisor: it assembles
# a cell { a /www namespace root + a restricted handle set + a resident-page cap },
# launches a real request/reply service (/bin/cellhello) inside it, drives a live
# ping/pong round-trip over the granted endpoints, confirms the service is isolated
# (the service itself proves a confined namespace + no ambient handles) and charged
# to the cell, then tears it down and reclaims the domain. The probe prints "cellsvcprobe: OK"
# only when every step holds. Single-core by default; the Makefile target also runs
# it under -smp 4.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root
guest_run /bin/cellsvcprobe

guest_expect \
  "cellsvcprobe: assembled cell=" \
  "CELLHELLO: namespace confined (/etc denied)" \
  "CELLHELLO: only granted handles (no ambient fd 0)" \
  "CELLHELLO: serving on the granted endpoint" \
  "cellsvcprobe: service replied pong from inside the cell" \
  "cellsvcprobe: cell_stat processes=1" \
  "CELLHELLO: stopped" \
  "cellsvcprobe: cell torn down, accounting reclaimed" \
  "cellsvcprobe: OK: a real service ran isolated in a cell (namespace + handles + cap) and tore down cleanly"
guest_forbid "cellsvcprobe: FAIL:" "CELLHELLO FAIL:"
guest_pass "C6e a real service ran isolated in a cell and tore down cleanly"
