# SwiftOS Capabilities And Handles

The forward design for swift-os authority: the object-capability **handle** model, **spawn-with-handles**,
handle-passing **IPC**, and the decision to make **Cells** a userland composition over small kernel
primitives rather than a fat in-kernel object.

> **Status: living design and implementation map.** C1–C7 are implemented:
> typed handle entries and rights, `spawn_handles`, object-scoped filesystem
> confinement, endpoint IPC with handle move semantics plus reply-port calls and
> badges, the C5 driver-service arc through a real userland virtio-input driver
> (MMIO map + `virt_to_phys`, C5h–C5j), and Cells as userland composition with
> page and handle caps and a restart supervisor (C6–C7). Still target design:
> IRQ endpoints and DMA-window handles, VMOs, and nested cells.
> Future C-series work still lands one milestone at a time, each building,
> booting, passing a test, and stopping for review (per
> [CLAUDE.md](../CLAUDE.md)).

The maintainer should read this against the **current** model, not an idealized one. Where the current
model already does the right thing, this note says so; where it is a placeholder, this note says that too.

---

## Product Contract Quick Reference

Read this document as a bridge between the operator-facing
[Security Guide](SECURITY_GUIDE.md), the syscall-level
[API Reference](API_REFERENCE.md), and the longer isolation roadmap below.
The current product contract is:

| Authority surface | Granted today by | User-visible effect | Evidence |
| --- | --- | --- | --- |
| Login identity | `/etc/swos/passwd` plus `SYS_LOGIN`, gated by `capConsole` | `id` reports the adopted principal, session, and capability mask | `./tests/console_login_test.sh` |
| Base filesystem reads | `capFsRead`, then per-handle `READ` rights | `cat /etc/motd` and `ls /` work only for contexts allowed to open readable objects | `./tests/cap_enforce_test.sh`, `make boot-test` |
| tmpfs writes | `capTmpWrite`, then per-handle `WRITE` rights | `/tmp` files can be created, renamed, chmodded, chowned, and removed by authorized processes | `./tests/swift_chmodown_test.sh`, `make boot-test` |
| Networking | `capNet` plus virtio-net in the boot profile | `/bin/nslookup`, `/bin/httpd`, `/bin/tcpecho`, and `/bin/udpecho` can create sockets | `./tests/dns_test.sh`, `./tests/httpd_test.sh`, `./tests/virtio_net_test.sh` |
| Explicit child authority | `spawn_handles` handle specs | A child starts with stdio plus exactly the listed handles, with attenuated rights | `./tests/spawn_self_exec_test.sh`, `make boot-test` |
| IPC delegation | `endpoint_create`, `ipc_send`, and `ipc_recv` | One handle can move across an endpoint; the sender loses the source fd on success | `./tests/ipc_socket_transfer_test.sh` |
| Device discovery grants | C5 opaque device handles | `/bin/drvsvcdemo` can discover and transfer metadata-only pseudo or virtio-input grants, but not MMIO/IRQ/DMA authority | `make device-authority-test` |
| Device MMIO authority | C5h grant with the `.map` right | `/bin/inputd` maps the virtio-input MMIO window and drives its virtqueue from userland; no IRQ or DMA handles | `make mmio-grant-test`, `make userland-driver-test` |

The practical rule is simple:

1. Process capability bits decide whether a process may mint a class of object,
   such as opening files or creating sockets.
2. Handle rights decide what the process may do with an already-minted object.
3. `spawn_handles` and IPC handle transfer are the intentional delegation
   mechanisms.
4. Device grants are metadata-only except `virtio-input.0`, `virtio-net.0`
   and `virtio-net.1`, which carry an MMIO grant (`device_mmap`, plus
   `virt_to_phys` for virtqueue setup). IRQ endpoints and DMA windows are not
   granted yet.

Example: pass a read-only file handle to a child without handing it the
parent's whole handle table:

```c
int fd = open("/etc/motd", O_RDONLY);
struct swiftos_spawn_handle handles[] = {
    { 0, 0, SWIFTOS_RIGHT_ALL, 0 },
    { 1, 1, SWIFTOS_RIGHT_ALL, 0 },
    { 2, 2, SWIFTOS_RIGHT_ALL, 0 },
    { fd, 3, SWIFTOS_RIGHT_READ | SWIFTOS_RIGHT_GETATTR, 0 },
};
char *const argv[] = { "argvdemo", "inheritcheck", 0 };
long status = spawn_handles("/bin/argvdemo", argv, handles, 4);
```

The child receives fd 3 with read and metadata rights only. It does not inherit
the parent's other open files or sockets through `spawn`.

## Choose An Authority Review

Use the narrowest authority review that matches the change or support question.
This document explains the model; the linked guides explain the operator or API
workflow around it.

| Question | Start With | Evidence |
| --- | --- | --- |
| Did login assign the expected identity and capabilities? | [Security Guide](SECURITY_GUIDE.md) account and login sections | `./tests/console_login_test.sh` plus `id` output |
| Can a process read or mutate the intended files only? | Product contract table above, then [Administration Guide](ADMINISTRATION_GUIDE.md) for account changes | `./tests/cap_enforce_test.sh`, focused filesystem command test, and file mode/capability evidence |
| Did a network service receive only network authority? | `capNet` row above, then [Networking Guide](NETWORKING_GUIDE.md) and [Service Guide](SERVICE_GUIDE.md) | Service-specific network test and principal/capability output |
| Is child authority explicit rather than inherited ambiently? | `spawn_handles` example above and [API Reference](API_REFERENCE.md) process creation section | `./tests/spawn_self_exec_test.sh` and handle-rights output from the child |
| Did IPC move a handle without duplicating authority? | C4 IPC section below and [API Reference](API_REFERENCE.md) IPC endpoints section | `./tests/ipc_socket_transfer_test.sh` |
| Is a driver-service grant still metadata-only? | C5 rows below and [Service Guide](SERVICE_GUIDE.md) driver-service smoke | `make device-authority-test` and serial lines showing MMIO/IRQ/DMA authority is withheld |

---

## 0. Where we are today (the honest baseline)

The current security core is `kernel/security/security.swift`:

```swift
struct ProcessSecurityContext {
    var principal: UInt32
    var session: UInt32
    var caps: UInt64          // flat bitmask
    var cell: CellId          // accounting domain + namespace root (C6)
    var realPrincipal: UInt32 // real identity kept across setuid-on-exec
    var realSession: UInt32
    var realCaps: UInt64
}

let capConsole: UInt64        = 1 << 0
let capSpawn: UInt64          = 1 << 1
let capFsRead: UInt64         = 1 << 2
let capTmpWrite: UInt64       = 1 << 3
let capProcessInspect: UInt64 = 1 << 4
let capNet: UInt64            = 1 << 5
let capLogExport: UInt64      = 1 << 6   // log export; not boot-granted by default
```

Every process carries a `(principal, session, caps)` triple. `caps` is a single 64-bit word of permission
bits. Authorization is a bitmask test against the **running process's** word:

- `vfsOpen` checks `caps & capFsRead` / `caps & capTmpWrite` (`kernel/vfs/vfs.swift`);
- the namespace-mutating syscalls check `caps & capTmpWrite`;
- `vfsSocket` / `vfsResolve` check `caps & capNet`;
- `processLogin` is gated on `caps & capConsole`.
- `processKill` needs `caps & capConsole` for a process of another principal.
- `SYS_LOG_READ` / `SYS_LOG_STATS` / `logtail` checks `caps & capLogExport`;
  the same bit remains reserved for future sink installation, and no seeded
  account receives it by default.

Authority no longer flows only by ambient inheritance. `fork` still copies the
parent's handle table as the compatibility path, but `spawn(path)` starts with
stdio only, and `spawn_handles` starts with exactly the caller-provided handle
spec vector. The flat `(principal, session, caps)` context still gates coarse
classes such as filesystem, network, console, and login authority.

File descriptors are now the observable view of a typed handle table.
`kernel/vfs/handle.swift` defines `HandleKind`, `Rights`, `HandleEntry`, and
explicit inheritance specs. `kernel/vfs/vfs.swift` stores per-process
`HandleEntry` slots and reference-counted `OpenDescription` objects behind
them. C1 keeps POSIX fd numbering, but each fd now carries a kind and rights
mask: `.file`, `.tty`, `.pipe`, `.socket`, `.endpoint`, `.event`, `.device`,
`.ptyMaster`, `.ptySlave`, or `.cell`.

Implemented C-series pieces:

- C1: fds-as-handles with per-handle rights and attenuation.
- C2: `spawn_handles` explicit inheritance, with `spawn` kept stdio-only and
  `fork` kept as the permissive compatibility path.
- C3: object-scoped filesystem confinement plus per-handle read/write checks,
  while the flat `caps` word remains a coarse class gate.
- C4a: `endpoint_create`, `ipc_send`, and `ipc_recv` with byte messages and
  one moved handle per message.
- C5a-C5f: `/bin/drvsvcdemo` supervises `/bin/drvinputd`, restarts it,
  discovers the metadata-only `virtio-input-meta.0` grant when QEMU exposes a
  keyboard (the real `virtio-input.0` grant goes to `/bin/inputd`) or the
  `pseudo-input.0` fallback on headless boots, moves the opaque device grant
  over IPC, proves the grant is busy while owned by the service, surfaces
  discovered MMIO metadata without granting mapping authority, proves future
  MMIO/IRQ/DMA authority bits stay clear, proves current grant rights remain
  metadata-only, and reclaims it after exit.
- C5h–C5j: `virtio-input.0` carries a real MMIO grant; `/bin/inputd` maps it,
  sets up its virtqueue with `virt_to_phys`, and injects keystrokes into the tty.
- C6–C7: Cells as userland composition (see §5 and the milestone table).

This is still short of the full architecture: there are no IRQ-endpoint or
DMA-window grants, and C4a plus the shmring channels are not yet the zero-copy
VMO data path.

---

## 1. The gap: capability-as-flag vs. capability-as-reference

There are two distinct things the word "capability" means. SwiftOS still keeps
the weaker one as a coarse compatibility gate, while the C-series is moving
toward the stronger one as checked object references.

**Capability-as-permission-flag (today).** A capability is a *bit* in a process-global word that grants a
*class* of operation. `capFsRead` means "this process may read files" — all files the namespace can name.
`capNet` means "this process may open sockets" — any address, any port. The check is `subject has
permission P?`. This is, structurally, a refined uid: a per-process label that a central monitor consults.
It is ambient (held by the process, not attached to any object) and coarse (one bit covers an entire object
class).

**Capability-as-unforgeable-reference (the vision).** A capability *is* a typed, unforgeable handle to a
*specific* object, and it *carries* the rights you have on that object. Possessing the handle *is* the
authority — there is no separate "may I?" check against process identity, because holding the handle is the
proof. This is the seL4 / KeyKOS / Fuchsia-Zircon / Capsicum sense. The check becomes `does this handle
grant operation P on its referent?`. Authority is conferred by *having a reference*, not by *being a
subject*, and it is scoped to the one object the reference names.

The documented examples in ARCHITECTURE.md are all the *reference* kind, and a bitmask cannot express any
of them:

| Documented capability        | Why a global bit cannot express it                                              |
|------------------------------|---------------------------------------------------------------------------------|
| `fs:read:/models/llama-7b`   | Scoped to one subtree. A `capFsRead` bit grants the whole namespace.            |
| `net:listen:tcp:8080`        | Parameterized by protocol + port. `capNet` grants every socket on every port.   |
| `accel:use:gpu0`             | Names a specific device instance. A bit cannot say *which* GPU.                 |
| device MMIO range + IRQ endpoint (driver model) | These are object references, not booleans; you grant *this* IRQ line, not "may receive interrupts." |

The deeper problems with the bitmask are structural, not cosmetic:

- **No object scoping.** Rights apply to a class, never an instance. You cannot hand a process read access
  to one model bundle without handing it read access to everything readable.
- **No parameters.** `tcp:8080` and `gpu0` are data attached to a grant. A bit has no room for data.
- **No delegation or attenuation.** You cannot give a child *a subset* of what you hold, or hand one
  specific door to one specific service. Inheritance is all-or-nothing (the parent's whole word).
- **No revocation granularity.** You cannot revoke one grant; you can only clear a class-wide bit.
- **Confused-deputy exposure.** Because authority is ambient, a privileged service acts with *its* full
  authority on behalf of any caller. Reference-passing closes this: the caller hands the service the exact
  handle to act on, and the service can hold no more authority than it was given.

This is not an argument that the bitmask was wrong to ship. It is an argument
that it is a **floor**, and the ceiling is a handle table. The migration started
with C1-C5f and continues through the remaining target design below.

---

## 2. Handle table ABI (proposed target)

The target is a **per-process handle table**: a generalization of today's `(proc, fd)` → `OpenDescription`
table to every kind of kernel-managed object. A handle is a small, copyable *descriptor* that names a
kernel object and carries the rights the holder has on it. The kernel object itself lives in a per-kind
table behind the handle; the handle is the only way userland can refer to it.

### 2.1 Types (sketch)

These are illustrative Embedded-Swift shapes, not a committed ABI. They follow the kernel style in
[PHILOSOPHY.md](PHILOSOPHY.md): value types, typed ids over raw integers, no existentials on hot paths.

```swift
// Typed object ids. Strong types stop a FileId from being used as an EndpointId
// by accident; the on-the-wire syscall ABI still passes small integers.
struct FileId:     Equatable { let raw: UInt32 }
struct DirId:      Equatable { let raw: UInt32 }
struct SocketId:   Equatable { let raw: UInt32 }
struct EndpointId: Equatable { let raw: UInt32 }   // IPC endpoint
struct DeviceId:   Equatable { let raw: UInt32 }
struct ProcessId:  Equatable { let raw: UInt32 }
struct CellId:     Equatable { let raw: UInt32 }
struct VmoId:      Equatable { let raw: UInt32 }    // shared-memory region

enum HandleKind: UInt8 {
    case file        // a vnode or directory opened for I/O
    case dir         // a directory / namespace root
    case socket      // a network endpoint
    case pipe
    case tty         // console
    case ipcEndpoint // a message/door endpoint
    case vmo         // a shared-memory region       (future rich IPC path)
    case device      // an opaque device grant today; MMIO/IRQ/DMA later
    case process     // a process control handle
    case cell        // a cell control handle        (C6)
    case clock       // time source
}

// Rights are per-handle and per-kind. An OptionSet is a typed bitset: it reads
// like flags but is checked per *handle*, not per *process*. Some bits are
// generic (read/write/duplicate/transfer); others are kind-specific and only
// meaningful for one HandleKind.
struct Rights: OptionSet {
    let rawValue: UInt32
    static let read       = Rights(rawValue: 1 << 0)
    static let write      = Rights(rawValue: 1 << 1)
    static let execute    = Rights(rawValue: 1 << 2)
    static let map        = Rights(rawValue: 1 << 3)   // mmap a file/vmo
    static let duplicate  = Rights(rawValue: 1 << 4)   // may dup this handle
    static let transfer   = Rights(rawValue: 1 << 5)   // may pass over IPC
    static let getattr    = Rights(rawValue: 1 << 6)
    static let setattr    = Rights(rawValue: 1 << 7)
    // kind-specific, e.g. socket:
    static let listen     = Rights(rawValue: 1 << 8)
    static let connect    = Rights(rawValue: 1 << 9)
    // process control:
    static let waitOn     = Rights(rawValue: 1 << 10)
    static let kill       = Rights(rawValue: 1 << 11)
}

// One entry in a process's handle table. The `object` is a typed id into the
// per-kind object pool; `rights` is the authority THIS holder has; `badge` is an
// optional caller-set tag the holding object can read back (used by IPC: a server
// stamps each client's endpoint handle with a badge so it can tell callers apart
// without a separate identity lookup — the Zircon idea).
struct HandleEntry {
    var inUse  = false
    var kind   = HandleKind.file
    var object: UInt32 = 0      // FileId/SocketId/... raw, interpreted per kind
    var rights = Rights()
    var badge: UInt64 = 0
    var cloexec = false         // survives from today's fd flag
}
```

The syscall surface gains handle-generic calls that subsume the fd calls:

```text
handle_duplicate(h, newRights) -> h'     // newRights must be a subset (attenuation)
handle_close(h)
handle_rights(h) -> Rights
handle_transfer(...)                       // only via IPC send (see §4)
```

`open`, `socket`, `accept`, `pipe` become *constructors* that mint a handle of the right kind with rights
derived from the request (`O_RDONLY` → `.read`, etc.). `read`/`write`/`lseek`/`mmap` become operations that
look up the handle, **check the per-handle right**, then dispatch on `kind`.

### 2.2 The current fd table is a special case

The mapping is direct and is exactly why C1 is *behavior-preserving*:

| Former fd-table shape (`vfs.swift`)       | Current/generalized handle table                  |
|-------------------------------------------|---------------------------------------------------|
| `FDEntry { inUse, file, cloexec }`        | `HandleEntry { inUse, kind, object, rights, … }`  |
| fd-kind tag on the shared description     | `HandleEntry.kind` (`HandleKind`)                 |
| description-readable/writable booleans    | `rights.contains(.read/.write)`                   |
| `OpenDescription.refCount` + pool         | per-kind object pool with its own refcount        |
| `(proc, fd)` index                        | `(proc, handleIndex)` index                       |
| `dup` / `dup2` (bump `refCount`)          | `handle_duplicate` (with rights ⊆ source)         |
| `vfsCloseCloexec` on exec                 | drop handles with `cloexec` on exec               |

So fds keep working as small-integer handles to `kind ∈ {file, dir, pipe, tty, socket}`; nothing about the
busybox path changes at C1. The new object kinds (`ipcEndpoint`, `vmo`, `device`, `cell`) are simply more
`HandleKind` cases that arrive in later milestones. POSIX fd numbering (lowest-free, 0/1/2 = stdio) is kept
as the *fd view* of the handle table; non-POSIX handles (an IPC endpoint, a cell control handle) need not be
small dense integers and can live in a separate index range.

### 2.3 `~Copyable` handles: the Swift-specific advantage

seL4 proves capability non-duplication with a machine-checked proof over C. Fuchsia enforces it with kernel
bookkeeping and a userland that must be careful. swift-os can get a meaningful slice of that guarantee
**from the type system**, for free, at compile time.

A kernel-internal *owning* handle should be a move-only type:

```swift
struct OwnedHandle: ~Copyable {
    let index: UInt32
    consuming func transfer(to dst: inout HandleTable) -> UInt32 { /* move, do not copy */ }
    deinit { /* drop the underlying object reference exactly once */ }
}
```

Because `OwnedHandle` is `~Copyable`:

- it **cannot be silently duplicated** — duplication must be the explicit `handle_duplicate` call, which is
  the only place attenuation (`rights ⊆ source`) is enforced;
- it **cannot be dropped twice or leaked** — `deinit` runs exactly once when the binding ends, so the
  underlying refcount/ownership is balanced by construction. This is the same move-only discipline
  ARCHITECTURE.md already mandates for page frames and locks ("Zero-cost ownership… so lifetimes are
  static"), applied to capabilities;
- the compiler, not a runtime check, rejects the accidental-copy bugs that are the classic capability
  footgun.

This does not replace the runtime handle table (userland still holds integer handles, and a malicious or
buggy process can still pass a bad integer — that is checked at the syscall boundary). It hardens the
*kernel's own* manipulation of capabilities, which is where a confused-deputy or double-free in the
authority layer would be catastrophic. It is the concrete reason "capabilities in Swift" is more than
"capabilities in C with extra syntax."

**Non-goal for the ABI:** sparse/global capability spaces (CSpaces with guards, à la seL4) and capability
derivation trees with full revocation graphs. Start with a flat per-process table and explicit
duplicate/close; a revocation graph can come later if a milestone needs cascading revoke.

---

## 3. Spawn-with-handles (replacing ambient inheritance)

This is the keystone change to the process model, and the **single most expensive thing to retrofit**, so
it should land early (C2) before more code is written assuming the fork-inherits-everything shape.

### 3.1 The target call

```swift
struct ResourceLimits {
    var memoryBytes: UInt64
    var processCount: UInt32
    var handleCount: UInt32
    var cpuTimeBudget: UInt64    // accounting first; enforcement follows (PHILOSOPHY)
}

func spawn(image: ImageRef,
           argv: [String],
           env: [String],
           inheritedHandles: [HandleSpec],   // EXACTLY these, nothing else
           limits: ResourceLimits) -> ProcessId
```

The child's handle table starts **empty** and is populated *only* from `inheritedHandles`. The default for
an ordinary program is the three stdio handles and nothing more — no implicit copy of the parent's open
files, no implicit `capFsRead`-equivalent reach over the whole namespace, no socket authority unless a
socket/endpoint handle was explicitly passed. Each entry may be **attenuated** on the way in (pass a
read-only view of a handle the parent holds read-write). This is precisely the "grant explicit capabilities
and inherited handles" step the Identity-and-login model in ARCHITECTURE.md already specifies, and the shape
the Cells section already calls for ("M6 process launch should be shaped like `spawn(image, argv, env,
inheritedHandles, limits)`").

Current state: `processSpawnChild` uses the stdio-only inheritance mode,
`processSpawnChildWithHandles` uses the explicit handle vector, and `fork`
keeps the permissive "copy every handle" compatibility mode. `copyProcessSecurity`
still copies the parent's coarse caps word; object authority is increasingly
carried by the handle set.

### 3.2 Emulating `fork` on top

busybox `ash` needs `fork`. swift-os keeps it, but as a *library/compat* operation built on the primitive,
not as the foundation — matching ARCHITECTURE.md's Syscall ABI rule ("prefer `spawn` and explicit inherited
handles over making `fork` the central process primitive… `fork` may be emulated"). `fork` is the special
case of "spawn a copy of *this* image with *all of my current handles* duplicated and the same rights" —
i.e. fork is `spawn` with `inheritedHandles = (every handle I hold, duplicated)`. The existing
`processFork` address-space clone and trap-frame copy stay; what changes is that handle inheritance routes
through the same explicit-set mechanism (with "all" as the argument) instead of a bespoke table copy. That
keeps one code path for "what does a child start with," with fork passing the permissive argument and
`spawn` passing a tight one.

### 3.3 Why early

Every program written, every service manifest authored, and every driver launched encodes an assumption
about what its children start with. If that assumption is "inherits everything" and we flip it later, every
one of those call sites is a latent over-privilege bug that must be re-audited. Flipping the default *once,
early*, while the userland is still just busybox + a few `swift_user` programs, is cheap. Flipping it after
the driver framework, the network service, and the AI-serving cells exist is a system-wide rewrite. C2 is
deliberately sequenced right after the handle table and before IPC for this reason.

---

## 4. IPC: the keystone for everything restartable

### 4.1 Why IPC is load-bearing

ARCHITECTURE.md commits to a set of things that **cannot exist without local IPC that passes handles**:

- **Restartable userland driver services** ("Driver loading model", "Future hot update model"): clients
  "communicate with it through handle-based IPC"; the kernel grants the driver an "IRQ endpoint" and
  "DMA/shared-memory windows" — those *are* handles, delivered and used over IPC.
- **The userland TCP/IP service** ("Future network stack model"): "TCP/IP as a userland service, reachable
  only through capabilities," is an IPC server. Its performance non-negotiables (zero-copy, batching, async
  rings) are IPC design requirements, not afterthoughts (see §4.3).
- **The operator console / control plane** ("Reliability and control-plane model"): a small command channel
  separate from telemetry — two IPC endpoints with different rights.
- **AI serving cells** ("Future AI-hosting model"): one model server per cell, reached by local RPC, with
  hot reload draining old generations — supervisor↔cell and client↔cell IPC.

There is a standing gap worth stating plainly: **virtio-blk and the primary
virtio-net driver still live in the kernel**, which falls short of the
documented "restartable userland driver services" vision. The virtio-input
driver has moved out (`/bin/inputd`, C5h–C5j), and `/bin/netsvc` (NS1–NS3)
drives a secondary NIC from userland, so the pattern is proven; IRQ and DMA
grants are still missing.

### 4.2 Minimal shape

Prior art to steal from, deliberately stripped down: **Solaris doors** (synchronous local RPC with
thread-handoff and credential passing), **QNX message passing** (the send/receive/reply core of a
microkernel), and **Zircon channels** (bidirectional message + handle transfer, with badges). The minimal
swift-os primitive:

```text
endpoint_create() -> (clientEnd: Handle, serverEnd: Handle)
ipc_send(endpoint, msgBytes, handles: [Handle])         // handles MOVE to receiver
ipc_recv(endpoint, into: buffer, outHandles: ...) -> (bytes, [Handle], badge)
ipc_call(endpoint, msg, handles) -> (reply, replyHandles) // send+block+reply, the doors fast path
```

Key properties:

- **Handle transfer, not copy.** A handle named in `ipc_send` is *removed* from the sender's table and
  *inserted* into the receiver's (subject to the `.transfer` right). This is how a name service hands a
  client a connected socket, how `spawn` could be expressed as "send the child its starting handles," and
  how a driver manager hands a driver its device/IRQ/DMA handles. The `~Copyable` `OwnedHandle.transfer`
  from §2.3 is exactly this move.
- **Attenuation on transfer.** *Implemented as QW5:* `ipc_send` takes `requested_rights`, and the handle
  installed in the receiver is `effective = held ∩ requested` — a fresh, attenuated `HandleEntry`. A grant
  can only ever narrow the sender's authority, never widen it (the intersection cannot conjure `.transfer`
  or `.write` the sender lacks). The `SWIFTOS_RIGHTS_ALL_INHERIT` sentinel (all-ones) is the identity
  intersection, i.e. "grant everything I hold." This is the L4/seL4-family delegation rule and the IPC twin
  of the spawn-time attenuation in §3.1.
- **Badges** let a server distinguish clients without a side-channel identity lookup: each client's
  send-capability carries a server-chosen badge that `ipc_recv` reports. This is the structural defense
  against confused-deputy for servers. *Implemented as QW4:* the badge lives on the send `HandleEntry`,
  is stamped with `ipc_badge(fd, badge)`, and is reported to the receiver by `ipc_recv_badged` (0 =
  unbadged).
- **Capability-reachable only.** An endpoint handle *is* the right to talk to the service. There is no
  global namespace of services that ambient authority can reach; you get a service by being handed its
  endpoint (typically by the supervisor / `init`).

### 4.3 Zero-copy, batching, async — tie to the network non-negotiables

The network "Performance model — non-negotiables" in ARCHITECTURE.md is, read carefully, a **specification
for the IPC layer**, because the userland network stack's data path *is* IPC. To avoid designing IPC twice,
those requirements are adopted here as first-class IPC features, not network-only optimizations:

- **Shared-memory regions (VMOs) as a handle kind.** Bulk data (packet buffers, model weight pages, file
  contents) lives in a shared region referenced by a `vmo` handle; only the *handle/descriptor* crosses the
  address-space boundary in a message, never the payload. This is requirement #1 (zero-copy, end to end).
- **Batched async rings + doorbells**, not a rendezvous per message. The control path uses
  virtio/io_uring-style shared descriptor rings: the sender enqueues N descriptors and rings a doorbell;
  the receiver drains in bulk on one wakeup. This is requirements #2 and #3 (batching everywhere; async
  notification, never sync-IPC-per-packet). Synchronous `ipc_call` remains available for control RPC (the
  doors model), but the *data* path is async rings.
- **Poll/event integration.** Doorbells must be pollable through the same event mechanism the rest of the
  system uses (today: `vfsPoll` over fds; an endpoint/ring is just another pollable handle). The network
  arc, libuv (Node), and serving loops all need one event surface.
- **Value-typed, no per-message allocation.** Preallocated message and ring slots; `~Copyable` ownership of
  buffer handles; no ARC on the send/recv path (requirement #5, and the PHILOSOPHY hot-path rule).

Designing IPC with these properties from the start is the difference between "userland services that are
multiples slower than an in-kernel monolith" and "userland services that match or beat one" (Arrakis, IX,
mTCP, Snap, cited in ARCHITECTURE.md). Retrofitting them means rewriting the data path, so they are C4
requirements, not C-later optimizations.

---

## 5. Cells — the decision

> **Recommendation: a Cell is a userland-supervisor composition over small kernel primitives, NOT a
> heavyweight in-kernel object.** The kernel keeps only a cheap per-process `CellId` tag (for accounting and
> namespace rooting); everything else that makes a "cell" is assembled in userland from primitives that
> already need to exist for other reasons.

### 5.1 The two options

**Option A — Cell as a fat kernel primitive.** Reify a `Cell` kernel object that owns the process group, the
namespace, the capability set, the resource counters, and the lifecycle state, the way **Solaris zones** and
**FreeBSD jails** are reified in their kernels. Authorization, resource control, and isolation all consult
this in-kernel object.

**Option B — Cell as a userland composition.** Define a Cell as a *bundle* of independently-useful kernel
primitives, assembled and supervised by a userland process (`init` / a cell supervisor):

```text
Cell  ≝  (a process-tree / job root)            // process control handles, supervision
       + (a set of handles / capabilities)       // §2 handle table — the cell's authority
       + (a resource-accounting domain)          // counters + limits keyed by a domain tag
       + (a VFS namespace + root view)           // per-process root/cwd, already in vfs.swift
```

The kernel does **not** have a `Cell` struct that owns all of that. It has a per-process `CellId` *tag* (one
`UInt32`, alongside today's `principal`/`session`) used for two cheap things: **resource accounting**
("charge this page/handle/CPU-tick to domain N") and **namespace rooting** ("this process's `/` resolves
within the cell's root"). This is the model **Fuchsia/Zircon** uses: there is no "container" object; a
"realm" is *composition* of jobs + handles + a namespace + a resource domain, assembled by component
manager in userland. **Genode** takes this even further — everything is recursive component composition over
capabilities, with no privileged container concept at all.

### 5.2 Why composition (the decision rationale)

This follows directly from PHILOSOPHY priority #1 ("Lightweight by design… every always-on subsystem must
justify its memory cost… and security surface") and #2 ("Simple enough to trust… avoid clever machinery when
a smaller explicit mechanism is enough"), and the decision rule "choose the smaller trusted surface."

A fat in-kernel `Cell` would **duplicate state that already exists**:

- the **process tree** already groups processes (`pParent` in `process.swift`);
- the **handle table** (§2) already holds a process's authority;
- the **namespace** already lives per-process (cwd/root in `vfs.swift`, which the Cells section already says
  should be "rooted in the current process/cell context");
- **resource accounting** is already per-process (`pResPages`, `pCpuTicks`) and only needs a domain key to
  aggregate.

Reifying a `Cell` object means a second source of truth for all of that, in the *trusted* core, that must be
kept consistent with the process tree, the handle tables, and the namespace on every operation. That is more
code, more invariants, more attack surface, and more boot-critical state — the opposite of the stated
priorities. Composition keeps the kernel's job to the one thing only the kernel can do (tag and isolate),
and pushes *policy* (what a cell contains, how it is supervised, when it restarts) to a userland supervisor
that can itself be restarted and updated.

### 5.3 The trade-off, honestly

This is not free. What composition **loses** versus zones/jails:

- **No single atomic kernel "destroy the cell" / "freeze the cell" operation.** Tearing down a cell is the
  supervisor walking the job tree and killing members, then reclaiming domain-tagged resources; there is no
  one syscall that atomically guarantees nothing in the cell still runs. Zones/jails get that atomicity from
  the kernel object. swift-os must get equivalent rigor from a correct supervisor + the resource-domain tag
  (so even a missed process is at least *contained and accounted*, and reclamation is bounded by the domain).
- **Isolation strength depends on the supervisor and the handle discipline**, not on a kernel-enforced wall.
  A bug that over-grants handles at cell creation under-isolates the cell. With jails, the kernel refuses
  cross-jail access regardless of handle bugs. Mitigation: the handle table *is* the wall — if a cell never
  receives a handle to something, it cannot name it (no ambient authority to fall back on, post-C2/C3); the
  per-process `CellId` plus a namespace root gives a coarse kernel-level backstop for VFS scoping.
- **More moving parts in userland.** The supervisor becomes a trusted component. But it is a *restartable,
  updatable* trusted component outside the kernel, which is consistent with the reliability model
  (supervisors, FDIR, restart) — preferable to growing the kernel.

What composition **gains**:

- a **small trusted core** (priority #1): the kernel learns one `UInt32` tag, not a subsystem;
- **reuse**: cells fall out of primitives (handles, jobs, namespaces, domains) that drivers, the network
  service, and serving all need anyway — no cell-specific kernel machinery;
- **flexibility**: "what a cell is" can evolve in userland (nested cells, different supervision policies)
  without kernel changes;
- **alignment** with the systems that got this right at scale recently (Fuchsia, Genode) rather than the
  monolithic-kernel ancestors (zones, jails).

**Capsicum** is the cross-check that the *capability* half is sound: FreeBSD's Capsicum showed you can
retrofit capability-mode (ambient authority dropped, rights attached to fds) onto a Unix process model
incrementally and usefully — which is essentially the C1→C3 path here. **seL4** is the cross-check on the
small-trusted-core half: a tiny capability-and-IPC kernel with everything else (including isolation domains)
built above it. swift-os sits deliberately between Capsicum's pragmatism and seL4's minimalism.

### 5.4 The CellId tag is consistent with this decision

Reserving a per-process `CellId` field now (the Cells section already asks M4 to "leave room for a `CellId`
or security context") is **not** a commitment to Option A. A tag is just an accounting/rooting key; it does
not imply a kernel `Cell` object owning state. Composition *wants* that tag — it is exactly the
resource-domain key and namespace-root selector §5.1 lists. So adding `CellId` to `ProcessSecurityContext`
(or alongside it) is the right, cheap, forward-compatible step, and it does not pre-decide the fat-object
question. C6 builds the supervisor that *uses* the tag; it does not add a kernel `Cell` struct.

---

## 6. Milestone staging (the C-series arc)

**Sequential, not parallel.** Every milestone below rewrites or extends the same three hot files
(`security.swift`, `process.swift`, `vfs.swift`) and each depends on the handle table from the one before.
Attempting these in parallel would mean three branches all rewriting `vfsProcessInit` and the process-create
path at once. They must land in order, and — per [CLAUDE.md](../CLAUDE.md) — each one **builds, boots in
QEMU, meets an acceptance test, is committed, then stops for review** before the next begins.

This arc slots after the current network work (the net-* series) in the same way the N-series followed the
M-series; naming it C1–C6 (capabilities) keeps it distinct from the M and net milestones.

| # | Milestone | What lands | Acceptance (illustrative) | Risk / note |
|---|-----------|------------|---------------------------|-------------|
| **C1** | Handle table + fds-as-handles | Implemented slice: typed `HandleEntry` table, `HandleKind`, per-handle `Rights`, and attenuation. POSIX fds remain the observable namespace. | busybox/coreutils fd behavior and handle unit tests stay green. | Landed as behavior-preserving groundwork. |
| **C2** | spawn-with-handles | Implemented slice: `spawn_handles` explicit inheritance; `spawn` is stdio-only; `fork` remains the all-handles compatibility path. | A restricted spawned child cannot reach handles it was not given. | Resource limits/env-rich spawn shape remains future work. |
| **C3** | Object-scoped authority | Implemented slice: filesystem confinement plus per-handle read/write rights. The flat `caps` word remains a coarse class gate. | Confined children cannot open outside their subtree; per-handle rights checks reject overuse. | Full bitmask retirement is not done. |
| **C4a** | Minimal handle-passing IPC | Implemented slice: `endpoint_create`, `ipc_send`, `ipc_recv`, plus the synchronous `ipc_call`/`ipc_reply_recv` reply-port verbs (QW1); byte messages, and one moved handle per message. | Processes exchange bytes and moved handles safely; a server hot loop is one `ipc_reply_recv` per request with kernel-correlated replies (`make ipc-call-test`). | Badges (`ipc_badge`, QW4) and shared-memory SPSC rings (`shmring_*`, LA3) have since landed; VMOs and a zero-copy data path remain future work. |
| **C5a-C5f** | Restartable driver-service smoke + device discovery authority envelope | Implemented slice: `/bin/drvsvcdemo` supervises `/bin/drvinputd`, restarts it, discovers the metadata-only `virtio-input-meta.0` when a keyboard is attached or `pseudo-input.0` as fallback, transfers the opaque grant, observes busy ownership, surfaces discovered MMIO metadata, proves future authority bits stay clear, proves current device-grant rights remain metadata-only, and reclaims it. | `make device-authority-test` is the aggregate C5 readiness gate; it includes the `-smp 4` QEMU driver-service/device-authority smokes and the host/static metadata-only rights guard. | The metadata-only smoke itself; real handoff landed in C5h–C5j. |
| **C5 proper** | First real userland driver over IPC (DONE, 2026-06-24) | Lift one non-boot-critical driver (candidate: **virtio-input**, then virtio-net) out of the kernel into a supervised userland service that receives device/IRQ/DMA + endpoint handles and serves clients over C4 IPC. | The driver runs as a process; killing and restarting it recovers service; clients reach it only via a handed endpoint handle. | Delivered for virtio-input with an MMIO grant + `virt_to_phys` (C5h–C5j, `make userland-driver-test`); IRQ/DMA handles are not part of it. |
| **C6** | Cell as userland composition | Add the per-process `CellId` tag (accounting domain + namespace root). A userland **cell supervisor** assembles a cell = job + handle set + resource domain + namespace, and launches a process inside it. **No kernel `Cell` object.** | Two cells with separate namespaces/roots and separate resource accounting; a process in one cannot name objects in the other (handles + namespace root); per-cell counters reported. | Delivers the Cells vision as composition (§5). The tag is cheap; the policy is userland. |
| **C6a** | Per-cell resource-accounting domain (DONE, 2026-06-24) | Implemented slice: `SYS_cell_stat(107)` aggregates one `CellId`'s live `{processes, residentPages, cpuTicks, handles}` by an on-demand scan keyed on the existing per-process `CellId` tag — **no per-cell counter table, zero per-op cost**; reaped charge drops out for free. Gated on `capProcessInspect`. Everything still runs in `globalCell`. | `make cell-accounting-test`: the `/bin/cellstatprobe` boot probe forks children, asserts the aggregate tracks the live processes (+ pages/handles) and reclaims a reaped process's charge. Single-core + `-smp 4`. | Cell creation/namespace/limits/teardown (C6b–C6d) are the remaining slices. |
| **C6b** | Cell creation + control handle + spawn-into-cell (DONE, 2026-06-24) | Implemented slice: `HandleKind.cell` (an opaque, transferable capability token, no byte stream); a bounded `cells[]` registry (index 0 = globalCell). `SYS_cell_create(108)` (capConsole) mints a fresh CellId + control-handle fd; `SYS_cell_spawn(109)` launches a child into the cell named by a held handle (**authority by handle** — EBADF without it), tagging the child before it can run, so its resources charge to the new domain. Closing the handle does NOT free the cell (teardown is C6d). | `make cell-create-test`: `/bin/cellcreateprobe` refuses a spawn without the handle, creates cell 2, launches `/bin/cellchild` into it, and asserts the child is charged to cell 2 (not globalCell) and reclaimed on reap. Single-core + `-smp 4`. | Cell namespace root (C6c) and limits/teardown (C6d) remain. The cell shares the global VFS root until C6c. |
| **C6c** | Per-cell namespace root (DONE, 2026-06-24) | Implemented slice: `CellSlot.root` carries a VFS root node (0 = unconfined). `SYS_cell_create` grows a `root_path` arg; `vfsProcessInit` sets a spawned member's C3 confinement root + cwd in `VFSProcessState` to the cell root, so it resolves `/` within the subtree and anything outside (including the global root) is refused by the existing `isDescendant` check. Pure C3 reuse — no per-cell mount table. | `make cell-namespace-test`: `/bin/cellnsprobe` roots a cell at /www, and `/bin/cellnschild` resolves a file inside but is refused /etc and `/`; the default cell stays unconfined; the C3 confinement markers stay green. Single-core + `-smp 4`. | Lifecycle/teardown + optional per-cell limits (C6d) remain. |
| **C6d** | Cell lifecycle: resource cap + enumerate + teardown (DONE, 2026-06-24) | Implemented slice: a hard resident-page cap (`cell_create` `page_cap` arg) refused at spawn-into-cell time (ENOMEM past the ceiling); `SYS_cell_pids(110)` enumerates a cell's members by tag; `SYS_cell_destroy(111)` frees the CellId, refused EBUSY while members live. Monotonic per-cell generation + a generation stamp on the `.cell` handle make a handle stale after destroy + slot reuse (no confused deputy). | `make cell-lifecycle-test`: `/bin/cellcapprobe` caps a cell, spawns until the cap refuses, enumerates members, proves destroy is EBUSY while live, then reaps + frees the CellId and reuses it (stale handle rejected). Single-core + `-smp 4`. | C6e end-to-end payoff + richer limits (handle/CPU caps, intra-member page enforcement) remain. No atomic kernel destroy (§5.3) — teardown is the supervisor walking the enumerated job tree. |
| **C6e** | One service per cell, end to end (DONE, 2026-06-24) | The payoff: `/bin/cellsvcprobe` assembles a cell = { a /www namespace root + a restricted handle set + a resident-page cap }, `cell_spawn`s a real request/reply service `/bin/cellhello` inside it (granted only stdout + the two RPC endpoint ends), drives a live `ping`→`pong` round-trip, confirms `cell_stat` charges it, then stops + reaps it and `cell_destroy`s the cell. The service proves its own isolation (a path outside /www denied; the ungranted fd 0 absent). | `make cell-service-test`: the cell-assembly + the service's isolation proofs + the pong round-trip + `processes=1` + clean teardown + `cellsvcprobe: OK`. Single-core + `-smp 4`. | Richer limits (C7a/C7b), nested cells, and lifting a production service into a cell (C7c/C7d) remain. |
| **C7a** | Intra-member resident-page cap enforcement (DONE, 2026-06-24) | Closes the C6d gap that the page cap was spawn-time-only: a single member could grow its own heap/mmap past the cap. A guard helper `processCellGrowthAllowed(slot, addPages)` is consulted at the per-process resident-page growth sites (`processSbrk`, both `processMmap` commit paths, `processMprotect` anon-commit, `processMapSharedFrames`), refusing with ENOMEM before allocating, so a capped cell's *aggregate* can never exceed its cap. Zero-cost for `globalCell` (one integer compare, no lock/scan). | `make cell-page-cap-test`: `/bin/cellgrowprobe` caps a cell + launches `/bin/cellgrower`; the grower `sbrk`s until refused (cap bites mid-member), confirms `mmap` is also refused (cross-path), and `cell_stat.residentPages <= cap` while an uncapped global member grows past `cap` pages unaffected. Single-core + `-smp 4`. | Out of scope: demand-paged file faults + device MMIO map (charged but not hard-refused). Handle cap (C7b), persistent restart/FDIR supervisor (C7c), real service in a cell (C7d) remain. |
| **C7b** | Per-cell handle cap (DONE, 2026-06-24) | The analogue of the page cap, **folded into `cell_create`** (symmetric, no new syscall): `cell_create(root, page_cap, handle_cap, out_cell_id)`; `CellSlot.handleCap`. Enforced at the user-facing handle constructors via an `allocUserFD` wrapper (open/dup/`handleDuplicate`/`F_DUPFD`/pipe/openpty/socketpair/endpoint/socket/accept) plus an inline `dup2` guard — a capped member minting a handle past the cell's aggregate count is refused with **EMFILE**. Delegation (spawn-grant install, IPC handle transfer) is NOT capped. Zero-cost for `globalCell`. | `make cell-handle-cap-test`: `/bin/cellhandleprobe` caps a cell + launches `/bin/cellopener`; the opener `open()`s until refused (EMFILE), `cell_stat.handles <= cap`, and an uncapped global member opens past `cap` handles unaffected. Single-core + `-smp 4`. | Persistent restart/FDIR supervisor (C7c), real service in a cell (C7d) remain. Optional CPU/tick budget deferred (needs scheduler integration). |
| **C7c** | Persistent restart/FDIR cell supervisor (DONE, 2026-06-24) | A dedicated long-running **`/bin/cell-supervisor`** hosts **`/bin/cell-svc`** in a cell, detects its exit/crash via `waitpid`, tears the cell down (`cell_pids` → reap → `cell_destroy`), and restarts in a FRESH cell (a different CellId, allocated before the faulted one is reclaimed) with accounting reclaimed across generations and **bounded restarts** (3) so a crash loop halts. Each cell carries the C7a page cap + C7b handle cap. | `make cell-supervisor-test`: gen 1 up (ping→pong) → faulted → gen 2 in a fresh CellId → gen 1 reclaimed; then a crash-looping service is restarted to the cap and halted. Single-core + `-smp 4`. | C7d (lift a real in-tree service into the supervised cell) remains. CPU/tick budget deferred. |
| **C7d** | A real in-tree service in a supervised cell (DONE, 2026-06-24) | The C7 payoff: lift the EXISTING real service **`/bin/kv`** (in-memory KV store) into a supervised cell, unchanged, over pipes. **`/bin/cell-kv-supervisor`** assembles a cell { `/tmp` root + page cap + handle cap }, `cell_spawn`s kv with exactly two handles (stdin + stdout pipes), drives a real `SET`/`GET` round-trip, asserts isolation + accounting, faults it (closes stdin), detects the exit, restarts in a FRESH cell whose store is empty (`GET` → `(nil)`, proving a new process), then reclaims + tears down. Caps generous (4096/16) so a real service is not strangled. | `make cell-kv-supervisor-test`: round-trip + isolation + fresh-cell restart + fresh-state + clean teardown + `cell-kv-supervisor: OK`. Single-core + `-smp 4`. | **C7 arc complete.** Optional CPU/tick budget, nested cells, and lifting a production service into a cell remain. |

Dependencies are strict: C2 needs C1's handle table; C3 needs C2's
explicit-grant model to have something to scope; C4 builds endpoint/VMO handle
kinds on C1's table and transfers them with C2's move mechanism; C5 is the
first thing that needs C1-C4 at once; C6 needs C5's supervisor pattern and C4's
IPC to assemble a cell. The implemented C1-C5f slices do not remove those
dependencies for the remaining richer work.

---

## 7. Explicit non-goals (this design)

- **Not** a global/sparse capability space with guards and full derivation/revocation graphs (seL4 CSpaces).
  Flat per-process tables + explicit duplicate/close first; cascading revocation only if a milestone needs
  it.
- **Not** a fat in-kernel `Cell`/zone/jail object (§5 — the whole point).
- **Not** network isolation, OCI/Docker images, image registries, overlay layers, seccomp-style policy VMs,
  nested cells, or live migration — all already postponed by ARCHITECTURE.md and unchanged here.
- **Not** a lock-free or per-CPU-sharded IPC layer. Handle tables and endpoints are lock-protected and run
  under SMP (the IPC tests run at `-smp 4`), but IPC scaling across CPUs is not designed for.
- **Not** a rewrite of `principal`/`session`. Those stay; handles and rights sit *beside* them. A principal
  still identifies *who*; handles increasingly carry *what you may touch*. The flat `caps` word narrows to a
  coarse gate (or retires) as object handles take over object-scoped authority.
- **Not** fully implemented. C1-C5f, C5 proper, the full C6a–C6e cell arc, and the full
  C7a–C7d arc (intra-member page cap + per-cell handle cap + persistent restart/FDIR
  supervisor + a real in-tree service in a supervised cell) exist (accounting → creation →
  namespace → lifecycle → one-service-per-cell → hardened page + handle caps → supervised
  restart → real service hosted). Richer IPC, an optional per-cell CPU budget, nested
  cells, and lifting a production service (the hosted site / a model server) into a cell
  remain planned work.

---

## 8. Prior art

- **seL4** — minimal capability-and-IPC microkernel; the gold standard for "small trusted core + everything
  above it." Cross-check for §2/§5.
- **Fuchsia / Zircon** — typed kernel object handles, rights, badges, handle transfer over channels; realms
  as *composition* (jobs + handles + namespaces), not a container object. The direct model for §2 and §5.
- **Genode** — recursive component composition over capabilities, no privileged container concept; the
  far end of the composition argument.
- **Capsicum (FreeBSD)** — incremental capability mode over a Unix process: ambient authority dropped,
  rights attached to fds. The model for the C1→C3 migration path.
- **FreeBSD jails / Solaris zones** — the reified-in-kernel isolation domains we are *not* copying (§5.1),
  and the source of the honest trade-offs in §5.3.
- **Solaris doors / QNX messages / Zircon channels** — local IPC: synchronous handoff RPC, the
  send/receive/reply core, bidirectional message+handle transfer. The model for §4.
- **Arrakis / IX / mTCP / Google Snap** — userland-service data-path performance via zero-copy, batching,
  and async rings; the evidence behind the §4.3 non-negotiables (and already cited in ARCHITECTURE.md).
