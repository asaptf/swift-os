#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# vm_race_test.sh — memory and process syscalls of threads on several CPUs.
#
# Boots the kernel (-kernel) with the packed base image attached, satisfies the
# M7 tty demo (a line + Ctrl-C), logs in as root, then runs every mode of
# /bin/vmraceprobe (see userland/vmraceprobe.swift):
#   shootdown — TLB flushes that start on two CPUs at once both succeed;
#   stale     — munmap and mprotect reach the CPUs that only a sibling thread ran on;
#   arena     — mmap, mprotect, munmap, file faults and sbrk of four threads;
#   cow       — four threads write to one page after a fork;
#   fork      — a fork next to writing threads shows the child nothing newer;
#   kill      — the threads of a killed process end before it is reaped;
#   slots     — fork and thread creation on four CPUs at once get different slots;
#   exec      — an exec ends the other threads first, and only the main thread may;
#   remote    — a process dies of a kill sent from another CPU;
#   orphans   — a child that ends while its parent is being reaped gets reaped too;
#   load      — programs loaded at the same time are not mixed up;
#   member    — a program started in a cell is confined from its first instruction on;
#   destroy   — a program never runs outside of a cell that is destroyed while it starts;
#   setuid    — a setuid program has the rights of its owner when it starts to run. The
#               old kernel rarely fails this one, its gap was a few instructions long.
# SMP_CPUS selects the CPU count (default 1); only 4 is a real test.
# VM_RACE_MODES limits the modes. KERNEL tests another kernel.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
SEND_CHAR_DELAY="${VM_RACE_CHAR_DELAY:-0.01}"
SEND_SEND_DELAY="${VM_RACE_SEND_DELAY:-0.08}"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"
KERNEL="${KERNEL:-$ROOT/build/kernel.elf}"
MODES="${VM_RACE_MODES:-shootdown stale arena cow fork kill slots exec remote orphans load member destroy setuid}"
SMP_CPU_COUNT="${SMP_CPUS:-1}"
if [[ "$SMP_CPU_COUNT" -gt 1 ]]; then
  DTB="${SMP_DTB:-$ROOT/build/virt-smp4.dtb}"
else
  DTB="${SMP_DTB:-$ROOT/build/virt.dtb}"
fi
QEMU="${QEMU:-qemu-system-aarch64}"
[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }

LOG="$(mktemp -t swiftos-vm-race.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-vm-race-pid.XXXXXX)"
INFIFO="$(mktemp -u -t swiftos-vm-race-in.XXXXXX)"; mkfifo "$INFIFO"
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

# Attach the packed base image (modern virtio-mmio) so /bin/vmraceprobe comes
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
    grep -qF "panic: rebooting" "$LOG" 2>/dev/null && return 1
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

drive_fail() {
  echo "FAIL: $1" >&2
  echo "--- serial (vmraceprobe driver) ---" >&2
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
  send_line "/bin/vmraceprobe $mode; echo RACE-$tag-RC=\$?"
  # The echo of the command line has a $ there, so only the shell's answer matches.
  await_regex "RACE-$tag-RC=[0-9]" 60 || drive_fail "vmraceprobe $mode did not finish (-smp $SMP_CPU_COUNT)"
  { grep -qF "vmraceprobe: $tag-OK" "$LOG" && grep -qE "RACE-$tag-RC=0" "$LOG"; } || drive_fail "vmraceprobe $mode did not pass (-smp $SMP_CPU_COUNT)"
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
echo "PASS: vmraceprobe $MODES (-smp $SMP_CPU_COUNT)"
