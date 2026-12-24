# SPDX-License-Identifier: Apache-2.0
#
# guest_shell.sh — boot the kernel in QEMU, log in, and run programs from the
# guest shell. For tests whose subject is an ordinary program in /bin: the kernel
# under test is the one that ships, and nothing is baked into its boot sequence.
#
# Usage (after ROOT is set):
#   # shellcheck source=tests/lib/guest_shell.sh
#   source "$ROOT/tests/lib/guest_shell.sh"
#   guest_boot                                # extra arguments go to QEMU
#   guest_login root
#   guest_run /bin/procmaxprobe               # fails unless it exits with 0
#   guest_expect "PROCMAX OK:"                # must be in the serial log
#   guest_forbid "PROCMAX FAIL:"              # must not be ("panic:" is implied)
#   guest_pass "process table grows past 64 slots"
#
# Every step ends the test with the serial tail when it does not succeed.
#
# Environment: SMP_CPUS (default 1), SMP_DTB, QEMU, GUEST_RUN_TIMEOUT (seconds a
# single command may take, default 120), DEMO_BOOT_TIMEOUT (see timeouts.sh).

# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"

GUEST_CPUS="${SMP_CPUS:-1}"
GUEST_DIR=""
GUEST_LOG=""
GUEST_QEMU_PID=""

guest_stop() {
  [[ -n "$GUEST_QEMU_PID" ]] || return 0
  kill "$GUEST_QEMU_PID" 2>/dev/null || true
  local n=0
  while (( n < 20 )) && kill -0 "$GUEST_QEMU_PID" 2>/dev/null; do
    sleep 0.1; n=$((n + 1))
  done
  kill -9 "$GUEST_QEMU_PID" 2>/dev/null || true    # a hung QEMU ignores SIGTERM
  wait "$GUEST_QEMU_PID" 2>/dev/null || true
  GUEST_QEMU_PID=""
}

_guest_cleanup() {
  guest_stop
  exec 3>&- 2>/dev/null
  [[ -n "$GUEST_DIR" ]] && rm -f "$GUEST_DIR/serial.log" "$GUEST_DIR/input" && rmdir "$GUEST_DIR"
}

guest_fail() {
  echo "FAIL: $1 (-smp $GUEST_CPUS)" >&2
  echo "--- serial tail ---" >&2
  [[ -f "$GUEST_LOG" ]] && tr -d '\r' <"$GUEST_LOG" | tail -120 >&2
  exit 1
}

guest_boot() {
  local kernel="$ROOT/build/kernel.elf" disk="$ROOT/build/base.img" dtb="$ROOT/build/virt.dtb"
  [[ "$GUEST_CPUS" -gt 1 ]] && dtb="$ROOT/build/virt-smp4.dtb"
  dtb="${SMP_DTB:-$dtb}"
  local f
  for f in "$kernel" "$disk" "$dtb"; do
    [[ -f "$f" ]] || { echo "FAIL: $f missing (make build base-image)" >&2; exit 2; }
  done

  GUEST_DIR="$(mktemp -d -t swiftos-guest.XXXXXX)"
  GUEST_LOG="$GUEST_DIR/serial.log"
  trap _guest_cleanup EXIT
  : >"$GUEST_LOG"
  mkfifo "$GUEST_DIR/input"
  exec 3<>"$GUEST_DIR/input"
  "${QEMU:-qemu-system-aarch64}" -M virt -cpu cortex-a72 -smp "$GUEST_CPUS" -m 256M \
    -nographic -no-reboot -global virtio-mmio.force-legacy=false \
    -device "loader,file=$dtb,addr=0x4FF00000,force-raw=on" \
    -drive "file=$disk,format=raw,if=none,id=swosbase,readonly=on" \
    -device virtio-blk-device,drive=swosbase \
    "$@" -kernel "$kernel" <"$GUEST_DIR/input" >"$GUEST_LOG" 2>&1 &
  GUEST_QEMU_PID=$!
}

# guest_await ERE MAXSEC [FROM_BYTE] — wait for a line in the serial log. Gives up
# early when the kernel panics or QEMU is gone.
guest_await() {
  local pattern="$1" max="$2" from="${3:-0}" deadline
  deadline=$((SECONDS + max))
  while true; do
    tail -c "+$((from + 1))" "$GUEST_LOG" | grep -qE -- "$pattern" && return 0
    grep -qF "panic:" "$GUEST_LOG" && guest_fail "kernel panic"
    kill -0 "$GUEST_QEMU_PID" 2>/dev/null || guest_fail "QEMU exited"
    (( SECONDS < deadline )) || return 1
    sleep 0.1
  done
}

_guest_log_size() { wc -c <"$GUEST_LOG" | tr -d '[:space:]'; }

# guest_login USER — answer the tty demo that precedes the login prompt, then log
# in with the development image's factory password.
guest_login() {
  guest_await "M7 tty: type a line then Enter" "$DEMO_BOOT_TIMEOUT" \
    || guest_fail "timed out waiting for tty line prompt"
  send_line 'tty-line'
  guest_await "M7 tty: running; press Ctrl-C" 40 || guest_fail "tty demo did not accept input"
  printf '\003' >&3
  _guest_enter_password "$1" 0
}

# guest_switch_user USER — leave the shell and log in again.
guest_switch_user() {
  local from
  from="$(_guest_log_size)"
  send_line "exit"
  _guest_enter_password "$1" "$from"
}

# Log in at the prompt that appears after byte FROM of the serial log.
_guest_enter_password() {
  local user="$1" from="$2" password="$1"
  [[ "$user" == root ]] && password=swordfish
  guest_await "swift-os login:" 90 "$from" || guest_fail "no login prompt"
  send_line "$user"
  guest_await "Password:" 90 "$from" || guest_fail "no password prompt"
  send_line "$password"
  guest_await "built-in shell \(ash\)" 120 "$from" || guest_fail "no shell for $user"
}

# guest_status COMMAND — run it and leave its exit status in GUEST_STATUS.
guest_status() {
  local from
  from="$(_guest_log_size)"
  send_line "$1; echo guest-exit:\$?"
  guest_await 'guest-exit:[0-9]+' "${GUEST_RUN_TIMEOUT:-120}" "$from" || guest_fail "'$1' did not finish"
  GUEST_STATUS="$(tail -c "+$((from + 1))" "$GUEST_LOG" | grep -oE 'guest-exit:[0-9]+' | tail -1)"
  GUEST_STATUS="${GUEST_STATUS#guest-exit:}"
}

guest_run() {
  guest_status "$1"
  [[ "$GUEST_STATUS" == 0 ]] || guest_fail "'$1' exited with status $GUEST_STATUS"
}

# guest_release_input_device — stop /bin/inputd, which init starts and which owns
# virtio-input.0, so that the program under test can claim the device.
guest_release_input_device() {
  local pid n=0
  guest_await "inputd: virtio-input driver ready" 60 || guest_fail "inputd did not start"
  pid="$(sed -nE 's/.*swos-init: started inputd pid ([0-9]+).*/\1/p' "$GUEST_LOG" | head -1)"
  [[ -n "$pid" ]] || guest_fail "no pid for inputd"
  guest_run "kill $pid"
  # kill returns before the target is gone. Look for its name: the next program that
  # the shell starts may already have its pid.
  while guest_status "ps | grep inputd"; [[ "$GUEST_STATUS" == 0 ]]; do
    (( n < 20 )) || guest_fail "inputd is still running after kill"
    n=$((n + 1)); sleep 0.2
  done
}

guest_expect() {
  local marker
  for marker in "$@"; do
    grep -qF -- "$marker" "$GUEST_LOG" || guest_fail "missing: $marker"
  done
}

guest_forbid() {
  local marker
  for marker in "$@"; do
    grep -qF -- "$marker" "$GUEST_LOG" && guest_fail "unexpected: $marker"
  done
  return 0
}

guest_pass() {
  guest_forbid "panic:"
  echo "PASS: $1 (-smp $GUEST_CPUS)"
  exit 0
}
