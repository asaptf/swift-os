#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# uart_rx_test.sh — serial input keeps working when bytes arrive at a bad moment.
#
# The PL011 raises its receive interrupt when a byte lands in the FIFO. A byte
# whose interrupt is cleared without the byte being read is never announced
# again, and the full (one-byte) FIFO then keeps QEMU from delivering the rest:
# the console is deaf until reboot. Two moments used to allow that:
#
#   1. a key pressed during early boot, before uartRxInit;
#   2. a byte arriving between the last FIFO check in uartHandleRx and the
#      interrupt acknowledge.
#
# Part 1 queues a byte before the guest starts; it is the first letter of the login
# name. Part 2 starts /bin/ttydemo, which does not read its input, writes a long burst
# with no pauses, so that every read of the data register has the next byte waiting,
# and ends it with Ctrl-C. Every byte must be echoed.
#
# Environment: KERNEL (default build/kernel.elf), FLOOD_LINES (default 1000, 61
# bytes each), FLOOD_TIMEOUT (seconds, default 60).

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/console_login.sh
source "$ROOT/tests/lib/console_login.sh"
KERNEL="${KERNEL:-$ROOT/build/kernel.elf}"
DTB="$ROOT/build/virt.dtb"
BASE_IMG="$ROOT/build/base.img"
QEMU="${QEMU:-qemu-system-aarch64}"
FLOOD_LINES="${FLOOD_LINES:-1000}"
FLOOD_TIMEOUT="${FLOOD_TIMEOUT:-60}"

[[ -f "$KERNEL" ]]   || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }
[[ -f "$BASE_IMG" ]] || { echo "FAIL: $BASE_IMG missing (make base-image)" >&2; exit 2; }

WORK="$(mktemp -d -t swiftos-uart-rx.XXXXXX)"
LOG="$WORK/serial.log"
FIFO="$WORK/in"
QEMU_PID=""
FLOOD_PID=""

cleanup() {
  [[ -n "$FLOOD_PID" ]] && kill "$FLOOD_PID" 2>/dev/null
  if [[ -n "$QEMU_PID" ]]; then
    kill "$QEMU_PID" 2>/dev/null
    wait "$QEMU_PID" 2>/dev/null
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

await() {  # await MARKER MAXSEC
  local marker="$1" max="$2" n=0
  while (( n < max * 10 )); do
    grep -qF "$marker" "$LOG" 2>/dev/null && return 0
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

fail() {
  echo "FAIL: $1" >&2
  echo "--- serial tail ---" >&2
  tail -c 1500 "$LOG" 2>/dev/null | tr -d '\r' >&2
  exit 1
}

dtb_args=()
[[ -f "$DTB" ]] && dtb_args=(-device "loader,file=$DTB,addr=0x4FF00000,force-raw=on")

mkfifo "$FIFO"
exec 3<>"$FIFO"
printf 'u' >&3   # part 1: in the UART before the kernel enables receive

"$QEMU" -M virt -cpu cortex-a72 -m 256M -nographic -no-reboot \
  -global virtio-mmio.force-legacy=false \
  ${dtb_args[@]+"${dtb_args[@]}"} \
  -drive "file=$BASE_IMG,format=raw,if=none,id=swosbase,readonly=on" \
  -device virtio-blk-device,drive=swosbase \
  -kernel "$KERNEL" <"$FIFO" >"$LOG" 2>&1 &
QEMU_PID=$!

await "swift-os login:" "$DEMO_BOOT_TIMEOUT" || fail "no login prompt"
printf 'ser\n' >&3               # with the early byte: "user"
await "Password:" 30 || fail "a byte sent before the kernel enabled receive stopped serial input"
send_line 'swordfish'
await "Welcome to swift-os, user" 60 || fail "the byte sent before the kernel enabled receive was lost"
await_shell_ready "$LOG" 60

send_line '/bin/ttydemo'         # computes until Ctrl-C and leaves the input alone
await "ttydemo: type a line then Enter" 30 || fail "ttydemo did not start"
send_line 'ready'
await "ttydemo: running; press Ctrl-C" 30 || fail "ttydemo did not start computing"

# In the background: if input stalls, the pipe fills and this write blocks.
before="$(wc -c <"$LOG" | tr -d ' ')"
line="$(printf 'x%.0s' {1..60})"
{ for (( i = 0; i < FLOOD_LINES; i++ )); do printf '%s\n' "$line"; done; printf '\003'; } >&3 &
FLOOD_PID=$!

if ! await '^C' "$FLOOD_TIMEOUT"; then   # its echo: the last byte arrived
  sleep 1
  size1="$(wc -c <"$LOG")"; sleep 1; size2="$(wc -c <"$LOG")"
  state="stopped"; (( size2 > size1 )) && state="still running, too slow"
  fail "burst of $((FLOOD_LINES * 61)) bytes not received in ${FLOOD_TIMEOUT}s; echo $state after $((size2 - before)) bytes"
fi
FLOOD_PID=""
echoed="$(tr -d '\r' <"$LOG" | grep -cx "$line")"
(( echoed == FLOOD_LINES )) || fail "burst lost bytes: $echoed of $FLOOD_LINES lines echoed intact"

echo "PASS: early byte and $((FLOOD_LINES * 61))-byte burst received on the serial console"
