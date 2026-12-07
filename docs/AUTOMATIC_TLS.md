<!-- SPDX-License-Identifier: Apache-2.0 -->
# Automatic TLS renewal

The production profile enables supervised `crond`. Its signed crontab runs
`/bin/acme renew` at boot and every twelve hours. The domain is read from
`/etc/swos/acme-domain` (the production fixture contains `swiftos.tech`).
No browser session, provider Rescue boot, or external renewal host is required
for ongoing renewal.

The client uses the production Let's Encrypt ACME v2 endpoint with mandatory
CA/hostname verification. DNS comes from the OS network configuration, not the
QEMU-specific resolver. HTTP-01 challenges are served on port 80 under
`/data/tls/challenges/.well-known/acme-challenge/`; website swaps do not change
this root. Keep public DNS and inbound TCP ports 80/443 pointing at this host.

Renewal starts with one third of the certificate's lifetime remaining, or
halfway through lifetimes shorter than ten days. The policy adapts to shorter
CA lifetimes. A malformed certificate or a clock before its validity period
causes an error rather than trusting an invalid date. ARI renewal-window support
is not implemented in this milestone; this is the lifetime-based fallback
recommended by [Let's Encrypt](https://letsencrypt.org/docs/integration-guide/).

`/data/acme/account.key` persists the P-256 account identity; the issued candidate
is stored under `/data/acme/<domain>/{cert,key}.pem`. Keys are mode 0600.
`last-attempt` persists a twelve-hour retry delay, including across reboots.
A lease in the private account directory protects ordinary overlapping attempts;
a later scheduled check reclaims an abandoned lease after six hours. Clock
corrections cannot leave either the lease or retry state blocked indefinitely.
Run manual forced renewals serially. The last check timestamp/result is written to `/data/acme/renewal-status`.
Jobs log errors without replacing the live pair when issuance fails. Keep the wall clock and CA roots current through OS
updates. This mechanism cannot guarantee issuance during CA/DNS/network outages.

Before publication, the issued chain must authenticate to the configured CA
roots, match the requested domain and generated private key, and be valid now.
The native verifier supports the ECDSA/SHA-384 P-384 issuer signatures used by
the ACME endpoint. Certificate processing remains in Swift. Account signing
uses the existing P-256 implementation and kernel-provided entropy; entropy
failure aborts key generation.

The candidate pair is flushed in `/data/tls/renew-next`, then the live directory
is retired to `renew-prev` and the candidate renamed to `current`. Each rename
is followed by a durable filesystem flush. If power fails in the gap,
`swupdate seed` restores the previous pair before nginx starts. A durable
`reload-pending` marker ensures a failed nginx reload is retried even when the
new certificate is no longer due for renewal. nginx configuration validation
precedes reload; validation failure restores the previous pair. The old nginx
process retains its loaded certificate while files are being replaced.

Normal operation needs no commands. To inspect the current policy decision:

```sh
/bin/acme renew
```

For an explicit end-to-end issuance/rotation check (bypasses the due check and
retry backoff, so do not schedule this command):

```sh
/bin/acme renew --force
```

The public server's presented certificate must be checked after a forced
rotation; a successful signal request alone does not prove that nginx loaded
it. For example, from an operator workstation:

```sh
openssl s_client -connect swiftos.tech:443 -servername swiftos.tech </dev/null \
  | openssl x509 -noout -serial -dates
```

## Shipping an OS update

Preserve the installed signing key and operator SSH identity. Publish a signed,
monotonically versioned SWSYS update as described in [SYSTEM_DISK.md](SYSTEM_DISK.md).
This release adds `swupdate os-apply-parts <part-0> ... <part-N>` for private SSH
transport: up to 32 ordered, nonempty files, each at most 4 MiB, with a total
bounded by the existing 96 MiB bundle limit. All parts are assembled and the
complete bundle signature/hashes checked before any staging begins. This avoids
requiring one large temporary file or exceeding datafs's per-file limit. Parts
are transport fragments, not independently installable updates.
sshd's exec accepts at most 8 argv words, so write the full command into a file
under `/data` and run it with `/bin/sh <file>`. The parts are assembled in one
growing array: on a 256 MiB system use parts just under 4 MiB, because 3 MiB
parts pushed the doubling peak past free memory. Kernels before the UEFI
memory-map handoff (see `docs/NOTES.md`) ran the Hetzner VM on 256 MiB.

## Verification

`tests/cert_renewal_test.swift` checks renewal timing, expired certificates,
invalid clocks and leap-year conversion. `tests/p384_test.sh` compares SHA-384
against OpenSSL at padding boundaries and verifies independent P-384 signatures,
rejecting modified signatures/messages, invalid points and malformed DER.
Existing ACME message and X.509 chain tests remain applicable. The verified mock
ACME server can sign the requested CSR using `ACME_SIGN_CSR=1`, so certificate
key/domain validation is exercised instead of accepting a canned unrelated leaf.

The production image was booted in QEMU with one and two CPUs. Checks include
verified access to the real ACME directory, CSR-backed mock issuance, rejection
of an unrelated CA, the native bind errno probe, and trusted HTTPS `/try`.
A failed nginx reload retained the old served certificate and the retry marker;
restoring its PID allowed the next check to reload the replacement. Rebooting
with `current` absent recovered a distinct test pair from `renew-prev`, proving
that recovery did not silently fall back to the baked certificate. A fresh
single-disk version-3 image also seeded an empty 32 GiB data volume, started both
cron jobs, and served `/try` with public CA verification. Its two-CPU reboot
retained private file/directory modes 0600/0700, including the TLS key and ACME
directory. The focused two-boot `tests/datafs_test.sh` checks persistent chmod
through the normal VFS interface with one CPU.

Live validation on `swiftos.tech` (2026-10-31) installed the complete 54,524,546-byte
signed bundle through the native multipart updater and booted the production
profile. `acme renew --force` completed production Let's Encrypt registration,
HTTP-01 authorization, issuance, certificate verification, and nginx rotation.
An external client with ordinary CA/hostname verification observed a different
served serial number. After another server reboot, that same renewed serial
was still served, the boot check reported `not-due`, and `swupdate confirm --auto`
confirmed both kernel and base slots healthy. The renewed certificate expires
on 2027-01-29 at 19:48:33 UTC.

### Migrating the original hosting image

The original updater cannot assemble transport parts and executable files copied
onto tmpfs/datafs are deliberately not executable: execution is restricted to
trusted image/package extents. A small host-signed maintenance base can supply
the new updater through the existing `swos-stagebase` and ESP activation tools.
It retains the operator SSH identity, starts supervised SSH, and is left
unconfirmed until the complete production image has been installed and checked.
It temporarily stops HTTP/HTTPS services. The complete bundle's parts must be
uploaded into a private mode-0700 directory, outside the nginx document root.
After booting the maintenance base, apply those parts, reboot into the complete
image, check SSH/HTTPS, and confirm. Later updates use the new updater directly.
SSH exec has a small direct-argument limit; wrap a multipart invocation in
`/bin/sh -c "..."` when sending many paths through SSH.
