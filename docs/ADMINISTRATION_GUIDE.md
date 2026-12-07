# SwiftOS Administration Guide

This guide explains how to administer the current SwiftOS image. It is written
for operators and release owners who maintain guest accounts, capability masks,
base-image configuration, package attachments, service launch procedures, and
verification evidence.

SwiftOS administration is image-centered today. Most durable changes are made on
the host, repacked into the immutable base image, and verified by booting the
guest. The running guest can use `/tmp` for scratch state and the persistent
`/data` disk for state that must survive reboot: changed passwords, the user
crontab, the nginx web root, TLS certificates, and runtime volume mounts live
there. System configuration in `/etc` stays in the immutable base image.

Use this guide with:

- [User Guide](USER_GUIDE.md) for interactive shell behavior.
- [Security Guide](SECURITY_GUIDE.md) for the authority model and guarantees.
- [Update And Rollback Guide](UPDATE_GUIDE.md) for artifact promotion and
  rollback.
- [Service Guide](SERVICE_GUIDE.md) for service lifecycle and health checks.
- [Package Guide](PACKAGE_GUIDE.md) for package payload and package-store
  workflows.
- [Support Guide](SUPPORT_GUIDE.md) for evidence collection.

## Administrative Model

| Area | Current administrative path |
| --- | --- |
| Accounts | Edit `base/etc/swos/passwd`, rebuild `build/base.img`, boot, verify login; users change their own password on the guest with `/bin/passwd` |
| Compatibility names | Edit `base/etc/passwd` and `base/etc/group` when tools need names |
| Installed programs | Stage into the base image or attach package payload images |
| System configuration | Store defaults in the immutable base image |
| Runtime state | `/tmp` is RAM-backed and cleared on reboot; `/data` is persistent |
| Services | Boot services are listed in `/etc/swos/services` and started by `swos-init`; ad-hoc services are launched from the shell |
| Logs and evidence | Capture QEMU serial output and run observability commands |
| Updates | Promote host-built artifacts, or use the checked A/B store and ESP slot commands for validation paths |

The current product profile is serial-first, with remote access through
`/bin/sshd` (command exec, an interactive PTY shell, and SFTP), which starts at
boot from `/etc/swos/services`. There is no web admin console and no
target-side editor for other users' accounts.

## Choose An Administrative Workflow

Start from the administrative object you need to change. Durable changes are
host-side inputs until a future target-side administration surface lands.

| Task | Source of truth | Rebuild or launch path | Minimum evidence |
| --- | --- | --- | --- |
| Add an account or change its default password | `base/etc/swos/passwd` | `make base-image` | `./tests/console_login_test.sh` and manual `id` after login |
| Change your own password on a running guest | `/data/swos/passwd.{0,1}` overlay | `/bin/passwd` | `./tests/passwd_persist_test.sh` |
| Change displayed user or group names | `base/etc/passwd`, `base/etc/group` | `make base-image` | `./tests/ls_l_test.sh` or a command that prints the expected name |
| Change the login message or static web content | `base/etc/motd`, `base/www/` | `make base-image` | `./tests/boot_test.sh`; use `./tests/httpd_test.sh` for `/www` |
| Add a first-party command to the image | `userland/`, Makefile rules, base staging rules | `make build base-image` | Command-specific test plus `./tests/boot_test.sh` |
| Test software outside the base image | Package payload or package-store fixture | `make package-fixture` or `make package-store-fixture` | `make package-overlay-test` or `make package-store-test` |
| Launch a network service | Serial shell under a principal with `capNet` | Boot a networking QEMU profile and run the service command | Service readiness marker plus the focused service test |
| Verify a process or resource issue | Running guest serial shell | `ps`, `top -b -n 2 -d 1`, `id` | Serial log and observability output |
| Promote an update candidate | Host-built artifact set or checked A/B path | Follow [Update And Rollback Guide](UPDATE_GUIDE.md) | Candidate manifest, validation command output, and rollback artifact |

Example evidence bundle for an account change:

```sh
git log -1 --oneline
git diff -- base/etc/swos/passwd base/etc/passwd base/etc/group
make base-image
./tests/console_login_test.sh
```

After booting manually, log in as the changed account and capture:

```sh
id
cat /etc/motd
echo ok >/tmp/admin-check.txt
```

## Admin Account Basics

The authoritative identity store is:

```text
base/etc/swos/passwd
```

It is packed into the guest as:

```text
/etc/swos/passwd
```

Each non-comment line has this shape:

```text
name:principal:session:caps:salt$sha256hex:shell
```

The checked-in accounts are:

| Login | Password | Principal | Session | Caps | Role |
| --- | --- | ---: | ---: | ---: | --- |
| `root` | `swordfish` | 1 | 1 | `63` / `0x3f` | Full seeded authority except reserved log export |
| `user` | `swordfish` | 2 | 2 | `14` / `0x0e` | Filesystem read and tmpfs write without networking |
| `guest` | `guest` | 3 | 3 | `2` / `0x02` | Spawn-only confinement checks |

Compatibility views live in:

```text
base/etc/passwd
base/etc/group
```

Those files help userland tools print names. They are not the kernel security
policy source.

## Capability Masks

Capability masks are decimal values in `base/etc/swos/passwd`. Combine the bits
you want to grant.

| Bit | Decimal | Hex | Name | Administrative meaning |
| ---: | ---: | ---: | --- | --- |
| 0 | 1 | `0x01` | `capConsole` | May call `login()` to adopt an authenticated context |
| 1 | 2 | `0x02` | `capSpawn` | May use normal process-launch paths in the identity model |
| 2 | 4 | `0x04` | `capFsRead` | May read and inspect filesystem objects |
| 3 | 8 | `0x08` | `capTmpWrite` | May write and mutate tmpfs nodes |
| 4 | 16 | `0x10` | `capProcessInspect` | Process-inspection authority bit |
| 5 | 32 | `0x20` | `capNet` | May create sockets and resolve names |
| 6 | 64 | `0x40` | `capLogExport` | May export local kernel log ring records and stats with `logtail` |

Common masks:

| Mask | Meaning |
| ---: | --- |
| `2` | Spawn-only restricted account |
| `6` | Spawn plus filesystem read |
| `14` | Spawn, filesystem read, tmpfs write |
| `46` | Spawn, filesystem read, tmpfs write, networking |
| `63` | Current full seeded authority except reserved log export |

Grant `capConsole` only to the boot/login context or to deliberately privileged
admin flows. Ordinary service accounts should not need it.

## Inspect Current Authority

Inside the guest, run:

```sh
id
```

Expected examples:

```text
principal=1(root) session=1 caps=0x3f
principal=2(user) session=2 caps=0xe
principal=3 session=3 caps=0x2
```

If the process cannot read `/etc/swos/passwd`, `id` still prints numeric values.
That is expected for restricted accounts without `capFsRead`.

## Add Or Change An Account

Adding an account or changing its default password is a host-side image
change. A user can change their own password on a running guest with
`/bin/passwd`, which writes a crash-safe overlay to `/data/swos/` (two
checksummed banks plus a monotonic anchor) using PBKDF2-HMAC-SHA256.
`console-login` merges that overlay over the base file, so once a user has
changed their password on a provisioned `/data` disk, editing
`base/etc/swos/passwd` no longer changes their password. The base file uses
the legacy `salt$sha256(salt + password)` format shown below; login accepts
both formats.

1. Choose a login name, principal id, session id, capability mask, salt, and
   shell.
2. Generate `sha256(salt + password)` in lowercase hex.
3. Edit `base/etc/swos/passwd`.
4. Optionally update `base/etc/passwd` and `base/etc/group` so tools can display
   names.
5. Rebuild `build/base.img`.
6. Boot and verify the login path.

Generate a password field:

```sh
salt=swos-netuser
password='change-me'
hash=$(printf '%s' "${salt}${password}" | shasum -a 256 | awk '{print $1}')
printf '%s$%s\n' "$salt" "$hash"
```

Example account with filesystem, tmpfs, and networking authority:

```text
netuser:4:4:46:swos-netuser$REPLACE_WITH_HASH:/bin/sh
```

The decimal mask `46` is:

```text
capSpawn + capFsRead + capTmpWrite + capNet
2 + 4 + 8 + 32
```

Optional compatibility view:

```text
netuser:x:4:4:netuser:/home/netuser:/bin/sh
```

Optional group view:

```text
netuser:x:4:
```

Rebuild and verify:

```sh
make base-image
./tests/console_login_test.sh
```

For a manual check, boot, log in as the new account, and run:

```sh
id
cat /etc/motd
echo ok >/tmp/netuser.txt
/bin/nslookup example.com
```

Use a QEMU network profile before testing networking.

## Disable Or Restrict An Account

Because the base identity store is immutable at runtime, disabling an account
means editing `base/etc/swos/passwd` and repacking the image. The `/data`
overlay only holds password changes; it cannot add or remove accounts.

Options:

- Remove or comment out the account line.
- Change the password hash to a value no user knows.
- Reduce the capability mask.
- Change the shell to a known test shell when such a shell exists in the image.

Example: keep `user` readable but remove tmpfs write authority:

```text
user:2:2:6:swos-user$REPLACE_WITH_HASH:/bin/sh
```

The mask `6` is `capSpawn + capFsRead`.

Verification:

```sh
make base-image
./tests/console_login_test.sh
```

Manual guest checks:

```sh
id
cat /etc/motd
echo should-fail >/tmp/restricted.txt
```

The read should work and the write should fail.

## Administer Files And Configuration

Durable system files live in the base image:

| Host path | Guest path | Purpose |
| --- | --- | --- |
| `base/etc/swos/passwd` | `/etc/swos/passwd` | Identity store |
| `base/etc/passwd` | `/etc/passwd` | Compatibility user names |
| `base/etc/group` | `/etc/group` | Compatibility group names |
| `base/etc/motd` | `/etc/motd` | Login/message fixture |
| `base/etc/swos/services` | `/etc/swos/services` | Boot services started by `swos-init` |
| `base/etc/swos/sudoers` | `/etc/swos/sudoers` | `/bin/sudo` policy |
| `base/etc/crontab` | `/etc/crontab` | System cron table (`/data/crond/crontab` is merged over it) |
| `base/etc/ssh/` | `/etc/ssh/` | sshd host key seed, `authorized_keys`, `known_hosts` |
| `base/usr/etc/nginx/` | `/usr/etc/nginx/` | nginx configurations |
| `base/www/` | `/www/` | Static HTTP content |
| `models/` through build rules | `/models/` | AI model bundles |

After editing host-side base files:

```sh
make base-image
./tests/boot_test.sh
```

Inside the guest, system directories are read-only:

```sh
echo no >/etc/motd
```

Use `/tmp` only for runtime scratch:

```sh
mkdir /tmp/admin
echo ok >/tmp/admin/check.txt
cat /tmp/admin/check.txt
```

A reboot clears `/tmp`.

## Administer Installed Software

There are two current install paths.

### Base Image Programs

Use the base image for first-party tools and boot-critical content.

Typical flow:

```sh
make build base-image
./tests/boot_test.sh
```

If the change adds a command, add or run the focused command test that proves
the new behavior.

### Package Payloads

Use package payloads for software that should be tested without baking it into
the base `/bin`.

Build and test the sample payload:

```sh
make package-fixture
make package-overlay-test
```

Build and test the package-store fixture:

```sh
make package-store-fixture
make package-store-test
```

Build and test the signed repository fixture:

```sh
make package-repo-fixture
make package-repo-install-test
```

Package payloads are read-only once active. The current system also has a narrow
local target-side install path: `pkg install FILE` can append a local `.swpkg`
to a writable package-store image and live-mount it. Signed repository install
can run `pkg repo set URL`, `pkg update [URL]`, `pkg search`,
`pkg info`, and `pkg install NAME` against the static HTTP fixture while
rejecting expired or incompatible catalogs, invalid dependency entries, and
package hash mismatches. Name-based dependency resolution and streamed
repository package installs into the package store are implemented, as are
`pkg list`, `pkg files NAME`, and `pkg remove NAME` (the package is deactivated
at the next boot; `make package-remove-test`). Version-constraint solving,
upgrade, rollback, and public hosted package channels remain roadmap work.

## Administer Services

Boot services are started by `swos-init` from `/etc/swos/services`, one
allowlisted token per line. The default list starts `inputd` (the userland
keyboard driver), `sshd`, and `crond` once. A `-supervised` token
(`sshd-supervised`, `nginx-supervised`, `crond-supervised`,
`llmd-supervised`) is restarted when it exits: a service that dies within
2 seconds of starting counts as a startup failure and is given up on after 5
consecutive failures, while a service that ran longer is restarted at once. The
production profile (`BASE_PROFILE=prod`) uses supervised tokens and runs
headless, with no console login. Boot services inherit the boot principal and
capabilities.

Services you start by hand from the serial shell run in the foreground and
inherit the current login principal and capability mask.

Common service commands:

| Service | Command | Required authority |
| --- | --- | --- |
| Static HTTP | `/bin/httpd` | `capFsRead`, `capNet` |
| TCP echo | `/bin/tcpecho` | `capNet` |
| UDP echo | `/bin/udpecho` | `capNet` |
| LLM HTTP serving | `/bin/llmd` | `capFsRead`, `capNet` |

Use the seeded `root` account for service validation unless you have created a
service-specific account with `capNet`.

Important current limits:

- Only boot services listed with a `-supervised` token are restarted.
- A service started by hand stops when its foreground process exits.
- `/bin/httpd` and `/bin/llmd` both bind guest TCP 8080; run one at a time.
- Service logs are primarily serial output and in-guest command output.

Verification examples:

```sh
./tests/httpd_test.sh
./tests/tcp_echo_test.sh
./tests/udp_echo_test.sh
./tests/llm_serve_test.sh
./tests/sshd_supervision_test.sh
./tests/init_restart_rate_test.sh
```

## Process And Resource Administration

Inside the guest:

```sh
ps
top -b -n 2 -d 1
id
```

Use [Observability Guide](OBSERVABILITY_GUIDE.md) for structured boot markers,
process snapshots, service metrics, and panic evidence.

Current limits:

- No persistent process accounting database.
- No per-cell administrative control surface yet.
- The restart policy is per service and rate-based; there is no dependency
  ordering between services.

## Network Administration

Networking requires both a QEMU virtio-net device and a process with `capNet`.

Operational checks:

```sh
/bin/nslookup example.com
/bin/tcpget 10.0.2.2 5555
/bin/tcpecho
/bin/udpecho
```

Use [Networking Guide](NETWORKING_GUIDE.md) for full QEMU commands, host
forwarding, IPv4, IPv6, TCP, UDP, DNS, and TLS test coverage.

Current limits:

- No target-side network configuration command.
- No persistent network profile store.
- No firewall or routing administration surface.
- `tlsget`, `swupdate`, and `acme` verify server certificates against
  `/etc/ssl/cert.pem` by default; there is no target-side trust-store editor.

## Administrative Verification Matrix

| Change | Minimum proof |
| --- | --- |
| Account, password, or capability mask | `make base-image`, `./tests/console_login_test.sh` |
| On-guest password change | `./tests/passwd_persist_test.sh` |
| Boot service list or restart policy | `./tests/sshd_supervision_test.sh`, `./tests/init_restart_rate_test.sh` |
| Compatibility names | `make base-image`, `./tests/ls_l_test.sh` |
| Base file content | `make base-image`, `./tests/boot_test.sh` |
| Command added to base image | Command-specific test plus `./tests/boot_test.sh` |
| Package payload | `make package-overlay-test` |
| Package store image | `make package-store-test` |
| Local package install | `make package-local-install-test` |
| Service launch path | Service-specific QEMU test |
| Network authority or network tool | Relevant networking test |
| AI serving admin change | `./tests/llm_run_test.sh`, `./tests/llm_serve_test.sh` |

For broad confidence:

```sh
make test
```

## Support Handoff Checklist

When handing an administrative issue to support, include:

1. `git log -1 --oneline`.
2. `git status --short --branch`.
3. The boot profile used.
4. The account or principal used.
5. The output of `id`.
6. The exact file or service changed.
7. The rebuild commands run.
8. The acceptance test that failed or passed.
9. The serial log around the failure.
10. Whether `/tmp`, `/data`, base image files, package images, or model files
    were involved.

Redact any non-test passwords, salts, private keys, model keys, or local tokens
before sharing logs.

## Roadmap Notes

The administration surface is intentionally small while the OS hardens its
application-hosting profile. Future work includes:

- Administrative reset of another user's password and target-side account
  creation (self-service `passwd` exists).
- Service dependencies and richer service manifests beyond the
  `/etc/swos/services` token list.
- Package upgrade, rollback, and history.
- Production update channels and key rotation beyond the checked A/B validation
  paths.
- An operator-facing per-cell administration command (cells, per-cell
  accounting, and page/handle caps exist at the syscall level).

Until those land, administer SwiftOS by treating signed images as the source of
truth: edit host-side inputs, rebuild immutable artifacts, stage through the
checked A/B paths when appropriate, boot, verify, and keep rollback artifacts
available.
