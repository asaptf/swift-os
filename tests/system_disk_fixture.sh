#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Assemble isolated fixtures; never modifies the production ESP or base image.
set -euo pipefail
umask 077
SIGNING_SEED="${SWOS_IMG_SIGNING_SEED:-models/dev-image-signing.seed}"
cd "$(dirname "$0")/.."
B=build/system-disk-fixture
rm -rf "$B"
mkdir -p "$B/root" "$B/esp" build/system-test-payload
cp -R "${SYSTEM_TEST_BASE_ROOT:-build/base-root}/." "$B/root/"
# Models are unrelated to the storage/update acceptance and enlarge every signed fixture.
rm -rf "$B/root/models" "$B/root/packages"
# Keep tests hermetic even when base-root was last built with the production site.
# The legacy-volume case must fit in 256 inodes; never retain production TLS keys.
rm -rf "$B/root/usr/share/nginx/html"
mkdir -p "$B/root/usr/share/nginx/html" "$B/root/usr/etc/nginx/certs"
printf 'system disk fixture\n' > "$B/root/usr/share/nginx/html/index.html"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj /CN=system-disk-fixture -keyout "$B/root/usr/etc/nginx/certs/server.key" \
  -out "$B/root/usr/etc/nginx/certs/server.crt" >/dev/null 2>&1
cp -R build/esp/. "$B/esp/"
cp build/systemdiskprobe.elf "$B/root/bin/systemdiskprobe"
cp fixtures/ssh/sshd_login_ed25519.pub "$B/root/etc/ssh/authorized_keys"
cp base/etc/ssh/ssh_host_ed25519_seed "$B/root/etc/ssh/ssh_host_ed25519_seed"
cp "${SYSTEM_TEST_SERVICES:-fixtures/swos/services-supervised}" "$B/root/etc/swos/services"
cp build/kernel-slot.bin "$B/esp/EFI/swift-os/kernelA.bin"
cp build/kernel-slot.bin "$B/esp/EFI/swift-os/kernelB.bin"
build/kernelboot "$B/esp/EFI/swift-os/kernel-boot" A build/kernel-slot.bin build/kernel-slot.bin "$SIGNING_SEED"
rm -f "$B/esp/EFI/swift-os/kernel-state"
cp build/kernel-slot.bin build/system-test-payload/new-kernel.bin
printf '\245' | dd of=build/system-test-payload/new-kernel.bin bs=1 seek=4194303 count=1 conv=notrunc 2>/dev/null
# B contains a small, valid same-version bundle for the anti-rollback check.
mkdir -p "$B/tiny" "$B/root/usr/share/system-test"
printf 'replay fixture\n' > "$B/tiny/fixture"
build/basepack "$B/tiny" "$B/tiny.img" "$SIGNING_SEED"
build/syspack create build/system-test-payload/new-kernel.bin "$B/tiny.img" "$B/root/usr/share/system-test/replay.swsys" --version 2 --seed "$SIGNING_SEED" --slot-bytes 4194304
printf 'SYSTEM-BASE-B\n' > "$B/root/etc/system-update-proof"
build/basepack "$B/root" "$B/base-b.img" "$SIGNING_SEED"
rm "$B/root/etc/system-update-proof" "$B/root/usr/share/system-test/replay.swsys"
build/syspack create build/system-test-payload/new-kernel.bin "$B/base-b.img" "$B/root/usr/share/system-test/update.swsys" --version 2 --seed "$SIGNING_SEED" --slot-bytes 4194304
build/basepack "$B/root" "$B/base-a.img" "$SIGNING_SEED"
cp "$B/base-a.img" "$B/esp/EFI/swift-os/base.img"
build/updatestore "$B/store.img" A "$B/base-a.img" "$B/base-a.img" --slot-bytes 134217728 --slot-a-version 1 --slot-b-version 1 --min-version 1
build/systemdisk "$B/system.img" "$B/esp" "$B/store.img" 1024
