#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# smp_boot_test.sh — boots on SMP_CPUS processors and runs the self-tests of
# kernel/selftest: processes and threads on every CPU, resource churn on all of them at
# once, no lost memory, no orphan left behind, clean kernel tables afterwards.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib/timeouts.sh
source "$ROOT/tests/lib/timeouts.sh"
# shellcheck source=tests/lib/bootargs.sh
source "$ROOT/tests/lib/bootargs.sh"
KERNEL="$ROOT/build/kernel.elf"
DISK="$ROOT/build/base.img"
QEMU="${QEMU:-qemu-system-aarch64}"
SMP_CPUS="${SMP_CPUS:-4}"

if [[ ! "$SMP_CPUS" =~ ^[1-8]$ ]]; then
  echo "FAIL: SMP_CPUS must be 1 to 8, got '$SMP_CPUS'." >&2
  exit 2
fi
for file in "$KERNEL" "$DISK"; do
  [[ -f "$file" ]] || { echo "FAIL: $file missing (make build base-image)" >&2; exit 2; }
done

# A log line shows its detail value only when it is not 0.
detail() { (( $1 == 0 )) || echo " detail=$1"; }

expected_lines() {
  local cpu psci=$(( SMP_CPUS == 1 ? 0 : (1 << SMP_CPUS) - 1 ))
  echo "[I] smp: S0g OK: PSCI discovery ready$(detail "$psci")"
  for (( cpu = 0; cpu < SMP_CPUS; cpu++ )); do
    echo "[I] smp: S1 CPU online$(detail "$cpu")"
    echo "[I] smp: S2a OK: per-CPU timer heartbeat ready detail=$((cpu + 1))"
  done
  cat <<LINES
[I] platform: M9 OK: hardware discovered from device tree
[I] smp: S0 OK: foundations ready
[I] smp: S0b OK: atomics and barriers ready
[I] smp: S0d OK: per-CPU state ready
[I] smp: S0e OK: secondary park mailbox ready
[I] smp: S0f OK: CPU topology ready detail=$SMP_CPUS
[I] smp: S1 OK: secondary CPUs online detail=$SMP_CPUS
[I] smp: S2a OK: scheduler boundary held detail=$SMP_CPUS
[I] smp: S2a OK: scheduler owner ready
[I] smp: S2b OK: process scheduler context scaffold ready
[I] smp: S2c OK: kernel scheduler owner ready
[I] smp: S2d OK: process run queue scaffold ready
[I] smp: S2e OK: dormant process scheduler CPUs published
[I] smp: S2f OK: process dispatch telemetry ready
[I] smp: S2h OK: secondary EL0 gate ready
[I] smp: S3a OK: address-space CPU mask scaffold ready
[I] smp: S3b OK: GIC SGI IPI substrate ready
[I] smp: S3c OK: TLB shootdown IPI scaffold ready
[I] smp: S3d OK: address-space TLB flush facade ready
[I] smp: S4a OK: PMM lock boundary ready
[I] smp: S4b OK: VFS lock boundary ready
[I] smp: S4c OK: kernel heap lock boundary ready
[I] smp: S4d OK: package-store lock boundary ready
[I] smp: S4e OK: network lock boundary ready
[I] smp: S5a OK: per-CPU utilization counters ready
[I] smp: S5g OK: default multi-CPU EL0 placement enabled detail=$SMP_CPUS
[I] selftest: kernel threads took turns
[I] selftest: kernel threads ran on CPU 0 only
[I] selftest: every CPU runs processes detail=$SMP_CPUS
[I] selftest: two busy processes shared CPU 0
[I] selftest: processes ran on the CPUs they were placed on detail=$SMP_CPUS
[I] selftest: threads ran on every CPU detail=$SMP_CPUS
[I] selftest: resource churn on every CPU passed detail=$SMP_CPUS
[I] selftest: resource churn gave every page frame back
[I] selftest: reclaim OK: no frame leak across fork/exec/exit/reap
[I] selftest: reclaim OK: no kernel heap leak across fork/exec/exit/reap
[I] selftest: every parent left an orphan
[I] selftest: orphan-reap OK: no zombie slot leak across orphan churn
[I] selftest: process tables are clean
[I] selftest: futex wait table is empty
[I] selftest: page allocator is sound
[I] selftest: kernel heap is sound
[I] selftest: file tables are sound
[I] selftest: package store is sound
[I] selftest: network tables are sound
LINES
}

LOG="$(mktemp -t swiftos-smp-boot.XXXXXX)"
DTB="$(mktemp -t swiftos-smp-boot.XXXXXX.dtb)"
SELFTEST_DTB="$(mktemp -t swiftos-smp-boot-selftest.XXXXXX.dtb)"
QEMU_PID=""
cleanup() {
  if [[ -n "$QEMU_PID" ]]; then
    kill -9 "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -f "$LOG" "$DTB" "$SELFTEST_DTB"
}
trap cleanup EXIT

if [[ -n "${SMP_DTB:-}" ]]; then
  cp "$SMP_DTB" "$DTB"
else
  "$QEMU" -M "virt,dumpdtb=$DTB" -cpu cortex-a72 -smp "$SMP_CPUS" -m 256M -nographic >/dev/null 2>&1
fi
bake_selftest_dtb "$DTB" "$SELFTEST_DTB" || exit 2

"$QEMU" -M virt -cpu cortex-a72 -smp "$SMP_CPUS" -m 256M -nographic -no-reboot \
  -device "loader,file=$SELFTEST_DTB,addr=0x4FF00000,force-raw=on" \
  -global virtio-mmio.force-legacy=false \
  -drive "file=$DISK,format=raw,if=none,id=swosbase,readonly=on" \
  -device virtio-blk-device,drive=swosbase \
  -kernel "$KERNEL" </dev/null >"$LOG" 2>&1 &
QEMU_PID=$!

# The tty prompt comes after the last self-test.
for (( i = 0; i < DEMO_BOOT_TIMEOUT * 10; i++ )); do
  grep -qaE "panic:|M7 tty: type a line then Enter" "$LOG" && break
  kill -0 "$QEMU_PID" 2>/dev/null || break
  sleep 0.1
done

ok=1
if grep -qa "panic:" "$LOG"; then
  echo "FAIL: the kernel panicked" >&2
  ok=0
elif ! grep -qaF "M7 tty: type a line then Enter" "$LOG"; then
  echo "FAIL: the self-tests did not finish in ${DEMO_BOOT_TIMEOUT}s" >&2
  ok=0
fi
# The exit status of an orphan is lost, so its complaint is the only sign.
if grep -qaF "orphandemo: endpoint_create failed" "$LOG"; then
  echo "FAIL: orphandemo could not create an endpoint" >&2
  ok=0
fi
while IFS= read -r line; do
  grep -qaF -- "$line" "$LOG" || { echo "FAIL: missing: $line" >&2; ok=0; }
done < <(expected_lines)

if (( ok )); then
  echo "PASS: kernel self-tests on $SMP_CPUS CPU(s)"
  exit 0
fi
echo "--- serial log ---" >&2
cat -v "$LOG" >&2
exit 1
