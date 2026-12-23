// newlib_syscalls.c — newlib's libc bottom end on the swift-os syscall ABI.
//
// Built newlib with --disable-newlib-supplied-syscalls, so libc references the
// `_*` stubs below; we implement them via our own `svc #0` ABI (number in x8,
// args x0..x2, return in x0). This is the "newlib port" layer.
//
// Do NOT include our lib/syscall.h here: it defines read/write/open as inline
// functions that would collide with newlib's <unistd.h> declarations.

#include <sys/stat.h>
#include <sys/types.h>
#include <sys/times.h>
#include <sys/time.h>
#include <errno.h>
#include <string.h>

#define SYS_OPEN  1
#define SYS_READ  2
#define SYS_WRITE 3
#define SYS_CLOSE 4
#define SYS_EXIT  5
#define SYS_LSEEK 6
#define SYS_STAT  14
#define SYS_FSTAT 15
#define SYS_KILL  10
#define SYS_GETPID 11
#define SYS_SBRK  19
#define SYS_UNLINK 27
#define SYS_TIME 37
#define SYS_RANDOM 80

static long sys3(long n, long a0, long a1, long a2) {
    register long x8 __asm__("x8") = n;
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2) : "memory");
    return x0;
}

static int ret_int(long r) {
    if (r < 0) { errno = (int)-r; return -1; }
    return (int)r;
}

static _off_t ret_off(long r) {
    if (r < 0) { errno = (int)-r; return (_off_t)-1; }
    return (_off_t)r;
}

// Kernel stat layout (kernel/vfs/vfs.swift writeStatMode), 48 bytes:
//   u32 mode, u32 uid, u64 size, u32 gid, u32 nlink, u64 mtime, u64 ino, u64 dev.
// ino/dev must be filled: SQLite's unix VFS compares st_ino across fstat/stat
// (SQLITE_FCNTL_HAS_MOVED); leaving them as stack garbage caused intermittent
// SQLITE_READONLY_DBMOVED ("attempt to write a readonly database") on /data.
struct kstat {
    unsigned int mode;
    unsigned int uid;
    unsigned long size;
    unsigned int gid;
    unsigned int nlink;
    unsigned long mtime;
    unsigned long ino;
    unsigned long dev;
};

char *__env[1] = { 0 };
char **environ = __env;

void _exit(int code) {
    sys3(SYS_EXIT, code, 0, 0);
    for (;;) {}
}

int _close(int fd) { return ret_int(sys3(SYS_CLOSE, fd, 0, 0)); }

int _read(int fd, char *buf, int len) { return ret_int(sys3(SYS_READ, fd, (long)buf, len)); }

int _write(int fd, const char *buf, int len) { return ret_int(sys3(SYS_WRITE, fd, (long)buf, len)); }

_off_t _lseek(int fd, _off_t off, int whence) { return ret_off(sys3(SYS_LSEEK, fd, off, whence)); }

// Translate newlib's BSD-style open flags into the kernel ABI (kernel/vfs/
// vfs.swift). The access mode bits (O_RDONLY 0, O_WRONLY 1, O_RDWR 2) already
// match; only the create/truncate/append bits differ.
#define NL_O_CREAT 0x0200
#define NL_O_TRUNC 0x0400
#define NL_O_APPEND 0x0008
#define NL_O_CLOEXEC 0x40000
#define K_O_CREAT 0x40
#define K_O_TRUNC 0x80
#define K_O_APPEND 0x100
#define K_O_CLOEXEC 0x200

int _open(const char *path, int flags, int mode) {
    (void)mode;
    int k = flags & 0x3;                       // RDONLY/WRONLY/RDWR
    if (flags & NL_O_CREAT)   k |= K_O_CREAT;
    if (flags & NL_O_TRUNC)   k |= K_O_TRUNC;
    if (flags & NL_O_APPEND)  k |= K_O_APPEND;
    if (flags & NL_O_CLOEXEC) k |= K_O_CLOEXEC;
    long r = sys3(SYS_OPEN, (long)path, k, 0);
    if (r < 0) { errno = (int)-r; return -1; }
    return (int)r;
}

int _isatty(int fd) { return fd < 3 ? 1 : 0; }

int _kill(int pid, int sig) { return ret_int(sys3(SYS_KILL, pid, sig, 0)); }

int _getpid(void) { return (int)sys3(SYS_GETPID, 0, 0, 0); }

void *_sbrk(int incr) { return (void *)sys3(SYS_SBRK, incr, 0, 0); }

int _fstat(int fd, struct stat *st) {
    // Zero the full newlib struct so st_ino/st_dev/st_blksize are never stack
    // garbage (SQLite and others read those fields even when we only care about
    // size/mode).
    memset(st, 0, sizeof(*st));
    if (fd < 3) {            // stdin/out/err are the console (a char device)
        st->st_mode = S_IFCHR;
        st->st_uid = 0;
        st->st_gid = 0;
        st->st_nlink = 1;
        st->st_ino = 1;
        st->st_dev = 1;
        st->st_blksize = 4096;
        return 0;
    }
    struct kstat k;
    if (sys3(SYS_FSTAT, fd, (long)&k, 0) != 0) { errno = EBADF; return -1; }
    st->st_mode = k.mode ? k.mode : S_IFREG;
    st->st_size = (off_t)k.size;
    st->st_uid = k.uid;
    st->st_gid = k.gid;
    st->st_nlink = k.nlink ? k.nlink : 1;
    st->st_ino = (ino_t)k.ino;
    st->st_dev = (dev_t)k.dev;
    st->st_blksize = 4096;
    st->st_mtim.tv_sec = (time_t)k.mtime;
    st->st_ctim.tv_sec = (time_t)k.mtime;
    st->st_atim.tv_sec = (time_t)k.mtime;
    return 0;
}

int _stat(const char *path, struct stat *st) {
    memset(st, 0, sizeof(*st));
    struct kstat k;
    if (sys3(SYS_STAT, (long)path, (long)&k, 0) != 0) { errno = ENOENT; return -1; }
    st->st_mode = k.mode;
    st->st_size = (off_t)k.size;
    st->st_uid = k.uid;
    st->st_gid = k.gid;
    st->st_nlink = k.nlink ? k.nlink : 1;
    st->st_ino = (ino_t)k.ino;
    st->st_dev = (dev_t)k.dev;
    st->st_blksize = 4096;
    st->st_mtim.tv_sec = (time_t)k.mtime;
    st->st_ctim.tv_sec = (time_t)k.mtime;
    st->st_atim.tv_sec = (time_t)k.mtime;
    return 0;
}

// Stubs newlib may pull in but that we don't support yet.
int _link(const char *a, const char *b) { (void)a; (void)b; errno = EMLINK; return -1; }
int _unlink(const char *a) {
    long r = sys3(SYS_UNLINK, (long)a, 0, 0);
    if (r < 0) { errno = (int)-r; return -1; }
    return (int)r;
}
int _times(struct tms *t) { (void)t; return -1; }
int _gettimeofday(struct timeval *tv, void *tz) {
    if (!tv) { errno = EFAULT; return -1; }
    tv->tv_sec = (time_t)sys3(SYS_TIME, 0, 0, 0);
    tv->tv_usec = 0;
    if (tz) {
        struct timezone *zone = (struct timezone *)tz;
        zone->tz_minuteswest = 0;
        zone->tz_dsttime = DST_NONE;
    }
    return 0;
}
int _wait(int *status) { (void)status; errno = ECHILD; return -1; }

// Native ELF thread-local storage (__thread / C++ thread_local) for the main
// thread. The AArch64 variant-I model accesses a __thread var as
// `tpidr_el0 + 16 + offset` (16-byte TCB), but nothing on SwiftOS set tpidr_el0
// up, so V8's thread_local read garbage/faulted. crt0 calls this before the
// C++ constructors run: build a block [16B TCB][.tdata copy][.tbss zero] and
// point tpidr_el0 at it. Linker symbols (user_newlib.ld): __tdata_start is the
// template, __tls_filesz its initialized size, __tls_memsz the full size. A
// fixed BSS block avoids needing malloc this early; pages commit on touch, so
// programs with no TLS only ever touch the 16-byte TCB. (Created threads still
// need their own block — set up in the pthread_create trampoline separately.)
// Use the section-boundary ADDRESS symbols and subtract — absolute linker size
// symbols read via PC-relative adrp/add yield garbage in position-dependent code.
extern char __tdata_start[];
extern char __tdata_end[];
extern char __tbss_end[];
#define SWOS_MAIN_TLS_CAP (128 * 1024)
static unsigned char swos_main_tls[16 + SWOS_MAIN_TLS_CAP] __attribute__((aligned(16)));

// Bytes a TLS block needs: 16-byte TCB + the template mem size. The
// pthread_create trampoline mmaps one of these per created thread.
unsigned long __swos_tls_blocksize(void) {
    return 16 + (unsigned long)(__tbss_end - __tdata_start);
}

// Lay out a TLS block at `blk` (16-aligned, >= __swos_tls_blocksize bytes) for
// the current thread and point tpidr_el0 at it: [16B TCB][.tdata copy][zeroed
// .tbss]. Used for both the main thread (static block) and created threads.
//
// TCB layout (must stay in sync with stubs.c SWOS_TCB_*_OFF):
//   [0..7]   self/dtv pointer (variant I)
//   [8..11]  malloc lock recursion depth — allocation-free per-thread slot so
//            __malloc_lock never touches compiler TLS / libgcc emutls
//   [12..15] pthread_t of a created thread, 0 in the main thread (stubs.c)
void __swos_tls_setup(void *blk) {
    unsigned long filesz = (unsigned long)(__tdata_end - __tdata_start);
    unsigned long memsz  = (unsigned long)(__tbss_end - __tdata_start);
    unsigned char *tp = (unsigned char *)blk;
    unsigned long i = 0;
    for (; i < filesz; i++) { tp[16 + i] = ((const unsigned char *)__tdata_start)[i]; }
    for (; i < memsz; i++) { tp[16 + i] = 0; }
    *(void **)tp = (void *)tp;   // TCB self/dtv slot (variant I)
    *(unsigned int *)(tp + 8) = 0;  // malloc lock depth (stubs.c)
    *(unsigned int *)(tp + 12) = 0; // pthread_t (stubs.c)
    __asm__ volatile("msr tpidr_el0, %0" :: "r"(tp) : "memory");
}

void __swos_init_tls(void) {
    unsigned long memsz = (unsigned long)(__tbss_end - __tdata_start);
    if (memsz <= SWOS_MAIN_TLS_CAP) { __swos_tls_setup(swos_main_tls); }
}

// Runtime entropy from virtio-rng (SYS_RANDOM). newlib's getentropy() wrapper
// and libstdc++ (std::random_device) bottom out here. getentropy fills exactly
// `len` bytes (<= 256) or fails wholesale.
int _getentropy(void *buf, size_t len) {
    if (len > 256) { errno = EIO; return -1; }
    unsigned char *p = (unsigned char *)buf;
    size_t got = 0;
    while (got < len) {
        long r = sys3(SYS_RANDOM, (long)(p + got), (long)(len - got), 0);
        if (r <= 0) { errno = (r < 0) ? (int)-r : EIO; return -1; }
        got += (size_t)r;
    }
    return 0;
}

// Public getentropy(). OpenSSL's getrandom seed source probes a *weak* extern
// `getentropy` (no underscore) and only calls it when the symbol is non-NULL:
//
//     extern int getentropy(void*, size_t) __attribute__((weak));
//     if (getentropy != NULL) { if (getentropy(buf,len)==0) return len; ... }
//
// newlib (built --disable-newlib-supplied-syscalls) supplies only the `_` stub,
// and a weak *undefined* reference never pulls a definition out of libc.a — so
// the symbol stays NULL, OpenSSL silently skips it, reaches no other source on
// this freestanding target, and its DRBG instantiate fails with "entropy source
// strength too weak" (taking nginx/TLS down) even though SYS_RANDOM works fine
// for everything that calls it directly (e.g. sshd). Defining the strong public
// name here — in an object that is always linked, not archived — makes the weak
// reference bind and routes OpenSSL through SYS_RANDOM like every other caller.
// Node's OpenSSL DRBG may request more than the POSIX 256-byte cap in one call,
// so fill the whole buffer in <=256-byte _getentropy chunks.
int getentropy(void *buf, size_t len) {
    unsigned char *p = (unsigned char *)buf;
    size_t got = 0;
    while (got < len) {
        size_t chunk = len - got;
        if (chunk > 256) chunk = 256;
        if (_getentropy(p + got, chunk) != 0) return -1;
        got += chunk;
    }
    return 0;
}

#include <sys/reent.h>

extern struct _reent *_impure_ptr;

/* Fallback for newlib programs linked without compat/stubs.c (e.g. newlibtest).
 * pthread-capable binaries override these with strong symbols in stubs.c. */
__attribute__((weak)) void __swos_bind_main_reent(void) { }

__attribute__((weak)) struct _reent *__getreent(void) {
    return _impure_ptr;
}
