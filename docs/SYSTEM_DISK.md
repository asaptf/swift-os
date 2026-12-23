<!-- SPDX-License-Identifier: Apache-2.0 -->
# Single-disk SwiftOS hosting installation

The Hetzner system disk is a modern **virtio-scsi PCI** device. Firmware-only
access to its ESP is insufficient: a running kernel must write that same disk
to install an OS update. The `system-disk` profile connects the existing signed
kernel/base A/B mechanism to this device and puts persistent data on a separate
GPT partition. An additional cloud Volume is not required.

## Layout

| Partition | Content | Update behavior |
| --- | --- | --- |
| 1: EFI System Partition, 256 MiB | UEFI loader, padded 4 MiB kernel A/B files, signed per-slot manifest, mutable boot selector, recovery base | Kernel update writes the inactive kernel and manifest entry before switching the selector |
| 2: SwiftOS base A/B | `SWOSBOOT` manifest + two signed base images; default capacity 128 MiB per slot | New read-only files are staged into the inactive base slot; base follows the kernel slot actually booted |
| 3: SwiftOS data | `SWDATAFS`, mounted at `/data`; 1 GiB by default | Preserved across OS updates and rollback |

Private GPT type GUIDs are `53574F53-424F-4F54-8000-000000000001` for the
base store and `53574F53-424F-4F54-8000-000000000002` for datafs. The kernel
validates the primary GPT header/table CRCs, entry bounds, and overlapping
partitions before exposing these views. The block layer maintains one physical
queue state while applying partition-relative bounds and offsets to each view.
Existing whole-disk virtio-blk layouts remain supported.

The SCSI transport supports one modern PCI controller and target IDs 0–255.
REPORT LUNS discovers ordinary 14-bit LUN addresses (up to 511 entries per target
in a bounded 4 KiB response); INQUIRY filters out CD-ROMs and other non-disk
devices. Only 512-byte logical sectors are supported. Hetzner exposes the
CD-ROM at target 0 / LUN 0 and the system disk at target 0 / LUN 1. The driver
uses READ/WRITE(16) and SYNCHRONIZE CACHE(10), with no hotplug. Wire layouts were checked against QEMU's
[virtio-scsi definitions](https://github.com/qemu/qemu/blob/master/include/standard-headers/linux/virtio_scsi.h)
and [device implementation](https://github.com/qemu/qemu/blob/master/hw/scsi/virtio-scsi.c).

### When the disk stops answering

Each request has 10 seconds to complete. After that the driver resets the
controller, waits until the device confirms the reset (from then on it no longer
owns the DMA buffers), rebuilds the queues and sends the same request again, up
to 5 times. A host storage stall of up to about a minute therefore delays
requests but fails none. The caller never sees the timeout, so an interrupted
`write` or `fsync` returns only once the device has completed it. Requests are
polled with the VFS lock held: file access stops for the whole machine during a
stall.

If the disk still does not answer, or the controller does not come back from a
reset, the kernel prints `panic: virtio-scsi: ...` and reboots after the usual
90-second countdown. It does not return I/O errors, because the base image,
`/data` and the update store are all on this disk: a server without it still
accepts connections but cannot serve a page or start a program. An error the disk
itself reports (bad sector, rejected command) is still returned as an I/O error.

## Build and retain signing material

Use the normal pinned toolchain and build newlib/busybox first. Retain the image
signing seed **outside disposable build directories**: future bundles must be
signed by the key trusted by the installed loader, kernel, and userland. Keep
operator SSH identity, SSH host seed, TLS private key, and site-signing seed out
of Git and public artifacts. Images containing production secrets are private.

```sh
make newlib busybox
make system-disk BASE_PROFILE=prod SYSTEM_DATA_MIB=1024
```

Output: `build/swift-os-system.img`. The host Swift `systemdisk` builder uses
`sgdisk` and `mtools`; no mounts or privileged host writes are needed. The
builder itself refuses device paths and existing output files. The Make target
replaces only its generated image. `SYSTEM_BASE_SLOT_BYTES` reserves room for
future base growth; setting it does not increase the current 96 MiB SWSYS
client download limit or the fixed 4 MiB kernel-slot limit.

Do not ship the default fixture SSH keys, demo password database, or self-signed
nginx certificate. Stage the operator's authorized key and stable host seed via
the existing Make overrides. The production profile locks password login.

## Installation and updates

The one-time Rescue migration must first preserve the old disk and its hash.
Test the candidate on the actual virtio-scsi topology before replacing the disk.
The initial image already contains both kernel/base slots, so no later provider
Rebuild is part of the ordinary update workflow. Rescue remains a recovery tool,
not a promise that firmware or severe storage failures can repair themselves.

Create a versioned signed update with the same installed image-signing key:

```sh
build/syspack create build/kernel.bin build/base.img build/release.swsys \
  --version 2 --seed /private/path/image-signing.seed --slot-bytes 4194304
```

On SwiftOS, fetch a bundle from an HTTPS endpoint trusted by its CA store:

```sh
swupdate os https://updates.example/release.swsys
reboot
# Verify SSH/HTTPS and application health after the trial boot.
swupdate confirm
```

The local-file equivalent is `swupdate os-apply-local PATH`. A full bundle can
exceed datafs's 4 MiB per-file limit; for those, fetch over HTTPS or copy the
bundle in parts and run `swupdate os-apply-parts PART...` (up to 32 parts of at
most 4 MiB each, 96 MiB in total), which reassembles the parts in memory and
verifies the whole bundle before staging. See
[AUTOMATIC_TLS.md](AUTOMATIC_TLS.md#shipping-an-os-update) for the SSH transport
details. The client verifies the bundle before staging and
the kernel independently verifies slot content/signatures. Both halves are
staged before the single ESP selector changes. Three unconfirmed boot attempts
cause the loader to select the fallback kernel; the base follows that slot.
Confirmation raises the anti-rollback floor. Keep monotonically increasing
release versions; replaying the confirmed version is rejected.

Only kernel and signed base content are updated by SWSYS. The EFI loader itself
is not updated by this command. `/data`, including site content and credentials,
is deliberately not rolled back with the OS.

## Persistent HTTPS credentials

The production nginx config reads `/data/tls/current/server.crt` and
`server.key`. Before services start, `swupdate seed` copies the initial baked
pair into a staging directory, restricts the private key, flushes, and renames
the directory into place. Subsequent boots/OS updates retain the existing pair.
Renewals can therefore replace the pair on `/data` and reload nginx without
rebuilding the base image. The production profile schedules native renewal
inside SwiftOS; see [AUTOMATIC_TLS.md](AUTOMATIC_TLS.md). A Certbot timer in
temporary Rescue Linux is not used.

New hosting data volumes reserve 1,024 inodes (files and directories). Existing
volumes retain the inode count recorded in their superblock, including the older
256-inode layout; updating the OS never expands or reformats an existing volume.
Tiny volumes retain 256 inodes. The approximately 4 MiB per-file limit and lack
of a filesystem journal still apply. Initial site seeding publishes its directory
only after the complete copy has been flushed.

Permission changes made with `chmod` write through to datafs inode metadata;
`fsync` or `sync` makes those changes durable. The two-boot
`tests/datafs_test.sh` checks retained file contents and modes 0600/0700.

## Acceptance

`make system-disk-test BASE_PROFILE=prod` builds isolated fixtures and runs the
normal two-CPU scenario. `SMP_CPUS=4 tests/system_disk_test.sh` and
`TEST_ROLLBACK=1 tests/system_disk_test.sh` reuse those fixtures.

`tests/system_disk_builder_test.sh` checks reserved slot offsets, invalid slot
sizes, and refusal to overwrite an existing output.
`tests/gpt_test.swift` tests CRC rejection, geometry, malformed entry counts,
out-of-range LBAs, and overlapping partitions. `tests/system_disk_test.sh`
uses a **single virtio-scsi system disk behind multifunction root-port function 5 at LUN 1**, with an
empty CD-ROM at LUN 0 matching the live Hetzner topology, and its signed
update fixture in the initial read-only base: it writes and fsyncs guest data, installs a distinct
signed kernel/base, reboots into B, verifies exact installed kernel bytes and
new base content, confirms, rejects version replay, and reboots again.
`TEST_ROLLBACK=1` instead exhausts trial boots and verifies coordinated rollback
with `/data` retained. The normal probe creates 300 files to cross the old inode
limit. `TEST_LEGACY=1` starts with an empty historical 256-inode volume and checks
that the same OS update preserves its layout and files. Evidence is retained under `build/system-disk-test-*`.

`make virtio-scsi-recovery-test` boots the same kind of disk with the HTTPS site
running and throttles it from the QEMU monitor: writes for longer than the
request timeout, then all I/O for good. The first stall must be survived without a reboot,
including a write that was in progress; the second must panic, reboot and serve
the site again.

The single-CPU UEFI test uses the FDT path because the pre-existing ACPI PSCI
self-test requires multiple CPUs:

```sh
SMP_CPUS=1 QEMU_MACHINE=virt,acpi=off,gic-version=2 tests/system_disk_test.sh
```

The 2026-10-31 candidate passed the full update/confirm/replay flow on 1, 2,
and 4 CPUs, the three-trial rollback flow, the historical 256-inode volume
flow, and two production-profile boots serving the real static site over
verified HTTPS with credentials retained on a 32 GiB data partition.

Live Hetzner validation also passed discovery on PCI bus 6 / target 0 / LUN 1,
initial persistent site/TLS seeding, trusted HTTPS `/try`, kernel/base
confirmation from SwiftOS, and a subsequent reboot with HTTPS and TLS files
available again. Narrow PCI config fields are extracted from aligned dwords:
the previous byte-read traversal skipped root-port functions 1–7 on this host.
