// SPDX-License-Identifier: Apache-2.0
// exec.swift — resolve a program path to an ELF image and marshal argv.
//
// spawn()/execve() resolve executable paths through the packed base image and
// package overlays. A disk-backed executable is read into a buffer of its own
// (ProgramImage). argv is read from the caller's address space (active during the
// syscall) and packed into a kernel buffer, so it survives the switch into the
// child's space.

/// A program file in memory, from its lookup until elfLoad has copied it into an
/// address space. Every load has its own, because several CPUs load at the same time.
/// A lock around one shared buffer would have to be held across the disk reads, which
/// a spinlock must not be.
///
/// The memory comes from the PMM (physically contiguous, identity-mapped) and not from
/// the small kernel heap: busybox has 1.1 MiB, the Node.js binary about 55 MiB.
/// Whoever holds an image while it waits for the new program keeps all of that
/// allocated, so drop it first.
struct ProgramImage: ~Copyable {
    let address: UInt
    let size: UInt
    /// The owner of a setuid file, whose identity the program gets. Otherwise nil.
    let setuidOwner: UInt32?
    private let pages: Int

    /// Allocates the memory and leaves it to the caller to fill it.
    fileprivate init?(size: Int, setuidOwner: UInt32?) {
        let pages = (size + 4095) / 4096
        let base = pmmAllocPages(pages)
        if base == 0 { return nil }
        self.pages = pages
        self.address = base
        self.size = UInt(size)
        self.setuidOwner = setuidOwner
    }

    deinit {
        for i in 0..<pages { pmmFreePage(address + UInt(i) * 4096) }
    }
}

// Hard ceiling on a single executable image. It only bounds a pathological/corrupt
// length: the largest program, Node.js, has about 55 MiB.
private let programImageMax = 128 * 1024 * 1024

/// Read the program at `path`. Nil if there is no such executable on a mounted image,
/// or if it cannot be read.
private func readProgram(_ path: UnsafePointer<UInt8>, honorSetuid: Bool) -> ProgramImage? {
    let ext = vfsDiskImageExtent(path)
    if !ext.found || ext.len <= 0 || ext.len > programImageMax { return nil }
    guard let image = ProgramImage(size: ext.len,
                                   setuidOwner: honorSetuid && ext.setuid ? ext.owner : nil) else {
        // The caller reports "no such file", so leave the real reason in the log.
        klog(.warn, "exec", "no contiguous memory for a program, bytes", UInt64(ext.len))
        return nil
    }
    let rc = vfsImageReadRange(ext.image, UInt64(ext.offset),
                               UnsafeMutableRawPointer(bitPattern: image.address), UInt32(ext.len))
    if rc != 0 { return nil }
    return image
}

/// Read a program that the kernel itself names. Setuid does not apply: the kernel's own
/// launchers run as root, and the busybox paths of execResolve are never elevated.
private func readProgram(_ path: StaticString) -> ProgramImage? {
    var name = [UInt8](repeating: 0, count: path.utf8CodeUnitCount + 1)
    path.withUTF8Buffer { b in for i in 0..<b.count { name[i] = b[i] } }
    var image: ProgramImage? = nil
    name.withUnsafeBufferPointer { image = readProgram($0.baseAddress!, honorSetuid: false) }
    return image
}

/// Load a program ELF from the packed base image, logging the source. Returns nil if
/// the path is not present on disk. This is the only program source now that the
/// embedded blob is gone — every boot medium supplies a base image.
func loadProgramImage(_ path: StaticString) -> ProgramImage? {
    guard let image = readProgram(path) else { return nil }
    uartPuts("M11d: exec loaded from disk ")
    uartPuts(path)
    uartPuts("\n")
    return image
}

/// Load the busybox image from the packed disk. Used by the kernel's own shell
/// launcher (main.swift).
func resolveBusyboxImage() -> ProgramImage? {
    guard let image = readProgram("/bin/busybox") else { return nil }
    uartPuts("M11d: busybox loaded from disk (/bin/busybox)\n")
    return image
}

/// Compare the NUL-terminated C string at user VA `va` to `expected`.
private func userPathEquals(_ va: UInt, _ expected: StaticString) -> Bool {
    guard let p = userCString(va) else { return false }
    var ok = true
    expected.withUTF8Buffer { e in
        var i = 0
        while i < e.count {
            if p[i] != e[i] { ok = false; return }
            i += 1
        }
        if p[e.count] != 0 { ok = false }
    }
    return ok
}

private func uartPutsCString(_ p: UnsafePointer<UInt8>) {
    var i = 0
    while p[i] != 0 {
        uartPutc(p[i])
        i += 1
    }
}

/// Read the program at a user path, or return nil if there is none. Normal executable
/// paths are read from the VFS, so package overlays can expose `/usr/bin/*`. Busybox's
/// synthetic re-exec paths still map to `/bin/busybox` (never setuid).
func execResolve(_ pathVA: UInt) -> ProgramImage? {
    // busybox + its standalone re-exec path: re-exec'ing /proc/self/exe (or
    // /bin/busybox or /bin/sh) reloads busybox, which dispatches to the applet
    // named by argv[0]. This is how the standalone shell runs ls/cat/echo.
    if userPathEquals(pathVA, "/proc/self/exe")
        || userPathEquals(pathVA, "/bin/busybox")
        || userPathEquals(pathVA, "/bin/sh")
        || userPathEquals(pathVA, "/bin/vi") {
        return loadProgramImage("/bin/busybox")
    }
    guard let path = userCString(pathVA),
          let image = readProgram(path, honorSetuid: true) else { return nil }
    uartPuts("M11d: exec loaded from disk ")
    uartPutsCString(path)
    uartPuts("\n")
    return image
}

/// Read a NULL-terminated argv array (of user VAs) from the caller's address
/// space and pack the strings as NUL-separated bytes in a kernel buffer.
/// Returns (buffer address, total length, argc).
///
/// Another thread may change the array and the strings between the two passes. The
/// second one therefore stops at the size that the first one allocated, and reports
/// what it really packed.
func packUserArgv(_ argvVA: UInt) -> (UInt, UInt, Int) {
    guard argvVA != 0, let arr8 = userReadableBuffer(argvVA, 8) else {
        return (0, 0, 0)
    }
    let arr = UnsafeRawPointer(arr8).assumingMemoryBound(to: UInt.self)

    // First pass: count args and total byte length.
    var argc = 0
    var total = 0
    while argc < 64 {
        guard userReadableBuffer(argvVA + UInt(argc) * 8, 8) != nil else { break }
        let entry = arr[argc]
        if entry == 0 { break }
        guard let s = userCString(entry) else { break }
        var len = 0
        while s[len] != 0 { len += 1 }
        total += len + 1
        if total > userAccessMaxCString { break }
        argc += 1
    }
    if argc == 0 { return (0, 0, 0) }

    guard let raw = swiftos_kernel_alloc(UInt(total), 16) else { return (0, 0, 0) }
    let buf = raw.bindMemory(to: UInt8.self, capacity: total)
    var off = 0
    var packed = 0
    while packed < argc && off < total {
        guard let s = userCString(arr[packed]) else { break }
        var j = 0
        while off < total - 1 {
            let byte = s[j]
            if byte == 0 { break }
            buf[off] = byte
            off += 1
            j += 1
        }
        buf[off] = 0
        off += 1
        packed += 1
    }
    return (UInt(bitPattern: raw), UInt(off), packed)
}
