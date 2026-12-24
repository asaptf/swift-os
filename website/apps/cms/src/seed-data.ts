/* Seed content for the swift-os website CMS. It mirrors
 * apps/web/src/lib/content/defaults.ts, so a fresh database renders the site
 * exactly like the bundled content. apps/web/tests/seed.test.ts checks that. */

export const home = {
  title: 'An operating system written in Swift.',
  leadHtml:
    'swift-os is built from scratch for 64-bit ARM. The kernel, TCP/IP stack and command-line tools are written in Embedded Swift.',
  hostedHeading: 'swift-os sent you this page',
  hostedLead:
    'swiftos.tech runs on swift-os, on an ARM virtual machine at Hetzner Cloud. Your request went through these five parts of the system.',
  featuresHeading: 'Inside swift-os',
  featuresLead:
    'The core is small on purpose. Programs are rebuilt from source against its own system calls and linked statically.',
  features: [
    { title: 'Kernel', bodyHtml: 'Freestanding Embedded Swift, without Foundation or the full standard library.' },
    { title: 'Isolation', bodyHtml: 'Each process has its own address space. Access depends on a capability mask and the rights on each handle. There is no all-powerful user ID.' },
    { title: 'Scheduling', bodyHtml: 'Processes run across CPU cores. Tested with four.' },
    { title: 'Networking', bodyHtml: 'TCP, UDP, DNS and DHCP in the kernel, with the protocol code written in Swift.' },
    { title: 'Storage', bodyHtml: 'A signed, read-only system image. <code>/tmp</code> is cleared on reboot and <code>/data</code> is kept.' },
    { title: 'Applications', bodyHtml: 'nginx, SQLite, Node.js 24.16 with npm, and a small language model served by a native Swift program.' }
  ],
  statusHeading: 'Where it stands',
  statusLead: 'swift-os is a learning project and is not ready for production.',
  statusItems: [
    { label: 'Boot on QEMU and an ARM VM', state: 'works' },
    { label: 'Four CPU cores', state: 'works' },
    { label: 'nginx with HTTPS', state: 'works' },
    { label: 'Node.js and npm', state: 'works' },
    { label: 'Signed updates with rollback', state: 'works' },
    { label: 'Disk and network drivers in userland', state: 'active' },
    { label: 'Network stack as a separate service', state: 'active' },
    { label: 'Interrupt and DMA grants for drivers', state: 'active' },
    { label: 'Remaining signal handling', state: 'active' },
    { label: 'Running Linux binaries', state: 'out' },
    { label: 'x86-64', state: 'out' },
    { label: 'Dynamic linking', state: 'out' },
    { label: 'Docker images', state: 'out' }
  ]
};

export const statusPage = {
  heading: 'System status',
  lead: 'What runs today, what is being built and what the project will not do. Each row in the first table has a command that checks it.',
  limitations: [
    { title: 'Not for production', bodyHtml: 'swift-os is a learning project. Expect rough edges and breaking changes.' },
    { title: 'No journal', bodyHtml: 'The <code>/data</code> filesystem has no journal. Programs call <code>fsync</code> and keep their own, as SQLite does.' },
    { title: 'CPU only', bodyHtml: 'Language models run on the CPU. There is no GPU support.' }
  ],
  nonGoals: [
    { title: 'Linux binaries', bodyHtml: 'swift-os has its own system calls. Programs are rebuilt from source.' },
    { title: 'x86-64', bodyHtml: 'AArch64 is the only target.' },
    { title: 'Dynamic linking', bodyHtml: 'Every program is linked statically.' },
    { title: 'Docker images', bodyHtml: 'Isolation comes from the system itself. Container images are not supported.' }
  ]
};

export const capabilities = [
  { name: 'Boot', detail: 'UEFI boot from a GPT disk, on QEMU and on the Hetzner Cloud ARM VM that serves this site.', command: 'make hetzner-deploy-test', order: 1 },
  { name: 'Multiple cores', detail: 'Processes are scheduled across CPUs. Tested with four, including TLB shootdown between them.', command: 'make smp-test', order: 2 },
  { name: 'Process isolation', detail: 'Each process has its own address space, a capability mask and explicit rights on every handle.', command: 'make test', order: 3 },
  { name: 'Swift userland', detail: 'Command-line tools, <code>ps</code>, <code>top</code> and an SSH server run unprivileged.', command: 'make test', order: 4 },
  { name: 'Networking', detail: 'DHCP, DNS, TCP and UDP. The protocol code is written in Swift.', command: 'make test', order: 5 },
  { name: 'nginx and HTTPS', detail: 'A static build of nginx serves this site.', command: 'make nginx-tls-test', order: 6 },
  { name: 'Persistent storage', detail: 'Files in <code>/data</code> survive a reboot. SQLite relies on its <code>fsync</code>.', command: 'make datafs-sqlite-test', order: 7 },
  { name: 'Signed updates', detail: 'A new kernel and system image boot on trial and roll back if they are not confirmed.', command: 'make os-update-test', order: 8 },
  { name: 'Packages', detail: 'Signed packages install from a file or a static repository.', command: 'make package-repo-install-test', order: 9 },
  { name: 'Language model', detail: '<code>/bin/llmd</code> answers completions over HTTP on the CPU.', command: 'make llm-serve-disk-test', order: 10 },
  { name: 'Node.js 24.16', detail: 'Runs on V8 without a JIT, as an optional build.', command: 'make node-test', order: 11 },
  { name: 'npm', detail: 'The bundled npm command runs with the same build.', command: 'make npm-test', order: 12 }
];

export const roadmapItems = [
  { phase: 'done', label: 'Typed handles and explicit rights', order: 1 },
  { phase: 'done', label: 'Scheduling across CPU cores', order: 2 },
  { phase: 'done', label: 'Keyboard driver in userland', order: 3 },
  { phase: 'done', label: 'Signed A/B updates with rollback', order: 4 },
  { phase: 'done', label: 'Hosting this site on an ARM VM', order: 5 },
  { phase: 'active', label: 'Moving the disk driver, the main network driver and the network stack out of the kernel', order: 6 },
  { phase: 'active', label: 'Interrupt and DMA grants for userland drivers', order: 7 },
  { phase: 'active', label: 'Process groups and the rest of signal handling', order: 8 },
  { phase: 'planned', label: 'JVM hosting', order: 9 },
  { phase: 'planned', label: 'System-wide metrics', order: 10 },
  { phase: 'planned', label: 'A smaller image for embedded devices', order: 11 }
];

export const quickstartPage = {
  heading: 'Run swift-os locally',
  leadHtml:
    'Build swift-os from source and boot it in QEMU. You need to compile the C library and the shell once; later builds are quick.',
  needHtml:
    '<strong>Before you start</strong>You need <code>qemu-system-aarch64</code>, LLVM with LLD, an <code>aarch64-elf</code> GCC and the pinned Swift toolchain. The <a class="link" href="/docs/installation-guide">installation guide</a> lists exact versions.',
  tracks: [
    {
      key: 'mac',
      label: 'macOS',
      steps: [
        {
          title: 'Install the tools',
          bodyHtml:
            'Apple Silicon is the main development platform. Install the Swift 6.3.2 release toolchain from <a class="link" href="https://www.swift.org/install/macos/">swift.org</a>, then the rest with Homebrew.',
          command: 'brew install qemu llvm lld aarch64-elf-gcc aarch64-elf-binutils'
        },
        {
          title: 'Get the source',
          command: 'git clone https://github.com/asaptf/swift-os\ncd swift-os'
        },
        {
          title: 'Build the C library and shell',
          bodyHtml: 'You only do this once. It cross-compiles newlib and busybox for swift-os.',
          command: 'make newlib && make busybox'
        },
        {
          title: 'Build and boot',
          bodyHtml: 'This builds the kernel and the signed system image, then starts QEMU in your terminal.',
          command: 'make build && make run',
          expectedTitle: 'Serial console',
          expected: `swift-os login: root
Password:
Welcome to swift-os, root
session: principal=1 session=1 caps=63
console-login: shell ready`
        },
        {
          title: 'Look around',
          bodyHtml: 'Sign in with <code>root</code> and <code>swordfish</code>, then try a few commands.',
          commandTitle: 'In swift-os',
          command: `id
ps
ls -l /
netinfo
cat /etc/motd`
        }
      ],
      footWarnHtml:
        '<strong>Leaving QEMU</strong>Press <kbd>Ctrl-A</kbd>, then <kbd>X</kbd>. Files in <code>/tmp</code> are lost at that point. Files in <code>/data</code> are kept in <code>build/data.img</code>.'
    },
    {
      key: 'linux',
      label: 'Linux',
      noteHtml:
        'The build also works on Linux, where CI runs it. <code>ci/toolchain.mk</code> sets the Linux tool paths. Install QEMU, LLVM, LLD and the Swift toolchain first.',
      command: `git clone https://github.com/asaptf/swift-os
cd swift-os
make newlib && make busybox
make build && make run`
    },
    {
      key: 'uefi',
      label: 'UEFI disk',
      noteHtml:
        'Boot from a GPT disk image through UEFI firmware, the way a real machine does, in place of QEMU’s direct kernel load.',
      command: `make disk
make disk-run`
    },
    {
      key: 'net',
      label: 'Networking',
      noteHtml:
        'QEMU gives swift-os the address <code>10.0.2.15</code> over DHCP. These commands run inside swift-os.',
      commandTitle: 'In swift-os',
      command: `netinfo
nslookup example.com
httpd 8080`
    }
  ]
};

export const glossaryTerms = [
  { key: 'kernel', definition: 'The trusted core of the OS. It runs at the highest privilege (EL1), owns memory and hardware, and mediates everything userland programs are allowed to do.' },
  { key: 'el0', definition: 'Exception Level 0 — the unprivileged mode where normal applications run on AArch64. Code here cannot touch hardware directly; it must ask the kernel via syscalls.' },
  { key: 'el1', definition: 'Exception Level 1 — the privileged kernel mode on AArch64. The MMU, scheduler, and drivers live here.' },
  { key: 'mmu', definition: 'Memory Management Unit — hardware that maps virtual addresses to physical ones. swift-os uses it to give each process its own isolated address space (its own TTBR0).' },
  { key: 'capability', definition: 'An unforgeable token granting a specific right to a specific object. In swift-os a process has a mask of capabilities, and each open handle has its own rights.' },
  { key: 'embedded swift', definition: 'A mode of Swift that compiles without the full runtime, standard library, or garbage collector — suitable for freestanding kernel and bare-metal code. The swift-os kernel is written in it.' },
  { key: 'tmpfs', definition: 'A filesystem that lives in RAM. Fast, and it vanishes on reboot — swift-os mounts writable /tmp this way over a signed read-only base image. Durable state goes to /data instead.' },
  { key: 'datafs', definition: 'swift-os’s persistent on-disk filesystem, mounted at /data on a dedicated virtio-blk data disk. Unlike the read-only base image and the RAM-backed /tmp, files written under /data survive reboot; SQLite databases there are crash-safe via fsync.' },
  { key: 'virtio-net', definition: 'A paravirtualized network device. Under QEMU it is the NIC the in-kernel pure-Swift TCP/IP stack drives.' },
  { key: 'uefi', definition: 'Unified Extensible Firmware Interface — the modern firmware standard that hands control to the bootloader (BOOTAA64.EFI), replacing legacy BIOS.' },
  { key: 'syscall', definition: 'A controlled doorway from EL0 into EL1: a userland program requests a privileged operation and the kernel decides whether to perform it. swift-os has its own POSIX-like syscall surface, not the Linux ABI.' },
  { key: 'llmd', definition: 'The native Swift inference daemon — serves a TinyStories transformer over HTTP (GET /health, POST /completion). swift-os’s proof of the application & AI-hosting profile.' },
  { key: 'swpkg', definition: 'swift-os’s signed package format. Packages install from a signed static repository into a content-addressed store, verified by Ed25519 signature + SHA-256.' }
];

export const faqs = [
  { question: 'Is this a Linux distribution?', answerHtml: 'No. swift-os has its own kernel and its own system calls, and it does not run Linux programs. Programs are rebuilt from source and linked statically.', category: 'General', order: 1 },
  { question: 'Why Swift?', answerHtml: 'Embedded Swift offers value types, ownership and checked memory access without a garbage collector or a large runtime. That suits a small kernel. Some C and assembly remain, mainly in third-party code and at the hardware boundary.', category: 'General', order: 2 },
  { question: 'Is this site really served by swift-os?', answerHtml: 'Yes. nginx runs on swift-os on an ARM virtual machine at Hetzner Cloud, using the kernel’s own TCP/IP stack. The pages are static files generated with SvelteKit.', category: 'General', order: 3 },
  { question: 'Can I use it in production?', answerHtml: 'No. It is a learning project with rough edges. The <a class="link" href="/status">status page</a> lists what works and what is missing.', category: 'General', order: 4 },
  { question: 'What hardware does it run on?', answerHtml: '64-bit ARM only. It is developed on the QEMU <code>virt</code> machine and also boots on a Hetzner Cloud ARM VM. x86-64 is out of scope.', category: 'Running it', order: 5 },
  { question: 'How do I run it?', answerHtml: 'Follow the <a class="link" href="/quickstart">quickstart</a> to build it and boot it in QEMU on macOS or Linux.', category: 'Running it', order: 6 },
  { question: 'Do files survive a reboot?', answerHtml: 'Files in <code>/data</code> do. The system image is read-only, and <code>/tmp</code> lives in memory and is cleared on reboot.', category: 'Running it', order: 7 },
  { question: 'Does it use more than one CPU core?', answerHtml: 'Yes. Processes are scheduled across cores, and the tests run with four. <code>make run</code> starts one core by default.', category: 'Running it', order: 8 },
  { question: 'Does it run Node.js?', answerHtml: 'Yes, as an optional build. Node.js 24.16 and npm run on V8 without a JIT, so heavy JavaScript is slow. The JVM is planned.', category: 'Running it', order: 9 },
  { question: 'Does it run language models?', answerHtml: 'It runs small ones on the CPU. <code>/bin/llmd</code> is a native Swift server that answers completions over HTTP. There is no GPU support.', category: 'Running it', order: 10 }
];

export const articles = [
  {
    slug: 'why-swift-for-an-os',
    title: 'Why Swift for an OS?',
    excerpt: 'What Embedded Swift brings to a kernel, and what the project gives up to use it.',
    date: '2026-05-30',
    body: `Most kernels are written in C, and for good reasons: it is close to the metal, predictable, and universally supported. The price is manual memory management, undefined behavior, and a class of bugs that tooling only partly contains.

## What Embedded Swift is

**Embedded Swift** compiles Swift without a garbage collector or a heavy runtime. The swift-os kernel is fully freestanding: no Foundation, no standard library. You keep value types, \`~Copyable\` ownership with \`deinit\` for resources (pages, locks, handles), and the type system; you drop the parts that assume an allocator and a runtime are always present.

## What the kernel gives up

The low levels use value types and \`Unsafe*\` pointers. Classes appear only after the heap is up, and sparingly, because reference counting has a cost on hot paths.

## What it gets back

- A compiler that catches whole categories of mistakes before boot.
- Kernel code that reads much like application code.
- One language across the kernel, the userland, and the host build tools. Some C and assembly remain, mainly third-party code and the hardware boundary.`
  },
  {
    slug: 'serving-http-and-ai-from-swiftos',
    title: 'Serving HTTP and AI from swift-os',
    excerpt: 'The network stack in the kernel, the servers on top of it, and what is still missing.',
    date: '2026-06-08',
    body: `This site runs on swift-os. Here is what handles a request, and what the system can and cannot host today.

## The network stack

The protocol code is written in Swift and runs in the kernel: Ethernet and ARP, IPv4, ICMP, UDP, TCP, and DNS. It does no input or output of its own, so the same code can be tested on the host, and it drives a virtio-net device.

## The servers

- **nginx**, built statically for swift-os, serves this site over HTTPS.
- \`/bin/httpd\` is a small static file server written in Swift, with MIME types and directory listings.
- \`/bin/llmd\` serves a small language model over HTTP: \`GET /health\`, \`POST /completion\`, and \`GET /metrics\`. The transformer and tokenizer are written in Embedded Swift.

All of them are ordinary user processes. They cannot touch the network card or the memory of other processes, and they need the \`capNet\` capability to open a socket.

## What it does not do

\`llmd\` runs small models on the CPU. It does not load ONNX, GGUF, or PyTorch models, and there is no GPU support. Node.js 24.16 runs as an optional build without a JIT, so heavy JavaScript is slow. The JVM is planned.`
  },
  {
    slug: 'how-swiftos-boots',
    title: 'How swift-os boots',
    excerpt: 'The handoffs from firmware to a shell, and what is checked along the way.',
    date: '2026-06-02',
    body: `A boot is a series of handoffs. Each stage prepares what the next one needs.

## The stages

1. **Firmware** — QEMU \`virt\`, or a UEFI environment that loads \`BOOTAA64.EFI\` and calls \`ExitBootServices\`.
2. The **kernel** takes over at EL1, brings up an early UART console, builds translation tables, and enables the MMU.
3. It initializes the GIC and the generic timer, then the scheduler and process substrate.
4. It checks the signature of the read-only system image and mounts it, then sets up \`/tmp\` in memory and, when a data disk is present, \`/data\`.
5. It spawns \`/bin/swos-init\` → \`/bin/console-login\` → the shell.

## How long it takes

The recorded QEMU boot in the repository reaches the shell in about 11 seconds. You can read [the full log](https://github.com/asaptf/swift-os/blob/main/docs/assets/boot.log).

## The same start every time

The system image does not change while the machine runs, and \`/tmp\` is empty after each boot. Only \`/data\` carries state from one boot to the next. The tests cover the direct kernel load and the UEFI disk, with one CPU and with four.`
  }
];

export const swiftcubePage = {
  title: 'SwiftCube',
  leadHtml:
    'SwiftCube is a cluster orchestrator for machines that run swift-os. You describe an application in a manifest, and it places copies on nodes, watches their health and updates the load balancer.',
  stateHtml:
    '<strong>Partly built</strong>The control plane and command-line tool are written and tested on the host with <code>make swiftcube-test</code>. The last step is missing: SwiftCube cannot yet start an application on a swift-os machine.',
  coreHeading: 'Cells take the place of containers',
  coreProseHtml:
    'A cell is a group of processes that the swift-os kernel isolates and accounts for. SwiftCube is designed to start each copy of an application in its own cell, so a node needs no container runtime or layered images.',
  cellParts: [
    { title: 'System image', bodyHtml: 'Read-only and shared by every copy on the node' },
    { title: 'Scratch space', bodyHtml: 'Private memory that is freed when the cell stops' },
    { title: 'Capabilities', bodyHtml: 'The exact kernel rights the application holds' },
    { title: 'Limits', bodyHtml: 'CPU and memory, counted for each cell' },
    { title: 'Files', bodyHtml: 'Its own view of the filesystem' }
  ],
  archHeading: 'From manifest to running application',
  archSubHtml:
    '<code>sctld</code> is one program that holds the API, the scheduler and the store. Three copies form a Raft group, and each node runs an agent called <code>slet</code>.',
  lifecycle: [
    { title: 'sctl apply', bodyHtml: 'Your manifest is committed by the Raft leader.' },
    { title: 'Scheduler', bodyHtml: 'Copies are assigned to nodes with enough CPU and memory.' },
    { title: 'slet', bodyHtml: 'The agent on each node starts, watches and removes cells.' },
    { title: 'Endpoints', bodyHtml: 'Healthy copies are added to the load balancer.' }
  ],
  lifecycleFootHtml: 'If a node stops renewing its lease, the scheduler moves its work to other nodes.',
  componentsHeading: 'Components',
  components: [
    { name: 'sctl', what: 'Command-line client for manifests, state and rollouts', k8s: 'kubectl' },
    { name: 'sctld', what: 'Control plane in one program', k8s: 'apiserver, scheduler, controller-manager' },
    { name: 'cubestore', what: 'Versioned key-value store with watch, built into <code>sctld</code>', k8s: 'etcd' },
    { name: 'slet', what: 'Agent on every node', k8s: 'kubelet' }
  ],
  manifestHeading: 'Manifest',
  manifestLead:
    'One flat file describes the application. With <code>--local</code>, <code>sctl</code> works against a state directory on your own machine.',
  manifestYaml: `app: edge-api
image: registry.local/edge-api@sha256:9f2c…   # the image is named by its hash
replicas: 3
command: [ /bin/edge-api, --serve ]
update: { strategy: canary, canarySteps: [25, 50, 100], progressDeadlineSeconds: 300 }
resources: { cpu: 500m, memory: 256Mi }
ports:
  - name: http
    container: 8080
    expose: { via: lb, provider: nginx, listen: 443, protocol: https, tlsCertRef: edge-api-tls }
env: { LOG_LEVEL: info }
secrets: [ db-password ]
volumes:
  - { name: state, mount: /var/lib/edge-api, persistent: true, size: 1Gi }
capabilities: [ net.listen:8080, fs.read:/etc/edge-api ]
health:
  readiness: { http: /health, port: 8080, period: 1s, failureThreshold: 3 }
  liveness: { http: /livez, port: 8080, period: 5s }
placement: { spread: node, nodeSelector: { zone: eu-central } }`,
  applyCmd: '$ sctl --local ./state apply -f edge-api.yaml',
  applyOut: 'deployment/edge-api created (revision 1, replicas 3)',
  readCmd: '$ sctl --local ./state get deployments',
  readOut: `NAME      REPLICAS  REVISION  STRATEGY-REQ
edge-api  3         1         cpu=500m/mem=256Mi`,
  featuresHeading: 'Built and tested on the host',
  features: [
    { title: 'Consistent state', bodyHtml: 'One Raft group accepts every write. A cut-off minority becomes read-only.' },
    { title: 'Rollouts', bodyHtml: 'Rolling, blue-green and canary updates wait for readiness and roll back on failure.' },
    { title: 'Load balancing', bodyHtml: 'Healthy copies are written to an nginx configuration.' },
    { title: 'Service names', bodyHtml: 'A proxy on each node lets applications reach each other by name.' },
    { title: 'Volumes', bodyHtml: 'Persistent volumes stay on one node and allow one writer.' }
  ],
  milestonesHeading: 'Milestones',
  milestonesLead: 'The code for each milestone is in the repository. The end-to-end run on swift-os nodes is still open.',
  milestones: [
    { id: 'SC0', text: 'Key-value store with watch, write-ahead log and snapshots' },
    { id: 'SC1', text: 'Raft elections, replication and leader forwarding' },
    { id: 'SC2', text: 'Node join with a bootstrap token, mutual TLS and leases' },
    { id: 'SC3', text: 'Node agent and cell supervisor' },
    { id: 'SC4', text: 'Scheduler that spreads copies across nodes' },
    { id: 'SC5', text: 'Readiness and liveness checks' },
    { id: 'SC6', text: 'Load balancer interface with an nginx provider' },
    { id: 'SC7', text: 'Service registry and node proxy' },
    { id: 'SC8', text: 'Node-local persistent volumes' },
    { id: 'SC9', text: 'Command-line tool, manifest parser and rollouts' }
  ]
};
