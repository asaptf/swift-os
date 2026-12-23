# SwiftOS Security Guide

This guide describes the current SwiftOS security model for operators,
application developers, and reviewers. It covers what is enforced today, how to
inspect it from the guest, and which parts remain roadmap work.

Use this guide with:

- [User Guide](USER_GUIDE.md) for shell behavior and available tools.
- [Administration Guide](ADMINISTRATION_GUIDE.md) for account and capability
  administration procedures.
- [API Reference](API_REFERENCE.md) for exact syscall and structure layouts.
- [Capabilities](CAPABILITIES.md) for the longer object-capability roadmap.
- [Troubleshooting](TROUBLESHOOTING.md) for failure diagnosis.

## Security Model At A Glance

SwiftOS is not Unix-root-centered. A process carries an explicit security
context:

```text
principal:u32
session:u32
capability-mask:u64
cell:u32
```

The current system enforces security through several layers:

| Layer | Current enforcement |
| --- | --- |
| Address spaces | Each EL0 process has its own user address space |
| User/kernel boundary | EL0 enters the kernel only through the SwiftOS syscall ABI |
| Identity | `console-login` authenticates a principal from `/etc/swos/passwd` |
| Coarse capabilities | Filesystem read, tmpfs and `/data` writes, console login, and networking are gated |
| Handle rights | File, pipe, tty, pty, socket, IPC endpoint, event, cell, and device-grant handles carry per-handle rights |
| Immutable base | `/bin`, `/etc`, `/www`, and model files come from a read-only base image whose Ed25519 signature the kernel checks at mount, with a signed content hash checked on each file open |
| Writable storage | `/tmp` is tmpfs scratch, lost on reboot; `/data` is a persistent datafs disk when one is attached |
| Memory permissions | `mmap`/`mprotect` reject writable-executable mappings |
| Package overlays | Package payloads are read-only images attached at boot |

The main design direction is to move from coarse process-wide bits toward
object-scoped handles. Some of that already exists in file descriptors,
`spawn_handles`, IPC handle transfer, and filesystem confinement; the broader
C-series capability work is tracked in [CAPABILITIES.md](CAPABILITIES.md).

## Current Guarantees

The checked-in system currently provides these practical guarantees:

1. An ordinary process cannot call `login()` to grant itself another principal
   or more capabilities unless it already holds `capConsole`. The one other way
   to gain authority is exec of a setuid binary from the signed base image
   (today only `/bin/sudo`), which raises the effective identity to root while
   keeping the invoker as the real identity; see
   [Sudo And Setuid](#sudo-and-setuid).
2. A process without `capFsRead` cannot open base files or list directories.
3. A process without `capTmpWrite` cannot create, rename, unlink, chmod, or
   chown tmpfs or `/data` nodes.
4. The base filesystem is read-only even for the fully capable seeded `root`
   principal, and the kernel refuses a base image whose Ed25519 signature does
   not verify against its built-in trust root. A file whose content no longer
   matches its signed hash fails to open.
5. A process without `capNet` cannot create sockets or use the kernel resolver.
6. Read and write operations on an already-open descriptor are checked against
   per-handle rights.
7. `spawn` starts a child with stdio only; `spawn_handles` starts a child with
   exactly the handles requested by the parent, with attenuated rights.
8. IPC handle passing moves one handle to the receiver and clears the sender's
   source fd on success.
9. Device access goes through claimed device-grant handles. A mappable grant
   (`virtio-input.0`, and `virtio-net.0`/`virtio-net.1`) carries a `MAP` right
   that lets the holder map that device's MMIO window with `device_mmap`; the
   userland keyboard driver `/bin/inputd` (C5h-C5j) works this way. Metadata-only
   grants such as `virtio-input-meta.0` or the headless `pseudo-input.0` cannot
   be mapped. There are no IRQ or DMA-window grants yet.
10. Device discovery and claiming are gated to the boot authority; claimed
    device grants are inspectable and transferable but not duplicable.
11. `confine(path)` can narrow a process to a filesystem subtree and cannot widen
   an existing confinement.
12. `mmap`/`mprotect` reject `PROT_WRITE | PROT_EXEC`.

## Choose A Security Verification

Start with the boundary you want to prove. Capture the guest command output
alongside the focused test so another reviewer can distinguish an enforced
guarantee from roadmap language.

| Boundary | Guest check | Expected evidence | Focused proof |
| --- | --- | --- | --- |
| Login adopts the selected principal | Log in as `root`, `user`, or `guest`, then run `id` | Principal, session, and capability mask match the identity store | `./tests/console_login_test.sh` |
| Restricted accounts cannot read base files | Log in as `guest`, then run `cat /etc/motd` | Read fails while `id` still prints numeric context | `./tests/cap_enforce_test.sh` |
| Non-network accounts cannot open sockets | Log in as `user`, then run `/bin/nslookup example.com` | Socket or resolver operation fails before traffic is sent | No automated check yet; verify by hand |
| tmpfs mutation is capability-gated | Compare `echo ok >/tmp/check.txt` under accounts with and without `capTmpWrite` | Writable account succeeds; restricted account fails | `./tests/swift_fileops_test.sh` covers the allow path; the deny path has no automated check yet |
| Base image stays immutable | Run `echo no >/etc/motd` | Write fails even from the fully capable seeded `root` account | `./tests/vfs_disk_test.sh` |
| Base image is signed | Boot a base image with a flipped byte or a foreign signing key | Mount is refused; a tampered file fails its content hash | `make signed-image-test` |
| Setuid elevation follows sudoers | Log in as `user`, then run `sudo /bin/id` | Prompts for `user`'s password, then reports the root context | `./tests/sudo_test.sh` |
| Ownership and modes are visible | Run `chmod`, `chown`, and `ls -l` on a `/tmp` file | Mode and owner metadata change on tmpfs only | `./tests/ls_l_test.sh`, `./tests/swift_chmodown_test.sh` |
| Explicit handle inheritance is attenuated | Run the spawn demo path or acceptance test | Child receives only listed handles and requested rights | `./tests/spawn_self_exec_test.sh` |
| IPC handle transfer moves ownership | Run the socket-transfer acceptance test | Sender fd is cleared and receiver gets the transferred handle | `./tests/ipc_socket_transfer_test.sh` |
| Device authority minting is capability-gated | Log in as `guest`, then run `/bin/deviceauthdemo` | Discovery and claim both fail with access denied | `make device-authority-cap-test` |
| Metadata-only grants stay metadata-only | Run the C5 device-authority gate | Discovery metadata is visible, hardware authority bits stay clear, and grant rights do not expand | `make c5-device-authority-test` |
| Mappable grants reach a userland driver | Run the MMIO grant and userland driver gates | The driver maps its device window, and the kernel stops driving the keyboard | `make c5-mmio-grant-test`, `make c5-userland-driver-test` |
| W^X memory policy is enforced | Run `/bin/mmapdemo` or the acceptance test | RW mapping can become RX, but RWX is rejected | `./tests/mmap_test.sh` |
| Package content remains read-only and verified | Install or mount package fixtures, then run the package smoke | Payloads execute from read-only `/usr` paths and repository metadata is verified | `make package-overlay-test`, `make package-repo-install-test` |

## Current Limits

The current model is useful and testable, but it is not the final security
architecture.

| Limit | Meaning |
| --- | --- |
| Coarse capability bits | `capFsRead` covers the readable namespace; it is not yet `fs:read:/one/subtree` |
| Mode and owner are metadata, not an access gate | `chmod`/`chown` change what `ls -l` reports, but read/write access is decided by capabilities and per-handle rights. `chmod 600` does not hide a file from a process holding `capFsRead`. Only the execute bit (at `exec`) and the setuid bit on signed base binaries are acted on by the kernel |
| Password hashing | Changed passwords use PBKDF2-HMAC-SHA256 (50,000 iterations); seeded base-image entries still use salted SHA-256. Neither is a memory-hard KDF |
| Limited target-side account management | `/bin/passwd` changes the caller's own password through an overlay on `/data`; adding accounts or resetting another user's password still means editing `base/etc/swos/passwd` and repacking the image |
| Coarse persistent storage | `/data` persists across reboot but is gated by the same `capTmpWrite` bit as `/tmp`; there are no per-user data areas |
| `capSpawn` is a scaffold bit | It is part of the identity model but not an enforcement boundary yet. `capProcessInspect` is enforced only for `cell_stat` |
| `capLogExport` is explicit | Local log export exists, but no seeded account receives the bit by default |
| Most drivers and networking are still in kernel | The keyboard driver runs in userland on an MMIO grant (C5h-C5j), and NS2/NS3 run a userland NIC service on a secondary NIC. The main NIC, block devices, and the TCP/IP stack stay in the kernel, and there are no IRQ or DMA grants |
| Cells implemented (C6a–C7d) | The `CellId` tag is a real isolation/accounting domain: per-cell resource accounting, resident-page and handle caps, namespace-root confinement, handle-gated spawn-into-cell, member enumerate + teardown, and a restarting cell supervisor. The system still boots into `globalCell`; services are placed in cells explicitly by a supervisor. Isolation strength depends on the supervisor + handle discipline (CAPABILITIES §5.3), with the per-process tag + namespace root as the kernel backstop. |

Do not describe the current system as a finished object-capability OS. It is a
capability-aware OS with an active migration path toward object-scoped authority.

## Accounts And Identity Store

The identity store lives in the immutable base image:

```text
/etc/swos/passwd
```

The source file is:

```text
base/etc/swos/passwd
```

Each non-comment line has this shape:

```text
name:principal:session:caps:salt$sha256hex:shell
```

The seeded base-image entries use the legacy hash:

```text
SHA-256(salt + password)
```

A password changed on the guest with `/bin/passwd` is stored as
`pbkdf2-sha256$<iterations>$<salthex>$<dkhex>` (PBKDF2-HMAC-SHA256, 50,000
iterations by default) in a crash-safe overlay on `/data`
(`/data/swos/passwd.{0,1}`). `console-login` merges that overlay over the base
store and accepts both formats. A changed password therefore survives reboot and
overrides the seeded one as long as the same `/data` disk is attached. Booting
with the `swos.recovery=1` bootarg makes login ignore the overlay and use the base
store again. Evidence: `./tests/passwd_change_test.sh`,
`./tests/passwd_persist_test.sh`, `./tests/passwd_recovery_test.sh`.

Seeded accounts:

| Login | Password | Principal | Session | Caps decimal | Caps hex | Purpose |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| `root` | `swordfish` | 1 | 1 | 63 | `0x3f` | Full seeded authority except reserved log export |
| `user` | `swordfish` | 2 | 2 | 14 | `0x0e` | Spawn, filesystem read, tmpfs write |
| `guest` | `guest` | 3 | 3 | 2 | `0x02` | Restricted capability checks |

Compatibility files:

```text
/etc/passwd
/etc/group
```

These exist for userland compatibility. They are not the kernel's source of
security policy.

## Capability Bits

The capability constants are defined in `kernel/security/security.swift`.

| Bit | Name | Mask | Current role |
| ---: | --- | ---: | --- |
| 0 | `capConsole` | `0x01` | Allows `SYS_LOGIN` to adopt an authenticated context, and `SYS_KILL` to signal the processes of other principals |
| 1 | `capSpawn` | `0x02` | Identity-model spawn authority bit; seeded accounts use it |
| 2 | `capFsRead` | `0x04` | Allows filesystem opens that read |
| 3 | `capTmpWrite` | `0x08` | Allows tmpfs writes and namespace mutations |
| 4 | `capProcessInspect` | `0x10` | Identity-model process-inspection authority bit |
| 5 | `capNet` | `0x20` | Allows sockets and DNS resolver use |
| 6 | `capLogExport` | `0x40` | Allows `SYS_LOG_READ` / `SYS_LOG_STATS` / `logtail` ring export; reserved for future sink installation |

Check the current process:

```sh
id
```

Examples:

```text
principal=1(root) session=1 caps=0x3f
principal=2(user) session=2 caps=0xe
principal=3 session=3 caps=0x2
```

`/bin/id` prints the numeric context even when it cannot read the identity store
to resolve a name.

## Login Flow

The boot context starts with:

```text
principal=1 session=1 caps=capConsole|capSpawn|capFsRead|capTmpWrite|capProcessInspect|capNet
```

`/bin/swos-init` runs first when present, starts allowlisted boot services, and
then runs `/bin/console-login` as its child. `console-login` reads
`/etc/swos/passwd` plus the `/data` password overlay, prompts for a login name and
password, verifies the password field, calls `SYS_LOGIN`, and then `execve`s the
configured shell.

Important behavior:

- Password input is not echoed.
- Wrong passwords return to the login prompt.
- `SYS_LOGIN` is denied unless the caller holds `capConsole`.
- The adopted principal, session, and capability mask survive the exec into the
  shell.
- When the shell exits, init returns to a fresh login prompt.

Acceptance evidence:

```sh
./tests/console_login_test.sh
```

## Signals

`SYS_KILL` checks the caller against the target. The first rule that applies decides:

1. No such process: `ESRCH`.
2. A process may signal itself.
3. A member of a cell reaches only its own cell. `capConsole` does not change that. A
   process outside of cells can reach into them.
4. Nobody may signal init. The probe `kill(pid, 0)` goes on to the next rule.
5. The effective principal has to be the same, or the caller holds `capConsole`.
   Otherwise: `EPERM`.

The effective identity counts on both sides. So `sudo kill PID` works, and a user cannot
signal a `sudo` that they started. Ctrl-C on a pseudo-terminal follows the same rules:
once when `SYS_PTY_SET_FOREGROUND` names the foreground process, and again for every
Ctrl-C, on behalf of whoever wrote it to the terminal.

Pids are visible to everybody, and a refused `kill` tells that the process exists.

Acceptance evidence:

```sh
make kill-permission-test
```

## Filesystem Security

SwiftOS has a three-tier filesystem:

| Tier | Writable | Authorization |
| --- | --- | --- |
| Packed base image | No | Reads require `capFsRead` |
| tmpfs scratch (`/tmp`) | Yes, lost on reboot | Reads require `capFsRead`; writes require `capTmpWrite` |
| datafs (`/data`) | Yes, persistent | Reads require `capFsRead`; writes require `capTmpWrite` |

The open path enforces:

| Operation | Required capability |
| --- | --- |
| Open for read | `capFsRead` |
| Open for write | `capTmpWrite` |
| `O_CREAT` | `capTmpWrite` |
| `O_TRUNC` | `capTmpWrite` |
| `mkdir`, `rmdir`, `unlink`, `rename` | `capTmpWrite` |
| `chmod`, `chown` | `capTmpWrite` |

The base image stays read-only even when the caller has `capTmpWrite`.

Example: restricted guest cannot read the filesystem:

```sh
id
cat /etc/motd
ls /
```

Expected guest context:

```text
principal=3 session=3 caps=0x2
```

Expected read/list failures include:

```text
can't open '/etc/motd'
can't open '/'
```

Acceptance evidence:

```sh
./tests/cap_enforce_test.sh
```

Example: `user` can read and write tmpfs, but not network:

```sh
id
cat /etc/motd
echo ok >/tmp/user-ok.txt
cat /tmp/user-ok.txt
/bin/nslookup example.com
```

The file operations should work. The network command should fail without
`capNet`.

## File Ownership And Modes

Base image files and tmpfs nodes carry owner and mode metadata. `ls -l` displays
that metadata:

```sh
ls -l /etc
echo sample >/tmp/mode-sample
chmod 600 /tmp/mode-sample
chown 2 /tmp/mode-sample
ls -l /tmp/mode-sample
```

Current authorization is still capability-first. Mode and owner metadata are
visible and useful for compatibility, but the capability checks above are the
primary enforcement boundary.

Acceptance evidence:

```sh
./tests/ls_l_test.sh
./tests/swift_chmodown_test.sh
```

## Handle Rights

Every open file, pipe, tty, pty master or slave, socket, IPC endpoint, event,
cell, or device grant is represented as a per-process descriptor with a handle
kind and rights. Rights
are defined in
`userland/lib/syscall.h` and `kernel/vfs/handle.swift`.

Common rights:

| Right | Meaning |
| --- | --- |
| `READ` | May read from the handle |
| `WRITE` | May write to the handle |
| `EXECUTE` | Reserved execute right |
| `MAP` | May map the object; on a mappable device grant this allows `device_mmap` of its MMIO window |
| `DUPLICATE` | May duplicate the handle |
| `TRANSFER` | May pass or move the handle through supported APIs |
| `GETATTR` | May inspect handle metadata |
| `SETATTR` | May change supported metadata |

The open mode determines the read/write rights on a file handle. Subsequent
`read`, `write`, `ftruncate`, `poll`, and socket operations check the handle's
rights, not only the process capability mask.

### Spawn With Explicit Handles

Plain `spawn` starts the child with stdio only. Use `spawn_handles` when a child
needs a specific file, pipe, socket, or endpoint.

The parent supplies:

```c
struct swiftos_spawn_handle {
    int source_fd;
    int target_fd;
    unsigned int rights;
    unsigned int flags;
};
```

The child receives only the listed handles. Requested rights are attenuated: the
child cannot receive rights the parent handle does not hold.

### IPC Handle Transfer

IPC endpoints can send bytes and optionally move one handle. On successful
transfer:

1. The sender's source fd is cleared.
2. The receiver gets a new fd.
3. Endpoint send requires write and transfer rights.
4. Endpoint receive requires read rights, and transfer rights when importing a
   transferred handle.

Acceptance evidence:

```sh
./tests/spawn_self_exec_test.sh
./tests/ipc_socket_transfer_test.sh
```

### Device Grants

A device is reached through a claimed grant handle, not a global permission bit.
A supervisor discovers grants with `device_discover`, claims one with
`device_claim` (boot authority only), checks it with `device_info`, and moves it
to a driver service over an IPC endpoint.

There are two kinds of grant:

- **Mappable grants** carry the MMIO-grant flag and a `MAP` right.
  `virtio-input.0` is one (C5h): `/bin/svc-input` receives it, maps the device's
  MMIO window with `device_mmap`, and `/bin/inputd` drives the keyboard virtqueue
  from EL0 while the kernel skips its own keyboard driver (C5i-C5j). The
  `virtio-net.0`/`virtio-net.1` grants are mappable in the same way; NS2/NS3 use
  the secondary NIC from a userland service. `virt_to_phys` gives a driver the
  physical address of its own buffers.
- **Metadata-only grants** carry `SWIFTOS_DEVICE_FLAG_NO_MMIO_GRANT`.
  `virtio-input-meta.0` (an inert sibling over the same keyboard window) and the
  headless `pseudo-input.0` fallback are of this kind. The C5 driver-service smoke
  (`drvsvcdemo` and `drvinputd`) claims `virtio-input-meta.0` to prove that
  authority stays withheld: `device_mmap` on it fails with `EACCES`, and its
  rights cannot expand.

Security properties:

- The sender loses the fd when `ipc_send` moves the handle.
- A second `device_claim` of a claimed name returns `-16` while the owner holds
  the live grant.
- Closing the final device fd releases the claim.
- There are no IRQ-endpoint or DMA-window grants. A userland driver polls its
  device, and the kernel does not confine the driver's DMA.

Acceptance evidence:

```sh
make c5-device-metadata-test
make c5-mmio-grant-test
make c5-userland-driver-test
```

`make c5-device-discovery-test` and `make c5-device-handle-test` remain
compatible aliases through the same driver-service harness.

## Sudo And Setuid

The kernel honors a setuid bit (octal `4000`) only on files served from the
signed, read-only base image. The packer marks exactly one binary setuid:
`/bin/sudo`. On exec of a setuid binary the kernel raises the process's effective
identity to root (`caps=0x3f`) and keeps the invoker as the real identity, the
SwiftOS analogue of Unix ruid/euid.

`/bin/sudo` then:

1. reads the real (invoking) identity;
2. checks `/etc/swos/sudoers` (one rule per line: a login name, then `ALL` or a
   comma-separated list of absolute command paths);
3. asks for the invoker's own password;
4. calls `login()` for the target identity (root, or `-u name`) and `execve`s the
   command.

The shipped policy is `user ALL`: the seeded `user` account can run any command as
root after entering its own password. root is always allowed and never prompted.
`guest` has no rule. Because the base image and its sudoers file are signed, the
policy changes only through an image rebuild.

Acceptance evidence:

```sh
./tests/sudo_test.sh
```

## Filesystem Confinement

`confine(path)` narrows the current process to a filesystem subtree. It is
confine-only: a process can move to the same or a deeper subtree, but cannot
widen its view after confinement.

Developer example:

```c
#include "lib/syscall.h"

int main(void) {
    if (confine("/www") < 0) {
        write(2, "confine failed\n", 15);
        return 1;
    }
    /* Opens outside /www are denied from this point. */
    return 0;
}
```

Confinement is a current object-scoped primitive and a step toward the stronger
handle/cell model.

## Network Security

Network authority is currently coarse:

```text
capNet
```

A process without `capNet` cannot create sockets and cannot use the kernel DNS
resolver. `root` has `capNet` in the seeded image; `user` and `guest` do not.

Operational example:

```sh
/bin/nslookup example.com
/bin/httpd
/bin/tcpecho
/bin/udpecho
```

These require both:

1. QEMU launched with virtio-net.
2. A principal holding `capNet`.

Longer term, the architecture wants object-scoped grants such as
`net:listen:tcp:8080`, not one global network bit. That transition is part of
the C-series and service-ization roadmap.

Acceptance evidence:

```sh
./tests/virtio_net_test.sh
./tests/httpd_test.sh
./tests/tcp_echo_test.sh
./tests/udp_echo_test.sh
./tests/dns_test.sh
```

## Memory Security

EL0 programs run in separate user address spaces. The kernel validates user
buffers before copying data across the syscall boundary.

Memory mapping rules:

- `mmap` creates anonymous user memory.
- `munmap` removes mappings.
- `mprotect` changes permissions.
- `PROT_WRITE | PROT_EXEC` is rejected.

This supports a W^X discipline for future language runtimes. A JIT-style flow
must map writable memory, write code, switch it to executable with `mprotect`,
and then execute.

Acceptance evidence:

```sh
./tests/mmap_test.sh
```

## Immutable Base And Package Security

Installed system files come from immutable images:

- `build/base.img` for the base OS and `/bin` tools.
- Package payload images for `/usr` overlays.

Operational consequences:

1. A running guest cannot edit `/bin`, `/etc`, `/www`, or `/models`.
2. Changing base content requires rebuilding `build/base.img`.
3. Package overlay content is attached read-only at boot.
4. Local `pkg install FILE` can activate a local `.swpkg` through a writable
   package-store image, but package payload content remains read-only once
   active.
5. `pkg repo set URL` and `pkg update [URL]` verify a signed repository
   catalog, reject expired or incompatible metadata, validate dependency
   entries, and `pkg install NAME` verifies downloaded package hashes before
   reusing the local package-store install path.
6. `pkg remove NAME` deactivates a package at the next boot
   (`make package-remove-test`). Upgrade, rollback, version-constraint solving,
   public hosted package channels, and package-level publisher signatures are
   not implemented yet.

The host `.swpkg` tool verifies package structure and payload hashes. Repository
signatures authenticate the fixture catalog, while catalog expiry,
target compatibility, dependency validation, and package SHA-256 checks reject
common stale or tampered repository states. Broader public repository policy
remains later package-management work.

Acceptance evidence:

```sh
./tests/vfs_disk_test.sh
make package-overlay-test
make package-local-install-test
```

## Security Checklist

Before using an image as a security demo, verify:

```sh
make build
./tests/console_login_test.sh
./tests/cap_enforce_test.sh
./tests/ls_l_test.sh
./tests/swift_chmodown_test.sh
./tests/spawn_self_exec_test.sh
./tests/ipc_socket_transfer_test.sh
make c5-device-metadata-test
./tests/mmap_test.sh
make package-overlay-test
```

For a broader release gate:

```sh
make test
```

## Reporting Security Issues

Include:

- Git commit and branch.
- Exact QEMU command.
- Serial log around the first failure.
- Account used and output of `id`.
- Whether the issue involves process identity, filesystem access, handle
  inheritance, IPC transfer, networking, memory permissions, or packages.
- The targeted test that should have caught it, if one exists.

If a security behavior is not backed by code and an acceptance test, treat it as
roadmap language rather than current product behavior.
