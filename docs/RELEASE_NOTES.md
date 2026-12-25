# SwiftOS Release Notes

These release notes describe the current checked-in SwiftOS snapshot. SwiftOS
does not yet publish stable external version numbers; use `git log -1 --oneline`
to identify the exact revision you are running.

SwiftOS is currently a QEMU-first AArch64 operating system with a native
Embedded Swift kernel and static userland. It is aimed at application and AI
hosting, with embedded/appliance deployment as a co-primary profile. Desktop use
is not excluded, but the current product surface is serial-first and
service-oriented.

## Snapshot Summary

| Area | Current state |
| --- | --- |
| Primary target | `qemu-system-aarch64 -M virt`; a Hetzner Cloud ARM VM (ACPI, GICv3, virtio-pci) through the `hetzner-*` profile |
| Boot paths | UEFI/GPT disk through AAVMF and direct `-kernel` fallback |
| Console | PL011 serial through QEMU `-nographic` |
| Filesystem | Read-only packed base image, RAM-backed `/tmp`, and a persistent `fsync`-durable `/data` disk |
| Userland | Static native SwiftOS programs plus busybox shell compatibility |
| ABI | SwiftOS POSIX-like syscall surface, not the Linux ABI |
| Security | Principal/session/capability context plus per-handle rights |
| Networking | virtio-net, TCP/UDP/DNS, IPv6, static HTTP server, nginx with TLS, sshd with exec, PTY shell, and SFTP, LLM serving |
| Packages | Host-built `.swpkg` artifacts, read-only package payload overlays, package-store activation, local and signed-repository installs, plus the fourteen-package seed ports repository fixture |
| AI hosting | Local inference (TinyStories, TinyLlama, GGUF Q4_K_M) and the `llmd` HTTP serving daemon with verified model bundles |
| Driver services | The virtio-input driver runs as a supervised, restartable userland service with a mapped MMIO grant (C5h–C5j); a userland virtio-net service does TX/RX on a secondary NIC (NS1–NS3). IRQ and DMA grants do not exist yet; the main NIC, block, and TCP/IP stack stay in the kernel |

## Use These Notes By Role

Treat these release notes as the product snapshot for the checked-in tree. They
summarize what can be demonstrated today, then point to the guide that contains
the exact command and evidence requirement.

| Role | Read For | Then Verify With |
| --- | --- | --- |
| First-time evaluator | Current product shape, supported boot targets, and known limits | [Getting Started](GETTING_STARTED.md) plus `./tests/boot_test.sh` |
| Release owner | Candidate scope, package/model/update status, and rollback boundaries | [Deployment Guide](DEPLOYMENT_GUIDE.md), [Update And Rollback Guide](UPDATE_GUIDE.md), and the validation matrix below |
| Application or package developer | Current ABI, static linking, package fixtures, and source-port state | [Developer Guide](DEVELOPER_GUIDE.md), [API Reference](API_REFERENCE.md), and [Package Guide](PACKAGE_GUIDE.md) |
| Operations or support engineer | User-visible commands, networking/services, evidence, and failure limits | [Operations Guide](OPERATIONS_GUIDE.md), [Troubleshooting](TROUBLESHOOTING.md), and [Support Guide](SUPPORT_GUIDE.md) |
| Security reviewer | Capability, handle, package, and driver-service guarantees versus gaps | [Security Guide](SECURITY_GUIDE.md), [Capabilities](CAPABILITIES.md), and [Risk Remediation Roadmap](RISK_REMEDIATION_ROADMAP.md) |

## Highlights

### Boot And Platform

- Boots at EL1 on AArch64 under QEMU `virt`.
- Reads the boot device tree for platform constants instead of relying only on
  hardcoded board addresses.
- Supports the primary UEFI/GPT disk image flow and a direct `-kernel` fallback.
- Mounts the immutable base image from virtio-blk.
- Keeps VirtualBox ARM notes as a best-effort hardware-adjacent path.
- Runs SMP: with `-smp N`, EL0 processes and threads are placed on any online
  CPU by default (S5g). S5a per-CPU utilization shows in `/bin/top`. `make run`
  still boots one CPU unless asked for more.

### User Experience

- Starts `/bin/console-login` on the serial console.
- Seeds three accounts: `root`, `user`, and `guest`.
- Provides a busybox `ash` shell for interactive use.
- Ships native SwiftOS tools for common workflows: `ls`, `cat`, `echo`, `pwd`,
  `ps`, `top`, `id`, `mkdir`, `rmdir`, `rm`, `mv`, `chmod`, `chown`, `head`,
  `touch`, `wc`, `date`, `calc`, `kv`, and more.
- `/bin/top` can render process/resource snapshots, aggregate CPU busy/idle,
  and per-CPU busy percentages under SMP test profiles.
- Uses `/tmp` as writable scratch storage. `/tmp` is RAM-backed and cleared on
  reboot. Persistent state goes on `/data`.

### Security And Isolation

- Runs EL0 user programs in separate address spaces.
- Tracks a principal, session, and capability mask per process.
- Enforces current filesystem and networking authorities through capability
  checks such as `capFsRead`, `capTmpWrite`, `capProcessInspect`, and `capNet`.
- Carries rights on handles and supports explicit handle inheritance with
  `spawn_handles`.
- Provides filesystem confinement through `confine(path)`.

### Filesystem And Packages

- Builds `build/base.img` from `base/` plus staged `/bin` programs and model
  bundle files.
- Keeps the base filesystem read-only by design.
- Provides tmpfs mutation under `/tmp` for scratch, and a persistent datafs at
  `/data` with `fsync` durability (backs SQLite, the site docroot, and the
  password overlay).
- Builds sample `.swpkg` artifacts, read-only package payload overlays, and a
  preseeded package-store image.
- Provides a narrow local target-side `pkg install FILE`, `pkg list`,
  `pkg info`, `pkg files`, and next-boot `pkg remove NAME` path.
- Provides signed HTTP repository fixture install with `pkg repo set`,
  `pkg update [URL]`, `pkg search`, `pkg info`, dependency resolution by package
  name, and `pkg install NAME`; the QEMU acceptance path rejects expired
  catalogs, incompatible catalogs, and package SHA-256 mismatches.
- Provides maintainer-side ports scaffolding: `ports/catalog.json`, checked
  Lua, zlib, bzip2, zstd, xz, libarchive, ca-certificates, OpenSSL, pcre2, curl, rsync, tzdata, nginx, and sqlite recipes,
  `swport catalog validate/list/inspect`, and `swport recipe` commands for
  `validate`, `manifest`, `fetch`, `package`, and `repo-fixture`.
- Cross-builds real static AArch64 `lua` and `luac` binaries against the local
  newlib sysroot and publishes them into a signed local repository fixture with
  `make ports-lua-repo-fixture`.
- Installs real Lua from the signed local repository fixture inside QEMU and
  runs `lua -v` plus a small expression smoke with
  `make package-lua-repo-install-test`.
- Publishes Lua, zlib, bzip2, zstd, xz, libarchive, ca-certificates, OpenSSL, pcre2, curl, rsync, tzdata, nginx, and sqlite
  into one signed local seed
  repository (rsync is installed by its own `make rsync-test`) and verifies `pkg install lua`, `pkg install zlib`,
  `pkg install bzip2`, `pkg install zstd`, `pkg install xz`,
  `pkg install libarchive`,
  `pkg install ca-certificates`, `pkg install openssl`, `pkg install pcre2`, `pkg install tzdata`,
  `pkg install curl`, `pkg install nginx`, and `pkg install sqlite`, Lua smoke commands,
  `minigzip`, bzip2, zstd, and xz round trips, `bsdtar` tar create/list smoke,
  the CA bundle marker, OpenSSL version/digest/marker checks, a
  `pcre2grep` regex match, curl HTTP fetch, the tzdata zoneinfo marker, nginx version/marker
  smoke, and a SQLite in-memory query with
  `make package-ports-seed-repo-install-test`.
- Publishes that seed into a static-hostable web root with `hosted-repo.json`,
  `repo-root.pub`, and SHA-256 sidecar checks, then verifies Lua, zlib, bzip2,
  zstd, xz, libarchive, ca-certificates, OpenSSL, pcre2, curl, tzdata, nginx, and sqlite install from that
  hosted layout with `make package-static-host-repo-install-test`.
- Verifies hosted static-root URLs from the host and proves target-side install
  from a DNS-resolved HTTP repository hostname with
  `make package-static-host-dns-repo-install-test`.
- Does not yet provide public hosted package channels, version-constraint
  solving, broad source-port coverage, live package unmount, upgrade, or
  rollback. Repository installs already stream payloads into the store.

### Networking And Services

- Exposes capability-gated socket syscalls for UDP, TCP, DNS resolution, and
  polling.
- Ships `/bin/httpd` for static files under `/www`.
- Ships `/bin/tcpecho`, `/bin/udpecho`, `/bin/tcpget`, and `/bin/nslookup` for
  network validation.
- Ships `/bin/tlsget` as a TLS 1.3 client. It verifies the server chain,
  CertificateVerify, SAN, and validity against `/etc/ssl/cert.pem` by default;
  `--insecure` turns that off for test servers.
- `/bin/httpd` and `/bin/llmd` both bind guest TCP port 8080, so run one at a
  time.

### AI Hosting

- `/bin/llm` runs a local TinyStories completion from the small `stories260K`
  model.
- `/bin/llmd` serves TinyStories completions over HTTP on TCP 8080.
- The default server resolves the verified bundle rooted at
  `/models/stories15M`.
- Bundle generations use
  `/models/stories15M/<generation>/{manifest.toml,model.bin,tokenizer.bin}`.
- The loader tries numeric generations newest-first, verifies manifest size and
  SHA-256 entries, rejects bad generations, and serves the newest verified one.
- The checked-in image deliberately includes a corrupt generation 2 and a valid
  generation 1 to prove fallback behavior in every serving test.

## Verification

Common gates:

```sh
make build
make base-image
make test
```

Focused gates:

```sh
./tests/boot_test.sh
./tests/console_login_test.sh
./tests/httpd_test.sh
./tests/package_overlay_test.sh
./tests/pkg_store_boot_test.sh
./tests/pkg_local_install_test.sh
make package-repo-install-test
make ports-catalog-test
make ports-recipe-test
make ports-lua-repo-fixture
make package-lua-repo-install-test
make ports-zlib-repo-fixture
make ports-seed-repo-fixture
make package-ports-seed-repo-install-test
make ports-static-host-publish
make package-static-host-repo-install-test
make ports-hosted-url-verify-test
make package-static-host-dns-repo-install-test
make smp-cpu-utilization-test
make s5-el0-fanout-test
make device-authority-test
./tests/llm_run_test.sh
./tests/llm_serve_test.sh
```

For the verified model-bundle path:

```sh
/usr/bin/swiftc tests/llm_bundle_test.swift userland/lib/modelbundle.swift kernel/crypto/sha256.swift -o build/llm_bundle_test
build/llm_bundle_test
./tests/llm_serve_test.sh
```

Expected `/bin/llmd` serial markers include:

```text
llmd: generation 2 rejected (model size/sha256 mismatch)
llmd: bundle stories15M generation 1 verified (ed25519+sha256)
llmd: model int8 Q8_0 GS=32
llmd: serving on 8080
llmd: served
```

## Known Limits

- No Linux ABI is provided. Software must be ported or rebuilt for the SwiftOS
  syscall surface.
- User programs are statically linked. There is no dynamic loader.
- The base filesystem is read-only. Persistent writes go to `/data`, a small
  non-journaling filesystem; crash safety relies on `fsync` plus the
  application's own journaling.
- Package payloads are read-only once active. Local target-side package install
  and signed repository fixture install with name-based dependencies exist. The
  checked seed repository can install Lua, zlib, bzip2, zstd, xz, libarchive, ca-certificates, OpenSSL, pcre2, curl,
  tzdata, nginx, and sqlite in QEMU, publish the same seed into a
  static-hostable web root, verify hosted static-root URLs, and install from
  target-side DNS-resolved HTTP repository URLs. Public production channels,
  broad source-port coverage, version-constraint solving, live package unmount,
  upgrade, and rollback remain roadmap work. Repository installs stream payload
  bytes directly into the package store.
- The handle-based capability model (C1–C7: typed handles, spawn-with-handles,
  handle-passing IPC, Cells) is in place; nested cells and richer per-cell
  limits are not.
- The main NIC driver, virtio-blk, and the TCP/IP stack still live in the
  kernel. Only virtio-input (C5h–C5j) and a secondary NIC (NS1–NS3) run as
  userland driver services, and they get MMIO grants only: IRQ and DMA grants
  are roadmap work.
- TLS clients verify certificates against a trust store baked into the base
  image; there is no certificate revocation checking.
- LLM inference under QEMU TCG is a correctness and integration demonstration,
  not a throughput target.
- The deliberately corrupt `/models/stories15M/2` generation is expected in the
  checked-in model image. Its manifest signature is valid, but its model payload
  hash fails, proving fallback to generation 1.
- Model-bundle manifests are signed with the development Ed25519 trust root
  staged as `/etc/swos/model-signing.pub`. Production key rotation and
  revocation are future work.

## Upgrade And Rollback Notes

- Rebuild the base image after changing staged files, userland programs, or
  model bundles:

```sh
make base-image
```

- Rebuild the UEFI disk image after loader or disk-layout changes:

```sh
make disk
```

- Rebuild model artifacts when model source files or tokenizers are missing or
  stale:

```sh
make model
make base-image
```

- The A/B model covers base-image slot staging, activation, confirmation,
  rollback, and durable writes; UEFI ESP kernel slot staging, new-kernel
  install, boot-state activation, health confirmation, and attempt-based
  rollback; signed `SWSYS` bundles that update kernel and base together over
  HTTPS (`swupdate os`); and a monotonic anti-rollback floor. Update servers,
  delta bundles, and key rotation remain roadmap work.
- For the current update and rollback procedures, use [UPDATE_GUIDE.md](UPDATE_GUIDE.md);
  for the store and manifest formats, use [UPDATE_STORE.md](UPDATE_STORE.md).

## More Information

- Start with [GETTING_STARTED.md](GETTING_STARTED.md) for the first boot.
- Use [USER_GUIDE.md](USER_GUIDE.md) for interactive operation.
- Use [COMMAND_REFERENCE.md](COMMAND_REFERENCE.md) for command syntax.
- Use [HOST_TOOL_REFERENCE.md](HOST_TOOL_REFERENCE.md) for host-side package,
  repository, ports, image, and model tools.
- Use [OPERATIONS_GUIDE.md](OPERATIONS_GUIDE.md) for tested runbooks.
- Use [TESTING_GUIDE.md](TESTING_GUIDE.md) for choosing and interpreting gates.
- Use [UPDATE_GUIDE.md](UPDATE_GUIDE.md) for artifact updates and rollback.
- Use [PACKAGE_BUILD_AUTOMATION.md](PACKAGE_BUILD_AUTOMATION.md) for the current
  ports recipe and package automation path.
- Use [API_REFERENCE.md](API_REFERENCE.md) and
  [DEVELOPER_GUIDE.md](DEVELOPER_GUIDE.md) for application development.
- Use [SUPPORT_GUIDE.md](SUPPORT_GUIDE.md) when collecting evidence for an
  issue report.
