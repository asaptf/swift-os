#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# tty_test.sh — line editing, echo and Ctrl-C on the serial console.
#
# /bin/ttydemo reads one line and prints what it got, then computes until it is
# killed. The line is typed as "pinXg", then corrected with the left arrow and a
# backspace; the program must only ever see "ping". Ctrl-C then has to end a program
# that never enters the kernel on its own.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root

send_line '/bin/ttydemo'
guest_await "ttydemo: type a line then Enter" 60 || guest_fail "ttydemo did not start"
send_text $'pinXg\033[D\177'
guest_forbid "you typed:"            # nothing is delivered before Enter
send_line ''
guest_await "you typed: ping" 30 || guest_fail "the corrected line was not delivered"
guest_await "ttydemo: running; press Ctrl-C" 30 || guest_fail "ttydemo did not start computing"
printf '\003' >&3
guest_status 'echo interrupted:$?'
guest_expect "interrupted:130"       # 128 + SIGINT

guest_pass "the terminal edits and echoes a line, Ctrl-C interrupts a program"
