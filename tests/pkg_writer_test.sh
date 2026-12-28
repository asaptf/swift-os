#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# pkg_writer_test.sh — the package store has one writer at a time.
#
# Runs /bin/pkgwriterprobe (see userland/pkgwriterprobe.swift) on a copy of the empty
# package store: a second writer is turned away while an install is in progress, and the
# store is free again when the first one gives up or is killed.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/guest_shell.sh
source "$ROOT/tests/lib/guest_shell.sh"

EMPTY_STORE="$ROOT/build/pkgstore-empty.img"
[[ -f "$EMPTY_STORE" ]] || { echo "FAIL: $EMPTY_STORE missing (make pkg-writer-test)" >&2; exit 2; }

guest_boot \
  -drive "file=$EMPTY_STORE,format=raw,if=none,id=swpkgstore,snapshot=on" \
  -device virtio-blk-device,drive=swpkgstore
guest_login root
guest_run pkgwriterprobe
guest_expect "pkgwriterprobe: OK"
guest_pass "one writer at a time, and a killed one lets go"
