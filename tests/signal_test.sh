#!/usr/bin/env bash
# signal_test.sh - C/newlib signal lifecycle checks for SwiftOS.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
SEND_CHAR_DELAY="${SIGNAL_CHAR_DELAY:-0.01}"
SEND_SEND_DELAY="${SIGNAL_SEND_DELAY:-0.08}"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"
KERNEL="$ROOT/build/kernel.elf"
SMP_CPUS="${SMP_CPUS:-1}"
DTB="$ROOT/build/virt.dtb"
(( SMP_CPUS > 1 )) && DTB="$ROOT/build/virt-smp$SMP_CPUS.dtb"
DTB="${SMP_DTB:-$DTB}"
DISK="$ROOT/build/base.img"
QEMU="${QEMU:-qemu-system-aarch64}"

[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }
if [[ ! -f "$DISK" ]]; then
  ( cd "$ROOT" && make base-image ) >/dev/null 2>&1 || { echo "FAIL: cannot build base.img" >&2; exit 2; }
fi

LOG="$(mktemp -t swiftos-signal.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-signal-pid.XXXXXX)"
INFIFO="$(mktemp -u -t swiftos-signal-in.XXXXXX)"; mkfifo "$INFIFO"
QP=""
stop_qemu() {
  if [[ -f "$PIDFILE" ]]; then
    local pid; pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; sleep 0.2; kill -9 "$pid" 2>/dev/null || true; }
  fi
  [[ -n "$QP" ]] && wait "$QP" 2>/dev/null || true
}
trap 'stop_qemu; exec 3>&-; rm -f "$LOG" "$PIDFILE" "$INFIFO"' EXIT

dtb_args=()
[[ -f "$DTB" ]] && dtb_args=(-device "loader,file=$DTB,addr=0x4FF00000,force-raw=on")

await() {
  local marker="$1" max="${2:-30}" n=0
  while (( n < max * 10 )); do
    grep -qF "$marker" "$LOG" 2>/dev/null && return 0
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

# The probe tries to break out to EL1, so also stop as soon as the kernel panics or
# the login session is gone.
await_probe() {
  local n=0
  while (( n < 1200 )); do
    grep -qF "SIGNALPROBE-OK" "$LOG" 2>/dev/null && return 0
    grep -qE "panic:|signalprobe: FAIL|M12c: session ended" "$LOG" 2>/dev/null && { sleep 1; return 1; }
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

drive_fail() {
  echo "FAIL: $1" >&2
  echo "--- serial (signal driver) ---" >&2
  sed 's/\r//' "$LOG" 2>/dev/null | tail -100 >&2 || true
  exit 1
}


"$QEMU" -M virt -cpu cortex-a72 -smp "$SMP_CPUS" -m 256M -nographic -no-reboot \
  -pidfile "$PIDFILE" \
  -global virtio-mmio.force-legacy=false \
  "${dtb_args[@]}" \
  -drive "file=$DISK,format=raw,if=none,id=swosbase,readonly=on" \
  -device virtio-blk-device,drive=swosbase \
  -kernel "$KERNEL" <"$INFIFO" >"$LOG" 2>&1 &
QP=$!
exec 3<>"$INFIFO"

await "M7 tty: type a line then Enter" "$DEMO_BOOT_TIMEOUT" || drive_fail "timed out waiting for tty line prompt"
if (( SMP_CPUS > 1 )); then
  grep -qF "S1 OK: secondary CPUs online detail=$SMP_CPUS" "$LOG" || drive_fail "kernel did not bring up $SMP_CPUS CPUs"
fi
send_line 'tty-line'
await "M7 tty: running; press Ctrl-C" 40 || drive_fail "timed out waiting for tty Ctrl-C prompt"
printf '\003' >&3
await "swift-os login:" 90 || drive_fail "timed out waiting for login prompt"
send_line 'root'
await "Password:" 90 || drive_fail "timed out waiting for password prompt"
send_line 'swordfish'
await "M12c: shell ready" 120 || drive_fail "root shell did not start"
await_shell_ready "$LOG" 60 || drive_fail "guest shell not reading after login"
send_line '/bin/signalprobe'
await_probe || drive_fail "/bin/signalprobe did not report success"
send_line 'exit'
await "M12c: session ended" 60 || true

exec 3>&-
stop_qemu
QP=""

clean="$(sed 's/\r//' "$LOG")"
ok=1
for marker in \
  "signalprobe: kill self probe OK" \
  "signalprobe: sigaction ignore/old OK" \
  "signalprobe: custom handler frame OK" \
  "signalprobe: sigreturn condition flags OK" \
  "signalprobe: sigreturn privileged state OK" \
  "signalprobe: sigreturn kernel addresses OK" \
  "signalprobe: child SIGTERM status OK" \
  "signalprobe: waitpid WNOHANG OK" \
  "signalprobe: multi-signal default terminate OK" \
  "signalprobe: ignored SIGCHLD is silent OK" \
  "signalprobe: SIGCHLD handler collects the child OK" \
  "signalprobe: sigprocmask holds signals back OK" \
  "signalprobe: mask and default action, fork, exec OK" \
  "signalprobe: sigsuspend OK" \
  "signalprobe: no SIGCHLD lost or early OK" \
  "signalprobe: child outlives its thread OK" \
  "signalprobe: threads share an ignored signal OK" \
  "SIGNALPROBE-OK"; do
  if grep -qF "$marker" <<<"$clean"; then
    echo "PASS: $marker"
  else
    echo "FAIL: missing marker: $marker" >&2
    ok=0
  fi
done

# sigreturn has to refuse these addresses itself. If it lets one through, the
# process still dies with SIGSEGV, but from a fault that the kernel reports.
if sed -n '/sigreturn with kernel PC/,/sigreturn kernel addresses OK/p' <<<"$clean" | grep -qF "EL0 fault"; then
  echo "FAIL: sigreturn returned to EL0 with an address outside user space" >&2
  ok=0
fi

if (( ok )); then exit 0; fi
echo "--- serial (signalprobe region) ---" >&2
sed -n '/signalprobe/,$p' <<<"$clean" | head -60 >&2
exit 1
