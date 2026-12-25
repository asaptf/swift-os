#!/usr/bin/env bash
# s4_resource_stress_test.sh - S4f restricted-SMP resource churn smoke.
#
# Boots with -smp 4, keeps the usual SMP/timer scaffolding live, then runs the
# /bin/resourcestress userland workload through the normal console-login path.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SEND_CHAR_DELAY="${S4F_CHAR_DELAY:-0.02}"
SEND_SEND_DELAY="${S4F_SEND_DELAY:-0.12}"
# shellcheck source=tests/lib/console_login.sh
source "$ROOT/tests/lib/console_login.sh"
KERNEL="$ROOT/build/kernel.elf"
DISK="$ROOT/build/base.img"
QEMU="${QEMU:-qemu-system-aarch64}"
SMP_CPUS="${SMP_CPUS:-4}"

if [[ ! "$SMP_CPUS" =~ ^[0-9]+$ ]] || (( 10#$SMP_CPUS < 1 )); then
  echo "FAIL: SMP_CPUS must be a positive integer, got '$SMP_CPUS'." >&2
  exit 2
fi
SMP_CPU_COUNT=$((10#$SMP_CPUS))
if (( SMP_CPU_COUNT < 2 )); then
  echo "FAIL: S4f resource stress expects at least 2 CPUs, got '$SMP_CPUS'." >&2
  exit 2
fi
if (( SMP_CPU_COUNT > 8 )); then
  echo "FAIL: SMP_CPUS must be <= 8 for current SMP scaffolding, got '$SMP_CPUS'." >&2
  exit 2
fi

[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }
# Dedicated image with /bin/resourcestress as root's login shell — avoids interactive
# busybox ash after console-login, which faults on aarch64 Linux CI before any
# typed command runs (see tests/log_export_test.sh / tls_truststore_test.sh).
DISK="$ROOT/build/base-resourcestress.img"
if [[ ! -f "$DISK" || "$ROOT/userland/resourcestress.c" -nt "$DISK" || "$ROOT/Makefile" -nt "$DISK" ]]; then
  ( cd "$ROOT" && make BASE_IMG="$DISK" ROOT_LOGIN_SHELL=/bin/resourcestress base-image ) >/dev/null 2>&1 || {
    echo "FAIL: cannot build base-resourcestress.img" >&2
    exit 2
  }
fi

LOG="$(mktemp -t swiftos-s4f.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-s4f-pid.XXXXXX)"
INFIFO="$(mktemp -u -t swiftos-s4f-in.XXXXXX)"; mkfifo "$INFIFO"
QP=""

stop_qemu() {
  if [[ -f "$PIDFILE" ]]; then
    local pid; pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; sleep 0.2; kill -9 "$pid" 2>/dev/null || true; }
  fi
  [[ -n "$QP" ]] && wait "$QP" 2>/dev/null || true
}
trap 'stop_qemu; exec 3>&-; rm -f "$LOG" "$PIDFILE" "$INFIFO"' EXIT

await() {
  local marker="$1" max="${2:-30}" n=0
  while (( n < max * 10 )); do
    if grep -qF "panic:" "$LOG" 2>/dev/null; then
      return 2
    fi
    grep -qF "$marker" "$LOG" 2>/dev/null && return 0
    sleep 0.1
    n=$((n + 1))
  done
  return 1
}

drive_fail() {
  echo "FAIL: $1" >&2
  echo "--- serial (S4f resource stress) ---" >&2
  sed 's/\r//' "$LOG" 2>/dev/null | tail -160 >&2 || true
  exit 1
}


DTB="${SMP_DTB:-$ROOT/build/virt-smp-${SMP_CPU_COUNT}.dtb}"
if [[ -z "${SMP_DTB:-}" ]]; then
  tmp_dtb="$DTB.tmp"
  mkdir -p "$(dirname "$DTB")"
  "$QEMU" -M "virt,dumpdtb=$tmp_dtb" -cpu cortex-a72 -smp "$SMP_CPU_COUNT" -m 256M -nographic >/dev/null 2>&1
  mv "$tmp_dtb" "$DTB"
elif [[ ! -f "$DTB" ]]; then
  echo "FAIL: SMP_DTB points to missing file: $DTB" >&2
  exit 2
fi

"$QEMU" -M virt -cpu cortex-a72 -smp "$SMP_CPU_COUNT" -m 256M -nographic -no-reboot \
  -pidfile "$PIDFILE" \
  -global virtio-mmio.force-legacy=false \
  -device "loader,file=$DTB,addr=0x4FF00000,force-raw=on" \
  -drive "file=$DISK,format=raw,if=none,id=swosbase,readonly=on" \
  -device virtio-blk-device,drive=swosbase \
  -kernel "$KERNEL" <"$INFIFO" >"$LOG" 2>&1 &
QP=$!
exec 3<>"$INFIFO"

# Login only — resourcestress is the login shell and runs immediately after auth.
console_enter_password root "$LOG" "$QP" || drive_fail "$LOGIN_ERROR"
await "exec: loaded from disk /bin/resourcestress" 90 || drive_fail "resourcestress did not execute"
# Fail fast on resourcestress: FAIL instead of waiting the full completion timeout.
ok_deadline=$(( $(date +%s) + 180 ))
while true; do
  if grep -qF "resourcestress: OK: resource stress completed" "$LOG" 2>/dev/null; then
    break
  fi
  if grep -qF "resourcestress: FAIL" "$LOG" 2>/dev/null; then
    drive_fail "resourcestress reported resourcestress: FAIL"
  fi
  if grep -qF "panic:" "$LOG" 2>/dev/null; then
    drive_fail "kernel panic during resourcestress"
  fi
  if (( $(date +%s) >= ok_deadline )); then
    drive_fail "resourcestress did not finish"
  fi
  sleep 0.1
done

exec 3>&-
stop_qemu
QP=""

clean="$(sed 's/\r//' "$LOG")"
ok=1
for marker in \
  "[I] smp: timer ticks on CPU detail=$((SMP_CPU_COUNT - 1))" \
  "resourcestress: ALLOC-OK" \
  "resourcestress: PIPE-OK" \
  "resourcestress: TMPFS-OK" \
  "resourcestress: FORK-OK" \
  "resourcestress: SPAWN-OK" \
  "resourcestress: OK: resource stress completed"; do
  grep -qF "$marker" <<<"$clean" || { echo "FAIL: missing marker: $marker" >&2; ok=0; }
done
grep -qF "resourcestress: FAIL" <<<"$clean" && { echo "FAIL: resourcestress reported a failure" >&2; ok=0; }
grep -qF "panic:" <<<"$clean" && { echo "FAIL: kernel panic seen during S4f stress" >&2; ok=0; }

if [[ "$ok" -eq 1 ]]; then
  echo "PASS: S4f resource stress exercised alloc/pipe/tmpfs/fork/spawn under -smp $SMP_CPU_COUNT"
  exit 0
fi
echo "--- serial (S4f resource stress region) ---" >&2
sed -n '/\/bin\/resourcestress/,$p' <<<"$clean" | head -80 >&2
exit 1
