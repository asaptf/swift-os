#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# selftest_kernel_test.sh — the self-tests are in build/kernel-selftest.elf and in no
# kernel that ships. Looks for every sentence that kernel/selftest/ prints.
set -euo pipefail

cd "$(dirname "$0")/.."
SHIPPED=build/kernel.elf
SELFTEST=build/kernel-selftest.elf
for file in "$SHIPPED" "$SELFTEST"; do
  [[ -f "$file" ]] || { echo "FAIL: $file missing (make build selftest-kernel)" >&2; exit 2; }
done

ok=1
count=0
while IFS= read -r text; do
  count=$((count + 1))
  grep -aqF -- "$text" "$SELFTEST" || { echo "FAIL: not in $SELFTEST: $text" >&2; ok=0; }
  if grep -aqF -- "$text" "$SHIPPED"; then
    echo "FAIL: in $SHIPPED: $text" >&2
    ok=0
  fi
done < <(grep -hoE '"[^"]*"' kernel/selftest/*.swift | tr -d '"' | grep -E '^[^\\]{16,}$' | grep ' ' | sort -u)

(( count >= 20 )) || { echo "FAIL: found only $count sentences in kernel/selftest/" >&2; ok=0; }
(( ok )) || exit 1
echo "PASS: $SHIPPED contains none of the $count self-test messages"
