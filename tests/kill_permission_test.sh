#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# kill_permission_test.sh — who may signal whom.
#
# Logs in three times:
#   root  — every mode of /bin/killprobe (see userland/killprobe.swift), then leaves a
#           sleeping process behind;
#   guest — /bin/kill must refuse that process and init, and end one of the guest's;
#   root  — the process is still there, and /bin/kill ends it.
# Single-core by default; the Makefile target also runs it under -smp 4. KILL_MODES
# limits the killprobe modes.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

# expect_kill ARGUMENTS STATUS [MESSAGE]
expect_kill() {
  guest_status "kill $1"
  [[ "$GUEST_STATUS" == "$2" ]] || guest_fail "'kill $1' exited with $GUEST_STATUS, not $2"
  [[ -z "${3:-}" ]] || guest_expect "kill: $3"
}

# sleeper_runs — whether the process left behind is still there. Asked of ps, because
# the next command may get the pid of a process that has ended.
sleeper_runs() {
  local from
  from="$(_guest_log_size)"
  guest_run ps
  tail -c "+$((from + 1))" "$GUEST_LOG" | tr -d '\r' | grep -qE "^ *$victim .*sleep"
}

guest_boot
guest_login root
for mode in ${KILL_MODES-rules pty setuid cell}; do
  guest_run "killprobe $mode"
done
guest_run 'sleep 1000 & echo victim=$!.'
victim="$(grep -aoE 'victim=[0-9]+\.' "$GUEST_LOG" | tail -1 | tr -dc '0-9')"

guest_switch_user guest
expect_kill "$victim" 1 "$victim: permission denied"
expect_kill "-KILL $victim" 1
expect_kill "-0 $victim" 1
expect_kill "-9 1" 1 "1: permission denied"
expect_kill "9999" 1 "9999: no such process"
expect_kill "-NOPE 1" 2 "-NOPE: unknown signal"
# A guest cannot start background jobs, that takes /dev/null.
guest_status "sh -c 'kill \$\$; sleep 5'"
[[ "$GUEST_STATUS" == 143 ]] || guest_fail "the guest could not end its own shell: status $GUEST_STATUS"

guest_switch_user root
sleeper_runs || guest_fail "the guest ended root's process"
expect_kill "-SIGTERM $victim" 0
# kill does not wait for the end of its target.
for _ in 1 2 3 4 5; do
  sleeper_runs || guest_pass "only an administrator can signal the processes of another principal"
  sleep 1
done
guest_fail "root could not end its own process"
