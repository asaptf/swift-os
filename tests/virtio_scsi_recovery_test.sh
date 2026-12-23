#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# virtio_scsi_recovery_test.sh — the system disk stops answering, then comes back.
#
# Boots the Hetzner storage layout (UEFI, GICv3, one GPT system disk behind
# virtio-scsi-pci holding the base image and /data) with the HTTPS site and sshd
# supervised, then throttles the disk to 1 byte/s from the QEMU monitor (at that
# rate even a one-sector request takes minutes):
#
#   1. Stall writes while /data is being written, for longer than the driver's 10 s
#      request timeout, then lift the throttle. The interrupted write and fsync
#      must finish, and the site, program loading and /data must work again
#      without a reboot.
#   2. Stall and never lift it. The kernel must panic by name and reboot rather
#      than stay up with no disk. Once the disk is healthy again the rebooted
#      system must serve the site and still hold the data fsync'd in step 1.
#
# TCG only: HVF cannot run this kernel.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "$ROOT/scripts/host-tools.sh"
QEMU="${QEMU:-qemu-system-aarch64}"
CPUS="${SMP_CPUS:-2}"
SSH_PORT="${SSHD_HOST_PORT:-$((35000 + ($$ % 4000)))}"
WEB_PORT="${HOST_PORT:-$((39000 + ($$ % 4000)))}"
FIXTURE="$ROOT/build/system-disk-fixture/system.img"
WORK="$ROOT/build/virtio-scsi-recovery-test-$CPUS"
SITE_MARK="system disk fixture"
FIRMWARE="$(host_aavmf_code)" || { echo "FAIL: AAVMF firmware missing" >&2; exit 2; }
[[ -f "$FIXTURE" ]] || { echo "FAIL: $FIXTURE missing (make virtio-scsi-recovery-test)" >&2; exit 2; }

rm -rf "$WORK"
mkdir -p "$WORK"
LOG="$WORK/serial.log"
MONITOR="$WORK/monitor.log"
: > "$LOG"
cp "$FIXTURE" "$WORK/system.img"
cp "$ROOT/fixtures/ssh/sshd_hc5_ed25519" "$WORK/login-key"
chmod 600 "$WORK/login-key"
"$ROOT/build/sshkey" known-host --host "[127.0.0.1]:$SSH_PORT" \
  --seed-file "$ROOT/base/etc/ssh/ssh_host_ed25519_seed" > "$WORK/known_hosts"

QP=""
PROBE=""
cleanup() {
  [[ -n "$PROBE" ]] && kill "$PROBE" 2>/dev/null || true
  if [[ -n "$QP" ]]; then kill "$QP" 2>/dev/null || true; wait "$QP" 2>/dev/null || true; fi
  exec 3>&- || true
  rm -f "$WORK/monitor.in" "$WORK/system.img"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  echo "--- serial tail ---" >&2
  sed 's/\r//' "$LOG" | tail -60 >&2
  exit 1
}
seen() { grep -cF "$1" "$LOG" || true; }
# await MARKER SECONDS [COUNT]: MARKER has been printed at least COUNT times.
await() {
  local i
  for ((i = 0; i < $2 * 10; i++)); do
    [[ "$(seen "$1")" -ge "${3:-1}" ]] && return 0
    kill -0 "$QP" 2>/dev/null || fail "QEMU exited while waiting for: $1"
    sleep 0.1
  done
  return 1
}
# Bytes per second: all I/O, reads, writes (0 = unlimited).
throttle() { printf 'block_set_io_throttle system %s %s %s 0 0 0\n' "$1" "$2" "$3" >&3; }
# TLS 1.2: macOS's curl (LibreSSL) cannot finish a TLS 1.3 handshake with the
# fixture's ECDSA certificate.
site_ok() {
  curl -k -s -m 10 --tls-max 1.2 "https://127.0.0.1:$WEB_PORT/" -o "$WORK/page.html" 2>/dev/null &&
    grep -qF "$SITE_MARK" "$WORK/page.html"
}
await_site() {
  local deadline=$((SECONDS + $1))
  while (( SECONDS < deadline )); do
    site_ok && return 0
    sleep 1
  done
  return 1
}
remote() {
  ssh -F /dev/null -p "$SSH_PORT" -o BatchMode=yes -o IdentitiesOnly=yes \
    -o ConnectTimeout=60 -o ServerAliveInterval=30 -o ServerAliveCountMax=6 \
    -o UserKnownHostsFile="$WORK/known_hosts" -o StrictHostKeyChecking=yes \
    -i "$WORK/login-key" root@127.0.0.1 "$1" < /dev/null
}
# sshd is restarted after each session, so a connection can land in the gap.
remote_retry() {
  local try
  for try in 1 2 3 4 5; do
    remote "$1" > "$2" 2> "$2.err" && return 0
    sleep 3
  done
  return 1
}

mkfifo "$WORK/monitor.in"
exec 3<>"$WORK/monitor.in"
# No -no-reboot: step 2 needs the panic's reset to boot the machine again.
"$QEMU" -accel tcg -M virt,gic-version=3 -cpu max -m 2G -smp "$CPUS" -bios "$FIRMWARE" \
  -device pcie-root-port,id=network,chassis=1,addr=2.0,multifunction=on \
  -device pcie-root-port,id=random,chassis=2,addr=2.1 \
  -device pcie-root-port,id=storage,chassis=3,addr=2.2 \
  -device virtio-scsi-pci,id=scsi,bus=storage \
  -drive "file=$WORK/system.img,format=raw,if=none,id=system,cache=writeback" \
  -device scsi-cd,bus=scsi.0,channel=0,scsi-id=0,lun=0 \
  -device scsi-hd,drive=system,bus=scsi.0,channel=0,scsi-id=0,lun=1 \
  -device virtio-gpu-pci,addr=1 -device virtio-rng-pci,bus=random \
  -device virtio-net-pci,netdev=n0,bus=network \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22,hostfwd=tcp:127.0.0.1:$WEB_PORT-:443" \
  -display none -serial "file:$LOG" -monitor stdio < "$WORK/monitor.in" > "$MONITOR" 2>&1 &
QP=$!

await 'D1 OK: datafs mounted at /data' 180 || fail "/data did not mount from the SCSI disk"
await 'sshd: listening on 22' 180 || fail "sshd did not start"
await_site 120 || fail "site not serving before the stall"

# --- 1. the disk stalls, then recovers ---------------------------------------
timeouts='virtio-scsi: request timed out'
# The probe writes and fsyncs a few hundred files, so the stall lands inside it.
remote '/bin/systemdiskprobe write' > "$WORK/write.txt" 2> "$WORK/write.err" &
PROBE=$!
await 'sshd: publickey auth accepted for root' 60 || fail "probe session did not authenticate"
sleep 3
kill -0 "$PROBE" 2>/dev/null || fail "the write probe finished before the stall; nothing was interrupted"
# Writes only, so the request that times out is certain to be one of the probe's.
throttle 0 0 1
await "$timeouts" 60 || fail "throttling did not stall a request past the driver's timeout"
kill -0 "$PROBE" 2>/dev/null || fail "the write probe finished during the stall"
sleep 5
throttle 0 0 0
echo "  disk stalled past the request timeout, throttle lifted"

await_site 90 || fail "site still down 90 s after the disk recovered"
wait "$PROBE" || fail "a write or fsync interrupted by the stall failed: $(cat "$WORK/write.txt" "$WORK/write.err")"
PROBE=""
grep -qF 'SYSTEM-DISK-PERSIST OK' "$WORK/write.txt" || fail "write probe did not report success"
# A new process image and new file reads, both from the recovered disk.
remote_retry '/bin/systemdiskprobe read' "$WORK/read.txt" || fail "cannot run a program or read /data after recovery"
grep -qF 'SYSTEM-DISK-PERSIST OK' "$WORK/read.txt" || fail "/data is wrong after recovery"
grep -qF 'panic' "$LOG" && fail "kernel panicked on a stall it should survive"
[[ "$(seen 'D1 OK: datafs mounted at /data')" -eq 1 ]] || fail "the machine rebooted during step 1"
echo "  site, program loading and /data work again without a reboot"

# --- 2. the disk never comes back --------------------------------------------
throttle 1 0 0
( site_ok || true ) &   # give the kernel a reason to touch the disk
await 'panic: virtio-scsi' 150 || fail "disk dead for 150 s and the kernel neither recovered nor panicked"
await 'panic: rebooting in' 10 || fail "no reboot countdown after the disk was given up on"
throttle 0 0 0
await 'D1 OK: datafs mounted at /data' 300 2 || fail "the panic did not reboot into a working system"
await 'sshd: listening on 22' 1 || true
await_site 180 || fail "site not serving after the automatic reboot"
remote_retry '/bin/systemdiskprobe read' "$WORK/reread.txt" || fail "cannot read /data after the automatic reboot"
grep -qF 'SYSTEM-DISK-PERSIST OK' "$WORK/reread.txt" || fail "data reported durable in step 1 was lost"

echo "PASS: $CPUS CPUs, virtio-scsi stall recovered in place; a dead disk panics and reboots; fsync'd data kept"
