#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# console_ctrlc_test.sh — Ctrl-C on the serial console interrupts the foreground
# command, whatever that command is waiting for, and nothing else.
#
# sshd, crond and the login shell take turns on the CPU while a foreground command
# waits, so Ctrl-C arrives while any of them may be the running process. The test
# therefore interrupts each kind of command several times:
#
#   httpd      blocked in poll() on a socket
#   crond      asleep in nanosleep()
#   cat        blocked reading the console
#   cat | cat  a pipeline: one end reads the console, the other end the pipe
#   ttydemo    computing in user mode
#   threads    computing in user mode on other CPUs, the main thread waits for them
#
# After every round the shell must be back, still the same login session. Ctrl-C at
# the prompt must drop the typed text and keep the session. At the end the boot
# daemons must still have the process ids they started with, and a server started
# with `&` must survive a Ctrl-C aimed at the foreground command.
#
# Environment: SMP_CPUS (default 1), SMP_DTB, CTRLC_ROUNDS (default 4),
# CTRLC_TIMEOUT (seconds the shell may take to come back, default 15).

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
DISK="$ROOT/build/base.img"
QEMU="${QEMU:-qemu-system-aarch64}"
ROUNDS="${CTRLC_ROUNDS:-4}"
BACK_TIMEOUT="${CTRLC_TIMEOUT:-15}"
HOST_PORT="${CTRLC_HOST_PORT:-$((21000 + $$ % 2000))}"

for f in "$KERNEL" "$DTB" "$DISK"; do
  [[ -f "$f" ]] || { echo "FAIL: $f missing (make build base-image)" >&2; exit 2; }
done
command -v curl >/dev/null 2>&1 || { echo "FAIL: curl not found" >&2; exit 2; }

LOG="$(mktemp -t swiftos-ctrlc.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-ctrlc-pid.XXXXXX)"
INFIFO="$(mktemp -u -t swiftos-ctrlc-in.XXXXXX)"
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
  echo "--- serial (console Ctrl-C, -smp $SMP_CPUS) ---" >&2
  tr -d '\r' <"$LOG" | tail -60 >&2
  exit 1
}

# await MARKER [MAXSEC] [COUNT] — wait until MARKER is on at least COUNT lines.
await() {
  local marker="$1" max="${2:-30}" want="${3:-1}" n=0
  while (( n < max * 10 )); do
    (( $(grep -acF -- "$marker" "$LOG") >= want )) && return 0
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

seen() { grep -acF -- "$1" "$LOG"; }
ctrl_c() { printf '\003' >&3; }

# The marker the shell prints differs from the text typed, so the console's echo of
# the command line never counts as the answer.
STEP=0
shell_is_back() {
  STEP=$((STEP + 1))
  send_line "echo BA''CK-$STEP"
  await "BACK-$STEP" "$BACK_TIMEOUT"
}

# interrupt LABEL COMMAND READY-MARKER — run COMMAND, wait until it is running, and
# press Ctrl-C once. An empty READY-MARKER means the command prints nothing.
interrupt() {
  local label="$1" cmd="$2" ready="$3" round before
  for (( round = 1; round <= ROUNDS; round++ )); do
    before=0
    [[ -n "$ready" ]] && before="$(seen "$ready")"
    send_line "$cmd"
    if [[ -n "$ready" ]]; then
      await "$ready" 40 $((before + 1)) || fail "$label did not start (round $round)"
    fi
    if [[ "$label" == ttydemo ]]; then
      before="$(seen 'running; press Ctrl-C')"
      send_line "line $round"
      await 'running; press Ctrl-C' 40 $((before + 1)) || fail "ttydemo did not start computing"
    fi
    # Not a wait for readiness: it moves the key press to a different point of the
    # scheduler's rotation each round.
    sleep "0.$((3 + round % 5))"
    ctrl_c
    shell_is_back || fail "$label kept running after Ctrl-C (round $round of $ROUNDS)"
  done
  echo "PASS: Ctrl-C stops $label ($ROUNDS of $ROUNDS)"
}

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
ctrl_c
await "swift-os login:" 90 || fail "login prompt did not appear"
send_text 'nobody'
ctrl_c # drops the typed name; the login program stays
send_line 'root'
await "Password:" 90 || fail "password prompt did not appear"
send_line 'swordfish'
await "M12c: shell ready" 120 || fail "root shell did not start"
await_shell_ready "$LOG" 60
SESSION="$(seen 'swift-os login:')"

interrupt httpd     '/bin/httpd'     'httpd: listening on 8080'
interrupt crond     '/bin/crond'     'crond: loaded'
interrupt cat       '/bin/cat'       ''
interrupt pipeline  '/bin/cat | /bin/cat' ''
interrupt ttydemo   '/bin/ttydemo'   'type a line then Enter'
interrupt threads   '/bin/threadsdemo spin' 'threadsdemo: spinning'

# At the prompt the shell is the foreground process: the typed text goes away and
# the session stays.
for (( i = 1; i <= ROUNDS; i++ )); do
  send_text "echo DIS''CARDED"
  ctrl_c
  shell_is_back || fail "the shell did not answer after Ctrl-C at the prompt"
done
(( $(seen DISCARDED) == 0 )) || fail "a line abandoned with Ctrl-C was executed"
echo "PASS: Ctrl-C at the prompt keeps the shell"

(( $(seen 'swift-os login:') == SESSION )) || fail "Ctrl-C ended the login session"
echo "PASS: one login session throughout"

send_line "ps; echo PS''-DONE"
await "PS-DONE" 30 || fail "ps did not finish"
for daemon in sshd crond; do
  pid="$(tr -d '\r' <"$LOG" | sed -n "s/^swos-init: started $daemon pid \([0-9]*\)$/\1/p" | head -1)"
  [[ -n "$pid" ]] || fail "$daemon was not started at boot"
  tr -d '\r' <"$LOG" | sed -n '/PID.*CMD/,/PS-DONE/p' | grep -Eq "^ *$pid +.*$daemon" \
    || fail "$daemon (pid $pid) did not survive Ctrl-C on the console"
done
echo "PASS: sshd and crond keep running"
tr -d '\r' <"$LOG" | sed -n '/PID.*CMD/,/PS-DONE/p' | grep -q threadsdemo \
  && fail "threads of an interrupted program are still there"
echo "PASS: no thread outlives its interrupted program"

# Last, because the shell does not come back after a foreground command while a
# background one is running (waitpid ignores WNOHANG): only the host can look.
before="$(seen 'httpd: listening on 8080')"
send_line '/bin/httpd &'
await 'httpd: listening on 8080' 40 $((before + 1)) || fail "background httpd did not start"
before="$(seen 'crond: loaded')"
send_line '/bin/crond'
await 'crond: loaded' 40 $((before + 1)) || fail "foreground crond did not start next to httpd"
for (( i = 1; i <= ROUNDS; i++ )); do ctrl_c; sleep 0.3; done
body="$(curl -s -m 10 "http://127.0.0.1:$HOST_PORT/hello.txt" || true)"
[[ "$body" == *"hello from the swift-os static file server"* ]] \
  || fail "Ctrl-C stopped a server that was started in the background"
echo "PASS: a background server survives Ctrl-C"
