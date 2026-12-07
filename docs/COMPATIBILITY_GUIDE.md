# SwiftOS Compatibility Guide

This guide describes what the current SwiftOS system is compatible with, what
requires a port, and what is intentionally outside the current product contract.
It is written for operators, application authors, and people evaluating whether
an existing workload can run on SwiftOS.

For a concise model of SwiftOS concepts and terminology before evaluating
compatibility, see [CONCEPTS.md](CONCEPTS.md).

SwiftOS is a modern, static, capability-aware operating system. Compatibility is
source-oriented: rebuild programs for the SwiftOS ABI, link statically, package
them into the immutable base image or a read-only package overlay, and design
runtime state around explicit capabilities and `/tmp` scratch storage.

## Compatibility Snapshot

| Area | Current support |
| --- | --- |
| CPU architecture | AArch64 only |
| Primary machine | QEMU `virt` |
| Firmware paths | Direct `-kernel` fallback and UEFI/AAVMF disk boot |
| VirtualBox ARM | Best-effort profile |
| Kernel ABI | SwiftOS POSIX-like syscall ABI, not Linux |
| Userland linking | Static only |
| Dynamic loader | Not present |
| Native Swift apps | Embedded Swift user programs through `userland/lib/swift_user.h` |
| C apps | Source ports through newlib and project-owned compatibility shims |
| Shell | Busybox `ash` for login by default; bash, zsh, and ncurses are opt-in builds (`INCLUDE_BASH=1`, `INCLUDE_ZSH=1`, `INCLUDE_NCURSES=1`) |
| Filesystem writes | `/tmp` tmpfs scratch plus the persistent `/data` datafs tier |
| Installed software | Immutable base image plus read-only package overlays and package-store activations |
| Networking | virtio-net, IPv4/IPv6 smoke, TCP, UDP, DNS, HTTP service smoke, TLS client smoke |
| Driver-service model | C5 supervisor, opaque device handle, and virtio-input discovery metadata smoke over endpoint IPC |
| Packages | Host-built `.swpkg`, read-only payload overlays, package-store activation, signed repository install, static-host ports fixture, and hosted-style HTTP repository URL smoke |
| Containers | No Docker/OCI compatibility |
| Linux binaries | Not supported |
| x86-64 binaries | Not supported |

For exact build variables and QEMU profiles, see
[CONFIGURATION_REFERENCE.md](CONFIGURATION_REFERENCE.md). For install and boot
profile selection, see [INSTALLATION_GUIDE.md](INSTALLATION_GUIDE.md). For
syscall details, see [API_REFERENCE.md](API_REFERENCE.md). For quick answers to
common compatibility questions, see [FAQ.md](FAQ.md).

## What Compatibility Means

SwiftOS does not try to run legacy binaries unchanged. A workload is considered
compatible when it can be:

1. Built for `aarch64-none-none-elf`.
2. Linked statically.
3. Run through the SwiftOS syscall ABI.
4. Given explicit process capabilities and handles.
5. Installed into the base image or a read-only package overlay.
6. Written so durable state is not assumed to live in a mutable root filesystem.

This keeps the trusted core small and makes compatibility testable. It also
means many Unix-like source programs can be ported, while Linux binary
compatibility is not a goal.

## Workload Compatibility Intake

Before starting a port, record the workload shape and the first proof you expect
to run. This keeps compatibility discussions grounded in current SwiftOS
behavior instead of assumptions from Linux, containers, or desktop operating
systems.

| Question | Compatible answer today | Evidence to collect |
| --- | --- | --- |
| Is the source available? | Yes, or the program is already written for SwiftOS | Upstream URL or local source path |
| What language/runtime is required? | Embedded Swift, small C/newlib port, or source-built static runtime | Build command and toolchain requirement |
| Can it link statically for AArch64? | Yes | Link command or current static-port blocker |
| Does it need dynamic loading or plugins? | No, or the design can remove them | List of disabled dynamic features |
| What files are installed? | Read-only base image files or `/usr` package payload files | Install manifest or package path list |
| What runtime state is written? | `/tmp` scratch, or `/data` for state that must survive reboot | State directory plan and reboot expectation |
| Does it need networking? | Works with `capNet` and QEMU virtio-net profiles | Guest command, host forwarding, and focused network test |
| Does it need durable databases or queues? | Use `/data`, which is `fsync`-durable; the filesystem does not journal, so the application must (as SQLite does) | `./tests/datafs_sqlite_test.sh`-style reboot proof |
| Does it need Linux `/proc`, `/sys`, ioctls, signals, or process groups? | No, or the dependency is removed or shimmed | Missing ABI list and proposed shim/test |
| Does it need device or driver access? | Only through C5 device grants: MMIO mapping for supervised userland drivers, no IRQ or DMA grants yet | C5 evidence or roadmap gap |
| How will it be delivered? | Base image, package overlay, package store, signed repository, or ports recipe | Matching package/build test |
| What proves success? | A focused QEMU test or host unit test plus user-facing docs | Test command and expected marker |

Minimal intake record:

```text
Workload:
  name:
  source:
  language/runtime:
  delivery path: base-image | package-overlay | package-store | signed-repository | ports recipe
  required capabilities: capFsRead | capTmpWrite | capNet | none
  installed files:
  runtime state:
  unsupported assumptions:
  first proof:
  current status: compatible | porting candidate | blocked by current limit
```

## Hardware And Platform Compatibility

### Supported Now

| Platform | Status | Notes |
| --- | --- | --- |
| QEMU `virt`, direct `-kernel` | Primary | Used by most development and acceptance tests |
| QEMU `virt`, UEFI/AAVMF disk | Primary boot path | Uses `build/swift-os.img` plus read-only base image |
| QEMU `virt`, virtio-net | Supported for network tests | Required for `httpd`, `llmd`, echo tools, DNS, and TLS smoke paths |
| QEMU `virt`, `-smp 4` | Acceptance-tested hardening profile | Covers CPU bring-up, per-CPU telemetry, and gated S5f run-any EL0 placement |
| QEMU `virt`, framebuffer/input | Smoke-tested | Used by graphical and busybox `vi` smoke paths |
| VirtualBox ARM | Best effort | Board profile exists; see [VIRTUALBOX.md](VIRTUALBOX.md) |
| ACPI-only ARM VM (Hetzner Cloud CAX topology: GICv3, PCIe ECAM, virtio-pci/scsi) | Deploy-tested | `make h5-acpi-test`, `make hetzner-deploy-test`; see [HETZNER_DEPLOYMENT.md](HETZNER_DEPLOYMENT.md) |

### Not Supported Now

| Platform | Status |
| --- | --- |
| x86-64 / amd64 | Not supported |
| Raspberry Pi boards | Not supported |
| PC BIOS boot | Not supported |
| Production SMP load balancing | Not a product contract yet; use current SMP tests for readiness only |
| Userland driver IRQ/DMA ownership | Not supported yet; C5h grants MMIO to a supervised userland driver and `/bin/inputd` owns the virtio-input queue, but IRQ and DMA windows are not granted |

Example primary boot:

```sh
make build base-image build/virt.dtb
make run
```

Example UEFI boot:

```sh
make disk base-image
make disk-run
```

Acceptance coverage: `./tests/boot_test.sh`, `./tests/uefi_boot_test.sh`,
`./tests/smp_boot_test.sh`.

## Application Compatibility

### Native Embedded Swift

Native SwiftOS user programs are the preferred application path.

Current contract:

- Use Embedded Swift.
- Do not import Foundation.
- Use the C bridge in `userland/lib/swift_user.h`.
- Export a C-callable `main`.
- Link statically with the SwiftOS userland startup objects.
- Stage the ELF into `/bin` through `make base-image` or into a package payload.

Minimal shape:

```swift
@_cdecl("main")
func main(_ argc: Int32,
          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
          _ envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32 {
    swiftos_puts("hello from SwiftOS\n")
    return 0
}
```

See [DEVELOPER_GUIDE.md](DEVELOPER_GUIDE.md) for the full workflow.

### C And newlib Source Ports

C programs can be ported at source level through:

- `userland/lib/syscall.h` for raw SwiftOS syscall helpers.
- `userland/lib/crt0_newlib.S` for newlib startup.
- `userland/lib/newlib_syscalls.c` for libc syscall glue.
- `userland/compat/` for POSIX-like compatibility declarations and stubs.

Use this path for small C utilities and selected compatibility software. It is
not glibc compatibility and not Linux syscall compatibility.

Build prerequisites:

```sh
make newlib
make busybox
```

### Busybox Compatibility

Busybox is present as `/bin/busybox` and is used as the login shell. It is a
bring-up and compatibility tool, not the long-term SwiftOS application model.

Useful current coverage:

```sh
/bin/busybox ash
/bin/busybox vi /tmp/note.txt
```

Acceptance coverage: `./tests/busybox_test.sh`, `./tests/vi_test.sh`.

### Linux Binaries

Linux ELF binaries do not run on SwiftOS.

Reasons:

- Syscall numbers and syscall semantics are SwiftOS-specific.
- There is no Linux dynamic loader.
- There is no glibc or musl userspace ABI contract.
- The security model is capabilities and handles, not Linux uid/capability
  inheritance.

Port the source instead. For new software, prefer native Embedded Swift.

## Runtime Compatibility

| Runtime | Current status | Guidance |
| --- | --- | --- |
| Embedded Swift user programs | Supported | Preferred path |
| Full Swift with Foundation | Not current | Avoid host-only APIs; use Embedded Swift |
| C/newlib | Supported for selected ports | Static source ports only |
| musl | Possible future option | Not the current libc path |
| Node.js | Opt-in runtime (Node 24.16, V8 lite mode) | `INCLUDE_NODE=1` stages `/bin/node`; proven by `make node-test`, `make node-http-test`, `make npm-test`, `make npm-install-test`; not shipped as a `.swpkg` |
| JVM | Long-horizon goal | Do not assume it works now |
| POSIX threads | newlib-compat pthread facade (create/join, mutexes, condvars, rwlocks, semaphores, barriers, TLS keys) | Proven by `make pthread-test` and `make threadsync-test`; see [PORTING_GUIDE.md](PORTING_GUIDE.md) |
| Dynamic languages needing files + sockets only | Porting candidate | Requires static runtime port and capability review |

The current AI-serving proof path is native Swift:

```sh
/bin/llm
/bin/llmd
```

`/bin/llm` keeps the small fp32 `stories260K` console inference path. `/bin/llmd`
defaults to the signed verified Q8_0 `stories15M` bundle under
`/models/stories15M` and can be started with explicit
`llmd [model.bin] [tokenizer.bin]` paths for supported checkpoint formats
without signed-bundle verification.

Acceptance coverage: `./tests/llm_run_test.sh`, `./tests/llm_serve_test.sh`.

## Filesystem And Data Compatibility

SwiftOS has a three-tier filesystem: the immutable base, RAM scratch, and persistent `/data`:

| Path | Source | Writable | Lifetime |
| --- | --- | --- | --- |
| `/bin` | Packed base image | No | Immutable until rebuilt |
| `/etc` | Packed base image | No | Immutable until rebuilt |
| `/www` | Packed base image | No | Immutable until rebuilt |
| `/models` | Packed base image | No | Immutable until rebuilt |
| `/sbin/nginx`, `/bin/sqlite3` | Packed base image | No | Immutable until rebuilt |
| `/tmp` | tmpfs | Yes, with `capTmpWrite` | Lost on reboot |
| `/data` | datafs on its own disk | Yes | Survives reboot (`fsync`-durable) |
| `/srv/models` | Signed read-only model disk | No | Present only with a model disk attached |
| `/usr/bin/pkghello` | Package overlay fixture | No | Present only with overlay attached |

Compatible applications should treat installed files as read-only, use `/tmp`
for runtime scratch, and keep state that must survive reboot under `/data`:

```sh
mkdir /tmp/app
echo ok >/tmp/app/status.txt
cat /tmp/app/status.txt
```

Not supported as current compatibility contracts:

- Persistent mutable root filesystem (the root stays immutable; only `/data` persists).
- ext2/ext4/FAT/UFS/ZFS mounting.
- journaling.
- fsck.
- POSIX ACLs.
- Extended attributes.
- User home directories with durable storage.

To change installed files, rebuild the base image:

```sh
make base-image
```

To add package overlay content, build and attach a payload image:

```sh
make package-fixture
make package-overlay-test
```

## Networking Compatibility

Socket programs require:

1. A QEMU virtio-net device.
2. A process with `capNet`.

For complete launch profiles, host forwarding, DNS, TCP/UDP, TLS, IPv6 smoke
paths, and troubleshooting, see [NETWORKING_GUIDE.md](NETWORKING_GUIDE.md).

Current user-visible network tools:

| Tool | Protocol | Purpose |
| --- | --- | --- |
| `/bin/httpd` | TCP 8080 | Static file server for `/www` |
| `/bin/llmd` | TCP 8080 | TinyStories inference over HTTP |
| `/bin/tcpecho` | TCP 5555 | One-shot TCP echo server |
| `/bin/udpecho` | UDP 5555 | One-shot UDP echo server |
| `/bin/tcpget` | TCP client | Guest-to-host TCP active open |
| `/bin/nslookup` | UDP DNS | A and AAAA lookup smoke |
| `/bin/tlsget` | TLS client | TLS 1.3 runtime smoke |

Example host forwarding for HTTP-style services:

```sh
qemu-system-aarch64 ... \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:8080-:8080 \
  -device virtio-net-device,netdev=n0
```

Then run one TCP 8080 service in the guest:

```sh
/bin/httpd
# or
/bin/llmd
```

`/bin/httpd` and `/bin/llmd` both bind guest TCP port 8080, so run one at a
time.

TLS note: `tlsget` verifies the server certificate chain by default against the
system trust store `/etc/ssl/cert.pem`; `--insecure` skips verification and is
for development only. See `./tests/tls_truststore_test.sh`.

Acceptance coverage: `./tests/httpd_test.sh`, `./tests/llm_serve_test.sh`,
`./tests/tcp_echo_test.sh`, `./tests/udp_echo_test.sh`,
`./tests/tcp_connect_test.sh`, `./tests/dns_test.sh`, `./tests/tls_test.sh`,
`./tests/ipv6_smoke_test.sh`, `./tests/ipv6_tcp_echo_test.sh`, and
`./tests/ipv6_udp_echo_test.sh`.

## Security And Identity Compatibility

SwiftOS exposes POSIX-like names where useful, but kernel authorization is not
Unix-root-centered.

Current identity source:

| File | Role |
| --- | --- |
| `base/etc/swos/passwd` | SwiftOS principal and capability source |
| `base/etc/passwd` | Compatibility view |
| `base/etc/group` | Compatibility view |

Seeded accounts:

| Account | Principal | Capability mask | Compatibility meaning |
| --- | ---: | ---: | --- |
| `root` | 1 | `0x3f` | Full seeded authority; not a Unix superuser contract |
| `user` | 2 | `0x0e` | Spawn, filesystem read, tmpfs write |
| `guest` | 3 | `0x02` | Spawn-only restricted account |

File owner and mode metadata are visible through `ls -l`, `chmod`, and `chown`,
but current access checks are capability-first. A port that assumes `uid == 0`
can override all filesystem and network policy must be adapted.

See [SECURITY_GUIDE.md](SECURITY_GUIDE.md) and
[CAPABILITIES.md](CAPABILITIES.md).

## Package And Distribution Compatibility

SwiftOS package compatibility is currently image-based, with a narrow local
target-side install path, a signed static HTTP repository fixture, and a local
static-host ports fixture for Lua, zlib, bzip2, zstd, xz, libarchive, ca-certificates, OpenSSL, pcre2, tzdata,
nginx, sqlite, and curl, plus a hosted-style HTTP repository URL smoke.

Supported now:

- Host `.swpkg` tool.
- Package manifests.
- Payload extraction.
- Read-only package payload image attachment at boot.
- Preseeded package-store image attachment at boot.
- Local target-side `pkg install FILE` into a writable package-store image.
- Target-side `pkg list` for active package-store records.
- Static signed HTTP repository fixture.
- Target-side `pkg update URL`, `pkg search`, `pkg info`, and
  `pkg install NAME` for packages present in a verified fixture catalog.
- Guest execution from attached package namespace, proven by `/usr/bin/pkghello`.
- Source-built Lua, zlib, bzip2, zstd, xz, libarchive, OpenSSL, pcre2, nginx, sqlite, curl, and rsync packages plus the ca-certificates/tzdata data packages
  published into one seed repository (14 packages; the seed install test installs 13, rsync has `make rsync-test`).
- Static-hostable repository root under `build/ports-static-host-root`, proven
  by `make package-static-host-repo-install-test`.
- Host-side hosted URL verification for a deployed static root.
- Target-side HTTP repository URLs with DNS hostnames, proven by
  `make package-static-host-dns-repo-install-test`.
- Target-side `pkg remove NAME`, which deactivates the package at next boot,
  proven by `make package-remove-test`.

Not supported now:

- Target-side upgrade, rollback, and history transactions.
- Public hosted package repositories and channel policy.
- Version-constraint solving beyond the current name-based fixture dependency
  path.
- RPM, DEB, APK, Homebrew, Nix, or OCI image compatibility.

Example:

```sh
make package-fixture
make package-overlay-test
make package-store-test
make package-local-install-test
make package-repo-install-test
make package-static-host-repo-install-test
make ports-hosted-url-verify-test
make package-static-host-dns-repo-install-test
```

For the complete package runbook, see [PACKAGE_GUIDE.md](PACKAGE_GUIDE.md). See
[PACKAGE_MANAGEMENT.md](PACKAGE_MANAGEMENT.md),
[SWPKG_FORMAT.md](SWPKG_FORMAT.md), [PKGSTORE_FORMAT.md](PKGSTORE_FORMAT.md),
and [PKGREPO_FORMAT.md](PKGREPO_FORMAT.md) for design and format details.

For a practical source-port workflow, see [PORTING_GUIDE.md](PORTING_GUIDE.md).

## Porting Decision Tree

Use this checklist before porting a program.

| Question | If yes | If no |
| --- | --- | --- |
| Is source code available? | Rebuild for SwiftOS | Binary-only software is not compatible |
| Can it link statically? | Continue | Remove dynamic-loader dependency first |
| Can it use the SwiftOS syscall surface or newlib shims? | Continue | Add or redesign the missing ABI path |
| Does it need persistent writable root? | Redesign state storage | Use base image plus `/tmp`, with durable state under `/data` |
| Does it need networking? | Run with `capNet` and virtio-net | It can run in non-network sessions |
| Does it need `fork` heavily? | Audit carefully | Prefer `spawn` or native process design |
| Does it assume Linux `/proc` or `/sys`? | Port or remove those assumptions | Continue |
| Does it require kernel modules? | Not compatible now | Continue |
| Does it need GPU/CUDA/ROCm? | Not compatible now | Continue |

## Porting Workflow

1. Start with the current docs map:

   ```sh
   less docs/DOCUMENTATION.md
   ```

2. Confirm the target build works:

   ```sh
   make tools-check
   make build
   ```

3. Choose the application path:

   - Native Embedded Swift: [DEVELOPER_GUIDE.md](DEVELOPER_GUIDE.md).
   - C/newlib source port: [DEVELOPER_GUIDE.md](DEVELOPER_GUIDE.md#c-programs-through-newlib).
   - Raw syscall C: [API_REFERENCE.md](API_REFERENCE.md).

4. Decide where files live:

   - Installed files: base image or package overlay.
   - Runtime scratch: `/tmp`.
   - Durable storage: not a current guest contract.

5. Decide capabilities:

   - File reads: `capFsRead`.
   - tmpfs writes: `capTmpWrite`.
   - networking: `capNet`.
   - process inspection: `capProcessInspect`.

6. Add an acceptance test that boots QEMU when the behavior depends on kernel,
   VFS, networking, process, or capability behavior.

7. Update user-facing docs and command references when the port becomes a
   shipped interface.

## Common Compatibility Questions

### Can I run a Linux static binary?

No. Static linking removes the dynamic loader dependency, but the binary still
uses the Linux syscall ABI. Rebuild the program for SwiftOS.

### Can I use `/tmp` like a normal writable filesystem?

Use it for scratch state only. It is RAM-backed and lost on reboot.

### Can a fully capable `root` process write `/etc`?

No. The base image is read-only by design. Change `/etc` by rebuilding the base
image.

### Can I run an HTTP service?

Yes, with a virtio-net boot profile and `capNet`. Current examples are
`/bin/httpd` and `/bin/llmd`.

### Can I run userland drivers?

Partly. C5h grants a supervised userland driver real MMIO authority through
`device_mmap`, and `/bin/inputd` (C5i/C5j) owns the virtio-input queue and feeds
keystrokes into the tty; it is a default boot service. NS2 runs a userland
virtio-net driver on a secondary NIC. IRQ endpoints and DMA windows are not
granted yet, and the main NIC, block devices, and TCP/IP stack stay in the
kernel. Proofs: `make c5-mmio-grant-test`, `make c5-userland-driver-test`,
`make c5-tty-inject-test`, `make ns2-net-driver-test`.

### Can I use TLS for production trust decisions?

For outbound clients, yes: `tlsget`, `/bin/acme`, and `swupdate` verify the
certificate chain, `CertificateVerify`, and the host name against the system
trust store `/etc/ssl/cert.pem` by default; `--insecure` is for development
only. See `./tests/tls_truststore_test.sh` and `./tests/tls_verify_test.sh`.

### Can I run Node.js or the JVM?

Node.js, yes, as an opt-in: `make base-image INCLUDE_NODE=1` stages Node 24.16
(V8 lite mode, no JIT) as `/bin/node`, and `make node-test`,
`make node-http-test`, `make npm-test`, and `make npm-install-test` prove it in
QEMU. It is not a `.swpkg` package yet. The JVM is a long-horizon goal; keep
ports from depending on choices that would block it later.

### Can I use Docker containers?

No. SwiftOS **Cells** are the native isolated execution domain (implemented, C6a–C6e:
per-cell accounting + resident-page cap, namespace-root confinement, handle-gated
spawn-into-cell, and teardown) — a capability composition over a per-process `CellId`
tag, not Docker / Linux-namespace / cgroup / overlayfs compatibility and not a
container daemon.

## Verification

Use the narrowest test that proves the compatibility path you changed.

| Path | Minimum verification |
| --- | --- |
| Native Swift user program | `make build base-image`, command-specific QEMU test |
| C/newlib user program | `make newlib`, `make build base-image`, relevant QEMU test |
| Base image content | `make base-image`, `./tests/vfs_disk_test.sh` |
| Package overlay/store/repository | `make package-overlay-test`; `make package-store-test`; `make package-repo-install-test`; `make package-static-host-repo-install-test`; `make package-static-host-dns-repo-install-test` |
| Login or capabilities | `./tests/console_login_test.sh`, `./tests/cap_enforce_test.sh` |
| Network service | Service-specific network test plus `./tests/virtio_net_test.sh` |
| Driver-service/device-authority smoke | `make c5-device-authority-test` |
| LLM serving | `./tests/llm_serve_test.sh` |
| UEFI boot | `UEFI_BOOT=disk ./tests/uefi_boot_test.sh` |
| SMP run-any placement | `make s5-run-any-placement-test` |

For broad release confidence, run:

```sh
make test
```

## Related Documents

- [GETTING_STARTED.md](GETTING_STARTED.md): first boot.
- [USER_GUIDE.md](USER_GUIDE.md): using the running guest.
- [COMMAND_REFERENCE.md](COMMAND_REFERENCE.md): command syntax and examples.
- [CONFIGURATION_REFERENCE.md](CONFIGURATION_REFERENCE.md): host and QEMU
  knobs.
- [DEVELOPER_GUIDE.md](DEVELOPER_GUIDE.md): writing and porting applications.
- [API_REFERENCE.md](API_REFERENCE.md): syscall and bridge ABI.
- [SECURITY_GUIDE.md](SECURITY_GUIDE.md): capability and handle model.
- [PACKAGE_MANAGEMENT.md](PACKAGE_MANAGEMENT.md): package ecosystem state.
