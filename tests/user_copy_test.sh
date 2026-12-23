#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# user_copy_test.sh — user memory that changes while a syscall works on it.
#
# Boots the kernel (-kernel) with the packed base image attached, satisfies the
# M7 tty demo (a line + Ctrl-C), logs in as root, then runs the modes of
# /bin/usercopyprobe (see userland/usercopyprobe.swift). `munmap` and `fork` fail on
# one CPU already; the others are races that need several.
# SMP_CPUS selects the CPU count (default 1).
# USER_COPY_MODES limits the modes, USER_COPY_SECONDS sets the length of a race.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
SEND_CHAR_DELAY="${USER_COPY_CHAR_DELAY:-0.01}"
SEND_SEND_DELAY="${USER_COPY_SEND_DELAY:-0.08}"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"
KERNEL="$ROOT/build/kernel.elf"
MODES="${USER_COPY_MODES:-munmap fork read small file write}"
SECONDS_PER_RACE="${USER_COPY_SECONDS:-5}"
SMP_CPU_COUNT="${SMP_CPUS:-1}"
if [[ "$SMP_CPU_COUNT" -gt 1 ]]; then
  DTB="${SMP_DTB:-$ROOT/build/virt-smp4.dtb}"
else
  DTB="${SMP_DTB:-$ROOT/build/virt.dtb}"
fi
QEMU="${QEMU:-qemu-system-aarch64}"
[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }

LOG="$(mktemp -t swiftos-user-copy.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-user-copy-pid.XXXXXX)"
INFIFO="$(mktemp -u -t swiftos-user-copy-in.XXXXXX)"; mkfifo "$INFIFO"
QP=""
stop_qemu() {
  if [[ -f "$PIDFILE" ]]; then
    local pid
    pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    if [[ -n "$pid" ]]; then
      kill "$pid" 2>/dev/null || true
      sleep 0.2
      kill -9 "$pid" 2>/dev/null || true
    fi
  fi
  if [[ -n "$QP" ]]; then
    wait "$QP" 2>/dev/null || true
  fi
}
cleanup() {
  stop_qemu
  exec 3>&-
  rm -f "$LOG" "$PIDFILE" "$INFIFO"
}
trap cleanup EXIT

dtb_args=()
if [[ -f "$DTB" ]]; then
  dtb_args=(-device "loader,file=$DTB,addr=0x4FF00000,force-raw=on")
fi

# Attach the packed base image (modern virtio-mmio) so /bin/usercopyprobe comes
# off disk.
DISK="$ROOT/build/base.img"
blk_args=()
if [[ -f "$DISK" ]]; then
  blk_args=(-global virtio-mmio.force-legacy=false \
            -drive "file=$DISK,format=raw,if=none,id=swosbase,readonly=on" \
            -device virtio-blk-device,drive=swosbase)
fi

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
    grep -qE "$regex" "$LOG" 2>/dev/null && return 0
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

drive_fail() {
  echo "FAIL: $1" >&2
  echo "--- serial (usercopyprobe driver) ---" >&2
  sed 's/\r//' "$LOG" 2>/dev/null | tail -80 >&2 || true
  exit 1
}


"$QEMU" -M virt -cpu cortex-a72 -smp "$SMP_CPU_COUNT" -m 256M -nographic -no-reboot \
  -pidfile "$PIDFILE" "${dtb_args[@]}" "${blk_args[@]}" -kernel "$KERNEL" <"$INFIFO" >"$LOG" 2>&1 &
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
for mode in $MODES; do
  tag="$(tr '[:lower:]' '[:upper:]' <<<"$mode")"
  send_line "/bin/usercopyprobe $mode $SECONDS_PER_RACE; echo COPY-$tag-RC=\$?"
  # The echo of the command line has a $ there, so only the shell's answer matches.
  await_regex "COPY-$tag-RC=[0-9]|panic: " $((SECONDS_PER_RACE + 40)) || drive_fail "usercopyprobe $mode did not finish (-smp $SMP_CPU_COUNT)"
  { grep -qF "usercopyprobe: $tag-OK" "$LOG" && grep -qE "COPY-$tag-RC=0" "$LOG"; } || drive_fail "usercopyprobe $mode did not pass (-smp $SMP_CPU_COUNT)"
done
send_line 'exit'
await "M12c: session ended" 60 || true

exec 3>&-
stop_qemu
QP=""

if grep -qE "warning: spinlock|panic" "$LOG"; then
  echo "FAIL: the kernel reported a problem" >&2
  sed 's/\r//' "$LOG" | grep -E "warning: spinlock|panic" >&2
  exit 1
fi
sed 's/\r//' "$LOG" | grep -E "^usercopyprobe: .*(copies|returned|share)"
echo "PASS: usercopyprobe $MODES (-smp $SMP_CPU_COUNT)"
