// SPDX-License-Identifier: Apache-2.0
// syscall.swift — the system call table: what each number means and which part of
// the kernel answers it.

/// Every system call. userland/lib/syscall.h has the same numbers.
private enum Syscall: UInt {
    case open = 1 // open(path, flags) -> fd
    case read = 2 // read(fd, buf, count)
    case write = 3 // write(fd, buf, count)
    case close = 4 // close(fd)
    case exit = 5 // exit(status)
    case lseek = 6 // lseek(fd, offset, whence)
    case tcGetAttr = 7 // tcgetattr(fd, termios*)
    case tcSetAttr = 8 // tcsetattr(fd, actions, termios*)
    case sigaction = 9 // sigaction(sig, handler)
    case kill = 10 // kill(pid, sig)
    case getpid = 11 // getpid()
    case spawn = 12 // spawn(path, argv) -> child exit status
    case waitpid = 13 // waitpid(pid, status*, options)
    case stat = 14 // stat(path, statbuf)
    case fstat = 15 // fstat(fd, statbuf)
    case getdents = 16 // getdents(fd, buf, count)
    case chdir = 17 // chdir(path)
    case getcwd = 18 // getcwd(buf, size)
    case sbrk = 19 // sbrk(incr) -> previous break
    case fork = 20 // fork() -> child pid (0 in child)
    case execve = 21 // execve(path, argv, envp)
    case psInfo = 22 // psinfo(buffer, capacity) -> total processes
    case dup = 23 // dup(fd)
    case dup2 = 24 // dup2(oldfd, newfd)
    case pipe = 25 // pipe(int fds[2])
    case poll = 26 // poll(pollfd*, nfds, timeout_ms)
    case unlink = 27 // unlink(path)
    case rename = 28 // rename(old, new)
    case mkdir = 29 // mkdir(path, mode)
    case rmdir = 30 // rmdir(path)
    case securityInfo = 31 // security_info(struct security_info*)
    case login = 32 // login(principal, session, caps) — needs capConsole
    case ftruncate = 33 // ftruncate(fd, length) — tmpfs file resize (busybox vi)
    case fcntl = 34 // fcntl(fd, cmd, arg) — F_DUPFD(_CLOEXEC)/GETFD/SETFD/GETFL (shell redirects)
    case chmod = 35 // chmod(path, mode) — tmpfs only
    case chown = 36 // chown(path, owner) — tmpfs only
    case time = 37 // time() — Unix seconds from the PL031 RTC
    case socket = 38 // socket(domain, type, proto) → fd (capNet)
    case bind = 39 // bind(fd, port) — local UDP port
    case sendto = 40 // sendto(fd, &msg) — UDP datagram out
    case recvfrom = 41 // recvfrom(fd, &msg) — UDP datagram in
    case listen = 42 // listen(fd, backlog) — TCP
    case accept = 43 // accept(fd) → connection fd — TCP
    case connect = 44 // connect(fd, ip, port) — TCP active open
    case resolve = 45 // resolve(name, server_ip, server_port) -> ip — DNS
    case sysInfo = 46 // sysinfo(buffer) — system stats for /bin/top
    case procStat = 47 // procstat(buffer, capacity) — rich per-proc records
    case threadCreate = 48 // thread_create(entry, arg, stackTop) -> tid
    case futex = 49 // futex(uaddr, op, val) — minimal WAIT/WAKE
    case confine = 50 // confine(path) — restrict FS access to a subtree
    case endpointCreate = 51 // endpoint_create(ends[2]) — IPC endpoint pair
    case ipcSend = 52 // ipc_send(fd, &msg) — bytes + optional handle
    case ipcRecv = 53 // ipc_recv(fd, &msg) -> bytes; installs any handle
    case mmap = 54 // mmap(addr, len, prot, flags) -> base VA — anonymous mmap
    case munmap = 55 // munmap(addr, len) — unmap+free anonymous pages
    case mprotect = 56 // mprotect(addr, len, prot) — change prot, W^X
    case nanosleep = 57 // nanosleep(seconds, nanos) — block on the timer tick
    case spawnHandles = 58 // spawn_handles(path, argv, specs, count) — only the named handles are inherited
    case mmapFile = 59 // mmap_file(fd, len, prot) -> base VA — file-backed read-only
    case pkgInstall = 60 // pkg_install(fd, name, version_revision) — append+activate package
    case pkgInfo = 61 // pkg_info(index, buf, cap) — active package summary
    case deviceClaim = 62 // device_claim(name, info*) -> fd (opaque grant)
    case deviceInfo = 63 // device_info(fd, info*) -> 0 (metadata)
    case deviceDiscover = 64 // device_discover(index, info*) -> 0 (what is present)
    case updateConfirm = 65 // update_confirm() — mark the booted A/B slot healthy; needs capConsole
    case updateActivate = 66 // update_activate() — promote the inactive A/B slot; needs capConsole
    case updateStage = 67 // update_stage() — copy the payload disk into the inactive A/B slot; needs capConsole
    case kernelStage = 68 // kernel_stage() — copy the active kernel slot image into the inactive ESP slot; needs capConsole
    case kernelActivate = 69 // kernel_activate() — flip the active kernel slot in kernel-state; needs capConsole
    case kernelConfirm = 70 // kernel_confirm() — mark the booted ESP kernel slot healthy; needs capConsole
    case eventfd = 71 // eventfd(initval, flags) — event notification counter
    case pkgStreamBegin = 72 // pkg_stream_begin(desc) — start streamed package payload install
    case pkgStreamWrite = 73 // pkg_stream_write(buf, len) — append payload bytes to package store
    case pkgStreamCommit = 74 // pkg_stream_commit() — verify, publish, and activate streamed package
    case pkgStreamAbort = 75 // pkg_stream_abort() — discard the active streamed package install
    case sigreturn = 76 // sigreturn() — restore a kernel-built user signal frame
    case logRead = 77 // log_read(buf, cap, max_count) — needs capLogExport
    case socketpair = 78 // socketpair(fds, flags) — local full-duplex fd pair
    case pkgFiles = 79 // pkg_files(name, buf, cap) — list active package payload files
    case random = 80 // random(buf, cap) — runtime entropy from virtio-rng
    case pkgRemove = 81 // pkg_remove(name) — deactivate package on next boot
    case logStats = 82 // log_stats(buf, cap) — needs capLogExport
    case netInfo = 83 // netinfo(buffer, cap) — network status snapshot
    case openpty = 84 // openpty(master*, slave*) — pseudo-terminal pair
    case ptySetForeground = 85 // pty_set_foreground(fd, pid) — tty signal target
    case securityInfoEx = 86 // security_info_ex(struct*) — effective + real identity (sudo)
    case fsync = 87 // fsync(fd)/fdatasync(fd) — flush the fd's filesystem to media
    case sync = 88 // sync() — flush all writable filesystems to media
    case recv = 89 // recv(fd, buf, len) MSG_PEEK on TCP — peek without consuming
    case reboot = 90 // reboot(cmd) — 0=SYSTEM_RESET, 1=SYSTEM_OFF; needs capConsole
    case ipcCall = 91 // ipc_call(fd, &msg) — send + block for reply
    case ipcReplyRecv = 92 // ipc_reply_recv(fd, &msg) — reply then receive
    case ipcBadge = 93 // ipc_badge(fd, badge) — stamp a server-chosen client tag
    case updateStageBegin = 94 // update_stage_begin(version, total) — reserve inactive A/B slot for streaming; needs capConsole
    case updateStageWrite = 95 // update_stage_write(buf, count) — append base-image bytes to the inactive slot; needs capConsole
    case updateStageCommit = 96 // update_stage_commit() — validate, flush, mark slot present+untried; needs capConsole
    case updateStageAbort = 97 // update_stage_abort() — discard an in-progress stage; needs capConsole
    case spawnHandlesAsync = 98 // spawn_handles_async(path, argv, specs, count) — non-blocking spawn_handles → child pid
    case nameRegister = 99 // name_register(name, endpoint_fd) — publish a recv-end endpoint under a name; needs capConsole
    case nameLookup = 100 // name_lookup(name) → fresh send-end fd — capability grant-by-lookup
    case deviceMmap = 101 // device_mmap(fd, len) -> base VA — map a claimed device's MMIO window, gated on the grant's .map right
    case shmRingCreate = 102 // shmring_create(pages) → channel id — shared-memory SPSC ring; needs capNet
    case shmRingMap = 103 // shmring_map(id) → base user VA (or negative errno) — map a channel's pages
    case shmRingClose = 104 // shmring_close(id) — drop the creator's base reference to a channel
    case virtToPhys = 105 // virt_to_phys(va, handle_fd) -> PA — resolve a VA to its physical address for a userland device driver's DMA/virtqueue setup, gated on owning a mappable device grant
    case ttyInject = 106 // tty_inject(byte) — feed one byte to the kernel tty input as if typed on the console; the userland input driver's path to the line discipline; needs capConsole
    case cellStat = 107 // cell_stat(cellId, buffer, cap) -> live process count; aggregate per-cell resource-accounting domain {processes, residentPages, cpuTicks, handles}; needs capProcessInspect
    case cellCreate = 108 // cell_create(root_path, page_cap, handle_cap, out_cell_id) -> .cell control handle fd; allocate a fresh CellId with an optional namespace root + page/handle caps; needs capConsole
    case cellSpawn = 109 // cell_spawn(cell_fd, path, argv, specs, count) -> child pid; launch a process into the cell named by the control handle
    case cellPids = 110 // cell_pids(cell_fd, buf, cap) -> live member count; enumerate a cell's processes by tag for teardown
    case cellDestroy = 111 // cell_destroy(cell_fd) -> 0/EBUSY; free the CellId once the cell has no live members
    case kernelInstallBegin = 112 // kernel_install_begin() — reserve the inactive ESP kernel slot for a streamed NEW-kernel install; needs capConsole
    case kernelInstallWrite = 113 // kernel_install_write(buf, count) — append kernel-image bytes to the inactive ESP slot; needs capConsole
    case kernelInstallCommit = 114 // kernel_install_commit(entry) — verify (hash + per-slot sig) and write the signed manifest entry; needs capConsole
    case kernelInstallAbort = 115 // kernel_install_abort() — discard an in-progress kernel install; needs capConsole
    case recoveryMode = 116 // recovery_mode() -> 1 if the kernel command line requested recovery, else 0
    case getWinsize = 117 // get_winsize() -> (rows<<16)|cols of the framebuffer text console (0 if serial-only); backs ioctl(TIOCGWINSZ)
    case mount = 118 // mount(selector, mountpoint, flags) — runtime capability-gated datafs mount; needs capConsole
    case unmount = 119 // unmount(mountpoint) — tear down a runtime graft, release the datafs slot; needs capConsole
    case sigprocmask = 120 // sigprocmask(how, set) -> old mask; how: 0 = set, 1 = block, 2 = unblock
    case sigsuspend = 121 // sigsuspend(mask) -> -EINTR; sleep under `mask` until a signal is delivered

    /// These return an address or another value that is not a plain errno. Signals wait
    /// for the next call or interrupt.
    var returnsValue: Bool {
        switch self {
        case .sbrk, .time, .resolve, .mmap, .mmapFile, .deviceMmap, .shmRingMap, .virtToPhys: true
        default: false
        }
    }
}

/// The caller's registers x0, x1, ... read as arguments.
private struct SyscallArguments {
    let frame: UnsafeMutablePointer<UInt>

    subscript(_ index: Int) -> UInt { frame[index] }
    func int(_ index: Int) -> Int { Int(bitPattern: frame[index]) }
    func int32(_ index: Int) -> Int32 { Int32(truncatingIfNeeded: frame[index]) }
    func uint32(_ index: Int) -> UInt32 { UInt32(truncatingIfNeeded: frame[index]) }
}

// Our termios layout (must match userland/lib/termios.h): four 32-bit flag
// words; only c_lflag (offset 12) is interpreted today.
private let termiosLflagOffset = 12
private let logStatsSize = 32

/// The one place that connects a number to its handler. The switch has no default, so
/// a new call without a handler does not compile.
func syscallDispatch(number: UInt, frame: UnsafeMutablePointer<UInt>) {
    guard let call = Syscall(rawValue: number) else {
        frame[0] = UInt(bitPattern: Errno.noSys.code)
        signalDeliverToCurrentFrame(frame)
        return
    }
    let args = SyscallArguments(frame: frame)
    let result: Int

    switch call {
    // Files and directories
    case .open: result = vfsOpen(path: args[0], flags: args[1])
    case .read: result = vfsRead(fd: args.int(0), buffer: args[1], count: args[2])
    case .write: result = vfsWrite(fd: args.int(0), buffer: args[1], count: args[2])
    case .close: result = vfsClose(fd: args.int(0))
    case .lseek: result = vfsLseek(fd: args.int(0), offset: args.int(1), whence: args.int(2))
    case .stat: result = vfsStat(path: args[0], statbuf: args[1])
    case .fstat: result = vfsFstat(fd: args.int(0), statbuf: args[1])
    case .getdents: result = vfsGetdents(fd: args.int(0), buffer: args[1], count: args[2])
    case .chdir: result = vfsChdir(path: args[0])
    case .getcwd: result = vfsGetcwd(buffer: args[0], size: args[1])
    case .confine: result = vfsConfine(path: args[0])
    case .unlink: result = vfsUnlink(path: args[0])
    case .rename: result = vfsRename(old: args[0], new: args[1])
    case .mkdir: result = vfsMkdir(path: args[0])
    case .rmdir: result = vfsRmdir(path: args[0])
    case .chmod: result = vfsChmod(path: args[0], mode: args[1])
    case .chown: result = vfsChown(path: args[0], owner: args[1])
    case .ftruncate: result = vfsFtruncate(fd: args.int(0), length: args.int(1))
    case .fsync: result = vfsFsync(fd: args.int(0))
    case .sync: result = vfsSyncAll()
    case .mount: result = vfsMount(selector: args[0], mountpoint: args[1], flags: args[2])
    case .unmount: result = vfsUnmount(mountpoint: args[0])

    // Descriptors, pipes, events
    case .dup: result = vfsDup(fd: args.int(0))
    case .dup2: result = vfsDup2(oldfd: args.int(0), newfd: args.int(1))
    case .fcntl: result = vfsFcntl(fd: args.int(0), cmd: args.int(1), arg: args.int(2))
    case .pipe: result = vfsPipe(fdsVA: args[0])
    case .socketpair: result = vfsSocketpair(fdsVA: args[0], flags: args.int(1))
    case .eventfd: result = vfsEventfd(initval: args[0], flags: args[1])
    case .poll: result = vfsPoll(fds: args[0], nfds: args[1], timeout: args.int(2))

    // Terminals
    case .tcGetAttr: result = syscallTcGetAttr(fd: args.int(0), termios: args[1])
    case .tcSetAttr: result = syscallTcSetAttr(fd: args.int(0), termios: args[2])
    case .getWinsize: result = syscallGetWinsize()
    case .openpty: result = vfsOpenpty(masterVA: args[0], slaveVA: args[1])
    case .ptySetForeground: result = vfsPtySetForeground(fd: args.int(0), pid: args.int(1))
    case .ttyInject: result = syscallTtyInject(byte: args[0])

    // Processes and threads
    case .exit: processExit(args.int(0))
    case .fork: result = processFork(frame)
    case .execve: result = syscallExecve(path: args[0], argv: args[1], envp: args[2], frame: frame)
    case .spawn: result = syscallSpawn(path: args[0], argv: args[1])
    case .spawnHandles:
        result = syscallSpawnHandles(path: args[0], argv: args[1], specs: args[2], count: args[3])
    case .spawnHandlesAsync:
        result = syscallSpawnHandlesAsync(path: args[0], argv: args[1], specs: args[2], count: args[3])
    case .waitpid: result = processWaitpid(args.int(0), args[1], args.uint32(2))
    case .getpid: result = processCurrentPid()
    case .psInfo: result = syscallPsInfo(buffer: args[0], capacity: args[1])
    case .procStat: result = processStatSnapshot(buffer: args[0], capacity: args[1])
    case .threadCreate:
        result = processThreadCreate(entryVA: args[0], argVA: args[1], stackTopVA: args[2])
    case .futex: result = futexOp(uaddrVA: args[0], op: args.int(1), val: args[2])
    case .nanosleep: result = processNanosleep(seconds: args[0], nanos: args[1])

    // Signals
    case .kill: result = processKill(args.int(0), args.int(1))
    case .sigaction:
        result = syscallSigaction(signal: args.int(0), handler: args[1], restorer: args[2])
    case .sigprocmask: result = processSignalChangeMask(how: args.int(0), set: UInt64(args[1]))
    case .sigsuspend: result = processSignalSuspend(UInt64(args[0]))
    case .sigreturn:
        processSignalReturn(frame) // restores every register, x0 included
        return

    // Memory
    case .sbrk: result = Int(bitPattern: processSbrk(args.int(0)))
    case .mmap:
        result = Int(bitPattern: processMmap(args[0], args[1], args.int32(2), args.int32(3)))
    case .mmapFile: result = Int(bitPattern: processMmapFile(args.int(0), args[1], args.int32(2)))
    case .munmap: result = processMunmap(args[0], args[1])
    case .mprotect: result = processMprotect(args[0], args[1], args.int32(2))

    // Identity
    case .securityInfo: result = processSecurityInfo(buffer: args[0])
    case .securityInfoEx: result = processSecurityInfoEx(buffer: args[0])
    case .login:
        result = processLogin(principal: args.uint32(0), session: args.uint32(1), caps: UInt64(args[2]))

    // Network
    case .socket: result = vfsSocket(domain: args.int(0), type: args.int(1), proto: args.int(2))
    case .bind: result = vfsSocketBind(fd: args.int(0), port: args.int(1))
    case .listen: result = vfsListen(fd: args.int(0), backlog: args.int(1))
    case .accept: result = vfsAccept(fd: args.int(0))
    case .connect: result = vfsConnect(fd: args.int(0), ip: args[1], port: args.int(2))
    case .sendto: result = vfsSendto(fd: args.int(0), msgVA: args[1])
    case .recvfrom: result = vfsRecvfrom(fd: args.int(0), msgVA: args[1])
    case .recv: result = vfsRecvPeek(fd: args.int(0), buffer: args[1], count: args[2])
    case .resolve: // an IPv4 address, 0 on failure
        result = vfsResolve(nameVA: args[0], serverIP: args[1], serverPort: args.int(2))
    case .netInfo: result = netInfoSnapshot(buffer: args[0], capacity: args[1])

    // Message passing and shared memory
    case .endpointCreate: result = vfsEndpointCreate(endsVA: args[0])
    case .ipcSend: result = vfsIpcSend(fd: args.int(0), msgVA: args[1])
    case .ipcRecv: result = vfsIpcRecv(fd: args.int(0), msgVA: args[1])
    case .ipcCall: result = vfsIpcCall(fd: args.int(0), msgVA: args[1])
    case .ipcReplyRecv: result = vfsIpcReplyRecv(fd: args.int(0), msgVA: args[1])
    case .ipcBadge: result = vfsIpcBadge(fd: args.int(0), badge: args.uint32(1))
    case .nameRegister: result = vfsNameRegister(nameVA: args[0], fd: args.int(1))
    case .nameLookup: result = vfsNameLookup(nameVA: args[0])
    case .shmRingCreate: result = syscallShmRingCreate(pages: args[0])
    case .shmRingMap: result = Int(bitPattern: shmRingChannelMap(id: args.int(0)))
    case .shmRingClose: result = shmRingChannelClose(id: args.int(0))

    // Cells
    case .cellCreate:
        result = vfsCellCreate(root: args[0], pageCap: args[1], handleCap: args[2], outId: args[3])
    case .cellSpawn:
        result = syscallCellSpawn(control: args.int(0), path: args[1], argv: args[2],
                                  specs: args[3], count: args[4])
    case .cellPids:
        result = syscallCellPids(control: args.int(0), buffer: args[1], capacity: args[2])
    case .cellStat:
        result = processCellStat(cell: args.uint32(0), buffer: args[1], capacity: args[2])
    case .cellDestroy: result = vfsCellFree(fd: args.int(0))

    // Devices, for drivers in userland
    case .deviceDiscover: result = vfsDeviceDiscover(index: args.int(0), info: args[1])
    case .deviceClaim: result = vfsDeviceClaim(name: args[0], info: args[1])
    case .deviceInfo: result = vfsDeviceInfo(fd: args.int(0), info: args[1])
    case .deviceMmap: result = Int(bitPattern: processDeviceMmap(args.int(0), args[1]))
    case .virtToPhys: result = Int(bitPattern: processVirtToPhys(args[0], args.int(1)))

    // Packages
    case .pkgInstall:
        result = pkgStoreInstall(fd: args.int(0), nameVA: args[1], versionVA: args[2])
    case .pkgInfo: result = pkgStoreActiveInfo(args.int(0), args[1], args[2])
    case .pkgFiles: result = pkgStoreActiveFiles(nameVA: args[0], outVA: args[1], cap: args[2])
    case .pkgRemove: result = pkgStoreRemove(nameVA: args[0])
    case .pkgStreamBegin: result = pkgStoreStreamBegin(descVA: args[0])
    case .pkgStreamWrite: result = pkgStoreStreamWrite(bufVA: args[0], count: args[1])
    case .pkgStreamCommit: result = pkgStoreStreamCommit()
    case .pkgStreamAbort: result = pkgStoreStreamAbort()

    // Updates of the base image and of the kernel
    case .updateConfirm: result = updateStoreConfirm()
    case .updateActivate: result = updateStoreActivateOther()
    case .updateStage: result = updateStoreStagePayload()
    case .updateStageBegin:
        result = updateStoreStageBegin(version: UInt64(args[0]), totalBytes: UInt64(args[1]))
    case .updateStageWrite: result = updateStoreStageWrite(bufVA: args[0], count: args[1])
    case .updateStageCommit: result = updateStoreStageCommit()
    case .updateStageAbort: result = updateStoreStageAbort()
    case .kernelStage: result = espStageActiveToInactive()
    case .kernelActivate: result = espActivateOtherKernel()
    case .kernelConfirm: result = espConfirmBootedKernel()
    case .kernelInstallBegin: result = kernelInstallBegin()
    case .kernelInstallWrite: result = kernelInstallWrite(bufVA: args[0], count: args[1])
    case .kernelInstallCommit: result = kernelInstallCommit(entryVA: args[0])
    case .kernelInstallAbort: result = kernelInstallAbort()

    // The machine
    case .time: result = Int(rtcNow())
    case .random: result = syscallRandom(buffer: args[0], capacity: args[1])
    case .sysInfo: result = processSysInfo(buffer: args[0], capacity: args[1])
    case .logRead:
        result = syscallLogRead(buffer: args[0], capacity: args[1], maxCount: args[2])
    case .logStats: result = syscallLogStats(buffer: args[0], capacity: args[1])
    case .recoveryMode: result = recoveryMode ? 1 : 0
    case .reboot: result = powerControl(command: args[0])
    }

    frame[0] = UInt(bitPattern: result)
    if !call.returnsValue { signalDeliverToCurrentFrame(frame) }
}

// MARK: - Starting programs

private typealias PackedStrings = (bytes: UInt, length: UInt, count: Int)

/// Loads the program at `path`, copies its arguments out of user memory and hands
/// both to `start`.
private func withProgram(path: UInt, argv: UInt,
                         _ start: (consuming ProgramImage, PackedStrings) -> Int) -> Int {
    guard let image = execResolve(path) else { return Errno.noEntry.code }
    let arguments: PackedStrings = packUserArgv(argv)
    defer { swiftos_kernel_free(UnsafeMutableRawPointer(bitPattern: arguments.bytes)) }
    return start(image, arguments)
}

private func syscallExecve(path: UInt, argv: UInt, envp: UInt,
                           frame: UnsafeMutablePointer<UInt>) -> Int {
    if processCurrentIsThread() { return Errno.invalid.code } // only the main thread may, see processExec
    return withProgram(path: path, argv: argv) { image, arguments in
        let environment: PackedStrings = packUserArgv(envp)
        defer { swiftos_kernel_free(UnsafeMutableRawPointer(bitPattern: environment.bytes)) }
        return processExec(image: image, packed: arguments.bytes, packedLen: arguments.length,
                           argc: arguments.count, envPacked: environment.bytes,
                           envPackedLen: environment.length, envc: environment.count, frame: frame)
    }
}

/// Returns when the child has ended: fork, exec and wait in one.
private func syscallSpawn(path: UInt, argv: UInt) -> Int {
    withProgram(path: path, argv: argv) { image, arguments in
        processSpawnChild(image, packed: arguments.bytes, packedLen: arguments.length,
                          argc: arguments.count)
    }
}

/// Like spawn, but the child gets only the handles that `specs` names.
private func syscallSpawnHandles(path: UInt, argv: UInt, specs: UInt, count: UInt) -> Int {
    withProgram(path: path, argv: argv) { image, arguments in
        processSpawnChildWithHandles(image, packed: arguments.bytes, packedLen: arguments.length,
                                     argc: arguments.count, specsVA: specs, specCount: count)
    }
}

/// Returns the pid at once, so that a supervisor can talk to the child while it runs
/// and collect it with waitpid.
private func syscallSpawnHandlesAsync(path: UInt, argv: UInt, specs: UInt, count: UInt) -> Int {
    withProgram(path: path, argv: argv) { image, arguments in
        processSpawnChildWithHandlesAsync(image, packed: arguments.bytes, packedLen: arguments.length,
                                          argc: arguments.count, specsVA: specs, specCount: count)
    }
}

/// Like spawn_handles_async, into the cell whose control handle the caller holds.
private func syscallCellSpawn(control: Int, path: UInt, argv: UInt, specs: UInt, count: UInt) -> Int {
    let (error, cell) = vfsCellTarget(controlFD: control)
    if error < 0 { return error }
    return withProgram(path: path, argv: argv) { image, arguments in
        processSpawnIntoCellAsync(cell, image, packed: arguments.bytes, packedLen: arguments.length,
                                  argc: arguments.count, specsVA: specs, specCount: count)
    }
}

// MARK: - Calls with a rule of their own

private func syscallCellPids(control: Int, buffer: UInt, capacity: UInt) -> Int {
    let cell = vfsCellResolveControl(fd: control)
    if cell < 0 { return cell }
    return processCellPids(UInt32(cell), buffer: buffer, capacity: capacity)
}

private func syscallPsInfo(buffer: UInt, capacity: UInt) -> Int {
    let total = processSnapshot(buffer: buffer, capacity: capacity)
    klogRing(.info, "proc", "psinfo")
    return total
}

private func syscallSigaction(signal: Int, handler: UInt, restorer: UInt) -> Int {
    // POSIX: SIGKILL and SIGSTOP can be neither caught nor ignored.
    guard signalIsValid(signal) && signal != SIGKILL && signal != SIGSTOP else {
        return Errno.invalid.code
    }
    let me = processCurrentSlot()
    processSignalSetHandler(me, signal, handler, restorer)
    // POSIX: ignoring a signal also drops one that is already waiting.
    if signalIsIgnored(signal, by: handler) { processSignalClearPendingInGroup(of: me, signal) }
    return 0
}

private func syscallShmRingCreate(pages: UInt) -> Int {
    if (processCurrentCaps() & capNet) == 0 { return Errno.perm.code }
    return shmRingChannelCreate(pages: pages)
}

/// The byte takes the way of one from the UART, so it reaches whoever reads the console.
private func syscallTtyInject(byte: UInt) -> Int {
    if (processCurrentCaps() & capConsole) == 0 { return Errno.perm.code }
    ttyOnInput(UInt8(truncatingIfNeeded: byte))
    return 0
}

private func syscallGetWinsize() -> Int {
    let (cols, rows) = fbConsoleDims()
    return (cols == 0 || rows == 0) ? 0 : Int((rows << 16) | cols)
}

private func syscallTcGetAttr(fd: Int, termios ptr: UInt) -> Int {
    guard let base = userWritableBuffer(ptr, 16) else { return Errno.invalid.code }
    // Read the c_lflag of the terminal behind this fd (pty end or console),
    // not a single global — see vfsTtyGetLflagForFD.
    let lflag = vfsTtyGetLflagForFD(fd)
    let words = UnsafeMutableRawPointer(mutating: base)
    // Zero the four flag words, then publish the current c_lflag.
    words.storeBytes(of: UInt32(0), toByteOffset: 0, as: UInt32.self)
    words.storeBytes(of: UInt32(0), toByteOffset: 4, as: UInt32.self)
    words.storeBytes(of: UInt32(0), toByteOffset: 8, as: UInt32.self)
    words.storeBytes(of: lflag, toByteOffset: termiosLflagOffset, as: UInt32.self)
    return 0
}

private func syscallTcSetAttr(fd: Int, termios ptr: UInt) -> Int {
    guard let base8 = userReadableBuffer(ptr, 16) else { return Errno.invalid.code }
    let base = UnsafeRawPointer(base8)
    let lflag = base.load(fromByteOffset: termiosLflagOffset, as: UInt32.self)
    vfsTtySetLflagForFD(fd, lflag)
    return 0
}

private func syscallLogRead(buffer ptr: UInt, capacity cap: UInt, maxCount: UInt) -> Int {
    if !klogCanExportRing(capabilities: processCurrentCaps()) { return Errno.perm.code } // EPERM
    if cap == 0 || maxCount == 0 { return 0 }
    if cap > UInt(Int.max) || maxCount > UInt(Int.max) { return Errno.invalid.code }
    guard let dst = userWritableBuffer(ptr, cap) else { return Errno.invalid.code }
    return logFormatRecentTail(Int(maxCount), into: dst, capacity: Int(cap))
}

private func syscallLogStats(buffer ptr: UInt, capacity cap: UInt) -> Int {
    if !klogCanExportRing(capabilities: processCurrentCaps()) { return Errno.perm.code } // EPERM
    if cap < UInt(logStatsSize) { return Errno.invalid.code }
    guard let dst = userWritableBuffer(ptr, UInt(logStatsSize)) else { return Errno.invalid.code }
    let raw = UnsafeMutableRawPointer(dst)
    raw.storeBytes(of: logRingStatsCapacity(), toByteOffset: 0, as: UInt64.self)
    raw.storeBytes(of: logRingStatsAvailable(), toByteOffset: 8, as: UInt64.self)
    raw.storeBytes(of: logRingStatsTotalWritten(), toByteOffset: 16, as: UInt64.self)
    raw.storeBytes(of: logRingStatsOverwritten(), toByteOffset: 24, as: UInt64.self)
    return 0
}

private func syscallRandom(buffer ptr: UInt, capacity cap: UInt) -> Int {
    if cap == 0 { return 0 }
    if cap > UInt(Int.max) { return Errno.invalid.code }
    guard let dst = userWritableBuffer(ptr, cap) else { return Errno.invalid.code }
    // Prefer the hypervisor's virtio-rng when present (QEMU `-device virtio-rng`);
    // otherwise serve the jitter-seeded kernel DRBG. Hetzner Cloud ARM VMs expose
    // no virtio-rng and N1 has no RNDR, so the fallback is what keeps getentropy()
    // — and therefore OpenSSL/TLS and sshd KEX — working there.
    if virtioRngAvailable() {
        return virtioRngRead(dst, Int(cap))
    }
    return sysRngFill(dst, Int(cap))
}
