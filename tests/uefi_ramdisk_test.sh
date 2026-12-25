#!/usr/bin/env bash
# uefi_ramdisk_test.sh — acceptance: boot to login from a RAM base image.
#
# Boots the GPT disk under UEFI on the Hetzner-faithful device model — GICv3,
# the boot disk on virtio-scsi-pci. The disk holds only an ESP: no raw base image
# and no SwiftOS partitions, so the kernel has nothing on it to mount. The loader
# reads base.img from the ESP into RAM and hands the kernel a ramdisk; the kernel
# mounts the read-only base FS from RAM, runs the userland from it, and reaches
# the login prompt.
#
# Asserts, in order: the loader staged base.img into RAM, the boot disk is the
# only disk and carries no base image, the base mounted (signature-verified) from
# RAM, and the system reached login — then logs in and runs a command served from
# the RAM base.
#
# MEM picks the RAM size (default 4G, as on the Hetzner VM). It moves the RAM that
# the loader can take for the image, which must stay clear of the kernel.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/console_login.sh
source "$ROOT/tests/lib/console_login.sh"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
# shellcheck source=scripts/host-tools.sh
source "$ROOT/scripts/host-tools.sh"
DISK_IMG="$ROOT/build/swift-os.img"
QEMU="${QEMU:-qemu-system-aarch64}"
MEM="${MEM:-4G}"
AAVMF_CODE="$(host_aavmf_code)" || true

[[ -f "$AAVMF_CODE" ]] || { echo "FAIL: AAVMF firmware missing at $AAVMF_CODE" >&2; exit 2; }
[[ -f "$DISK_IMG" ]]   || { echo "FAIL: $DISK_IMG missing (run 'make disk' after 'make base-image')" >&2; exit 2; }

LOG="$(mktemp -t swiftos-h3.XXXXXX)"
IN="$(mktemp -u -t swiftos-uefi-ramdisk-in.XXXXXX)"
mkfifo "$IN"
QP=""
cleanup() {
    [[ -n "$QP" ]] && kill "$QP" 2>/dev/null
    exec 3>&-
    rm -f "$LOG" "$IN"
}
trap cleanup EXIT

wait_for() {
    local needle="$1" tenths="${2:-300}"
    for _ in $(seq 1 "$tenths"); do
        grep -qF "$needle" "$LOG" 2>/dev/null && return 0
        kill -0 "$QP" 2>/dev/null || return 1
        sleep 0.1
    done
    return 1
}
send_text() {
    local text="$1" i
    for (( i = 0; i < ${#text}; i++ )); do printf '%s' "${text:i:1}" >&3 || return 1; sleep 0.02; done
}

# Hetzner-faithful: GICv3, boot disk on virtio-scsi-pci (no virtio-blk), virtio
# over PCIe. The firmware reads the ESP (kernel + base.img); the kernel serves the
# base from the RAM image the loader staged.
"$QEMU" -M virt,gic-version=3 -cpu max -smp 2 -m "$MEM" -nographic -no-reboot \
        -bios "$AAVMF_CODE" \
        -drive "file=$DISK_IMG,format=raw,if=none,id=hdd" \
        -device virtio-scsi-pci -device scsi-hd,drive=hdd \
        -device virtio-rng-pci \
        <"$IN" >"$LOG" 2>&1 &
QP=$!
exec 3<>"$IN"

if ! console_login root "$LOG" "$QP"; then
    echo "FAIL: $LOGIN_ERROR" >&2
else
    send_text $'echo RAMDISK''-LOGIN-OK\n'
    wait_for "RAMDISK-LOGIN-OK" 240 || true
    send_text $'exit\n'
fi
exec 3>&-
kill "$QP" 2>/dev/null; wait "$QP" 2>/dev/null; QP=""

ok=1
check() { grep -qF "$1" "$LOG" || { echo "FAIL: missing '$1'" >&2; ok=0; }; }
check "base.img staged in RAM"                 # loader read base.img from the ESP
check "ramdisk: base"                       # kernel received the ramdisk handoff
check "virtio-scsi: disk ready, target 0 LUN 0" # the kernel sees the boot disk ...
if [[ "$(grep -c "virtio-scsi: disk ready" "$LOG")" != 1 ]] \
        || grep -qE "sector 0 holds a base image|SWOSBOOT manifest valid" "$LOG"; then
    echo "FAIL: a block device offered a base image, so the RAM base is not proven" >&2; ok=0
fi                                             # ... and it holds no base image
check "base image signature verified"          # RAM base read + ed25519-verified
check "read-only base mounted from disk" # base FS mounted (from RAM)
check "swift-os login:"                        # booted to login
check "RAMDISK-LOGIN-OK"                           # a command ran, served from the RAM base

if [[ "$ok" == 1 ]]; then
    echo "PASS: booted to login from a RAM base image; the only disk holds no base"
    exit 0
fi
echo "--- tail ---"; sed 's/\r//' "$LOG" | tail -30
exit 1
