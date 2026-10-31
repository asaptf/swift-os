#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Hetzner topology: empty CD-ROM at LUN 0, system disk at LUN 1, persistent /data.
# Signed kernel+base
# update, trial boot, explicit confirmation, and rejection of replayed bundles.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/host-tools.sh"
QEMU="${QEMU:-qemu-system-aarch64}"
CPUS="${SMP_CPUS:-2}"
MACHINE="${QEMU_MACHINE:-virt,gic-version=3}"
WORK="$ROOT/build/system-disk-test-$CPUS${TEST_ROLLBACK:+-rollback}${TEST_LEGACY:+-legacy}"
mkdir -p "$WORK"
cp "$ROOT/fixtures/ssh/sshd_hc5_ed25519" "$WORK/login-key"
chmod 600 "$WORK/login-key"
cp "$ROOT/build/system-disk-fixture/system.img" "$WORK/system.img"
PROBE_SUFFIX=""
if [[ "${TEST_LEGACY:-0}" == 1 ]]; then
    "$ROOT/build/datafs_legacy_fixture" "$WORK/system.img"
    PROBE_SUFFIX=" legacy"
fi
PORT="${SSHD_HOST_PORT:-34224}"
FIRMWARE="$(host_aavmf_code)"
"$ROOT/build/sshkey" known-host --host "[127.0.0.1]:$PORT" --seed-file "$ROOT/base/etc/ssh/ssh_host_ed25519_seed" > "$WORK/known_hosts"
QP=""
stop() { if [[ -n "$QP" ]]; then kill "$QP" 2>/dev/null || true; wait "$QP" 2>/dev/null || true; QP=""; fi; }
trap stop EXIT
fail() { echo "FAIL: $*"; tail -60 "$LOG"; exit 1; }
await() {
    local marker="$1"
    for ((i=0; i<1800; i++)); do
        grep -qF "$marker" "$LOG" 2>/dev/null && return 0
        kill -0 "$QP" 2>/dev/null || fail "QEMU exited before $marker"
        sleep 0.1
    done
    fail "timeout: $marker"
}
boot() {
    LOG="$WORK/$1.log"
    : > "$LOG"
    "$QEMU" -M "$MACHINE" -cpu max -m 2G -smp "$CPUS" -no-reboot -bios "$FIRMWARE" \
      -device pcie-root-port,id=network,chassis=1,addr=2.0,multifunction=on \
      -device pcie-root-port,id=port2,chassis=2,addr=2.1 \
      -device pcie-root-port,id=port3,chassis=3,addr=2.2 \
      -device pcie-root-port,id=port4,chassis=4,addr=2.3 \
      -device pcie-root-port,id=random,chassis=5,addr=2.4 \
      -device pcie-root-port,id=storage,chassis=6,addr=2.5 \
      -device virtio-scsi-pci,id=scsi,bus=storage \
      -drive "file=$WORK/system.img,format=raw,if=none,id=system,cache=writeback" \
      -device scsi-cd,bus=scsi.0,channel=0,scsi-id=0,lun=0 \
      -device scsi-hd,drive=system,bus=scsi.0,channel=0,scsi-id=0,lun=1 \
      -device virtio-gpu-pci,addr=1 -device virtio-rng-pci,bus=random \
      -device virtio-net-pci,netdev=n0,bus=network \
      -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
      -display none -serial "file:$LOG" -monitor none > "$WORK/qemu-$1.log" 2>&1 & QP=$!
    await 'virtio-scsi: disk ready, target 0 LUN 1'
    await 'D1 OK: datafs mounted at /data'
    await 'D2 OK: data sync path ready'
    await 'sshd: listening on 22'
}
remote() {
    ssh -F /dev/null -p "$PORT" -o BatchMode=yes -o IdentitiesOnly=yes \
      -o ConnectTimeout=60 -o ServerAliveInterval=10 -o ServerAliveCountMax=3 \
      -o UserKnownHostsFile="$WORK/known_hosts" -o StrictHostKeyChecking=yes \
      -i "$WORK/login-key" root@127.0.0.1 "$1"
}
boot first
await 'base slot A coordinated with ESP kernel slot A'
remote "/bin/systemdiskprobe write$PROBE_SUFFIX" > "$WORK/write.txt"
grep -qF SYSTEM-DISK-PERSIST "$WORK/write.txt" || fail 'write/read /data'
remote '/bin/swupdate confirm' > "$WORK/confirm-a.txt"
remote '/bin/swupdate os-apply-local /usr/share/system-test/update.swsys' > "$WORK/update.txt"
grep -qF 'kernel+base activate together' "$WORK/update.txt" || fail 'coordinated update did not activate'
stop
boot second
await 'base slot B coordinated with ESP kernel slot B'
remote "/bin/systemdiskprobe read$PROBE_SUFFIX" > "$WORK/read.txt"
grep -qF SYSTEM-DISK-PERSIST "$WORK/read.txt" || fail 'data lost across update/reboot'
remote '/bin/cat /etc/system-update-proof' > "$WORK/base-b.txt"
grep -qF SYSTEM-BASE-B "$WORK/base-b.txt" || fail 'new read-only base not running'
mcopy -o -i "$WORK/system.img@@1048576" ::/EFI/swift-os/kernelB.bin "$WORK/installed-kernel.bin"
cmp "$WORK/installed-kernel.bin" "$ROOT/build/system-test-payload/new-kernel.bin" || fail 'installed kernel bytes differ'
if [[ "${TEST_ROLLBACK:-0}" == 1 ]]; then
    stop
    boot trial2; await 'base slot B coordinated with ESP kernel slot B'; stop
    boot trial3; await 'base slot B coordinated with ESP kernel slot B'; stop
    boot rollback; await 'base slot A coordinated with ESP kernel slot A'
    remote "/bin/systemdiskprobe read$PROBE_SUFFIX" > "$WORK/rollback-data.txt"
    grep -qF SYSTEM-DISK-PERSIST "$WORK/rollback-data.txt" || fail 'rollback lost data'
    if remote '/bin/cat /etc/system-update-proof' > "$WORK/rollback-base.txt"; then fail 'rollback still served base B'; fi
    echo "PASS: $CPUS CPUs, coordinated kernel+base rollback after three unconfirmed boots, /data preserved"
    exit 0
fi
remote '/bin/swupdate confirm' > "$WORK/confirm-b.txt"
if remote '/bin/swupdate os-apply-local /usr/share/system-test/replay.swsys' > "$WORK/replay.txt"; then fail 'replayed version accepted'; fi
grep -qF 'anti-rollback' "$WORK/replay.txt" || fail 'replay rejection reason'
stop
boot confirmed
await 'base slot B coordinated with ESP kernel slot B'
remote "/bin/systemdiskprobe read$PROBE_SUFFIX" > "$WORK/confirmed-data.txt"
grep -qF SYSTEM-DISK-PERSIST "$WORK/confirmed-data.txt" || fail 'confirmed boot lost data'
echo "PASS: $CPUS CPUs, one SCSI disk, /data durable, new kernel/base B, confirm and replay rejection"
