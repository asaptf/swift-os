# PHILOSOPHY

swift-os is a full-fledged, modern operating system with a clear security and performance model. Its flagship
profile is **application & AI hosting**; **embedded/appliance** deployment is a co-primary profile; **desktop
use is not excluded**. The same minimalist core serves all three — they differ in which optional services and
devices are present, not in the kernel. The project is not trying to become a general-purpose
legacy-compatible Unix. Its guiding value is *efficient, reliable minimalism*: it chooses clarity, speed,
isolation, and testable correctness over broad compatibility, and it pursues minimalism by **removing legacy**
rather than emulating it.

## Product Implications

Use the philosophy as a decision filter before promising support, accepting a
porting requirement, or changing the default image. The product promise is a
small, explicit, testable OS profile; claims should point to the guide and proof
that make the claim concrete.

| Question | SwiftOS stance | Read next | Proof to cite |
| --- | --- | --- | --- |
| Can this workload run unchanged from Linux? | No; rebuild from source against the SwiftOS ABI or port it deliberately | [Compatibility Guide](COMPATIBILITY_GUIDE.md), [Porting Guide](PORTING_GUIDE.md) | Workload intake plus focused QEMU or package test |
| Should this become default system software? | Only if it belongs in the immutable base image and justifies boot, memory, security, and maintenance cost | [Base Image](BASE_IMAGE.md), [Deployment Guide](DEPLOYMENT_GUIDE.md) | Base-image hash, boot log, and focused command/service test |
| Should optional software be packaged instead? | Yes; optional programs should use `.swpkg`, package-store, signed repository, or ports recipes | [Package Guide](PACKAGE_GUIDE.md), [Package Build Automation Guide](PACKAGE_BUILD_AUTOMATION.md) | Package fixture, repository install smoke, or ports seed proof |
| Does a feature need ambient root authority? | Prefer explicit capabilities, handle rights, and scoped delegation | [Security Guide](SECURITY_GUIDE.md), [Capabilities](CAPABILITIES.md) | Capability/handle test evidence and support bundle |
| Is broader compatibility worth added legacy surface? | Only when the compatibility layer is narrow, isolated, useful, and tested | [API Reference](API_REFERENCE.md), [Application Cookbook](APPLICATION_COOKBOOK.md) | API verification map plus source-port or app test |
| Is a future profile ready to advertise? | Advertise only checked behavior; label roadmap work as roadmap work | [Release Notes](RELEASE_NOTES.md), [Risk Remediation Roadmap](RISK_REMEDIATION_ROADMAP.md) | Release validation matrix and current known-limits list |
| Is this feature legible to an automated operator? | Prefer a definite machine-readable verdict — structured output, honest exit codes, readiness as an oracle — over human-formatted text a caller must scrape | [Agent-Operated Workflow](AGENT_WORKFLOW.md), [Observability Guide](OBSERVABILITY_GUIDE.md) | A check that consumes the output programmatically, with no timed sleep |

## Core priorities

Priorities are ordered. When they conflict, the earlier priority wins unless the maintainer explicitly
decides otherwise.

1. **Lightweight by design.** Keep the kernel and default system small. Every always-on subsystem must justify
   its memory cost, CPU cost, boot-time cost, and security surface.
2. **Simple enough to trust.** Prefer designs that can be understood, tested, audited, and debugged. Avoid
   clever machinery when a smaller explicit mechanism is enough.
3. **Secure by construction.** Reduce ambient authority, global mutable state, unchecked sharing, and
   unnecessary privileged code. Fewer privileged components means fewer failure and attack points.
4. **Correctness proven by tests.** Each milestone must ship executable checks. Important invariants should be
   tested at the lowest practical layer and again through integration or QEMU boot assertions.
5. **Modern over legacy.** Support modern server workloads and intentionally rebuilt userland tools. Do not
   add legacy ABIs, old platform quirks, or compatibility layers unless they directly serve the project's
   goals and remain isolated.
6. **Fast boot and fast steady state.** Boot time is a product feature. Runtime paths should minimize
   allocation, locking, scheduler overhead, and avoidable copying.
7. **Modular, but not fragmented.** Keep clear ownership boundaries between architecture code, memory
   management, scheduler, VFS, drivers, runtime support, and userland services. Modularity must make the
   system easier to reason about, not add needless indirection.

## Who operates the system

The hosting profile assumes a second kind of operator beside the human
administrator: an **autonomous agent** that writes an application, deploys it,
verifies it, and iterates without a human in each cycle. This is a distinct
meaning of "AI" from the flagship AI *workload* (serving models, see
[AI Hosting Guide](AI_HOSTING_GUIDE.md)), and the two should not be conflated.

The stance, recorded in full in
[Agent-Operated Workflow](AGENT_WORKFLOW.md): an automated operator needs a
substrate that is deterministic, disposable, safely isolated, and
machine-legible. Those are the properties the immutable signed base, Cells, and
capability-scoped authority already provide for hosting — the claim is that they
are the same properties, not that agents need new machinery. Speed matters, but
it is one property of four and not the first: a fast environment an agent cannot
trust or cannot interrogate is worth less than a slower one it can.

Two guardrails keep this from becoming a slogan:

- **It is a hypothesis until measured.** No latency or cost advantage may be
  advertised before the benchmark in that note has been run against container
  baselines. This is the same rule as any other unverified profile claim.
- **It does not reopen the compatibility stance.** The absence of a Linux ABI is
  a real headwind for this positioning — portability is precisely what makes the
  incumbent stacks attractive to an agent — and the answer is to scope the claim
  to applications built against our own ABI, never to add OCI or Linux
  compatibility to serve it.

## Swift as a systems language

The kernel is written in Embedded Swift, but it must meet the standards expected from a high-quality C kernel:

- predictable code generation and explicit low-level control;
- no Foundation and no full standard library in the kernel;
- value types and `Unsafe*` pointers for low-level data structures;
- move-only ownership (`~Copyable`) for resources such as pages, handles, locks, and mappings;
- protocols as compile-time capability interfaces for drivers, filesystems, HAL seams, and test doubles;
- classes only when the heap is available and the ARC cost is acceptable;
- no hidden allocation or reference-counting traffic on hot paths;
- clear boundaries around assembly and C helper code.

Swift is not an excuse for abstraction overhead. It is used because its type system, ownership model, and
modern tooling can make low-level code safer without giving up control.

Protocol-oriented design is encouraged when it keeps interfaces small and statically dispatched. Prefer
generic constraints such as `func use<D: BlockDevice>(_ device: inout D)` over existential storage such as
`any BlockDevice` in kernel code. Runtime polymorphism should remain explicit: tagged tables, fixed operation
tables, or handle registries are easier to audit in freestanding code than hidden allocation or witness-box
machinery.

## Security model

swift-os should move toward explicit authority:

- one address space per process;
- capability-like handles for files, devices, IPC endpoints, clocks, and process control;
- cells as isolation and resource domains (delivered in C6–C7 as userland composition over a kernel `CellId` tag);
- identity as principals, sessions, cells, and capabilities rather than Unix `root` as the primary authority;
- private namespaces where isolation requires them;
- restartable userland driver services where possible;
- small trusted kernel core.

The system should avoid a design where "root can do everything" becomes the primary security mechanism.
POSIX-like APIs may exist for porting, but kernel internals should check explicit rights.

## Compatibility stance

swift-os is not a Linux clone and does not provide the Linux syscall ABI. Userland tools are rebuilt from
source against the swift-os syscall surface and libc port.

Compatibility is acceptable when it is narrow, testable, and useful:

- POSIX-like file and process concepts for porting;
- statically linked C programs for bring-up;
- newlib first, musl possible later;
- future support for Swift apps, Node.js, JVM, and AI-hosting requirements when they do not distort the core
  model.

Compatibility is rejected when it imports legacy complexity:

- Linux ABI compatibility;
- broad amd64/x86-64 bring-up before the aarch64 system is proven;
- dynamic linking in the early system;
- broad kernel-module ABI;
- Docker/OCI compatibility as a core OS goal;
- filesystem crash-consistency machinery before the project needs persistent writable storage;
- mutable root filesystem updates instead of signed immutable image updates.

## Modularity model

Modularity should follow ownership and fault boundaries:

- architecture-specific code lives under `arch/<target>/`;
- memory management owns page allocation, virtual mappings, and heap policy;
- scheduler owns runnable entities and preemption policy;
- VFS owns path resolution and filesystem dispatch;
- boot-critical drivers may live in the kernel;
- non-critical drivers should become restartable userland services;
- cells provide isolation and resource boundaries for groups of processes.

Avoid "module" designs that merely split files while preserving hidden global coupling.

## Observability

A small OS still needs deep visibility. Debuggability is part of reliability.

The system should grow:

- cheap boot progress markers;
- kernel counters;
- structured tracepoints;
- per-process and per-cell accounting;
- AI-serving metrics such as latency, throughput, model load time, memory pressure, and cell restarts;
- health states for critical services, drivers, cells, and update generations;
- driver state and version reporting;
- boot tests that catch accidental behavioral and timing regressions.

Observability should be built into the architecture, not bolted on after the system becomes opaque.

## Decision rules

When choosing between designs:

- choose the smaller trusted surface;
- choose explicit ownership over implicit sharing;
- choose explicit recovery paths over ad hoc failure handling;
- choose measured behavior over assumptions;
- choose static structure on boot-critical paths;
- choose staged initialization and lazy services over a large early service manager;
- choose simple, typed, validated configuration over flexible but surprising formats;
- choose restartable services over privileged in-kernel code when practical;
- choose dynamic resource accounting over baked-in boot-time capacity assumptions;
- choose a typed kernel object over an unstructured integer or pointer;
- choose one well-tested path over multiple partially working paths;
- choose post-M8 documentation over premature implementation for long-horizon features.

## Current focus

The implementation target is aarch64 (QEMU `virt`, plus a UEFI+GPT disk path). Work is organized in phases:

- **Phase 0 — bring-up (done, historical).** M0–M13 + the N-series network stack. The system boots,
  isolates each process with the MMU, runs a native Swift userland, and has an in-kernel TCP/IP stack. The
  bring-up userland was a statically linked busybox `sh`; the native Swift userland is now the direction.
- **Phase 1 — hardening for the product profile.** The capability/handle model (C1–C7, including Cells)
  and SMP (S0–S5) are delivered, and the first drivers run as restartable userland services (virtio-input,
  and a userland net service on a secondary NIC). The block driver, the primary NIC driver, and the TCP/IP
  stack still live in the kernel. See `docs/RISK_REMEDIATION_ROADMAP.md`.
- **Phase 2 — full-OS capabilities.** Partly built: A/B kernel + base updates with rollback and kernel-slot
  health confirmation, an opt-in Node.js runtime (`INCLUDE_NODE=1`), and serving counters in `llmd`
  (`/metrics`). Still forward: system-wide observability, production update channels, JVM hosting, and the
  embedded footprint profile.

AI-hosting is the flagship hosting workload, and embedded/appliance use is a co-primary profile; both build on
the same core. The base userland and networking already exist — the focus now is making the core
concurrency-safe and capability-honest enough to carry these profiles credibly.
