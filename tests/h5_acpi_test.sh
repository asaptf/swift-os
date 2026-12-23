#!/usr/bin/env bash
# h5_acpi_test.sh — H5 acceptance: the kernel derives its platform config from
# ACPI, with no device tree.
#
# Boots the GPT disk under UEFI on the Hetzner device model (GICv3, virtio over
# PCIe, ACPI firmware). The loader forwards the ACPI RSDP; the kernel walks
# RSDP→XSDT→MADT/MCFG/SPCR/FADT and derives the GIC (GICD/GICR), the PCIe ECAM,
# the console UART, the CPU topology, and the PSCI conduit — without an FDT. The
# proof is "M9 OK: hardware discovered from ACPI" (not "from device tree"),
# followed by the whole stack coming up on those ACPI-derived values: GICv3
# interrupts, the secondary CPU online via PSCI, a virtio-pci device (ECAM), and
# a DHCP lease over virtio-net-pci. RAM is sized from the loader's UEFI memory
# map: all 4 GiB, with the firmware's reserved parts kept out of the PMM.
#
# SMP_CPUS picks the CPU count (default 2, as on the Hetzner VM). One CPU is its
# own case: ACPI declares PSCI for the whole platform, so the boot CPU is in the
# PSCI mask even with no secondary to release, unlike in QEMU's device tree.

set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/host-tools.sh
source "$ROOT/scripts/host-tools.sh"
DISK_IMG="$ROOT/build/swift-os.img"
QEMU="${QEMU:-qemu-system-aarch64}"
CPUS="${SMP_CPUS:-2}"
[[ "$CPUS" =~ ^[1-8]$ ]] || { echo "FAIL: SMP_CPUS must be 1..8, got '$CPUS'" >&2; exit 2; }
AAVMF_CODE="$(host_aavmf_code)" || true

[[ -f "$AAVMF_CODE" ]] || { echo "FAIL: AAVMF firmware missing at $AAVMF_CODE" >&2; exit 2; }
[[ -f "$DISK_IMG" ]]   || { echo "FAIL: $DISK_IMG missing (run 'make disk' after 'make base-image')" >&2; exit 2; }

LOG="$(mktemp -t swiftos-h5.XXXXXX)"
PIDFILE="$(mktemp -t swiftos-h5-pid.XXXXXX)"
QP=""
stop_qemu() {
  if [[ -f "$PIDFILE" ]]; then
    local pid; pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    [[ -n "$pid" ]] && { kill "$pid" 2>/dev/null || true; sleep 0.2; kill -9 "$pid" 2>/dev/null || true; }
  fi
  [[ -n "$QP" ]] && wait "$QP" 2>/dev/null || true
}
trap 'stop_qemu; rm -f "$LOG" "$PIDFILE"' EXIT

# ACPI firmware (no acpi=off), GICv3, boot disk on virtio-scsi-pci, NIC + RNG on
# PCIe — exactly the Hetzner device model. No DTB is injected.
"$QEMU" -M virt,gic-version=3 -cpu max -m 4G -smp "$CPUS" -nographic -no-reboot \
  -pidfile "$PIDFILE" \
  -bios "$AAVMF_CODE" \
  -drive "file=$DISK_IMG,format=raw,if=none,id=hdd" \
  -device virtio-scsi-pci -device scsi-hd,drive=hdd \
  -device virtio-net-pci,netdev=n0 -netdev user,id=n0 \
  -device virtio-rng-pci \
  </dev/null >"$LOG" 2>&1 &
QP=$!

n=0
while (( n < 1200 )); do
  grep -qF "net-dhcp OK: lease" "$LOG" 2>/dev/null && break
  grep -qF "panic" "$LOG" 2>/dev/null && break
  grep -qF "M9 OK: hardware discovered from device tree" "$LOG" 2>/dev/null && break
  sleep 0.1; n=$((n + 1))
done
stop_qemu; QP=""

clean="$(sed 's/\r//' "$LOG")"
ok=1
chk() { grep -qF "$1" <<<"$clean" || { echo "FAIL: missing '$1'" >&2; ok=0; }; }
# Anchored at the end of the line, so detail=1 does not match detail=15.
chk_end() { grep -qE "$1\$" <<<"$clean" || { echo "FAIL: missing '$1'" >&2; ok=0; }; }
# Platform config came from ACPI, not a device tree.
chk "M9 OK: hardware discovered from ACPI"
grep -qF "M9 OK: hardware discovered from device tree" <<<"$clean" \
  && { echo "FAIL: kernel used the device tree, not ACPI" >&2; ok=0; }
# The exact device map ACPI yielded (GICD/GICR/UART/ECAM).
chk "M9 platform: ACPI gic 0x0000000008000000 redist 0x00000000080A0000 uart 0x0000000009000000 ecam 0x0000004010000000"
# The whole stack came up on the ACPI-derived config:
chk "M2 GIC: GICv3"                        # GIC from MADT → interrupts live
# CPU topology (MADT) + PSCI (FADT): every CPU found, in the PSCI mask, online.
chk_end "S0f OK: CPU topology ready detail=$CPUS"
chk_end "S0g OK: PSCI discovery ready detail=$(((1 << CPUS) - 1))"
chk_end "S1 OK: secondary CPUs online detail=$CPUS"
chk "H2 OK: virtio-pci"                    # ECAM (MCFG) → PCI enumeration
chk "net-dhcp OK: lease"                   # NIC over PCI → DHCP
# RAM came from the loader's UEFI memory map, not the 256 MiB default: the VM
# has 4 GiB at 0x4000_0000, so the run ends at 0x1_4000_0000 and the 3 GiB past
# the 1 GiB linear map go through the high-RAM window.
chk "RAM run 0x0000000040000000..0x0000000140000000, kernel RAM 4096 MiB"
chk "LM4 vm: high-RAM window mapped, 3 GiB above 0x8000_0000"
free_frames="$(sed -n 's/.*M4\.5 pmm: \([0-9]*\) free frames.*/\1/p' <<<"$clean" | head -1)"
# 4 GiB is 1,048,576 frames; the kernel image, PMM metadata, base image and
# firmware take a few tens of MiB.
if [[ -z "$free_frames" || "$free_frames" -lt 1000000 ]]; then
  echo "FAIL: PMM manages ${free_frames:-no} free frames, expected > 1000000 (≈ 4 GiB)" >&2; ok=0
fi

if [[ "$ok" -eq 1 ]]; then
  echo "PASS: $CPUS CPU(s), kernel derived GIC/ECAM/UART/CPU/PSCI from ACPI and booted the stack (no FDT)"
  grep -aF "M9 platform: ACPI" <<<"$clean" | head -1
  grep -aE "UEFI memory map|M4\.5 pmm|pmm: kept" <<<"$clean" | head -3
  exit 0
fi
echo "--- serial ---" >&2; grep -aiE 'M9|ACPI|M2 GIC|S0[fg] |S1 |H2 OK|net-dhcp|LM4|pmm|panic|FAR_EL1' <<<"$clean" | tail -40 >&2
exit 1
