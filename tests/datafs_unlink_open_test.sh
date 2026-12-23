#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# datafs_unlink_open_test.sh — a /data file deleted or replaced while open keeps
# working through its descriptors, never touches another file, and is freed on the
# last close, or at the next mount if the machine lost power before that.
#
#   Boot 1: /bin/datafsunlinkprobe writes through descriptors of deleted and
#           replaced files (own, inherited over fork, sent over IPC) and checks the
#           files created after them. The shell creates a file in a directory that
#           was removed under it. Then the probe keeps two deleted files open and
#           QEMU is killed, as a power loss.
#   Boot 2: mounts the same disk. The probe checks that both files are gone and the
#           others intact; the host checks that no inode or block is lost.
#
# DATAFS_UNLINK_KERNEL runs another kernel (e.g. one without the fix) and
# DATAFS_TEST_BASE_IMAGE reuses a base image built with INCLUDE_DATAFS_FAULT_TEST=1.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
KERNEL="${DATAFS_UNLINK_KERNEL:-$ROOT/build/kernel.elf}"
DTB="$ROOT/build/virt.dtb"
QEMU="${QEMU:-qemu-system-aarch64}"
HOST_SWIFTC="${HOST_SWIFTC:-/usr/bin/swiftc}"

[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }
if [[ ! -f "$DTB" ]]; then
  ( cd "$ROOT" && make build/virt.dtb ) >/dev/null 2>&1 || { echo "FAIL: cannot build virt.dtb" >&2; exit 2; }
fi

WORK="$(mktemp -d -t swiftos-dfsunlink.XXXXXX)"
BASE_IMG="$WORK/base.img"
DATA_IMG="$WORK/data.img"
PIDFILE="$WORK/qemu.pid"
QP=""; CURLOG=""

"$HOST_SWIFTC" -parse-as-library "$ROOT/tests/datafs_check.swift" -o "$WORK/datafs_check" \
  || { echo "FAIL: could not build datafs_check" >&2; rm -rf "$WORK"; exit 2; }

# Own image with non-supervised services, so the serial login is available (see
# datafs_test.sh), plus the probe.
if [[ -n "${DATAFS_TEST_BASE_IMAGE:-}" ]]; then
  cp "$DATAFS_TEST_BASE_IMAGE" "$BASE_IMG" || exit 2
else
  printf 'inputd\nsshd\ncrond\n' >"$WORK/services"
  if ! ( cd "$ROOT" && make BASE_IMG="$BASE_IMG" BASE_ROOT="$WORK/base-root" \
         SWOS_SERVICES_FILE="$WORK/services" INCLUDE_DATAFS_FAULT_TEST=1 base-image ) >"$WORK/base-image.log" 2>&1; then
    echo "FAIL: could not build the base image" >&2
    tail -40 "$WORK/base-image.log" >&2
    rm -rf "$WORK"; exit 2
  fi
fi

dd if=/dev/zero of="$DATA_IMG" bs=1048576 count=16 2>/dev/null
printf 'SWDATAFS' | dd of="$DATA_IMG" bs=1 seek=0 conv=notrunc 2>/dev/null

stop_qemu() {
  [[ -n "$QP" ]] && kill -9 "$QP" 2>/dev/null
  [[ -n "$QP" ]] && wait "$QP" 2>/dev/null
  QP=""
  exec 3>&- # no 2>/dev/null here: on exec it would silence the rest of the script
}
cleanup() { stop_qemu; rm -rf "$WORK"; }
trap cleanup EXIT

await() {  # await MARKER [MAXSEC]
  local marker="$1" max="${2:-60}" n=0
  while (( n < max * 10 )); do
    grep -qF -- "$marker" "$CURLOG" 2>/dev/null && return 0
    kill -0 "$QP" 2>/dev/null || return 1 # QEMU exited
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

fail() {
  echo "FAIL: $1" >&2
  echo "--- serial tail ---" >&2
  sed 's/\r//' "$CURLOG" 2>/dev/null | tail -60 >&2 || true
  exit 1
}

start_boot() {  # start_boot NAME
  CURLOG="$WORK/$1.log"
  rm -f "$WORK/in"; mkfifo "$WORK/in"
  "$QEMU" -M virt -accel tcg -cpu cortex-a72 -m 256M -nographic -no-reboot \
    -pidfile "$PIDFILE" \
    -global virtio-mmio.force-legacy=false \
    -device "loader,file=$DTB,addr=0x4FF00000,force-raw=on" \
    -drive "file=$BASE_IMG,format=raw,if=none,id=swosbase,readonly=on" \
    -device virtio-blk-device,drive=swosbase \
    -drive "file=$DATA_IMG,format=raw,if=none,id=swosdata" \
    -device virtio-blk-device,drive=swosdata \
    -kernel "$KERNEL" <"$WORK/in" >"$CURLOG" 2>&1 &
  QP=$!
  exec 3<>"$WORK/in"
}

login() {
  await "M7 tty: type a line then Enter" "$DEMO_BOOT_TIMEOUT" || fail "no tty line prompt"
  send_line 'tty-line'
  await "M7 tty: running; press Ctrl-C" 40 || fail "no tty Ctrl-C prompt"
  printf '\003' >&3; sleep 0.15
  await "swift-os login:" 90 || fail "no login prompt"
  send_line 'root'
  await "Password:" 90 || fail "no password prompt"
  send_line 'swordfish'
  await "Welcome to swift-os, root" 120 || fail "root login did not complete"
  await_shell_ready "$CURLOG" 60 || fail "guest shell not reading after login"
}

verdict=0
wrong() { echo "$1" >&2; verdict=1; }
probe() {  # probe VERB
  send_line "datafsunlinkprobe $1"
  await "DUP: $1 end" 60 || fail "datafsunlinkprobe $1 did not finish"
  grep -qF "DUP: $1 bad=0" "$CURLOG" && return
  wrong "datafsunlinkprobe $1 got wrong results:"
  sed 's/\r//' "$CURLOG" | grep -E "^DUP: .*(BAD|bad=)" >&2
}
check_image() {  # check_image WHEN EXPECTED
  local got; got="$("$WORK/datafs_check" "$DATA_IMG")"
  [[ "$got" == "data.img: $2" ]] || { wrong "$1 the disk should show '$2', but:"; echo "$got" >&2; }
}

# ---- Boot 1: use deleted files, then lose power with two still open ----------
start_boot use
login
probe run
# The new directory gets the removed one's inode; nothing may be created in it
# through the shell's old working directory.
send_line 'mkdir /data/gone && cd /data/gone && rmdir /data/gone && mkdir /data/fresh'
send_line 'echo x > strayfile; cd /; echo removed-dir-""done'
await "removed-dir-done" 30 || fail "the shell did not get past the removed directory"
grep -qaF strayfile "$DATA_IMG" && wrong "a file was created in a removed directory"
probe hold
stop_qemu
check_image "after the power loss" "errors=0 wasted=0 deleted=2"

# ---- Boot 2: the mount frees them --------------------------------------------
start_boot reclaim
login
probe after
stop_qemu
check_image "after the next mount" "errors=0 wasted=0 deleted=0"

(( verdict == 0 )) || { echo "FAIL: datafs mishandles files deleted while open" >&2; exit 1; }
echo "PASS: deleted open files stay private and are freed on close or at the next mount"
