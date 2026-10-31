#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Host-side reservation/bounds checks; operates only inside a fresh temp folder.
set -euo pipefail
cd "$(dirname "$0")/.."
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
printf 'slot A' > "$W/a"
printf 'slot B with growth' > "$W/b"
build/updatestore "$W/store.img" A "$W/a" "$W/b" --slot-bytes 1048576 > "$W/build.log"
[[ $(wc -c < "$W/store.img") -eq 2101248 ]]
dd if="$W/store.img" of="$W/read-a" bs=1 skip=4096 count=6 2>/dev/null
cmp "$W/a" "$W/read-a"
dd if="$W/store.img" of="$W/read-b" bs=1 skip=1052672 count=18 2>/dev/null
cmp "$W/b" "$W/read-b"
for size in 1 513 536871424; do
 if build/updatestore "$W/bad.img" A "$W/a" "$W/b" --slot-bytes "$size" > "$W/reject.log" 2>&1; then
  echo "FAIL: accepted invalid reservation $size"; exit 1
 fi
done
# Existing paths must be rejected before the builder opens/writes anything.
printf 'keep this file' > "$W/existing.img"
cp "$W/existing.img" "$W/expected"
if build/systemdisk "$W/existing.img" "$W/no-esp" "$W/store.img" 1024 > "$W/reject.log" 2>&1; then
 echo 'FAIL: builder accepted an existing output'; exit 1
fi
cmp "$W/existing.img" "$W/expected"
echo 'PASS: reserved slot offsets, invalid sizes, existing output preserved'
