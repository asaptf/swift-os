#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# spinlock_misuse_test.sh — spinlock misuse must panic, not freeze or race.
#
# Boots a TEST-ONLY kernel (built with -D SPINLOCK_MISUSE_INJECT) three times,
# once per misuse the shared SpinLock must catch, picked via /chosen/bootargs:
#   - take one lock twice on the same CPU. IRQs are masked while a spinlock is
#     held, so this used to spin forever with no output: the same silent freeze
#     swiftos.tech showed;
#   - release a lock nobody holds;
#   - a `...Locked` check with the lock not held.
# Each boot must print a panic naming the lock and the CPU and start the
# auto-reboot countdown; the injector must never get past the misuse.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KERNEL="${SPINLOCK_MISUSE_KERNEL:-$ROOT/build/kernel-spinlockmisusetest.elf}"
DTB="$ROOT/build/virt.dtb"
DISK="$ROOT/build/base.img"
QEMU="${QEMU:-qemu-system-aarch64}"

[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (run: make spinlock-misuse-test)" >&2; exit 2; }
[[ -f "$DISK" ]]   || { echo "FAIL: $DISK missing (make base-image)" >&2; exit 2; }

LOG="$(mktemp -t swiftos-spinlock.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-spinlock-pid.XXXXXX)"
QP=""
stop_qemu() {
  if [[ -f "$PIDFILE" ]]; then
    local pid; pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; sleep 0.2; kill -9 "$pid" 2>/dev/null || true; }
  fi
  [[ -n "$QP" ]] && wait "$QP" 2>/dev/null || true
}
MODE_DTB="$(mktemp -t swiftos-spinlock-dtb.XXXXXX)"
trap 'stop_qemu; rm -f "$LOG" "$PIDFILE" "$MODE_DTB"' EXIT

# shellcheck source=tests/lib/bootargs.sh
source "$ROOT/tests/lib/bootargs.sh"

await() {  # await MARKER MAXSEC
  local marker="$1" max="${2:-120}" n=0
  while (( n < max * 10 )); do
    grep -qF "$marker" "$LOG" 2>/dev/null && return 0
    if [[ -n "$QP" ]] && ! kill -0 "$QP" 2>/dev/null; then return 2; fi
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

fail() {
  echo "FAIL: $1"
  echo "--- serial log (tail) ---"
  tail -n 30 "$LOG"
  exit 1
}

# run_mode BOOTARGS INJECTOR_LINE EXPECTED_PANIC
run_mode() {
  local args="$1" started="$2" expect="$3" dtb="$DTB"
  if [[ -n "$args" ]]; then
    bake_bootargs "$DTB" "$MODE_DTB" "$args" || fail "could not bake bootargs '$args'"
    dtb="$MODE_DTB"
  fi
  : >"$LOG"
  "$QEMU" -M virt -cpu cortex-a72 -m 256M -nographic -no-reboot \
    -pidfile "$PIDFILE" \
    -global virtio-mmio.force-legacy=false \
    -device "loader,file=$dtb,addr=0x4FF00000,force-raw=on" \
    -drive "file=$DISK,format=raw,if=none,id=swosbase,readonly=on" \
    -device virtio-blk-device,drive=swosbase \
    -kernel "$KERNEL" >"$LOG" 2>&1 </dev/null &
  QP=$!

  await "$started" 120 || fail "injector never ran: '$started'"
  await "panic: rebooting in" 30 || fail "no panic within 30 s of: $started"
  grep -qF "$expect" "$LOG" || fail "panic did not name the lock and CPU: expected '$expect'"
  grep -qF "spinlock-misuse-test: misuse went unnoticed" "$LOG" && fail "misuse went unnoticed: $started"
  stop_qemu; QP=""
  echo "ok: $started"
}

[[ -f "$DTB" ]] || { echo "FAIL: $DTB missing" >&2; exit 2; }

run_mode "" "spinlock-misuse-test: taking one lock twice" \
  "panic: spinlock 'inject-test' taken again by the CPU that already holds it (cpu 0, holder cpu 0)"
run_mode "spinlock-misuse=release" "spinlock-misuse-test: releasing a lock nobody holds" \
  "panic: spinlock 'inject-test' released by a CPU that does not hold it (cpu 0, holder none)"
run_mode "spinlock-misuse=assert" "spinlock-misuse-test: asserting a lock nobody holds" \
  "panic: spinlock 'inject-test' required but not held by this CPU (cpu 0, holder none)"

echo "PASS: double acquire, unheld release and an unheld ...Locked check all panicked with the lock name"
