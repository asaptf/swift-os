#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# datafs_write_error_test.sh — a disk write that fails is reported by the call that
# needed it, and never corrupts the volume.
#
# QEMU's blkdebug driver fails chosen sectors of the data disks. Three boots:
#   1. Healthy disks: format three labeled volumes and create files on them.
#   2. The same disks with errors injected: /bin/datafsfaultprobe repeats writes,
#      truncates, renames, unlinks, fsync and sync and compares every return code.
#      The host then checks that no file on the images points at a free block.
#   3. A blank disk whose bitmap cannot be written: the mount must fail and leave
#      the disk unformatted, so that a later boot formats it again.
#
# DATAFS_FAULT_KERNEL runs another kernel (e.g. one without the fix) and
# DATAFS_TEST_BASE_IMAGE reuses a base image built with INCLUDE_DATAFS_FAULT_TEST=1.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/send_line.sh
source "$ROOT/tests/lib/send_line.sh"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
KERNEL="${DATAFS_FAULT_KERNEL:-$ROOT/build/kernel.elf}"
DTB="$ROOT/build/virt.dtb"
QEMU="${QEMU:-qemu-system-aarch64}"
HOST_SWIFTC="${HOST_SWIFTC:-/usr/bin/swiftc}"

[[ -f "$KERNEL" ]] || { echo "FAIL: $KERNEL missing (make build)" >&2; exit 2; }
if [[ ! -f "$DTB" ]]; then
  ( cd "$ROOT" && make build/virt.dtb ) >/dev/null 2>&1 || { echo "FAIL: cannot build virt.dtb" >&2; exit 2; }
fi

WORK="$(mktemp -d -t swiftos-dfswerr.XXXXXX)"
BASE_IMG="$WORK/base.img"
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

# make_disk FILE [LABEL] — 16 MiB, marked as datafs but not formatted.
make_disk() {
  dd if=/dev/zero of="$1" bs=1048576 count=16 2>/dev/null
  printf 'SWDATAFS' | dd of="$1" bs=1 seek=0 conv=notrunc 2>/dev/null
  if [[ -n "${2:-}" ]]; then
    printf "\\$(printf '%03o' "${#2}")" | dd of="$1" bs=1 seek=60 conv=notrunc 2>/dev/null
    printf '%s' "$2" | dd of="$1" bs=1 seek=61 conv=notrunc 2>/dev/null
  fi
}

stop_qemu() {
  if [[ -f "$PIDFILE" ]]; then
    local pid; pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    if [[ -n "$pid" ]]; then
      kill "$pid" 2>/dev/null || true; sleep 0.2; kill -9 "$pid" 2>/dev/null || true
    fi
  fi
  [[ -n "$QP" ]] && wait "$QP" 2>/dev/null || true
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

# Error rules, as blkdebug inject-error entries. A 16 MiB volume has its inode table
# in blocks 1-32 (sector 8 on, four inodes per sector), its bitmap in block 33 and
# data from block 34 on.
rule() {  # rule IOTYPE [SECTOR [ONCE]]
  printf '{"event":"none","iotype":"%s","errno":5' "$1"
  [[ -n "${2:-}" ]] && printf ',"sector":%s' "$2"
  printf ',"once":%s}' "${3:-false}"
}
INODES_0_TO_3=8
INODES_4_TO_7=9
BITMAP=264
# Last sector of block 46, the first one free after the six two-block files that
# boot 1 creates on the "inode" volume.
NEXT_FREE_BLOCK=375

DISKS=()
add_disk() {  # add_disk NODE FILE [RULES]
  local file="{\"driver\":\"file\",\"filename\":\"$2\"}" node="\"node-name\":\"$1\""
  if [[ -n "${3:-}" ]]; then
    DISKS+=(-blockdev "{\"driver\":\"blkdebug\",$node,\"image\":$file,\"inject-error\":[$3]}")
  else
    DISKS+=(-blockdev "{\"driver\":\"raw\",$node,\"file\":$file}")
  fi
  DISKS+=(-device "virtio-blk-device,drive=$1")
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
    "${DISKS[@]}" \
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

make_disk "$WORK/data.img"
for label in bitmap inode flush; do make_disk "$WORK/$label.img" "$label"; done

# ---- Boot 1: healthy disks --------------------------------------------------
DISKS=()
add_disk data "$WORK/data.img"
for label in bitmap inode flush; do add_disk "$label" "$WORK/$label.img"; done
start_boot seed
login
send_line 'datafsfaultprobe seed'
await "DFE: seed done" 120 || fail "seeding did not finish"
grep -qF "DFE: seed done bad=0" "$CURLOG" || fail "file operations failed on healthy disks"
stop_qemu
"$WORK/datafs_check" "$WORK"/{bitmap,inode,flush}.img || fail "images inconsistent before any error"

# ---- Boot 2: the same disks, now with errors --------------------------------
DISKS=()
add_disk data "$WORK/data.img"
add_disk bitmap "$WORK/bitmap.img" "$(rule write $BITMAP)"
add_disk inode "$WORK/inode.img" "$(rule write $INODES_4_TO_7),$(rule write $NEXT_FREE_BLOCK true)"
add_disk flush "$WORK/flush.img" "$(rule flush),$(rule write $BITMAP true),$(rule write $INODES_0_TO_3 true),$(rule write $INODES_0_TO_3 true)"
start_boot check
login
send_line 'datafsfaultprobe check'
await "DFE: check done" 120 || fail "the probe did not finish on failing disks"
stop_qemu
verdict=0
if ! grep -qF "DFE: check done bad=0" "$CURLOG"; then
  echo "wrong results with failing disks:" >&2
  sed 's/\r//' "$CURLOG" | grep -F "DFE:" | grep -E "BAD|done" >&2
  verdict=1
fi
if ! CHECKED="$("$WORK/datafs_check" "$WORK"/{bitmap,inode,flush}.img)"; then
  echo "files point at blocks they do not own:" >&2
  verdict=1
fi
echo "$CHECKED"
# Where the bitmap works again after an error, nothing may have been wasted.
grep -qF "flush.img: errors=0 wasted=0" <<<"$CHECKED" || { echo "flush.img should have no wasted blocks" >&2; verdict=1; }

# ---- Boot 3: formatting a disk whose bitmap cannot be written ---------------
make_disk "$WORK/blank.img"
DISKS=()
add_disk blank "$WORK/blank.img" "$(rule write $BITMAP)"
start_boot format
# The D2 probe runs after the mount attempt, whichever way that went.
await "D2" "$DEMO_BOOT_TIMEOUT" || fail "boot with an unformattable disk got stuck"
stop_qemu
if ! grep -qF "D1: datafs mount failed" "$CURLOG"; then
  echo "a disk that could not be formatted was mounted" >&2
  verdict=1
fi
version="$(od -An -tu4 -j8 -N4 "$WORK/blank.img" | tr -d ' ')"
if [[ "$version" != 0 ]]; then
  echo "a failed format left the disk marked as formatted (version $version)" >&2
  verdict=1
fi

(( verdict == 0 )) || { echo "FAIL: datafs hid or mishandled a disk error" >&2; exit 1; }
echo "PASS: datafs reports disk write and flush errors and stays consistent"
