#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# shell_background_test.sh — the shell stays usable while a background job runs.
#
# After every foreground command ash asks waitpid(WNOHANG) whether another child
# has exited as well. A kernel that ignores the option blocks there until the
# background job ends, so with a server in the background the shell never comes
# back. Checked here:
#
#   wait       `wait` still sleeps until the jobs end and reports their status
#   server     /bin/httpd in the background, then several foreground commands
#   reaping    a background job that ended is collected by a later command
#   Ctrl-C     interrupts a `wait` that would last as long as the server, with and
#              without a trap
#
# Environment: SMP_CPUS (default 1), SMP_DTB, SHELL_BG_ROUNDS (default 6),
# SHELL_BG_TIMEOUT (seconds the shell may take to come back, default 15).

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
# shellcheck source=tests/lib/hostfwd_lanes.sh
source "$ROOT/tests/lib/hostfwd_lanes.sh"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"

KERNEL="${KERNEL:-$ROOT/build/kernel.elf}"
SMP_CPUS="${SMP_CPUS:-1}"
DTB="${SMP_DTB:-$ROOT/build/virt.dtb}"
[[ "$DTB" == /* ]] || DTB="$ROOT/$DTB"
DISK="${BASE_IMG:-$ROOT/build/base.img}"
QEMU="${QEMU:-qemu-system-aarch64}"
ROUNDS="${SHELL_BG_ROUNDS:-6}"
BACK_TIMEOUT="${SHELL_BG_TIMEOUT:-15}"
HOST_PORT="${SHELL_BG_HOST_PORT:-$((23000 + $$ % 2000))}"

for f in "$KERNEL" "$DTB" "$DISK"; do
  [[ -f "$f" ]] || { echo "FAIL: $f missing (make build base-image)" >&2; exit 2; }
done
command -v curl >/dev/null 2>&1 || { echo "FAIL: curl not found" >&2; exit 2; }

LOG="$(mktemp -t swiftos-shellbg.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-shellbg-pid.XXXXXX)"
INFIFO="$(mktemp -u -t swiftos-shellbg-in.XXXXXX)"
mkfifo "$INFIFO"
QP=""
stop_qemu() {
  if [[ -f "$PIDFILE" ]]; then
    local pid; pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; sleep 0.2; kill -9 "$pid" 2>/dev/null || true; }
  fi
  [[ -n "$QP" ]] && wait "$QP" 2>/dev/null || true
}
trap 'stop_qemu; exec 3>&-; rm -f "$LOG" "$PIDFILE" "$INFIFO"' EXIT

fail() {
  echo "FAIL: $1" >&2
  echo "--- serial (shell background jobs, -smp $SMP_CPUS) ---" >&2
  tr -d '\r' <"$LOG" | tail -40 >&2
  exit 1
}

await() {
  local marker="$1" max="${2:-30}" n=0
  while (( n < max * 10 )); do
    grep -aqF -- "$marker" "$LOG" && return 0
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

# Every marker is typed with '' inside, so the console's echo of the command line
# never counts as the shell's answer.
"$QEMU" -M virt -cpu cortex-a72 -smp "$SMP_CPUS" -m 256M -nographic -no-reboot \
  -pidfile "$PIDFILE" -global virtio-mmio.force-legacy=false \
  -device "loader,file=$DTB,addr=0x4FF00000,force-raw=on" \
  -drive "file=$DISK,format=raw,if=none,id=swosbase,readonly=on" \
  -device virtio-blk-device,drive=swosbase \
  -netdev "user,id=n0$(hostfwd_lanes 127.0.0.1 "$HOST_PORT" 1 8080)" \
  -device virtio-net-device,netdev=n0 \
  -kernel "$KERNEL" <"$INFIFO" >"$LOG" 2>&1 &
QP=$!
exec 3<>"$INFIFO"

await "M7 tty: type a line then Enter" "$DEMO_BOOT_TIMEOUT" || fail "tty demo did not become ready"
send_line 'tty-line'
await "M7 tty: running; press Ctrl-C" 40 || fail "tty demo did not accept input"
printf '\003' >&3
await "swift-os login:" 90 || fail "login prompt did not appear"
send_line 'root'
await "Password:" 90 || fail "password prompt did not appear"
send_line 'swordfish'
await "M12c: shell ready" 120 || fail "root shell did not start"
await_shell_ready "$LOG" 60

# --- wait ------------------------------------------------------------------------
# No server yet: a plain `wait` waits for every job of the shell.
send_line "(sleep 1; echo SLO''W-JOB; exit 7) & wait \$!; echo STAT''US-\$?"
await "STATUS-" "$BACK_TIMEOUT" || fail "'wait PID' did not return after the job ended"
await "STATUS-7" 1 || fail "'wait PID' did not report the exit status of the job"
send_line "sleep 1 & (sleep 2; echo LA''ST-JOB) & wait; echo ALL''-DONE"
await "ALL-DONE" "$BACK_TIMEOUT" || fail "'wait' did not return after all jobs ended"
order="$(tr -d '\r' <"$LOG" | grep -aoE '^(SLOW-JOB|STATUS-7|LAST-JOB|ALL-DONE)' | tr '\n' ' ')"
[[ "$order" == "SLOW-JOB STATUS-7 LAST-JOB ALL-DONE " ]] \
  || fail "'wait' returned before the jobs ended (order: $order)"
echo "PASS: wait returns when the jobs end, with their status"

# --- a server in the background ----------------------------------------------------
send_line '/bin/httpd &'
await 'httpd: listening on 8080' 40 || fail "background httpd did not start"
for (( i = 1; i <= ROUNDS; i++ )); do
  # date is a program of its own, so the shell forks and waits every time.
  send_line "/bin/date; echo BA''CK-$i"
  await "BACK-$i" "$BACK_TIMEOUT" \
    || fail "the shell did not come back while a job runs in the background (command $i of $ROUNDS)"
done
send_line "/bin/cat /etc/passwd | /bin/cat; echo PI''PE-DONE"
await "PIPE-DONE" "$BACK_TIMEOUT" || fail "the shell did not come back after a pipeline"
echo "PASS: $ROUNDS commands and a pipeline ran next to a background server"

body="$(curl -s -m 10 "http://127.0.0.1:$HOST_PORT/hello.txt" || true)"
[[ "$body" == *"hello from the swift-os static file server"* ]] \
  || fail "the background server does not answer"
echo "PASS: the background server answers"

# --- a finished job is collected ---------------------------------------------------
# Process ids are reused at once, so look at the state column.
send_line "sleep 1 & echo ST''ARTED"
await "STARTED" "$BACK_TIMEOUT" || fail "the second background job did not start"
sleep 2
send_line "/bin/date; ps; echo PS''-DONE"
await "PS-DONE" 30 || fail "ps did not finish"
table="$(tr -d '\r' <"$LOG" | sed -n '/PID PPID/,/^PS-DONE/p')"
grep -q 'httpd' <<<"$table" || fail "ps does not show the background server"
grep -q 'ZOMB' <<<"$table" && fail "the ended job was not collected"
echo "PASS: a finished background job is collected, the server stays"

# --- Ctrl-C ends a wait ------------------------------------------------------------
send_line "echo WAI''TING; wait"
await "WAITING" "$BACK_TIMEOUT" || fail "the shell did not run the wait line"
sleep 1
printf '\003' >&3
send_line "echo AFTER''-WAIT"
await "AFTER-WAIT" "$BACK_TIMEOUT" || fail "Ctrl-C did not end 'wait'"
(( $(grep -acF 'swift-os login:' "$LOG") == 1 )) || fail "Ctrl-C in 'wait' ended the login session"
echo "PASS: Ctrl-C ends wait and keeps the shell"

# With a trap set the shell runs it, and `wait` reports 128 + SIGINT.
send_line "trap \"echo TRA''PPED\" INT; echo WAI''TING-2; wait; echo WST''AT-\$?"
await "WAITING-2" "$BACK_TIMEOUT" || fail "the shell did not run the second wait line"
sleep 1
printf '\003' >&3
await "WSTAT-" "$BACK_TIMEOUT" || fail "a trapped Ctrl-C did not end 'wait'"
await "WSTAT-130" 1 || fail "'wait' did not report the trapped signal"
grep -aqE '^TRAPPED' "$LOG" || fail "the INT trap did not run"
echo "PASS: a trap ends wait"
