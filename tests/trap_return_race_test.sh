#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# trap_return_race_test.sh — no interrupt may land inside trap_return's restore.
#
# /bin/trapraceprobe forks workers that call poll() with a zero timeout in a
# tight loop. That syscall enables IRQs and returns straight through
# trap_return, so timer interrupts keep arriving while ELR/SPSR are restored.
# Without the interrupt mask a hit kills a worker with SIGILL (EL0 resumes at a
# kernel PC) or wedges the CPU in EL1. The probe must print "TRAPRACE OK" and the
# serial log must show no EL0 fault. SMP_CPUS selects the CPU count.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
SEND_CHAR_DELAY="${TRAPRACE_CHAR_DELAY:-0.01}"
SEND_SEND_DELAY="${TRAPRACE_SEND_DELAY:-0.08}"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"
KERNEL="$ROOT/build/kernel.elf"
SMP_CPU_COUNT="${SMP_CPUS:-1}"
if [[ "$SMP_CPU_COUNT" -gt 1 ]]; then
  DTB="${SMP_DTB:-$ROOT/build/virt-smp4.dtb}"
else
  DTB="${SMP_DTB:-$ROOT/build/virt.dtb}"
fi
PROBE_SECONDS="${TRAPRACE_SECONDS:-20}"
DISK="$ROOT/build/base.img"
QEMU="${QEMU:-qemu-system-aarch64}"

[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }
if [[ ! -f "$DISK" ]]; then
  ( cd "$ROOT" && make base-image ) >/dev/null 2>&1 || { echo "FAIL: cannot build base.img" >&2; exit 2; }
fi

LOG="$(mktemp -t swiftos-traprace.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-traprace-pid.XXXXXX)"
INFIFO="$(mktemp -u -t swiftos-traprace-in.XXXXXX)"; mkfifo "$INFIFO"
QP=""
stop_qemu() {
  if [[ -f "$PIDFILE" ]]; then
    local pid; pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; sleep 0.2; kill -9 "$pid" 2>/dev/null || true; }
  fi
  [[ -n "$QP" ]] && wait "$QP" 2>/dev/null || true
}
trap 'stop_qemu; exec 3>&- 2>/dev/null || true; rm -f "$LOG" "$PIDFILE" "$INFIFO"' EXIT

dtb_args=()
[[ -f "$DTB" ]] && dtb_args=(-device "loader,file=$DTB,addr=0x4FF00000,force-raw=on")

await() {  # await MARKER [MAXSEC]
  local marker="$1" max="${2:-30}" n=0
  while (( n < max * 10 )); do
    grep -qF "$marker" "$LOG" 2>/dev/null && return 0
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

await_regex() {  # await_regex REGEX [MAXSEC]
  local regex="$1" max="${2:-30}" n=0
  while (( n < max * 10 )); do
    sed 's/\r//' "$LOG" 2>/dev/null | grep -Eq -- "$regex" && return 0
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

drive_fail() {
  echo "FAIL: $1" >&2
  echo "--- serial (traprace driver) ---" >&2
  sed 's/\r//' "$LOG" 2>/dev/null | grep -v 'panic: rebooting in' | tail -80 >&2 || true
  exit 1
}


"$QEMU" -M virt -cpu cortex-a72 -smp "$SMP_CPU_COUNT" -m 256M -nographic -no-reboot \
  -pidfile "$PIDFILE" \
  -global virtio-mmio.force-legacy=false \
  "${dtb_args[@]}" \
  -drive "file=$DISK,format=raw,if=none,id=swosbase,readonly=on" \
  -device virtio-blk-device,drive=swosbase \
  -kernel "$KERNEL" <"$INFIFO" >"$LOG" 2>&1 &
QP=$!
exec 3<>"$INFIFO"

await "M7 tty: type a line then Enter" "$DEMO_BOOT_TIMEOUT" || drive_fail "timed out waiting for tty line prompt"
send_line 'tty-line'
await "M7 tty: running; press Ctrl-C" 40 || drive_fail "timed out waiting for tty Ctrl-C prompt"
printf '\003' >&3
await "swift-os login:" 90 || drive_fail "timed out waiting for login prompt"
send_line 'root'
await "Password:" 90 || drive_fail "timed out waiting for password prompt"
send_line 'swordfish'
await "M12c: shell ready" 120 || drive_fail "root shell did not start"
await_shell_ready "$LOG" 60 || drive_fail "guest shell not reading after login"
send_line "/bin/trapraceprobe $PROBE_SECONDS 4"
# A wedged CPU never prints a verdict, so the wait itself is part of the check.
await_regex 'TRAPRACE (OK|FAIL)' $((PROBE_SECONDS * 6 + 60)) \
  || drive_fail "/bin/trapraceprobe printed no verdict (kernel wedged?) under -smp $SMP_CPU_COUNT"

exec 3>&-
stop_qemu
QP=""

clean="$(sed 's/\r//' "$LOG")"
if grep -q "TRAPRACE OK" <<<"$clean" && ! grep -q "EL0 fault" <<<"$clean"; then
  echo "PASS: $(grep -m1 -o 'TRAPRACE OK.*' <<<"$clean") under -smp $SMP_CPU_COUNT, no EL0 fault"
  exit 0
fi
echo "FAIL: trap-return race under -smp $SMP_CPU_COUNT" >&2
sed -n '/trapraceprobe/,$p' <<<"$clean" | grep -E "TRAPRACE|EL0 fault" | head -20 >&2
exit 1
