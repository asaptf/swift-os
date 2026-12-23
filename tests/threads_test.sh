#!/usr/bin/env bash
# threads_test.sh — rt-a acceptance: userland threads + futex.
#
# Boots the kernel (-kernel) with the packed base image attached, satisfies the
# M7 tty demo (a line + Ctrl-C), logs in as root, then runs /bin/threadsdemo:
# two EL0 threads share the address space and each increment a shared counter
# 2000 times under a futex mutex, joining via a futex. The final counter must be
# 2*2000 = 4000, printed as `threadsdemo: counter=4000`.
#
# Then /bin/threadsdemo crash: a fault in one thread must end the whole process with
# SIGSEGV, although a second thread computes and the main thread waits on a futex.
# And /bin/threadsdemo leave: when main returns, the threads that still compute end too.
# And /bin/threadsdemo fork: two processes wait on the same futex address, and a
# wake-up must reach only the process that sent it.
# And /bin/threadsdemo wake: 200 futex round trips (400 wake-ups) with a helper thread
# must take less than 400 ms. When wake-ups wait for a 10 ms timer tick they take 2 to 4
# seconds, both across CPUs and between a thread and a syscall that keeps the CPU.
# SMP_CPUS selects the CPU count (default 1).

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
SEND_CHAR_DELAY="${THREADS_CHAR_DELAY:-0.01}"
SEND_SEND_DELAY="${THREADS_SEND_DELAY:-0.08}"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"
KERNEL="$ROOT/build/kernel.elf"
SMP_CPU_COUNT="${SMP_CPUS:-1}"
if [[ "$SMP_CPU_COUNT" -gt 1 ]]; then
  DTB="${SMP_DTB:-$ROOT/build/virt-smp4.dtb}"
else
  DTB="${SMP_DTB:-$ROOT/build/virt.dtb}"
fi
QEMU="${QEMU:-qemu-system-aarch64}"
[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }

LOG="$(mktemp -t swiftos-threads.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-threads-pid.XXXXXX)"
INFIFO="$(mktemp -u -t swiftos-threads-in.XXXXXX)"; mkfifo "$INFIFO"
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

# Attach the packed base image (modern virtio-mmio) so /bin/threadsdemo comes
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

drive_fail() {
  echo "FAIL: $1" >&2
  echo "--- serial (threadsdemo driver) ---" >&2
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
send_line '/bin/threadsdemo'
await "threadsdemo: counter=4000" 90 || drive_fail "threadsdemo did not complete"
send_line '/bin/threadsdemo wake'
await "threadsdemo: helper 3:" 60 || drive_fail "the wake-up measurement did not complete"
for round in 1 2 3; do
  send_line "/bin/threadsdemo crash; echo CRASH-$round-RC=\$?"
  await "CRASH-$round-RC=139" 30 || drive_fail "a fault in one thread did not end the process with SIGSEGV"
done
for round in 1 2 3; do
  send_line "/bin/threadsdemo leave; echo LEAVE-$round-RC=\$?"
  await "LEAVE-$round-RC=7" 30 || drive_fail "the process did not end when main returned"
done
for round in 1 2 3; do
  send_line "/bin/threadsdemo fork; echo FORK-$round-RC=\$?"
  await "FORK-$round-RC=0" 60 || drive_fail "two processes that wait on the same futex address disturbed each other"
done
# Nothing of those processes may be left behind.
send_line 'ps; echo PS-DONE-""2'
await "PS-DONE-2" 30 || drive_fail "ps did not finish"
send_line 'exit'
await "M12c: session ended" 60 || true

exec 3>&-
stop_qemu
QP=""

ok=1
grep -qF "threadsdemo: counter=" "$LOG" || { echo "FAIL: no threadsdemo output" >&2; ok=0; }
grep -qF "threadsdemo: counter=4000" "$LOG" || { echo "FAIL: counter != 4000 (race or join bug)" >&2; ok=0; }

WAKE_MS="$(sed 's/\r//' "$LOG" | sed -nE 's/^threadsdemo: helper [1-3]: 200 round trips in ([0-9]+) ms$/\1/p')"
[[ "$(wc -w <<<"$WAKE_MS")" -eq 3 ]] || { echo "FAIL: expected three wake-up measurements" >&2; ok=0; }
for ms in $WAKE_MS; do
  (( ms < 400 )) || { echo "FAIL: 200 futex round trips took $ms ms: wake-ups wait for the timer tick" >&2; ok=0; }
done

sed 's/\r//' "$LOG" | sed -n '/FORK-3-RC=0/,/PS-DONE-2/p' | grep -v 'FORK-\|echo ' | grep -q threadsdemo \
  && { echo "FAIL: threads of a finished process are still there" >&2; ok=0; }

if [[ "$ok" -eq 1 ]]; then
  echo "PASS: threadsdemo two threads + futex mutex/join, counter=4000; a crash or main returning ends all threads; a futex wake-up stays in its process; 200 futex round trips in" $WAKE_MS "ms (-smp $SMP_CPU_COUNT)"
  exit 0
fi
echo "--- serial (threadsdemo region) ---" >&2
sed 's/\r//' "$LOG" | sed -n '/threadsdemo/,$p' >&2
echo "--- tail ---" >&2
sed 's/\r//' "$LOG" | tail -20 >&2
exit 1
