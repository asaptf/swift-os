#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# multisector_test.sh — U1f-2a acceptance: the virtio-blk driver now serves every
# base-image read through multi-sector requests (blkDoMulti / virtioBlkReadRange),
# moving whole runs of sectors per virtio request instead of one at a time.
#
# This is exercised end-to-end, not by a synthetic probe: with a multi-sector
# read path backing the read-only base, a SINGLE wrong byte anywhere fails one of
# the image's cryptographic checks, so a clean boot proves byte-exact transfers
# across read sizes that span chunk boundaries:
#   - the signed [header|entries|strings] region (Ed25519)  -> "signature verified"
#   - a small payload file (/etc/motd, < 1 sector)          -> motd content
#   - busybox.elf (~1.1 MB ≈ 18 of the 64 KiB multi-sector chunks), loaded by
#     execResolve via virtioBlkReadRange in one call: the ash shell only launches
#     if that large, multi-chunk read is byte-exact -> "console-login: shell ready"
#
# A regression in the multi-sector logic (off-by-one sector count, chunk-boundary
# copy slip, capacity clamp) corrupts one of these.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

guest_boot
guest_login root    # loads busybox.elf
guest_expect \
  "base image signature verified (ed25519)" \
  "read-only base mounted from disk"

guest_run 'cat /etc/motd'
guest_expect "Welcome to swift-os."

guest_status /bin/hello    # a small ELF; it exits with 7
[[ "$GUEST_STATUS" == 7 ]] || guest_fail "/bin/hello exited with status $GUEST_STATUS, not 7"

guest_pass "multi-sector virtio-blk: signed metadata, payload files and a ~1.1 MB busybox ELF read byte-exact"
