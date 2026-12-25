// stubs.c — link-time POSIX surface for busybox on swift-os newlib.
//
// Implements (or safely stubs) the functions our compat headers declare and
// busybox references but newlib lacks. Everything is `weak`, so a real newlib
// symbol always wins and there are never duplicate-definition link errors;
// where newlib has nothing, these fill the gap. Real behaviour is provided over
// our syscall ABI where it matters (dirent via getdents, termios via 7/8,
// fork/exec/wait); the rest are benign ENOSYS-style stubs.

#ifndef _POSIX_THREADS
#define _POSIX_THREADS 1
#endif
#ifndef _UNIX98_THREAD_MUTEX_ATTRIBUTES
#define _UNIX98_THREAD_MUTEX_ATTRIBUTES 1
#endif
#ifndef _POSIX_READER_WRITER_LOCKS
#define _POSIX_READER_WRITER_LOCKS 1
#endif
#ifndef _POSIX_SEMAPHORES
#define _POSIX_SEMAPHORES 1
#endif
#ifndef _POSIX_BARRIERS
#define _POSIX_BARRIERS 1
#endif

#include <sys/types.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <dirent.h>
#include <termios.h>
#include <time.h>
#include <pwd.h>
#include <grp.h>
#include <sys/utsname.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <net/if.h>
#include <signal.h>
#include <pthread.h>
#include <semaphore.h>
#include <syslog.h>
#include <iconv.h>
#include <langinfo.h>
#include <utime.h>
#include <malloc.h>
#include <sys/reent.h>

#define W __attribute__((weak))

/* __DYNAMIC_REENT__: route all threads through the single global _impure_data.
 * newlib's malloc uses the process-wide __malloc_av_ arena (sbrk); giving each
 * pthread its own struct _reent made errno/stdio independent but still shared the
 * same heap — npm install intermittently SIGSEGV'd in _malloc_r while walking
 * corrupted freelists. Per-thread reent is reserved for a future split-heap
 * design; until then one reent + __malloc_lock is the safe model. */
extern struct _reent _impure_data;
extern struct _reent *_impure_ptr;

void __swos_bind_main_reent(void) {
    _impure_ptr = &_impure_data;
}

struct _reent *__getreent(void) {
    return _impure_ptr ? _impure_ptr : &_impure_data;
}

extern char **environ;

static long sys3(long n, long a0, long a1, long a2) {
    register long x8 __asm__("x8") = n;
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2) : "memory");
    return x0;
}

static long sys4(long n, long a0, long a1, long a2, long a3) {
    register long x8 __asm__("x8") = n;
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    register long x3 __asm__("x3") = a3;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3) : "memory");
    return x0;
}

#define SYS_READ 2
#define SYS_WRITE 3
#define SYS_EXIT 5
#define SYS_LSEEK 6
#define SYS_TCGETATTR 7
#define SYS_TCSETATTR 8
#define SYS_SIGACTION 9
#define SYS_KILL 10
#define SYS_WAITPID 13
#define SYS_GETPID 11
#define SYS_GETDENTS 16
#define SYS_FORK 20
#define SYS_EXECVE 21
#define SYS_DUP 23
#define SYS_DUP2 24
#define SYS_PIPE 25
#define SYS_POLL 26
#define SYS_UNLINK 27
#define SYS_RENAME 28
#define SYS_MKDIR 29
#define SYS_RMDIR 30
#define SYS_FTRUNCATE 33
#define SYS_FCNTL 34
#define SYS_FSYNC 87
#define SYS_SYNC 88
#define SYS_RECV 89
#define SYS_CHOWN 36
#define SYS_TIME 37
#define SYS_SOCKET 38
#define SYS_BIND 39
#define SYS_SENDTO 40
#define SYS_RECVFROM 41
#define SYS_LISTEN 42
#define SYS_ACCEPT 43
#define SYS_CONNECT 44
#define SYS_RESOLVE 45
#define SYS_SYSINFO 46
#define SYS_THREAD_CREATE 48
#define SYS_FUTEX 49
#define SYS_MMAP 54
#define SYS_MUNMAP 55
#define SYS_MPROTECT 56
#define SYS_NANOSLEEP 57
#define SYS_EVENTFD 71
#define SYS_SIGRETURN 76
#define SYS_SOCKETPAIR 78
#define SYS_GET_WINSIZE 117
#define SYS_SIGPROCMASK 120
#define SYS_SIGSUSPEND 121

static int sysret(long r) {
    if (r < 0) { errno = (int)-r; return -1; }
    return (int)r;
}

static long sysret_long(long r) {
    if (r < 0) { errno = (int)-r; return -1; }
    return r;
}

#ifndef EAFNOSUPPORT
#define EAFNOSUPPORT 97
#endif
#ifndef EPROTONOSUPPORT
#define EPROTONOSUPPORT 93
#endif
#ifndef EOPNOTSUPP
#define EOPNOTSUPP 95
#endif
#ifndef ENOTSOCK
#define ENOTSOCK 88
#endif
#ifndef EDESTADDRREQ
#define EDESTADDRREQ 89
#endif
#ifndef ENOPROTOOPT
#define ENOPROTOOPT 92
#endif
#ifndef FD_CLOEXEC
#define FD_CLOEXEC 1
#endif
#ifndef O_NONBLOCK
#define O_NONBLOCK 0x4000
#endif
#ifndef O_CLOEXEC
#define O_CLOEXEC 0x40000
#endif
#ifndef EFD_SEMAPHORE
#define EFD_SEMAPHORE 1
#endif
#ifndef EFD_NONBLOCK
#define EFD_NONBLOCK O_NONBLOCK
#endif
#ifndef EFD_CLOEXEC
#define EFD_CLOEXEC O_CLOEXEC
#endif

typedef uint64_t eventfd_t;

#ifndef PTHREAD_PROCESS_PRIVATE
#define PTHREAD_PROCESS_PRIVATE 0
#endif

// newlib's fcntl (sysfcntl.o) is a hard ENOSYS stub that never reaches a syscall
// stub, so override the symbol here (strong, pulled before libc). The busybox
// shell saves/restores descriptors around redirects with F_DUPFD_CLOEXEC; the
// kernel handles the command set (kernel/vfs/vfs.swift vfsFcntl).
int fcntl(int fd, int cmd, ...) {
    va_list ap;
    va_start(ap, cmd);
    int arg = va_arg(ap, int);
    va_end(ap);
    return sysret(sys3(SYS_FCNTL, fd, cmd, arg));
}

static int compat_apply_fd_flags(int fd, int set_nonblock, int set_cloexec) {
    if (set_nonblock) {
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl < 0) { return -1; }
        if (fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) { return -1; }
    }
    if (set_cloexec) {
        int fl = fcntl(fd, F_GETFD, 0);
        if (fl < 0) { return -1; }
        if (fcntl(fd, F_SETFD, fl | FD_CLOEXEC) < 0) { return -1; }
    }
    return 0;
}

// ---- process ---------------------------------------------------------------
static pid_t compat_fork_with_atfork(void);
W pid_t fork(void) { return compat_fork_with_atfork(); }
W pid_t vfork(void) { return compat_fork_with_atfork(); }
W int execve(const char *path, char *const argv[], char *const envp[]) {
    return (int)sys3(SYS_EXECVE, (long)path, (long)argv, (long)envp);
}
W int execv(const char *path, char *const argv[]) { return execve(path, argv, environ); }
W int execvp(const char *file, char *const argv[]) {
    if (strchr(file, '/')) { return execve(file, argv, environ); }
    char buf[128];
    // Try /bin/<file> then /<file>.
    buf[0] = '/'; buf[1] = 'b'; buf[2] = 'i'; buf[3] = 'n'; buf[4] = '/';
    size_t n = strlen(file);
    if (n < sizeof(buf) - 6) { memcpy(buf + 5, file, n + 1); execve(buf, argv, environ); }
    buf[0] = '/'; if (n < sizeof(buf) - 2) { memcpy(buf + 1, file, n + 1); execve(buf, argv, environ); }
    errno = ENOENT;
    return -1;
}
W int execvpe(const char *file, char *const argv[], char *const envp[]) {
    if (strchr(file, '/')) { return execve(file, argv, envp); }
    char buf[128];
    // Try /bin/<file> then /<file>, matching execvp's SwiftOS search path.
    buf[0] = '/'; buf[1] = 'b'; buf[2] = 'i'; buf[3] = 'n'; buf[4] = '/';
    size_t n = strlen(file);
    if (n < sizeof(buf) - 6) { memcpy(buf + 5, file, n + 1); execve(buf, argv, envp); }
    buf[0] = '/'; if (n < sizeof(buf) - 2) { memcpy(buf + 1, file, n + 1); execve(buf, argv, envp); }
    errno = ENOENT;
    return -1;
}
W pid_t waitpid(pid_t pid, int *status, int options) {
    return (pid_t)sysret(sys3(SYS_WAITPID, pid, (long)status, options));
}
W pid_t wait(int *status) { return waitpid(-1, status, 0); }
W int kill(pid_t pid, int sig) { return sysret(sys3(SYS_KILL, pid, sig, 0)); }

// ---- ids / process groups (single-user; we are root) -----------------------
W uid_t getuid(void) { return 0; }
W uid_t geteuid(void) { return 0; }
W gid_t getgid(void) { return 0; }
W gid_t getegid(void) { return 0; }
W int setuid(uid_t u) { (void)u; return 0; }
W int setgid(gid_t g) { (void)g; return 0; }
W int seteuid(uid_t u) { (void)u; return 0; }
W int setegid(gid_t g) { (void)g; return 0; }
// Single-user root: real/effective are always 0; accept any set* and succeed.
W int setreuid(uid_t r, uid_t e) { (void)r; (void)e; return 0; }
W int setregid(gid_t r, gid_t e) { (void)r; (void)e; return 0; }
W int getgroups(int n, gid_t *l) { (void)n; (void)l; return 0; }
W int initgroups(const char *user, gid_t group) { (void)user; (void)group; return 0; }
W pid_t getppid(void) { return 1; }
W pid_t setsid(void) { return 0; }
W int setpgid(pid_t a, pid_t b) { (void)a; (void)b; return 0; }
W pid_t getpgrp(void) { return 1; }
W pid_t getpgid(pid_t p) { (void)p; return 1; }
W pid_t tcgetpgrp(int fd) { (void)fd; return 1; }
W int tcsetpgrp(int fd, pid_t pgrp) { (void)fd; (void)pgrp; return 0; }
// newlib has no getpagesize; libbb/procps.c and coreutils/dd.c reference it.
W int getpagesize(void) { return 4096; }
W void openlog(const char *ident, int option, int facility) {
    (void)ident; (void)option; (void)facility;
}
W void vsyslog(int priority, const char *format, va_list ap) {
    (void)priority; (void)format; (void)ap;
}
W void syslog(int priority, const char *format, ...) {
    (void)priority; (void)format;
}
W void closelog(void) {}
W int setlogmask(int mask) { return mask; }

// Delegate to newlib's memalign, which actually returns an aligned block and
// whose bookkeeping free() understands. The previous stub just malloc'd and
// failed unless the pointer happened to already be aligned -- so aligned
// allocations (e.g. V8's Isolate and many internal structures) succeeded only
// when malloc coincidentally returned an aligned address, which varies per boot.
// That was THE source of node's per-boot-intermittent init crashes (a NULL from
// a failed aligned alloc surfaced as a null-`this` ctor, a failed table, etc.).
extern void *memalign(size_t alignment, size_t size);
W int posix_memalign(void **memptr, size_t alignment, size_t size) {
    if (!memptr || alignment < sizeof(void *) || (alignment & (alignment - 1)) != 0) {
        return EINVAL;
    }
    void *ptr = memalign(alignment, size);
    if (!ptr) { return ENOMEM; }
    *memptr = ptr;
    return 0;
}

// No on-disk mode bits to change: base files are read-only and tmpfs nodes get
// their mode at creation (kernel/vfs/vfs.swift). busybox mkdir chmod()s the new
// directory to the requested mode; accepting it as a no-op leaves the kernel's
// 0755 default, which is what mkdir wants anyway.
W int chmod(const char *path, mode_t m) { (void)path; (void)m; return 0; }
W int fchmod(int fd, mode_t m) { (void)fd; (void)m; return 0; }

// ---- passwd / group (resolved from /etc/passwd + /etc/group) ---------------
// busybox `ls -l` (FEATURE_LS_USERNAME) maps st_uid/st_gid to names via these.
// We parse the generated compat views so owners show as "root"/"user"/… ; an
// unknown id returns NULL and busybox falls back to printing the number.

// Copy at most cap-1 bytes of [s, end) into dst and NUL-terminate.
static void copy_field(char *dst, size_t cap, const char *s, const char *end) {
    size_t n = (size_t)(end - s);
    if (n >= cap) n = cap - 1;
    memcpy(dst, s, n);
    dst[n] = 0;
}

// Split a colon-delimited line in place into up to max fields (pointers into
// the line buffer); returns the field count. Trailing newline is trimmed.
static int split_colon(char *line, char **fields, int max) {
    int n = 0;
    char *p = line;
    fields[n++] = p;
    while (*p && n < max) {
        if (*p == ':') { *p = 0; fields[n++] = p + 1; }
        p++;
    }
    // Trim newline from the last field.
    for (char *q = fields[n - 1]; *q; q++) {
        if (*q == '\n' || *q == '\r') { *q = 0; break; }
    }
    return n;
}

static struct passwd g_pw;
static char g_pw_name[64], g_pw_dir[64], g_pw_shell[64];

// Find a /etc/passwd line by uid (byUid != 0) or by name. Returns &g_pw or NULL.
static struct passwd *pw_lookup(int byUid, uid_t uid, const char *name) {
    FILE *f = fopen("/etc/passwd", "r");
    if (!f) return 0;
    char line[256];
    struct passwd *res = 0;
    while (fgets(line, sizeof(line), f)) {
        if (line[0] == '#' || line[0] == '\n') continue;
        char *fl[7];
        if (split_colon(line, fl, 7) < 4) continue;   // name:passwd:uid:gid:...
        char *endp;
        long fuid = strtol(fl[2], &endp, 10);
        int match = byUid ? (fuid == (long)uid) : (strcmp(fl[0], name) == 0);
        if (!match) continue;
        copy_field(g_pw_name, sizeof(g_pw_name), fl[0], fl[0] + strlen(fl[0]));
        g_pw.pw_name = g_pw_name;
        g_pw.pw_passwd = (char *)"x";
        g_pw.pw_uid = (uid_t)fuid;
        g_pw.pw_gid = (gid_t)strtol(fl[3], &endp, 10);
        g_pw.pw_comment = (char *)"";
        g_pw.pw_gecos = (char *)"";
        g_pw.pw_dir = g_pw_dir; g_pw_dir[0] = 0;
        g_pw.pw_shell = g_pw_shell; g_pw_shell[0] = 0;
        res = &g_pw;
        break;
    }
    fclose(f);
    return res;
}

W struct passwd *getpwuid(uid_t uid) { return pw_lookup(1, uid, 0); }
W struct passwd *getpwnam(const char *name) { return pw_lookup(0, 0, name); }
W struct passwd *getpwent(void) { return 0; }
W void setpwent(void) {}
W void endpwent(void) {}

static struct group g_gr;
static char g_gr_name[64];
static char *g_gr_mem[1] = { 0 };

// Find an /etc/group line by gid (byGid != 0) or by name. Returns &g_gr or NULL.
static struct group *gr_lookup(int byGid, gid_t gid, const char *name) {
    FILE *f = fopen("/etc/group", "r");
    if (!f) return 0;
    char line[256];
    struct group *res = 0;
    while (fgets(line, sizeof(line), f)) {
        if (line[0] == '#' || line[0] == '\n') continue;
        char *fl[4];
        if (split_colon(line, fl, 4) < 3) continue;    // name:passwd:gid:members
        char *endp;
        long fgid = strtol(fl[2], &endp, 10);
        int match = byGid ? (fgid == (long)gid) : (strcmp(fl[0], name) == 0);
        if (!match) continue;
        copy_field(g_gr_name, sizeof(g_gr_name), fl[0], fl[0] + strlen(fl[0]));
        g_gr.gr_name = g_gr_name;
        g_gr.gr_passwd = (char *)"x";
        g_gr.gr_gid = (gid_t)fgid;
        g_gr.gr_mem = g_gr_mem;
        res = &g_gr;
        break;
    }
    fclose(f);
    return res;
}

W struct group *getgrgid(gid_t gid) { return gr_lookup(1, gid, 0); }
W struct group *getgrnam(const char *name) { return gr_lookup(0, 0, name); }
W struct group *getgrent(void) { return 0; }
W void setgrent(void) {}
W void endgrent(void) {}

// ---- directories over getdents --------------------------------------------
struct DIR { int fd; long pos; long len; char buf[2048]; };
W DIR *opendir(const char *name) {
    int fd = open(name, 0 /*O_RDONLY*/);
    if (fd < 0) { return 0; }
    DIR *d = (DIR *)malloc(sizeof(DIR));
    if (!d) { close(fd); return 0; }
    d->fd = fd; d->pos = 0; d->len = 0;
    return d;
}
W struct dirent *readdir(DIR *d) {
    if (!d) { return 0; }
    if (d->pos >= d->len) {
        long n = sys3(SYS_GETDENTS, d->fd, (long)d->buf, (long)sizeof(d->buf));
        if (n <= 0) { return 0; }
        d->len = n; d->pos = 0;
    }
    struct dirent *de = (struct dirent *)(d->buf + d->pos);
    d->pos += de->d_reclen;
    return de;
}
W int closedir(DIR *d) { if (!d) { return -1; } int fd = d->fd; free(d); return close(fd); }
W int dirfd(DIR *d) { return d ? d->fd : -1; }
W void rewinddir(DIR *d) { if (d) { d->pos = d->len = 0; lseek(d->fd, 0, 0); } }

// ---- termios over syscalls 7/8 --------------------------------------------
W int tcgetattr(int fd, struct termios *t) { (void)fd; return (int)sys3(SYS_TCGETATTR, fd, (long)t, 0); }
W int tcsetattr(int fd, int act, const struct termios *t) { return (int)sys3(SYS_TCSETATTR, fd, act, (long)t); }
W int tcflush(int fd, int q) { (void)fd; (void)q; return 0; }
W int tcdrain(int fd) { (void)fd; return 0; }
W int tcsendbreak(int fd, int d) { (void)fd; (void)d; return 0; }
W int tcflow(int fd, int a) { (void)fd; (void)a; return 0; }
W speed_t cfgetispeed(const struct termios *t) { return t ? t->c_ispeed : 0; }
W speed_t cfgetospeed(const struct termios *t) { return t ? t->c_ospeed : 0; }
W int cfsetispeed(struct termios *t, speed_t s) { if (t) t->c_ispeed = s; return 0; }
W int cfsetospeed(struct termios *t, speed_t s) { if (t) t->c_ospeed = s; return 0; }
W void cfmakeraw(struct termios *t) { if (t) { t->c_lflag &= ~(ICANON | ECHO | ISIG); } }

// ---- ioctl (terminal queries busybox/ash make) -----------------------------
W int ioctl(int fd, unsigned long req, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, req);
    void *arg = __builtin_va_arg(ap, void *);
    __builtin_va_end(ap);
    switch (req) {
    case 0x5413: { // TIOCGWINSZ
        unsigned short *ws = (unsigned short *)arg; // row, col, xpix, ypix
        if (ws) {
            // Ask the kernel for the framebuffer text-console size so full-screen
            // apps (mc) fill the whole graphical window; fall back to 24x80 on a
            // serial-only console (kernel returns 0 when there is no framebuffer).
            long v = sys3(SYS_GET_WINSIZE, fd, 0, 0);
            if (v > 0) { ws[0] = (unsigned short)(v >> 16); ws[1] = (unsigned short)(v & 0xffff); }
            else       { ws[0] = 24; ws[1] = 80; }
            ws[2] = 0; ws[3] = 0;
        }
        return 0;
    }
    case 0x5401: return tcgetattr(fd, (struct termios *)arg); // TCGETS
    case 0x5402: return tcsetattr(fd, 0, (struct termios *)arg); // TCSETS
    default: return 0;
    }
}

// ---- misc libc gaps --------------------------------------------------------
W int ftruncate(int fd, off_t length) { return sysret(sys3(SYS_FTRUNCATE, fd, (long)length, 0)); }
W int lstat(const char *path, struct stat *st) { return stat(path, st); }
W int mknod(const char *p, mode_t m, dev_t d) { (void)p; (void)m; (void)d; errno = ENOSYS; return -1; }
// Header-declared in newlib <sys/stat.h> but not linked in aarch64-elf libc.
// Needed so bash does not compile its own K&R mkfifo against the const prototype.
W int mkfifo(const char *path, mode_t mode) { (void)path; (void)mode; errno = ENOSYS; return -1; }
W int uname(struct utsname *u) {
    if (!u) { errno = EFAULT; return -1; }
    strcpy(u->sysname, "swift-os"); strcpy(u->nodename, "swiftos");
    strcpy(u->release, "0.1"); strcpy(u->version, "#1"); strcpy(u->machine, "aarch64");
    return 0;
}
W int clearenv(void) { if (environ) environ[0] = 0; return 0; }
struct swiftos_sysinfo_legacy {
    unsigned long uptime_ticks;
    unsigned long idle_ticks;
    unsigned long mem_total;
    unsigned long mem_free;
    unsigned long kernel_image;
    unsigned long kernel_heap;
    unsigned int hz;
    unsigned int proc_total;
    unsigned int proc_running;
    unsigned int reserved;
};

static int swiftos_monotonic_timespec(struct timespec *tp, unsigned int *hz_out) {
    struct swiftos_sysinfo_legacy info;
    memset(&info, 0, sizeof(info));
    long r = sys3(SYS_SYSINFO, (long)&info, sizeof(info), 0);
    if (r < 0) { return sysret(r); }
    if (info.hz == 0) { errno = EIO; return -1; }
    if (hz_out) { *hz_out = info.hz; }
    if (tp) {
        unsigned long ticks = info.uptime_ticks;
        unsigned long hz = info.hz;
        tp->tv_sec = (time_t)(ticks / hz);
        tp->tv_nsec = (long)(((ticks % hz) * 1000000000UL) / hz);
    }
    return 0;
}

static int swiftos_realtime_timespec(struct timespec *tp) {
    long sec = sys3(SYS_TIME, 0, 0, 0);
    if (tp) {
        tp->tv_sec = (time_t)sec;
        tp->tv_nsec = 0;
    }
    return 0;
}

W int clock_gettime(clockid_t clock_id, struct timespec *tp) {
    if (!tp) { errno = EFAULT; return -1; }
    switch (clock_id) {
    case CLOCK_REALTIME:
    case CLOCK_REALTIME_COARSE:
        return swiftos_realtime_timespec(tp);
    case CLOCK_MONOTONIC:
    case CLOCK_MONOTONIC_RAW:
    case CLOCK_MONOTONIC_COARSE:
    case CLOCK_BOOTTIME:
        return swiftos_monotonic_timespec(tp, 0);
    default:
        errno = EINVAL;
        return -1;
    }
}

W int clock_getres(clockid_t clock_id, struct timespec *res) {
    switch (clock_id) {
    case CLOCK_REALTIME:
    case CLOCK_REALTIME_COARSE:
        if (res) { res->tv_sec = 1; res->tv_nsec = 0; }
        return 0;
    case CLOCK_MONOTONIC:
    case CLOCK_MONOTONIC_RAW:
    case CLOCK_MONOTONIC_COARSE:
    case CLOCK_BOOTTIME: {
        unsigned int hz = 0;
        if (swiftos_monotonic_timespec(0, &hz) < 0) { return -1; }
        if (res) {
            if (hz <= 1) {
                res->tv_sec = 1;
                res->tv_nsec = 0;
            } else {
                res->tv_sec = 0;
                res->tv_nsec = (long)(1000000000UL / hz);
                if (res->tv_nsec == 0) { res->tv_nsec = 1; }
            }
        }
        return 0;
    }
    default:
        errno = EINVAL;
        return -1;
    }
}

// Real blocking sleep over SYS_NANOSLEEP: the kernel parks us until the
// requested time elapses (resolution = one timer tick) or a signal arrives.
// Then this fails with EINTR and *rem, when asked for, gets the time that was
// left. Otherwise *rem is zero.
W int nanosleep(const struct timespec *req, struct timespec *rem) {
    if (!req) { errno = EFAULT; return -1; }
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    long r = sys3(SYS_NANOSLEEP, (long)req->tv_sec, (long)req->tv_nsec, 0);
    if (rem) {
        rem->tv_sec = 0;
        rem->tv_nsec = 0;
        if (r < 0) { // a signal ended the sleep: report what is left of it
            clock_gettime(CLOCK_MONOTONIC, &now);
            long long left = ((long long)req->tv_sec - (now.tv_sec - start.tv_sec)) * 1000000000LL
                             + req->tv_nsec - (now.tv_nsec - start.tv_nsec);
            if (left > 0) {
                rem->tv_sec = (time_t)(left / 1000000000LL);
                rem->tv_nsec = (long)(left % 1000000000LL);
            }
        }
    }
    return sysret(r);
}
W int usleep(useconds_t usec) {
    struct timespec ts = { (time_t)(usec / 1000000UL), (long)((usec % 1000000UL) * 1000UL) };
    return nanosleep(&ts, 0);
}
W unsigned int alarm(unsigned int seconds) {
    (void)seconds;
    return 0;
}
W unsigned int sleep(unsigned int s) {
    struct timespec ts = { (time_t)s, 0 }, rem;
    if (nanosleep(&ts, &rem) == 0) { return 0; }
    return (unsigned int)rem.tv_sec + (rem.tv_nsec > 0 ? 1 : 0); // unslept, rounded up
}
W long sysconf(int name) {
    switch (name) {
    case 2: return 100;   // _SC_CLK_TCK
    case 8: return 4096;  // _SC_PAGESIZE (newlib value varies; harmless)
    case 4: return 512;   // _SC_OPEN_MAX (matches kernel maxFDs)
    default: return -1;
    }
}
W ssize_t getdelim(char **lineptr, size_t *n, int delim, FILE *stream) {
    if (!lineptr || !n) { errno = EINVAL; return -1; }
    if (!*lineptr || *n == 0) { *n = 128; *lineptr = (char *)malloc(*n); if (!*lineptr) return -1; }
    size_t len = 0;
    int c;
    while ((c = fgetc(stream)) != EOF) {
        if (len + 1 >= *n) { *n *= 2; char *p = (char *)realloc(*lineptr, *n); if (!p) return -1; *lineptr = p; }
        (*lineptr)[len++] = (char)c;
        if (c == delim) { break; }
    }
    if (len == 0) { return -1; }
    (*lineptr)[len] = 0;
    return (ssize_t)len;
}
W ssize_t getline(char **lineptr, size_t *n, FILE *stream) { return getdelim(lineptr, n, '\n', stream); }

W int sched_getaffinity(int pid, unsigned long sz, void *mask) { (void)pid; (void)sz; (void)mask; errno = ENOSYS; return -1; }
W int sched_setaffinity(int pid, unsigned long sz, const void *mask) { (void)pid; (void)sz; (void)mask; errno = ENOSYS; return -1; }
W int getrlimit(int r, struct rlimit *l) {
    if (!l) { errno = EFAULT; return -1; }
    switch (r) {
    case RLIMIT_NOFILE:
        l->rlim_cur = 512;   // matches kernel maxFDs (per-process fd ceiling)
        l->rlim_max = 512;
        return 0;
    case RLIMIT_CORE:
        l->rlim_cur = 0;
        l->rlim_max = 0;
        return 0;
    case RLIMIT_STACK:
        l->rlim_cur = 8 * 1024 * 1024;
        l->rlim_max = 8 * 1024 * 1024;
        return 0;
    case RLIMIT_CPU:
    case RLIMIT_FSIZE:
    case RLIMIT_DATA:
    case RLIMIT_RSS:
    case RLIMIT_NPROC:
    case RLIMIT_MEMLOCK:
    case RLIMIT_AS:
        l->rlim_cur = RLIM_INFINITY;
        l->rlim_max = RLIM_INFINITY;
        return 0;
    default:
        errno = EINVAL;
        return -1;
    }
}
W int setrlimit(int r, const struct rlimit *l) { (void)r; (void)l; return 0; }
W int getrusage(int who, struct rusage *u) {
    (void)who;
    if (!u) { errno = EFAULT; return -1; }
    memset(u, 0, sizeof(*u));
    return 0;
}
W int getpriority(int w, id_t who) { (void)w; (void)who; return 0; }
W int setpriority(int w, id_t who, int p) { (void)w; (void)who; (void)p; return 0; }
W int statfs(const char *p, void *b) { (void)p; (void)b; errno = ENOSYS; return -1; }
W int fstatfs(int fd, void *b) { (void)fd; (void)b; errno = ENOSYS; return -1; }
W int sysinfo(void *info) { (void)info; errno = ENOSYS; return -1; }
W void *mmap(void *a, size_t l, int p, int f, int fd, long o) {
    (void)fd; (void)o;
    long r = sys4(SYS_MMAP, (long)a, (long)l, p, f);
    if (r < 0 && r >= -4095) { errno = (int)-r; return (void *)-1; }
    return (void *)r;
}
W int munmap(void *a, size_t l) { return sysret(sys3(SYS_MUNMAP, (long)a, (long)l, 0)); }
W int mprotect(void *a, size_t l, int p) { return sysret(sys3(SYS_MPROTECT, (long)a, (long)l, p)); }
W int poll(void *fds, unsigned long n, int timeout) { return sysret(sys3(SYS_POLL, (long)fds, (long)n, timeout)); }

// ---- event notification ---------------------------------------------------
#define COMPAT_K_EVENT_SEMAPHORE 1
#define COMPAT_K_O_CLOEXEC 0x200

W int eventfd(unsigned int initval, int flags) {
    const int known = EFD_SEMAPHORE | EFD_NONBLOCK | EFD_CLOEXEC;
    if ((flags & ~known) != 0) { errno = EINVAL; return -1; }
    int kflags = 0;
    if (flags & EFD_SEMAPHORE) { kflags |= COMPAT_K_EVENT_SEMAPHORE; }
    if (flags & EFD_NONBLOCK) { kflags |= O_NONBLOCK; }
    if (flags & EFD_CLOEXEC) { kflags |= COMPAT_K_O_CLOEXEC; }
    return sysret(sys3(SYS_EVENTFD, initval, kflags, 0));
}

W int eventfd_read(int fd, eventfd_t *value) {
    if (!value) { errno = EFAULT; return -1; }
    ssize_t n = read(fd, value, sizeof(*value));
    if (n == (ssize_t)sizeof(*value)) { return 0; }
    if (n >= 0) { errno = EINVAL; }
    return -1;
}

W int eventfd_write(int fd, eventfd_t value) {
    ssize_t n = write(fd, &value, sizeof(value));
    if (n == (ssize_t)sizeof(value)) { return 0; }
    if (n >= 0) { errno = EINVAL; }
    return -1;
}

// ---- pthread facade over thread_create + futex ----------------------------
#define COMPAT_FUTEX_WAIT 0
#define COMPAT_FUTEX_WAKE 1
#define COMPAT_MUTEX_STATIC ((unsigned int)0xFFFFFFFFu)
/* An error-check mutex keeps its owner in its own word: this flag (set while the
 * mutex exists, so no plain or static mutex word has it), a waiters bit, and the
 * owner's kernel id, 0 when unlocked. */
#define COMPAT_MUTEX_ERRORCHECK 0x40000000u
#define COMPAT_MUTEX_EC_WAITERS 0x20000000u
#define COMPAT_MUTEX_EC_OWNER_MASK 0x1FFFFFFFu
#define COMPAT_COND_STATIC ((unsigned int)0xFFFFFFFFu)
#define COMPAT_RWLOCK_STATIC ((unsigned int)0xFFFFFFFFu)
#define COMPAT_RWLOCK_WRITER ((unsigned int)0x80000000u)
#define COMPAT_RWLOCK_READER_MASK ((unsigned int)0x7FFFFFFFu)
#define COMPAT_PTHREAD_MAX_THREADS 64
#define COMPAT_PTHREAD_MAX_KEYS 32
#define COMPAT_PTHREAD_MAX_ATFORK 16
#define COMPAT_PTHREAD_MAX_MUTEXES 32
#define COMPAT_PTHREAD_MAX_BARRIERS 16
#define COMPAT_PTHREAD_MAX_CONDS 32
/* Max number of *concurrent* threads with thread-local storage in one process.
 * This is a count of live threads, NOT a kernel-id ceiling: TLS is indexed by a
 * per-process slot allocated below, so a large/unbounded kernel tid/pid never
 * overflows the table (the prior code indexed by the raw pid and silently broke
 * pthread_setspecific once the pid reached 32 — which intermittently took down
 * OpenSSL's TLS-guarded config autoload and thus every algorithm fetch). */
#define COMPAT_PTHREAD_TID_MAX 64
#define COMPAT_PTHREAD_NAME_MAX 16
#define COMPAT_PTHREAD_DEFAULT_STACK (2 * 1024 * 1024)

static unsigned int atomic_load_u32(unsigned int *p) {
    return __atomic_load_n(p, __ATOMIC_SEQ_CST);
}

static void atomic_store_u32(unsigned int *p, unsigned int v) {
    __atomic_store_n(p, v, __ATOMIC_SEQ_CST);
}

static unsigned int atomic_cas_u32(unsigned int *p, unsigned int expected, unsigned int desired) {
    __atomic_compare_exchange_n(p, &expected, desired, 0,
                                __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    return expected;
}

static unsigned int atomic_swap_u32(unsigned int *p, unsigned int desired) {
    return __atomic_exchange_n(p, desired, __ATOMIC_SEQ_CST);
}

static unsigned int atomic_add_u32(unsigned int *p, unsigned int delta) {
    return __atomic_fetch_add(p, delta, __ATOMIC_SEQ_CST);
}

static int futex_raw(unsigned int *uaddr, int op, unsigned int val) {
    long r = sys3(SYS_FUTEX, (long)uaddr, op, (long)val);
    return r < 0 ? (int)-r : (int)r;
}

static void futex_lock_word(unsigned int *word) {
    unsigned int c = atomic_cas_u32(word, 0, 1);
    if (c == 0) { return; }
    for (;;) {
        if (c == 2 || atomic_cas_u32(word, 1, 2) != 0) {
            (void)futex_raw(word, COMPAT_FUTEX_WAIT, 2);
        }
        c = atomic_cas_u32(word, 0, 2);
        if (c == 0) { return; }
    }
}

static void futex_unlock_word(unsigned int *word) {
    if (atomic_swap_u32(word, 0) == 2) {
        (void)futex_raw(word, COMPAT_FUTEX_WAKE, 1);
    }
}

/* newlib malloc is shared across pthreads (Node/V8/libuv). Without these hooks
 * concurrent allocators corrupt the heap once futex-backed blocking works.
 *
 * Recursion depth must be per-thread (not a global cached owner): on SMP a
 * stale owner let a second thread re-enter malloc without taking the lock
 * (intermittent SIGSEGV in _malloc_r/_free_r during npm install).
 *
 * Do NOT use __thread for the depth counter. On aarch64-elf bare metal, GCC
 * often lowers __thread to libgcc emulated TLS (__emutls_get_address), which
 * allocates its block with malloc — so the first process malloc becomes:
 *   malloc → _malloc_r → __malloc_lock → __emutls_get_address → malloc → …
 * and burns the EL0 stack. Store the depth in the 16-byte TCB that
 * __swos_tls_setup installs at tpidr_el0 (layout owned by newlib_syscalls.c):
 *   [0..7]  self/dtv pointer
 *   [8..11] malloc lock recursion depth (this slot)
 *   [12..15] pthread_t of a created thread, 0 in the main thread
 * crt0 / pthread_trampoline set tpidr_el0 before any malloc can run. */
static unsigned int malloc_heap_lock;

#define SWOS_TCB_MALLOC_DEPTH_OFF 8
#define SWOS_TCB_PTHREAD_OFF 12

/* Fallback for a process with no TLS block: the kernel enters EL0 with
 * tpidr_el0 = 0 (user_entry.S) and __swos_init_tls silently skips setup when the
 * .tdata/.tbss template exceeds SWOS_MAIN_TLS_CAP. Without this, the TCB slot
 * would resolve to address 8 and the first malloc would die on a NULL store.
 * A global is correct in that state: threads only exist once pthread_create has
 * installed a per-thread block, so a TLS-less process is single-threaded. */
static unsigned int malloc_lock_depth_no_tls;

static unsigned int *swos_malloc_lock_depth(void) {
    unsigned char *tp;
    __asm__ volatile("mrs %0, tpidr_el0" : "=r"(tp));
    if (tp == 0) { return &malloc_lock_depth_no_tls; }
    return (unsigned int *)(tp + SWOS_TCB_MALLOC_DEPTH_OFF);
}

void __malloc_lock(struct _reent *reent) {
    (void)reent;
    unsigned int *depth = swos_malloc_lock_depth();
    if ((*depth)++ != 0) { return; }
    futex_lock_word(&malloc_heap_lock);
}

void __malloc_unlock(struct _reent *reent) {
    (void)reent;
    unsigned int *depth = swos_malloc_lock_depth();
    if (*depth == 0) { return; }
    if (--(*depth) != 0) { return; }
    futex_unlock_word(&malloc_heap_lock);
}

extern void *_malloc_r(struct _reent *, size_t);

static void *swos_calloc_locked(struct _reent *r, size_t nelem, size_t elsize) {
    if (nelem != 0 && elsize > (size_t)-1 / nelem) {
        if (r) { _REENT_ERRNO(r) = ENOMEM; }
        return NULL;
    }
    size_t sz = nelem * elsize;
    __malloc_lock(r);
    void *p = _malloc_r(r, sz);
    if (p) { memset(p, 0, sz); }
    __malloc_unlock(r);
    return p;
}

/* newlib _calloc_r unlocks before memset; another thread can claim the same
 * chunk or coalesce metadata while zeroing — nghttp2_session_callbacks_new
 * hit this as an intermittent _malloc_r SIGSEGV during npm install. Override
 * both public calloc and _calloc_r (libc internals call the latter directly). */
void *calloc(size_t nelem, size_t elsize) {
    return swos_calloc_locked(__getreent(), nelem, elsize);
}

void *_calloc_r(struct _reent *r, size_t nelem, size_t elsize) {
    return swos_calloc_locked(r, nelem, elsize);
}

static unsigned int pthread_global_lock;

struct compat_pthread_atfork_handler {
    void (*prepare)(void);
    void (*parent)(void);
    void (*child)(void);
};

struct compat_pthread_mutex_record {   // recursive mutexes only
    unsigned int used;
    pthread_mutex_t *mutex;
    unsigned int owner;
    unsigned int recursion;
};

struct compat_pthread_record {
    unsigned int used;
    pthread_t handle;   // what pthread_create returned; never reused
    unsigned int tid;   // kernel id; the new thread waits until it is set
    unsigned int done;
    unsigned int detached;
    unsigned int joining;
    void *retval;
    void *stack;
    size_t stack_size;
    int stack_owned;
    void *tls_block;
    size_t tls_size;
    void *reent_block;
    size_t reent_size;
    void *(*start)(void *);
    void *arg;
    char name[COMPAT_PTHREAD_NAME_MAX];
};

struct compat_pthread_barrier_record {
    unsigned int used;
    unsigned int threshold;
    unsigned int arrived;
    unsigned int leaving;
    unsigned int generation;
};

struct compat_pthread_cond_record {
    unsigned int used;
    pthread_cond_t *cond;
    clockid_t clock;
};

static struct compat_pthread_record pthread_records[COMPAT_PTHREAD_MAX_THREADS];
static struct compat_pthread_atfork_handler pthread_atfork_handlers[COMPAT_PTHREAD_MAX_ATFORK];
static struct compat_pthread_mutex_record pthread_mutex_records[COMPAT_PTHREAD_MAX_MUTEXES];
static struct compat_pthread_barrier_record pthread_barriers[COMPAT_PTHREAD_MAX_BARRIERS];
static struct compat_pthread_cond_record pthread_cond_records[COMPAT_PTHREAD_MAX_CONDS];
static unsigned int pthread_key_live[COMPAT_PTHREAD_MAX_KEYS];
static void (*pthread_key_destructor[COMPAT_PTHREAD_MAX_KEYS])(void *);
static const void *pthread_key_values[COMPAT_PTHREAD_MAX_KEYS][COMPAT_PTHREAD_TID_MAX];
/* slot -> owning thread id (0 = free). Maps an unbounded kernel id to a small
 * dense TLS-array index so a large pid/tid can never overflow the table. */
static pthread_t pthread_tls_slot_id[COMPAT_PTHREAD_TID_MAX];
static char pthread_main_name[COMPAT_PTHREAD_NAME_MAX];
static int pthread_concurrency_level;
static int pthread_atfork_handler_count;

static pthread_t pthread_current_tid(void) {
    long r = sys3(SYS_GETPID, 0, 0, 0);
    return r > 0 ? (pthread_t)r : (pthread_t)0;
}

/* Find (or, if `create`, allocate) the TLS slot for thread `tid`. Returns the
 * slot index in [0, COMPAT_PTHREAD_TID_MAX), or -1 if absent/exhausted. Caller
 * must hold pthread_global_lock. Slot 0 is reserved by never storing tid 0
 * (pthread_current_tid never returns 0 for a live thread). */
static int pthread_tls_slot_locked(pthread_t tid, int create) {
    int freeslot = -1;
    for (int i = 0; i < COMPAT_PTHREAD_TID_MAX; i++) {
        if (pthread_tls_slot_id[i] == tid) { return i; }
        if (freeslot < 0 && pthread_tls_slot_id[i] == 0) { freeslot = i; }
    }
    if (create && freeslot >= 0) {
        pthread_tls_slot_id[freeslot] = tid;
        return freeslot;
    }
    return -1;
}

static void mutex_lazy_init(pthread_mutex_t *mutex) {
    unsigned int *word = (unsigned int *)mutex;
    if (atomic_load_u32(word) == COMPAT_MUTEX_STATIC) {
        unsigned int expected = COMPAT_MUTEX_STATIC;
        __atomic_compare_exchange_n(word, &expected, 0, 0,
                                    __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    }
}

static void cond_lazy_init(pthread_cond_t *cond) {
    unsigned int *word = (unsigned int *)cond;
    if (atomic_load_u32(word) == COMPAT_COND_STATIC) {
        unsigned int expected = COMPAT_COND_STATIC;
        __atomic_compare_exchange_n(word, &expected, 0, 0,
                                    __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    }
}

static void rwlock_lazy_init(pthread_rwlock_t *rwlock) {
    unsigned int *word = (unsigned int *)rwlock;
    if (atomic_load_u32(word) == COMPAT_RWLOCK_STATIC) {
        unsigned int expected = COMPAT_RWLOCK_STATIC;
        __atomic_compare_exchange_n(word, &expected, 0, 0,
                                    __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    }
}

static int pthread_mutex_type_is_valid(int type) {
    return type == PTHREAD_MUTEX_NORMAL ||
           type == PTHREAD_MUTEX_DEFAULT ||
           type == PTHREAD_MUTEX_ERRORCHECK ||
           type == PTHREAD_MUTEX_RECURSIVE;
}

/* Error-check mutexes have no side-table record: libuv makes every mutex of this
 * type when NDEBUG is unset, and Node has far more of them than the table holds. */
static int mutex_word_is_errorcheck(unsigned int state) {
    return (state & ~(COMPAT_MUTEX_EC_WAITERS | COMPAT_MUTEX_EC_OWNER_MASK)) ==
           COMPAT_MUTEX_ERRORCHECK;
}

static int errorcheck_mutex_lock(unsigned int *word, unsigned int self) {
    unsigned int waiters = 0;
    for (;;) {
        unsigned int state = atomic_cas_u32(word, COMPAT_MUTEX_ERRORCHECK,
                                            COMPAT_MUTEX_ERRORCHECK | waiters | self);
        if (state == COMPAT_MUTEX_ERRORCHECK) { return 0; }
        if ((state & COMPAT_MUTEX_EC_OWNER_MASK) == self) { return EDEADLK; }
        unsigned int contended = state | COMPAT_MUTEX_EC_WAITERS;
        if (state != contended && atomic_cas_u32(word, state, contended) != state) { continue; }
        (void)futex_raw(word, COMPAT_FUTEX_WAIT, contended);
        // An unlock clears the bit and wakes one thread; others may still wait.
        waiters = COMPAT_MUTEX_EC_WAITERS;
    }
}

static int errorcheck_mutex_unlock(unsigned int *word, unsigned int self) {
    if ((atomic_load_u32(word) & COMPAT_MUTEX_EC_OWNER_MASK) != self) { return EPERM; }
    if (atomic_swap_u32(word, COMPAT_MUTEX_ERRORCHECK) & COMPAT_MUTEX_EC_WAITERS) {
        (void)futex_raw(word, COMPAT_FUTEX_WAKE, 1);
    }
    return 0;
}

static int compat_abstime_expired_clock(const struct timespec *abstime, clockid_t clock_id) {
    if (!abstime) { return 0; }
    struct timespec now;
    if (clock_gettime(clock_id, &now) != 0) { return 0; }
    return now.tv_sec > abstime->tv_sec ||
           (now.tv_sec == abstime->tv_sec && now.tv_nsec >= abstime->tv_nsec);
}

static int compat_abstime_expired(const struct timespec *abstime) {
    return compat_abstime_expired_clock(abstime, CLOCK_REALTIME);
}

static void compat_short_sleep(void) {
    struct timespec ts = { 0, 1000000 };
    (void)nanosleep(&ts, 0);
}

/* A pthread_t must stay unique until the thread is joined, but the kernel gives
 * the id of an exited thread to the next one it creates. So a created thread gets
 * its own handle: the top bit (no kernel id has it), a serial number, and the
 * index of its record. The thread keeps it in its TCB, so pthread_self needs no
 * lock and is safe in a signal handler. The main thread has no record; its
 * pthread_t is its kernel id. */
#define COMPAT_PTHREAD_HANDLE_BIT 0x80000000u
static unsigned int pthread_handle_serial;

static pthread_t pthread_new_handle_locked(int index) {
    unsigned int serial = pthread_handle_serial++;
    return (pthread_t)(COMPAT_PTHREAD_HANDLE_BIT |
                       ((serial * COMPAT_PTHREAD_MAX_THREADS + (unsigned int)index) &
                        ~COMPAT_PTHREAD_HANDLE_BIT));
}

static struct compat_pthread_record *pthread_find_locked(pthread_t thread) {
    if (!((unsigned int)thread & COMPAT_PTHREAD_HANDLE_BIT)) { return 0; }
    struct compat_pthread_record *rec =
        &pthread_records[(unsigned int)thread % COMPAT_PTHREAD_MAX_THREADS];
    return rec->used && rec->handle == thread ? rec : 0;
}

static int pthread_name_store(char dst[COMPAT_PTHREAD_NAME_MAX], const char *name) {
    if (!name) { return EINVAL; }
    size_t len = strlen(name);
    if (len >= COMPAT_PTHREAD_NAME_MAX) { return ERANGE; }
    memcpy(dst, name, len + 1);
    return 0;
}

static int pthread_name_load(const char src[COMPAT_PTHREAD_NAME_MAX], char *name, size_t size) {
    if (!name || size == 0) { return EINVAL; }
    size_t len = strlen(src);
    if (len + 1 > size) { return ERANGE; }
    memcpy(name, src, len + 1);
    return 0;
}

static struct compat_pthread_barrier_record *pthread_barrier_find_locked(const pthread_barrier_t *barrier) {
    if (!barrier) { return 0; }
    unsigned int id = *(const unsigned int *)barrier;
    if (id == 0 || id > COMPAT_PTHREAD_MAX_BARRIERS) { return 0; }
    struct compat_pthread_barrier_record *rec = &pthread_barriers[id - 1];
    return rec->used ? rec : 0;
}

static struct compat_pthread_mutex_record *pthread_mutex_find_locked(const pthread_mutex_t *mutex) {
    for (int i = 0; i < COMPAT_PTHREAD_MAX_MUTEXES; i++) {
        if (pthread_mutex_records[i].used && pthread_mutex_records[i].mutex == mutex) {
            return &pthread_mutex_records[i];
        }
    }
    return 0;
}

static void pthread_mutex_record_clear_locked(pthread_mutex_t *mutex) {
    struct compat_pthread_mutex_record *rec = pthread_mutex_find_locked(mutex);
    if (rec) { memset(rec, 0, sizeof(*rec)); }
}

static void pthread_cond_record_set(pthread_cond_t *cond, clockid_t clock_id) {
    futex_lock_word(&pthread_global_lock);
    for (int i = 0; i < COMPAT_PTHREAD_MAX_CONDS; i++) {
        if (pthread_cond_records[i].used && pthread_cond_records[i].cond == cond) {
            pthread_cond_records[i].clock = clock_id;
            futex_unlock_word(&pthread_global_lock);
            return;
        }
    }
    for (int i = 0; i < COMPAT_PTHREAD_MAX_CONDS; i++) {
        if (!pthread_cond_records[i].used) {
            pthread_cond_records[i].used = 1;
            pthread_cond_records[i].cond = cond;
            pthread_cond_records[i].clock = clock_id;
            break;
        }
    }
    futex_unlock_word(&pthread_global_lock);
}

static clockid_t pthread_cond_record_clock(pthread_cond_t *cond) {
    clockid_t clock_id = CLOCK_REALTIME;
    futex_lock_word(&pthread_global_lock);
    for (int i = 0; i < COMPAT_PTHREAD_MAX_CONDS; i++) {
        if (pthread_cond_records[i].used && pthread_cond_records[i].cond == cond) {
            clock_id = pthread_cond_records[i].clock;
            break;
        }
    }
    futex_unlock_word(&pthread_global_lock);
    return clock_id;
}

static void pthread_cond_record_clear(pthread_cond_t *cond) {
    futex_lock_word(&pthread_global_lock);
    for (int i = 0; i < COMPAT_PTHREAD_MAX_CONDS; i++) {
        if (pthread_cond_records[i].used && pthread_cond_records[i].cond == cond) {
            memset(&pthread_cond_records[i], 0, sizeof(pthread_cond_records[i]));
            break;
        }
    }
    futex_unlock_word(&pthread_global_lock);
}

static void pthread_record_clear_locked(struct compat_pthread_record *rec) {
    memset(rec, 0, sizeof(*rec));
}

static void pthread_release_record(struct compat_pthread_record *rec, int unmap_stack) {
    void *stack = 0;
    size_t stack_size = 0;
    void *tls = 0;
    size_t tls_size = 0;
    if (unmap_stack && rec->stack_owned) {
        stack = rec->stack;
        stack_size = rec->stack_size;
    }
    if (rec->tls_block) {
        tls = rec->tls_block;
        tls_size = rec->tls_size;
    }
    void *reent = rec->reent_block;
    size_t reent_size = rec->reent_size;
    futex_lock_word(&pthread_global_lock);
    pthread_record_clear_locked(rec);
    futex_unlock_word(&pthread_global_lock);
    if (stack && stack_size) {
        (void)munmap(stack, stack_size);
    }
    if (tls && tls_size) {
        (void)munmap(tls, tls_size);
    }
    if (reent && reent_size) {
        (void)munmap(reent, reent_size);
    }
}

static void pthread_run_key_destructors(void) {
    pthread_t tid = pthread_current_tid();
    futex_lock_word(&pthread_global_lock);
    int slot = pthread_tls_slot_locked(tid, 0);
    futex_unlock_word(&pthread_global_lock);
    if (slot < 0) { return; }
    for (int i = 0; i < COMPAT_PTHREAD_MAX_KEYS; i++) {
        const void *value = pthread_key_values[i][slot];
        if (value) {
            pthread_key_values[i][slot] = 0;
            if (pthread_key_live[i] && pthread_key_destructor[i]) {
                pthread_key_destructor[i]((void *)value);
            }
        }
    }
    /* Release the slot so it can be reused by a future thread. */
    futex_lock_word(&pthread_global_lock);
    pthread_tls_slot_id[slot] = 0;
    futex_unlock_word(&pthread_global_lock);
}

/* ---- atexit / __cxa_atexit: reliable, malloc-free, lock-light override -----
 * newlib's atexit grows its handler table with malloc past 32 entries and takes
 * an internal lock; under Node's ~150 C++ global-destructor __cxa_atexit
 * registrations that intermittently fails, and atexit() returning non-zero makes
 * OpenSSL's ossl_init_register_atexit -> OPENSSL_init_crypto -> EVERY algorithm
 * fetch (incl. CTR-DRBG, i.e. the CSPRNG seed) fail. A fixed table that never
 * allocates and always succeeds removes that failure mode. These are STRONG and
 * this object links ahead of libc.a, so they supersede newlib's. Handlers run
 * LIFO from newlib's exit() via the __call_exitprocs override; stdio flush is
 * independent (handled by newlib's reent __cleanup, not atexit). */
#define COMPAT_ATEXIT_MAX 4096
struct compat_atexit_entry { void (*fn)(void *); void *arg; int has_arg; };
static struct compat_atexit_entry compat_atexit_table[COMPAT_ATEXIT_MAX];
static int compat_atexit_count;

static int compat_atexit_push(void (*fn)(void *), void *arg, int has_arg) {
    int ok = 0;
    futex_lock_word(&pthread_global_lock);
    if (compat_atexit_count < COMPAT_ATEXIT_MAX) {
        compat_atexit_table[compat_atexit_count].fn = fn;
        compat_atexit_table[compat_atexit_count].arg = arg;
        compat_atexit_table[compat_atexit_count].has_arg = has_arg;
        compat_atexit_count++;
        ok = 1;
    }
    futex_unlock_word(&pthread_global_lock);
    return ok ? 0 : -1;   /* atexit/__cxa_atexit: 0 = success */
}

int __cxa_atexit(void (*fn)(void *), void *arg, void *dso) {
    (void)dso;
    if (!fn) return 0;
    return compat_atexit_push(fn, arg, 1);
}

int atexit(void (*fn)(void)) {
    if (!fn) return 0;
    return compat_atexit_push((void (*)(void *))fn, 0, 0);
}

/* newlib's exit() calls __call_exitprocs to run registered handlers; run ours
 * LIFO. A handler may itself register more (re-check the count each pass). */
void __call_exitprocs(int code, void *dso) {
    (void)code; (void)dso;
    for (;;) {
        futex_lock_word(&pthread_global_lock);
        if (compat_atexit_count <= 0) { futex_unlock_word(&pthread_global_lock); break; }
        struct compat_atexit_entry e = compat_atexit_table[--compat_atexit_count];
        futex_unlock_word(&pthread_global_lock);
        if (e.has_arg) e.fn(e.arg);
        else ((void (*)(void))e.fn)();
    }
}

extern unsigned long __swos_tls_blocksize(void);
extern void __swos_tls_setup(void *blk);

static void pthread_trampoline(unsigned long arg) {
    struct compat_pthread_record *rec = (struct compat_pthread_record *)arg;
    while (atomic_load_u32(&rec->tid) == 0) {
        (void)futex_raw(&rec->tid, COMPAT_FUTEX_WAIT, 0);
    }
    // TLS was reserved in pthread_create; without a per-thread block, every
    // worker shares the main thread's tpidr_el0 (including the TCB malloc-lock
    // depth slot) and heap locks become no-ops — intermittent _malloc_r SIGSEGV.
    if (!rec->tls_block) { pthread_exit(0); }
    __swos_tls_setup(rec->tls_block);
    *(pthread_t *)((unsigned char *)rec->tls_block + SWOS_TCB_PTHREAD_OFF) = rec->handle;
    void *retval = rec->start(rec->arg);
    pthread_exit(retval);
}

W int pthread_atfork(void (*prepare)(void), void (*parent)(void), void (*child)(void)) {
    futex_lock_word(&pthread_global_lock);
    if (pthread_atfork_handler_count >= COMPAT_PTHREAD_MAX_ATFORK) {
        futex_unlock_word(&pthread_global_lock);
        return ENOMEM;
    }
    pthread_atfork_handlers[pthread_atfork_handler_count].prepare = prepare;
    pthread_atfork_handlers[pthread_atfork_handler_count].parent = parent;
    pthread_atfork_handlers[pthread_atfork_handler_count].child = child;
    pthread_atfork_handler_count++;
    futex_unlock_word(&pthread_global_lock);
    return 0;
}

static pid_t compat_fork_with_atfork(void) {
    struct compat_pthread_atfork_handler handlers[COMPAT_PTHREAD_MAX_ATFORK];
    int count;

    futex_lock_word(&pthread_global_lock);
    count = pthread_atfork_handler_count;
    memcpy(handlers, pthread_atfork_handlers, sizeof(handlers[0]) * (size_t)count);
    futex_unlock_word(&pthread_global_lock);

    for (int i = count - 1; i >= 0; i--) {
        if (handlers[i].prepare) { handlers[i].prepare(); }
    }

    long r = sys3(SYS_FORK, 0, 0, 0);
    if (r == 0) {
        pthread_global_lock = 0;
        for (int i = 0; i < count; i++) {
            if (handlers[i].child) { handlers[i].child(); }
        }
        return 0;
    }

    for (int i = 0; i < count; i++) {
        if (handlers[i].parent) { handlers[i].parent(); }
    }
    if (r < 0) {
        errno = (int)-r;
        return -1;
    }
    return (pid_t)r;
}

W int pthread_attr_init(pthread_attr_t *attr) {
    if (!attr) { return EINVAL; }
    memset(attr, 0, sizeof(*attr));
    attr->is_initialized = 1;
    attr->stacksize = COMPAT_PTHREAD_DEFAULT_STACK;
    attr->contentionscope = PTHREAD_SCOPE_SYSTEM;
    attr->inheritsched = PTHREAD_INHERIT_SCHED;
    attr->detachstate = PTHREAD_CREATE_JOINABLE;
    return 0;
}
W int pthread_attr_destroy(pthread_attr_t *attr) { if (!attr) { return EINVAL; } memset(attr, 0, sizeof(*attr)); return 0; }
W int pthread_attr_setstack(pthread_attr_t *attr, void *stackaddr, size_t stacksize) {
    if (!attr || !stackaddr || stacksize < PTHREAD_STACK_MIN || stacksize > (size_t)INT_MAX) { return EINVAL; }
    attr->stackaddr = stackaddr;
    attr->stacksize = (int)stacksize;
    return 0;
}
W int pthread_attr_getstack(const pthread_attr_t *attr, void **stackaddr, size_t *stacksize) {
    if (!attr || !stackaddr || !stacksize) { return EINVAL; }
    *stackaddr = attr->stackaddr;
    *stacksize = (size_t)attr->stacksize;
    return 0;
}
W int pthread_attr_getstacksize(const pthread_attr_t *attr, size_t *stacksize) {
    if (!attr || !stacksize) { return EINVAL; }
    *stacksize = attr->stacksize > 0 ? (size_t)attr->stacksize : COMPAT_PTHREAD_DEFAULT_STACK;
    return 0;
}
W int pthread_attr_setstacksize(pthread_attr_t *attr, size_t stacksize) {
    if (!attr || stacksize < PTHREAD_STACK_MIN || stacksize > (size_t)INT_MAX) { return EINVAL; }
    attr->stacksize = (int)stacksize;
    return 0;
}
W int pthread_attr_getstackaddr(const pthread_attr_t *attr, void **stackaddr) {
    if (!attr || !stackaddr) { return EINVAL; }
    *stackaddr = attr->stackaddr;
    return 0;
}
W int pthread_attr_setstackaddr(pthread_attr_t *attr, void *stackaddr) {
    if (!attr) { return EINVAL; }
    attr->stackaddr = stackaddr;
    return 0;
}
// Report a thread's REAL stack bounds. V8's conservative GC stack scanner reads
// these (pthread_getattr_np -> pthread_attr_getstack -> stack_start = base+size)
// and asserts CHECK_GE(stack_start, current_sp); a bogus base aborts node the
// first time a GC scans the stack. Created threads use their mmap'd record stack;
// the main thread uses SwiftOS's fixed 16-page stack at the top of the user
// window (kernel userStackTop=0x9000_0000, userStackPages=512 -> [0x8FFE_0000,
// 0x9000_0000)). Keep these in sync with kernel/user/process.swift.
#define COMPAT_MAIN_STACK_TOP  0x90000000UL
#define COMPAT_MAIN_STACK_SIZE 0x200000UL  /* 512 * 4096 */
W int pthread_getattr_np(pthread_t thread, pthread_attr_t *attr) {
    if (!attr) { return EINVAL; }
    if (pthread_attr_init(attr) != 0) { return EAGAIN; }
    void *base = 0;
    size_t size = 0;
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_record *rec = pthread_find_locked(thread);
    if (rec && rec->stack && rec->stack_size > 0) {
        base = rec->stack;
        size = rec->stack_size;
    }
    futex_unlock_word(&pthread_global_lock);
    if (!base) {   // main thread (no record)
        base = (void *)(COMPAT_MAIN_STACK_TOP - COMPAT_MAIN_STACK_SIZE);
        size = COMPAT_MAIN_STACK_SIZE;
    }
    attr->stackaddr = base;
    attr->stacksize = (int)size;
    return 0;
}
W int pthread_attr_getdetachstate(const pthread_attr_t *attr, int *detachstate) {
    if (!attr || !detachstate) { return EINVAL; }
    *detachstate = attr->detachstate;
    return 0;
}
W int pthread_attr_setdetachstate(pthread_attr_t *attr, int detachstate) {
    if (!attr || (detachstate != PTHREAD_CREATE_JOINABLE && detachstate != PTHREAD_CREATE_DETACHED)) { return EINVAL; }
    attr->detachstate = detachstate;
    return 0;
}
W int pthread_attr_getguardsize(const pthread_attr_t *attr, size_t *guardsize) {
    if (!attr || !guardsize) { return EINVAL; }
    *guardsize = 0;
    return 0;
}
W int pthread_attr_setguardsize(pthread_attr_t *attr, size_t guardsize) {
    (void)guardsize;
    return attr ? 0 : EINVAL;
}
W int pthread_attr_setschedparam(pthread_attr_t *attr, const struct sched_param *param) {
    if (!attr || !param) { return EINVAL; }
    attr->schedparam = *param;
    return 0;
}
W int pthread_attr_getschedparam(const pthread_attr_t *attr, struct sched_param *param) {
    if (!attr || !param) { return EINVAL; }
    *param = attr->schedparam;
    return 0;
}

W int pthread_mutexattr_init(pthread_mutexattr_t *attr) {
    if (!attr) { return EINVAL; }
    memset(attr, 0, sizeof(*attr));
    attr->is_initialized = 1;
    attr->type = PTHREAD_MUTEX_NORMAL;
    return 0;
}
W int pthread_mutexattr_destroy(pthread_mutexattr_t *attr) { if (!attr) { return EINVAL; } memset(attr, 0, sizeof(*attr)); return 0; }
W int pthread_mutexattr_getpshared(const pthread_mutexattr_t *attr, int *pshared) {
    if (!attr || !pshared) { return EINVAL; }
    *pshared = 0;
    return 0;
}
W int pthread_mutexattr_setpshared(pthread_mutexattr_t *attr, int pshared) {
    if (!attr || pshared != 0) { return EINVAL; }
    return 0;
}
W int pthread_mutexattr_gettype(const pthread_mutexattr_t *attr, int *kind) {
    if (!attr || !kind) { return EINVAL; }
    *kind = attr->type;
    return 0;
}
W int pthread_mutexattr_settype(pthread_mutexattr_t *attr, int kind) {
    if (!attr) { return EINVAL; }
    if (!pthread_mutex_type_is_valid(kind)) { return EINVAL; }
    attr->type = kind;
    return 0;
}
W int pthread_mutex_init(pthread_mutex_t *mutex, const pthread_mutexattr_t *attr) {
    if (!mutex) { return EINVAL; }
    int type = PTHREAD_MUTEX_NORMAL;
    if (attr) {
        int r = pthread_mutexattr_gettype(attr, &type);
        if (r != 0) { return r; }
    }
    if (!pthread_mutex_type_is_valid(type)) { return EINVAL; }

    futex_lock_word(&pthread_global_lock);
    pthread_mutex_record_clear_locked(mutex);
    if (type == PTHREAD_MUTEX_RECURSIVE) {
        struct compat_pthread_mutex_record *rec = 0;
        for (int i = 0; i < COMPAT_PTHREAD_MAX_MUTEXES; i++) {
            if (!pthread_mutex_records[i].used) {
                rec = &pthread_mutex_records[i];
                break;
            }
        }
        if (!rec) {
            futex_unlock_word(&pthread_global_lock);
            return ENOMEM;
        }
        memset(rec, 0, sizeof(*rec));
        rec->used = 1;
        rec->mutex = mutex;
    }
    atomic_store_u32((unsigned int *)mutex,
                     type == PTHREAD_MUTEX_ERRORCHECK ? COMPAT_MUTEX_ERRORCHECK : 0);
    futex_unlock_word(&pthread_global_lock);
    return 0;
}
W int pthread_mutex_destroy(pthread_mutex_t *mutex) {
    if (!mutex) { return EINVAL; }
    unsigned int state = atomic_load_u32((unsigned int *)mutex);
    if (mutex_word_is_errorcheck(state) && state != COMPAT_MUTEX_ERRORCHECK) { return EBUSY; }
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_mutex_record *rec = pthread_mutex_find_locked(mutex);
    if (rec && rec->owner != 0) {
        futex_unlock_word(&pthread_global_lock);
        return EBUSY;
    }
    if (rec) { memset(rec, 0, sizeof(*rec)); }
    atomic_store_u32((unsigned int *)mutex, COMPAT_MUTEX_STATIC);
    futex_unlock_word(&pthread_global_lock);
    return 0;
}
W int pthread_mutex_lock(pthread_mutex_t *mutex) {
    if (!mutex) { return EINVAL; }
    mutex_lazy_init(mutex);
    pthread_t self = pthread_current_tid();
    if (mutex_word_is_errorcheck(atomic_load_u32((unsigned int *)mutex))) {
        return errorcheck_mutex_lock((unsigned int *)mutex, (unsigned int)self);
    }
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_mutex_record *rec = pthread_mutex_find_locked(mutex);
    if (rec) {
        if (rec->owner == (unsigned int)self && rec->recursion > 0) {
            if (rec->recursion == UINT_MAX) {
                futex_unlock_word(&pthread_global_lock);
                return EAGAIN;
            }
            rec->recursion++;
            futex_unlock_word(&pthread_global_lock);
            return 0;
        }
        futex_unlock_word(&pthread_global_lock);
        futex_lock_word((unsigned int *)mutex);
        futex_lock_word(&pthread_global_lock);
        rec = pthread_mutex_find_locked(mutex);
        if (rec) {
            rec->owner = (unsigned int)self;
            rec->recursion = 1;
        }
        futex_unlock_word(&pthread_global_lock);
        return 0;
    }
    futex_unlock_word(&pthread_global_lock);
    futex_lock_word((unsigned int *)mutex);
    return 0;
}
W int pthread_mutex_trylock(pthread_mutex_t *mutex) {
    if (!mutex) { return EINVAL; }
    mutex_lazy_init(mutex);
    pthread_t self = pthread_current_tid();
    if (mutex_word_is_errorcheck(atomic_load_u32((unsigned int *)mutex))) {
        unsigned int locked = COMPAT_MUTEX_ERRORCHECK | (unsigned int)self;
        return atomic_cas_u32((unsigned int *)mutex, COMPAT_MUTEX_ERRORCHECK, locked) ==
               COMPAT_MUTEX_ERRORCHECK ? 0 : EBUSY;
    }
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_mutex_record *rec = pthread_mutex_find_locked(mutex);
    if (rec && rec->owner == (unsigned int)self && rec->recursion > 0) {
        if (rec->recursion == UINT_MAX) {
            futex_unlock_word(&pthread_global_lock);
            return EAGAIN;
        }
        rec->recursion++;
        futex_unlock_word(&pthread_global_lock);
        return 0;
    }
    futex_unlock_word(&pthread_global_lock);

    if (atomic_cas_u32((unsigned int *)mutex, 0, 1) != 0) { return EBUSY; }

    futex_lock_word(&pthread_global_lock);
    rec = pthread_mutex_find_locked(mutex);
    if (rec) {
        rec->owner = (unsigned int)self;
        rec->recursion = 1;
    }
    futex_unlock_word(&pthread_global_lock);
    return 0;
}
W int pthread_mutex_unlock(pthread_mutex_t *mutex) {
    if (!mutex) { return EINVAL; }
    mutex_lazy_init(mutex);
    pthread_t self = pthread_current_tid();
    if (mutex_word_is_errorcheck(atomic_load_u32((unsigned int *)mutex))) {
        return errorcheck_mutex_unlock((unsigned int *)mutex, (unsigned int)self);
    }
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_mutex_record *rec = pthread_mutex_find_locked(mutex);
    if (rec) {
        if (rec->owner != (unsigned int)self || rec->recursion == 0) {
            futex_unlock_word(&pthread_global_lock);
            return EPERM;
        }
        if (rec->recursion > 1) {
            rec->recursion--;
            futex_unlock_word(&pthread_global_lock);
            return 0;
        }
        rec->owner = 0;
        rec->recursion = 0;
        futex_unlock_word(&pthread_global_lock);
        unsigned int old = atomic_swap_u32((unsigned int *)mutex, 0);
        if (old == 0) { return EPERM; }
        if (old == 2) { (void)futex_raw((unsigned int *)mutex, COMPAT_FUTEX_WAKE, 1); }
        return 0;
    }
    futex_unlock_word(&pthread_global_lock);
    unsigned int old = atomic_swap_u32((unsigned int *)mutex, 0);
    if (old == 0) { return EPERM; }
    if (old == 2) { (void)futex_raw((unsigned int *)mutex, COMPAT_FUTEX_WAKE, 1); }
    return 0;
}

W int pthread_condattr_init(pthread_condattr_t *attr) {
    if (!attr) { return EINVAL; }
    memset(attr, 0, sizeof(*attr));
    attr->is_initialized = 1;
    attr->clock = CLOCK_REALTIME;
    return 0;
}
W int pthread_condattr_destroy(pthread_condattr_t *attr) { if (!attr) { return EINVAL; } memset(attr, 0, sizeof(*attr)); return 0; }
W int pthread_condattr_getclock(const pthread_condattr_t *attr, clockid_t *clock_id) {
    if (!attr || !clock_id) { return EINVAL; }
    *clock_id = attr->clock;
    return 0;
}
W int pthread_condattr_setclock(pthread_condattr_t *attr, clockid_t clock_id) {
    if (!attr) { return EINVAL; }
    if (clock_id != CLOCK_REALTIME && clock_id != CLOCK_MONOTONIC) { return EINVAL; }
    attr->clock = clock_id;
    return 0;
}
W int pthread_condattr_getpshared(const pthread_condattr_t *attr, int *pshared) {
    if (!attr || !pshared) { return EINVAL; }
    *pshared = 0;
    return 0;
}
W int pthread_condattr_setpshared(pthread_condattr_t *attr, int pshared) {
    if (!attr || pshared != 0) { return EINVAL; }
    return 0;
}
W int pthread_cond_init(pthread_cond_t *cond, const pthread_condattr_t *attr) {
    if (!cond) { return EINVAL; }
    clockid_t clock_id = attr ? attr->clock : CLOCK_REALTIME;
    if (clock_id != CLOCK_REALTIME && clock_id != CLOCK_MONOTONIC) { return EINVAL; }
    atomic_store_u32((unsigned int *)cond, 0);
    pthread_cond_record_set(cond, clock_id);
    return 0;
}
W int pthread_cond_destroy(pthread_cond_t *cond) {
    if (!cond) { return EINVAL; }
    pthread_cond_record_clear(cond);
    atomic_store_u32((unsigned int *)cond, COMPAT_COND_STATIC);
    return 0;
}
W int pthread_cond_signal(pthread_cond_t *cond) {
    if (!cond) { return EINVAL; }
    cond_lazy_init(cond);
    atomic_add_u32((unsigned int *)cond, 1);
    (void)futex_raw((unsigned int *)cond, COMPAT_FUTEX_WAKE, 1);
    return 0;
}
W int pthread_cond_broadcast(pthread_cond_t *cond) {
    if (!cond) { return EINVAL; }
    cond_lazy_init(cond);
    atomic_add_u32((unsigned int *)cond, 1);
    (void)futex_raw((unsigned int *)cond, COMPAT_FUTEX_WAKE, UINT_MAX);
    return 0;
}
W int pthread_cond_wait(pthread_cond_t *cond, pthread_mutex_t *mutex) {
    if (!cond || !mutex) { return EINVAL; }
    cond_lazy_init(cond);
    unsigned int seq = atomic_load_u32((unsigned int *)cond);
    int r = pthread_mutex_unlock(mutex);
    if (r != 0) { return r; }
    (void)futex_raw((unsigned int *)cond, COMPAT_FUTEX_WAIT, seq);
    return pthread_mutex_lock(mutex);
}
W int pthread_cond_timedwait(pthread_cond_t *cond, pthread_mutex_t *mutex,
                             const struct timespec *abstime) {
    if (!cond || !mutex || !abstime) { return EINVAL; }
    if (abstime->tv_nsec < 0 || abstime->tv_nsec >= 1000000000L) { return EINVAL; }
    cond_lazy_init(cond);
    unsigned int *word = (unsigned int *)cond;
    unsigned int seq = atomic_load_u32(word);
    clockid_t clock_id = pthread_cond_record_clock(cond);
    int r = pthread_mutex_unlock(mutex);
    if (r != 0) { return r; }
    int result = 0;
    for (;;) {
        if (atomic_load_u32(word) != seq) {
            break;
        }
        if (compat_abstime_expired_clock(abstime, clock_id)) {
            result = ETIMEDOUT;
            break;
        }
        compat_short_sleep();
    }
    r = pthread_mutex_lock(mutex);
    return r != 0 ? r : result;
}

W int pthread_rwlockattr_init(pthread_rwlockattr_t *attr) {
    if (!attr) { return EINVAL; }
    memset(attr, 0, sizeof(*attr));
    attr->is_initialized = 1;
    return 0;
}
W int pthread_rwlockattr_destroy(pthread_rwlockattr_t *attr) {
    if (!attr) { return EINVAL; }
    memset(attr, 0, sizeof(*attr));
    return 0;
}
W int pthread_rwlockattr_getpshared(const pthread_rwlockattr_t *attr, int *pshared) {
    if (!attr || !pshared) { return EINVAL; }
    *pshared = 0;
    return 0;
}
W int pthread_rwlockattr_setpshared(pthread_rwlockattr_t *attr, int pshared) {
    if (!attr || pshared != 0) { return EINVAL; }
    return 0;
}
W int pthread_rwlock_init(pthread_rwlock_t *rwlock, const pthread_rwlockattr_t *attr) {
    (void)attr;
    if (!rwlock) { return EINVAL; }
    atomic_store_u32((unsigned int *)rwlock, 0);
    return 0;
}
W int pthread_rwlock_destroy(pthread_rwlock_t *rwlock) {
    if (!rwlock) { return EINVAL; }
    atomic_store_u32((unsigned int *)rwlock, COMPAT_RWLOCK_STATIC);
    return 0;
}
W int pthread_rwlock_tryrdlock(pthread_rwlock_t *rwlock) {
    if (!rwlock) { return EINVAL; }
    rwlock_lazy_init(rwlock);
    unsigned int *word = (unsigned int *)rwlock;
    for (;;) {
        unsigned int state = atomic_load_u32(word);
        if ((state & COMPAT_RWLOCK_WRITER) != 0) { return EBUSY; }
        if ((state & COMPAT_RWLOCK_READER_MASK) == COMPAT_RWLOCK_READER_MASK) { return EAGAIN; }
        if (atomic_cas_u32(word, state, state + 1) == state) { return 0; }
    }
}
W int pthread_rwlock_rdlock(pthread_rwlock_t *rwlock) {
    if (!rwlock) { return EINVAL; }
    rwlock_lazy_init(rwlock);
    unsigned int *word = (unsigned int *)rwlock;
    for (;;) {
        unsigned int state = atomic_load_u32(word);
        if ((state & COMPAT_RWLOCK_WRITER) == 0 &&
            (state & COMPAT_RWLOCK_READER_MASK) != COMPAT_RWLOCK_READER_MASK &&
            atomic_cas_u32(word, state, state + 1) == state) {
            return 0;
        }
        (void)futex_raw(word, COMPAT_FUTEX_WAIT, state);
    }
}
W int pthread_rwlock_trywrlock(pthread_rwlock_t *rwlock) {
    if (!rwlock) { return EINVAL; }
    rwlock_lazy_init(rwlock);
    return atomic_cas_u32((unsigned int *)rwlock, 0, COMPAT_RWLOCK_WRITER) == 0 ? 0 : EBUSY;
}
W int pthread_rwlock_wrlock(pthread_rwlock_t *rwlock) {
    if (!rwlock) { return EINVAL; }
    rwlock_lazy_init(rwlock);
    unsigned int *word = (unsigned int *)rwlock;
    for (;;) {
        if (atomic_cas_u32(word, 0, COMPAT_RWLOCK_WRITER) == 0) { return 0; }
        unsigned int state = atomic_load_u32(word);
        (void)futex_raw(word, COMPAT_FUTEX_WAIT, state);
    }
}
W int pthread_rwlock_timedrdlock(pthread_rwlock_t *rwlock, const struct timespec *abstime) {
    for (;;) {
        int r = pthread_rwlock_tryrdlock(rwlock);
        if (r != EBUSY) { return r; }
        if (compat_abstime_expired(abstime)) { return ETIMEDOUT; }
        compat_short_sleep();
    }
}
W int pthread_rwlock_timedwrlock(pthread_rwlock_t *rwlock, const struct timespec *abstime) {
    for (;;) {
        int r = pthread_rwlock_trywrlock(rwlock);
        if (r != EBUSY) { return r; }
        if (compat_abstime_expired(abstime)) { return ETIMEDOUT; }
        compat_short_sleep();
    }
}
W int pthread_rwlock_unlock(pthread_rwlock_t *rwlock) {
    if (!rwlock) { return EINVAL; }
    rwlock_lazy_init(rwlock);
    unsigned int *word = (unsigned int *)rwlock;
    for (;;) {
        unsigned int state = atomic_load_u32(word);
        if (state == COMPAT_RWLOCK_WRITER) {
            if (atomic_cas_u32(word, COMPAT_RWLOCK_WRITER, 0) == COMPAT_RWLOCK_WRITER) {
                (void)futex_raw(word, COMPAT_FUTEX_WAKE, UINT_MAX);
                return 0;
            }
        } else if ((state & COMPAT_RWLOCK_READER_MASK) != 0 &&
                   (state & COMPAT_RWLOCK_WRITER) == 0) {
            if (atomic_cas_u32(word, state, state - 1) == state) {
                if (state == 1) { (void)futex_raw(word, COMPAT_FUTEX_WAKE, UINT_MAX); }
                return 0;
            }
        } else {
            return EPERM;
        }
    }
}

W int pthread_barrierattr_init(pthread_barrierattr_t *attr) {
    if (!attr) { return EINVAL; }
    memset(attr, 0, sizeof(*attr));
    attr->is_initialized = 1;
#if defined(_POSIX_THREAD_PROCESS_SHARED)
    attr->process_shared = PTHREAD_PROCESS_PRIVATE;
#endif
    return 0;
}
W int pthread_barrierattr_destroy(pthread_barrierattr_t *attr) {
    if (!attr) { return EINVAL; }
    memset(attr, 0, sizeof(*attr));
    return 0;
}
W int pthread_barrierattr_getpshared(const pthread_barrierattr_t *attr, int *pshared) {
    if (!attr || !pshared) { return EINVAL; }
#if defined(_POSIX_THREAD_PROCESS_SHARED)
    *pshared = attr->process_shared;
#else
    *pshared = 0;
#endif
    return 0;
}
W int pthread_barrierattr_setpshared(pthread_barrierattr_t *attr, int pshared) {
    if (!attr || pshared != PTHREAD_PROCESS_PRIVATE) { return EINVAL; }
#if defined(_POSIX_THREAD_PROCESS_SHARED)
    attr->process_shared = pshared;
#endif
    return 0;
}
W int pthread_barrier_init(pthread_barrier_t *barrier, const pthread_barrierattr_t *attr, unsigned count) {
    if (!barrier || count == 0) { return EINVAL; }
    if (attr) {
        int pshared = PTHREAD_PROCESS_PRIVATE;
        int r = pthread_barrierattr_getpshared(attr, &pshared);
        if (r != 0) { return r; }
        if (pshared != PTHREAD_PROCESS_PRIVATE) { return EINVAL; }
    }
    futex_lock_word(&pthread_global_lock);
    for (int i = 0; i < COMPAT_PTHREAD_MAX_BARRIERS; i++) {
        if (!pthread_barriers[i].used) {
            memset(&pthread_barriers[i], 0, sizeof(pthread_barriers[i]));
            pthread_barriers[i].used = 1;
            pthread_barriers[i].threshold = count;
            *(unsigned int *)barrier = (unsigned int)(i + 1);
            futex_unlock_word(&pthread_global_lock);
            return 0;
        }
    }
    futex_unlock_word(&pthread_global_lock);
    return EAGAIN;
}
W int pthread_barrier_destroy(pthread_barrier_t *barrier) {
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_barrier_record *rec = pthread_barrier_find_locked(barrier);
    if (!rec) {
        futex_unlock_word(&pthread_global_lock);
        return EINVAL;
    }
    if (rec->arrived != 0 || rec->leaving != 0) {
        futex_unlock_word(&pthread_global_lock);
        return EBUSY;
    }
    memset(rec, 0, sizeof(*rec));
    *(unsigned int *)barrier = 0;
    futex_unlock_word(&pthread_global_lock);
    return 0;
}
W int pthread_barrier_wait(pthread_barrier_t *barrier) {
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_barrier_record *rec = pthread_barrier_find_locked(barrier);
    if (!rec) {
        futex_unlock_word(&pthread_global_lock);
        return EINVAL;
    }
    unsigned int generation = rec->generation;
    rec->arrived++;
    if (rec->arrived == rec->threshold) {
        rec->arrived = 0;
        rec->leaving = rec->threshold;
        rec->generation = generation + 1;
        (void)futex_raw(&rec->generation, COMPAT_FUTEX_WAKE, UINT_MAX);
        rec->leaving--;
        if (rec->leaving == 0) {
            (void)futex_raw(&rec->leaving, COMPAT_FUTEX_WAKE, UINT_MAX);
        }
        futex_unlock_word(&pthread_global_lock);
        return PTHREAD_BARRIER_SERIAL_THREAD;
    }
    while (generation == rec->generation) {
        futex_unlock_word(&pthread_global_lock);
        (void)futex_raw(&rec->generation, COMPAT_FUTEX_WAIT, generation);
        futex_lock_word(&pthread_global_lock);
        rec = pthread_barrier_find_locked(barrier);
        if (!rec) {
            futex_unlock_word(&pthread_global_lock);
            return EINVAL;
        }
    }
    rec->leaving--;
    if (rec->leaving == 0) {
        (void)futex_raw(&rec->leaving, COMPAT_FUTEX_WAKE, UINT_MAX);
    }
    futex_unlock_word(&pthread_global_lock);
    return 0;
}

W int pthread_create(pthread_t *pthread, const pthread_attr_t *attr,
                     void *(*start_routine)(void *), void *arg) {
    if (!pthread || !start_routine) { return EINVAL; }

    size_t stack_size = COMPAT_PTHREAD_DEFAULT_STACK;
    void *stack = 0;
    int stack_owned = 1;
    int detached = PTHREAD_CREATE_JOINABLE;
    if (attr) {
        if (attr->stacksize > 0) { stack_size = (size_t)attr->stacksize; }
        if (attr->stackaddr) { stack = attr->stackaddr; stack_owned = 0; }
        detached = attr->detachstate;
    }
    if (stack_size < PTHREAD_STACK_MIN) { return EINVAL; }

    struct compat_pthread_record *rec = 0;
    futex_lock_word(&pthread_global_lock);
    for (int i = 0; i < COMPAT_PTHREAD_MAX_THREADS; i++) {
        if (!pthread_records[i].used) {
            rec = &pthread_records[i];
            memset(rec, 0, sizeof(*rec));
            rec->used = 1;
            rec->handle = pthread_new_handle_locked(i);
            break;
        }
    }
    futex_unlock_word(&pthread_global_lock);
    if (!rec) { return EAGAIN; }
    pthread_t handle = rec->handle;

    if (!stack) {
        stack = mmap(0, stack_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (stack == MAP_FAILED) {
            pthread_release_record(rec, 0);
            return errno ? errno : ENOMEM;
        }
    }

    unsigned long tlssz = (__swos_tls_blocksize() + 4095UL) & ~4095UL;
    void *tlsblk = mmap(0, tlssz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (tlsblk == MAP_FAILED) {
        if (stack_owned) { (void)munmap(stack, stack_size); }
        pthread_release_record(rec, 0);
        return errno ? errno : ENOMEM;
    }

    size_t reentsz = (sizeof(struct _reent) + 4095UL) & ~4095UL;
    void *reentblk = mmap(0, reentsz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (reentblk == MAP_FAILED) {
        if (stack_owned) { (void)munmap(stack, stack_size); }
        (void)munmap(tlsblk, tlssz);
        pthread_release_record(rec, 0);
        return errno ? errno : ENOMEM;
    }
    memset(reentblk, 0, sizeof(struct _reent));
    _REENT_INIT_PTR_ZEROED((struct _reent *)reentblk);

    rec->stack = stack;
    rec->stack_size = stack_size;
    rec->stack_owned = stack_owned;
    rec->tls_block = tlsblk;
    rec->tls_size = (size_t)tlssz;
    rec->reent_block = reentblk;
    rec->reent_size = reentsz;
    rec->detached = (detached == PTHREAD_CREATE_DETACHED);
    rec->start = start_routine;
    rec->arg = arg;

    unsigned long top = ((unsigned long)stack + stack_size) & ~15UL;
    long tid = sys3(SYS_THREAD_CREATE, (long)pthread_trampoline, (long)rec, (long)top);
    if (tid < 0) {
        int err = (int)-tid;
        if (stack_owned) { (void)munmap(stack, stack_size); }
        (void)munmap(tlsblk, tlssz);
        (void)munmap(reentblk, reentsz);
        rec->tls_block = 0;
        rec->tls_size = 0;
        rec->reent_block = 0;
        rec->reent_size = 0;
        pthread_release_record(rec, 0);
        return err;
    }
    atomic_store_u32(&rec->tid, (unsigned int)tid);
    (void)futex_raw(&rec->tid, COMPAT_FUTEX_WAKE, UINT_MAX);
    *pthread = handle; // not rec->handle: a detached thread may be gone already
    return 0;
}

W int pthread_join(pthread_t pthread, void **value_ptr) {
    if (pthread == pthread_self()) { return EDEADLK; }
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_record *rec = pthread_find_locked(pthread);
    if (!rec) {
        futex_unlock_word(&pthread_global_lock);
        return ESRCH;
    }
    if (rec->detached || rec->joining) {
        futex_unlock_word(&pthread_global_lock);
        return EINVAL;
    }
    rec->joining = 1;
    futex_unlock_word(&pthread_global_lock);

    while (atomic_load_u32(&rec->done) == 0) {
        (void)futex_raw(&rec->done, COMPAT_FUTEX_WAIT, 0);
    }
    if (value_ptr) { *value_ptr = rec->retval; }
    pthread_release_record(rec, 1);
    return 0;
}

W int pthread_detach(pthread_t pthread) {
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_record *rec = pthread_find_locked(pthread);
    if (!rec) {
        futex_unlock_word(&pthread_global_lock);
        return ESRCH;
    }
    if (rec->detached || rec->joining) {
        futex_unlock_word(&pthread_global_lock);
        return EINVAL;
    }
    rec->detached = 1;
    int done = rec->done != 0;
    futex_unlock_word(&pthread_global_lock);
    if (done) { pthread_release_record(rec, 1); }
    return 0;
}

W void pthread_exit(void *value_ptr) {
    pthread_run_key_destructors();
    pthread_t self = pthread_self();
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_record *rec = pthread_find_locked(self);
    if (rec) {
        rec->retval = value_ptr;
        atomic_store_u32(&rec->done, 1);
        (void)futex_raw(&rec->done, COMPAT_FUTEX_WAKE, UINT_MAX);
        int detached = rec->detached;
        futex_unlock_word(&pthread_global_lock);
        if (detached) { pthread_release_record(rec, 0); }
    } else {
        futex_unlock_word(&pthread_global_lock);
    }
    sys3(SYS_EXIT, 0, 0, 0);
    for (;;) {}
}

W pthread_t pthread_self(void) {
    unsigned char *tp;
    __asm__ volatile("mrs %0, tpidr_el0" : "=r"(tp));
    pthread_t self = tp ? *(pthread_t *)(tp + SWOS_TCB_PTHREAD_OFF) : 0;
    return self ? self : pthread_current_tid();
}
W int pthread_equal(pthread_t t1, pthread_t t2) { return t1 == t2; }
W int pthread_setname_np(pthread_t thread, const char *name) {
    pthread_t self = pthread_current_tid();
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_record *rec = pthread_find_locked(thread);
    int r;
    if (rec) {
        r = pthread_name_store(rec->name, name);
    } else if (thread == self) {
        r = pthread_name_store(pthread_main_name, name);
    } else {
        r = ESRCH;
    }
    futex_unlock_word(&pthread_global_lock);
    return r;
}
W int pthread_getname_np(pthread_t thread, char *name, size_t size) {
    pthread_t self = pthread_current_tid();
    futex_lock_word(&pthread_global_lock);
    struct compat_pthread_record *rec = pthread_find_locked(thread);
    int r;
    if (rec) {
        r = pthread_name_load(rec->name, name, size);
    } else if (thread == self) {
        r = pthread_name_load(pthread_main_name, name, size);
    } else {
        r = ESRCH;
    }
    futex_unlock_word(&pthread_global_lock);
    return r;
}
W int pthread_getcpuclockid(pthread_t thread, clockid_t *clock_id) {
    (void)thread; (void)clock_id;
    return ENOSYS;
}
W int pthread_setconcurrency(int new_level) {
    if (new_level < 0) { return EINVAL; }
    pthread_concurrency_level = new_level;
    return 0;
}
W int pthread_getconcurrency(void) { return pthread_concurrency_level; }
W void pthread_yield(void) {}

W int pthread_once(pthread_once_t *once_control, void (*init_routine)(void)) {
    if (!once_control || !init_routine) { return EINVAL; }
    /* Match Linux/glibc layout: one 32-bit word (0/1/2). OpenSSL CRYPTO_ONCE and
     * libuv uv_once_t are only 4 bytes in the Node/openssl objects; never read a
     * second word — that was aliasing adjacent .bss and re-entering OpenSSL init. */
    unsigned int *state = (unsigned int *)once_control;
    for (;;) {
        unsigned int s = __atomic_load_n(state, __ATOMIC_SEQ_CST);
        if (s == 2) { return 0; }
        if (s == 0) {
            unsigned int expected = 0;
            if (__atomic_compare_exchange_n(state, &expected, 1, 0,
                                            __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
                init_routine();
                __atomic_store_n(state, 2, __ATOMIC_SEQ_CST);
                (void)futex_raw(state, COMPAT_FUTEX_WAKE, UINT_MAX);
                return 0;
            }
        }
        (void)futex_raw(state, COMPAT_FUTEX_WAIT, 1);
    }
}

W int pthread_key_create(pthread_key_t *key, void (*destructor)(void *)) {
    if (!key) { return EINVAL; }
    futex_lock_word(&pthread_global_lock);
    for (int i = 0; i < COMPAT_PTHREAD_MAX_KEYS; i++) {
        if (!pthread_key_live[i]) {
            pthread_key_live[i] = 1;
            pthread_key_destructor[i] = destructor;
            for (int t = 0; t < COMPAT_PTHREAD_TID_MAX; t++) { pthread_key_values[i][t] = 0; }
            *key = (pthread_key_t)i;
            futex_unlock_word(&pthread_global_lock);
            return 0;
        }
    }
    futex_unlock_word(&pthread_global_lock);
    return EAGAIN;
}
W int pthread_setspecific(pthread_key_t key, const void *value) {
    if (key >= COMPAT_PTHREAD_MAX_KEYS || !pthread_key_live[key]) { return EINVAL; }
    pthread_t tid = pthread_current_tid();
    futex_lock_word(&pthread_global_lock);
    int slot = pthread_tls_slot_locked(tid, 1);
    if (slot < 0) { futex_unlock_word(&pthread_global_lock); return EAGAIN; }
    pthread_key_values[key][slot] = value;
    futex_unlock_word(&pthread_global_lock);
    return 0;
}
W void *pthread_getspecific(pthread_key_t key) {
    if (key >= COMPAT_PTHREAD_MAX_KEYS || !pthread_key_live[key]) { return 0; }
    pthread_t tid = pthread_current_tid();
    futex_lock_word(&pthread_global_lock);
    int slot = pthread_tls_slot_locked(tid, 0);
    void *v = (slot >= 0) ? (void *)pthread_key_values[key][slot] : 0;
    futex_unlock_word(&pthread_global_lock);
    return v;
}
W int pthread_key_delete(pthread_key_t key) {
    if (key >= COMPAT_PTHREAD_MAX_KEYS) { return EINVAL; }
    futex_lock_word(&pthread_global_lock);
    if (!pthread_key_live[key]) {
        futex_unlock_word(&pthread_global_lock);
        return EINVAL;
    }
    pthread_key_live[key] = 0;
    pthread_key_destructor[key] = 0;
    for (int t = 0; t < COMPAT_PTHREAD_TID_MAX; t++) { pthread_key_values[key][t] = 0; }
    futex_unlock_word(&pthread_global_lock);
    return 0;
}

W int pthread_cancel(pthread_t pthread) { (void)pthread; return ENOSYS; }
W int pthread_setcancelstate(int state, int *oldstate) {
    if (oldstate) { *oldstate = PTHREAD_CANCEL_DISABLE; }
    return (state == PTHREAD_CANCEL_ENABLE || state == PTHREAD_CANCEL_DISABLE) ? 0 : EINVAL;
}
W int pthread_setcanceltype(int type, int *oldtype) {
    if (oldtype) { *oldtype = PTHREAD_CANCEL_DEFERRED; }
    return (type == PTHREAD_CANCEL_DEFERRED || type == PTHREAD_CANCEL_ASYNCHRONOUS) ? 0 : EINVAL;
}
W void pthread_testcancel(void) {}
W void _pthread_cleanup_push(struct _pthread_cleanup_context *context,
                             void (*routine)(void *), void *arg) {
    if (context) {
        context->_routine = routine;
        context->_arg = arg;
        context->_canceltype = PTHREAD_CANCEL_DISABLE;
        context->_previous = 0;
    }
}
W void _pthread_cleanup_pop(struct _pthread_cleanup_context *context, int execute) {
    if (execute && context && context->_routine) {
        context->_routine(context->_arg);
    }
}
W void _pthread_cleanup_push_defer(struct _pthread_cleanup_context *context,
                                   void (*routine)(void *), void *arg) {
    _pthread_cleanup_push(context, routine, arg);
}
W void _pthread_cleanup_pop_restore(struct _pthread_cleanup_context *context, int execute) {
    _pthread_cleanup_pop(context, execute);
}

W int sem_init(sem_t *sem, int pshared, unsigned int value) {
    if (!sem) { errno = EINVAL; return -1; }
    if (pshared != 0 || value > (unsigned int)SEM_VALUE_MAX) { errno = EINVAL; return -1; }
    atomic_store_u32(&sem->value, value);
    return 0;
}
W int sem_destroy(sem_t *sem) {
    if (!sem) { errno = EINVAL; return -1; }
    atomic_store_u32(&sem->value, 0);
    return 0;
}
W int sem_trywait(sem_t *sem) {
    if (!sem) { errno = EINVAL; return -1; }
    for (;;) {
        unsigned int value = atomic_load_u32(&sem->value);
        if (value == 0) { errno = EAGAIN; return -1; }
        if (atomic_cas_u32(&sem->value, value, value - 1) == value) { return 0; }
    }
}
W int sem_wait(sem_t *sem) {
    if (!sem) { errno = EINVAL; return -1; }
    for (;;) {
        unsigned int value = atomic_load_u32(&sem->value);
        if (value != 0 && atomic_cas_u32(&sem->value, value, value - 1) == value) {
            return 0;
        }
        (void)futex_raw(&sem->value, COMPAT_FUTEX_WAIT, 0);
    }
}
W int sem_timedwait(sem_t *sem, const struct timespec *abstime) {
    if (!sem || !abstime) { errno = EINVAL; return -1; }
    for (;;) {
        if (sem_trywait(sem) == 0) { return 0; }
        if (errno != EAGAIN) { return -1; }
        if (compat_abstime_expired(abstime)) { errno = ETIMEDOUT; return -1; }
        compat_short_sleep();
    }
}
W int sem_post(sem_t *sem) {
    if (!sem) { errno = EINVAL; return -1; }
    for (;;) {
        unsigned int value = atomic_load_u32(&sem->value);
        if (value >= (unsigned int)SEM_VALUE_MAX) { errno = EOVERFLOW; return -1; }
        if (atomic_cas_u32(&sem->value, value, value + 1) == value) {
            (void)futex_raw(&sem->value, COMPAT_FUTEX_WAKE, 1);
            return 0;
        }
    }
}
W int sem_getvalue(sem_t *sem, int *sval) {
    if (!sem || !sval) { errno = EINVAL; return -1; }
    *sval = (int)atomic_load_u32(&sem->value);
    return 0;
}

W ssize_t readv(int fd, const struct iovec *iov, int iovcnt) {
    if (!iov || iovcnt < 0) { errno = EINVAL; return -1; }
    ssize_t total = 0;
    for (int i = 0; i < iovcnt; i++) {
        char *base = (char *)iov[i].iov_base;
        size_t left = iov[i].iov_len;
        while (left > 0) {
            size_t requested = left;
            ssize_t n = read(fd, base, left);
            if (n < 0) { return total > 0 ? total : -1; }
            if (n == 0) { return total; }
            total += n;
            base += n;
            left -= (size_t)n;
            if ((size_t)n < requested) { return total; }
        }
    }
    return total;
}

W ssize_t writev(int fd, const struct iovec *iov, int iovcnt) {
    if (!iov || iovcnt < 0) { errno = EINVAL; return -1; }
    ssize_t total = 0;
    for (int i = 0; i < iovcnt; i++) {
        const char *base = (const char *)iov[i].iov_base;
        size_t left = iov[i].iov_len;
        while (left > 0) {
            ssize_t n = write(fd, base, left);
            if (n < 0) { return total > 0 ? total : -1; }
            if (n == 0) { return total; }
            total += n;
            base += n;
            left -= (size_t)n;
        }
    }
    return total;
}

W ssize_t pwritev(int fd, const struct iovec *iov, int iovcnt, off_t offset) {
    off_t saved = lseek(fd, 0, SEEK_CUR);
    if (saved == (off_t)-1) { return -1; }
    if (lseek(fd, offset, SEEK_SET) == (off_t)-1) { return -1; }
    ssize_t r = writev(fd, iov, iovcnt);
    off_t ignored = lseek(fd, saved, SEEK_SET);
    (void)ignored;
    return r;
}
// ppoll and pselect put `mask` in place for the time of the call. Unlike sigsuspend
// this is not atomic: a signal that arrives just before the poll does not end it.
static const sigset_t *mask_swap(const sigset_t *mask, sigset_t *saved) {
    return mask && sigprocmask(SIG_SETMASK, mask, saved) == 0 ? saved : NULL;
}
static int mask_restore(const sigset_t *saved, int result) {
    int saved_errno = errno;
    if (saved) { (void)sigprocmask(SIG_SETMASK, saved, NULL); }
    errno = saved_errno;
    return result;
}

W int ppoll(void *fds, unsigned long n, const void *ts, const void *sig) {
    int timeout = -1;
    if (ts) {
        const long *p = (const long *)ts;
        timeout = (int)(p[0] * 1000 + p[1] / 1000000);
    }
    sigset_t saved;
    const sigset_t *restore = mask_swap((const sigset_t *)sig, &saved);
    return mask_restore(restore, poll(fds, n, timeout));
}

#define COMPAT_POLLIN  0x001
#define COMPAT_POLLPRI 0x002
#define COMPAT_POLLOUT 0x004
#define COMPAT_POLLERR 0x008
#define COMPAT_POLLHUP 0x010
#define COMPAT_POLLNVAL 0x020

struct select_pollfd { int fd; short events; short revents; };

static int select_timeout_ms_from_timeval(const struct timeval *tv) {
    if (!tv) { return -1; }
    if (tv->tv_sec < 0 || tv->tv_usec < 0 || tv->tv_usec >= 1000000) {
        errno = EINVAL;
        return -2;
    }
    unsigned long ms = (unsigned long)tv->tv_sec * 1000UL;
    ms += ((unsigned long)tv->tv_usec + 999UL) / 1000UL;
    return ms > (unsigned long)INT_MAX ? INT_MAX : (int)ms;
}

static int select_timeout_ms_from_timespec(const struct timespec *ts) {
    if (!ts) { return -1; }
    if (ts->tv_sec < 0 || ts->tv_nsec < 0 || ts->tv_nsec >= 1000000000L) {
        errno = EINVAL;
        return -2;
    }
    unsigned long ms = (unsigned long)ts->tv_sec * 1000UL;
    ms += ((unsigned long)ts->tv_nsec + 999999UL) / 1000000UL;
    return ms > (unsigned long)INT_MAX ? INT_MAX : (int)ms;
}

static void select_sleep_ms(int timeout_ms) {
    if (timeout_ms <= 0) { return; }
    struct timespec ts;
    ts.tv_sec = timeout_ms / 1000;
    ts.tv_nsec = (long)(timeout_ms % 1000) * 1000000L;
    (void)nanosleep(&ts, 0);
}

static int select_common(int nfds, fd_set *readfds, fd_set *writefds,
                         fd_set *exceptfds, int timeout_ms) {
    if (nfds < 0 || nfds > FD_SETSIZE) { errno = EINVAL; return -1; }
    if (timeout_ms == -2) { return -1; }

    struct select_pollfd pfds[FD_SETSIZE];
    int map[FD_SETSIZE];
    int count = 0;
    for (int fd = 0; fd < nfds; fd++) {
        short events = 0;
        if (readfds && FD_ISSET(fd, readfds)) { events |= COMPAT_POLLIN; }
        if (writefds && FD_ISSET(fd, writefds)) { events |= COMPAT_POLLOUT; }
        if (exceptfds && FD_ISSET(fd, exceptfds)) { events |= COMPAT_POLLPRI; }
        if (events) {
            pfds[count].fd = fd;
            pfds[count].events = events;
            pfds[count].revents = 0;
            map[count] = fd;
            count++;
        }
    }

    if (readfds) { FD_ZERO(readfds); }
    if (writefds) { FD_ZERO(writefds); }
    if (exceptfds) { FD_ZERO(exceptfds); }

    if (count == 0) {
        if (timeout_ms < 0) {
            for (;;) { select_sleep_ms(1000); }
        }
        select_sleep_ms(timeout_ms);
        return 0;
    }

    long r = sys3(SYS_POLL, (long)pfds, (long)count, timeout_ms);
    if (r < 0) { errno = (int)-r; return -1; }
    int ready = 0;
    for (int i = 0; i < count; i++) {
        int fd = map[i];
        short re = pfds[i].revents;
        if (re & COMPAT_POLLNVAL) { errno = EBADF; return -1; }
        int fd_ready = 0;
        if (readfds && (re & (COMPAT_POLLIN | COMPAT_POLLHUP | COMPAT_POLLERR))) {
            FD_SET(fd, readfds);
            fd_ready = 1;
        }
        if (writefds && (re & (COMPAT_POLLOUT | COMPAT_POLLERR))) {
            FD_SET(fd, writefds);
            fd_ready = 1;
        }
        if (exceptfds && (re & COMPAT_POLLPRI)) {
            FD_SET(fd, exceptfds);
            fd_ready = 1;
        }
        if (fd_ready) { ready++; }
    }
    return ready;
}

W int select(int nfds, fd_set *readfds, fd_set *writefds,
             fd_set *exceptfds, struct timeval *timeout) {
    int timeout_ms = select_timeout_ms_from_timeval(timeout);
    return select_common(nfds, readfds, writefds, exceptfds, timeout_ms);
}

W int pselect(int nfds, fd_set *readfds, fd_set *writefds,
              fd_set *exceptfds, const struct timespec *timeout,
              const sigset_t *sigmask) {
    int timeout_ms = select_timeout_ms_from_timespec(timeout);
    sigset_t saved;
    const sigset_t *restore = mask_swap(sigmask, &saved);
    return mask_restore(restore, select_common(nfds, readfds, writefds, exceptfds, timeout_ms));
}

// ---- networking -----------------------------------------------------------
// POSIX-shaped wrappers over swift-os's intentionally small socket syscalls.
// The kernel ABI is not Linux: bind/connect take port/ip scalars, and UDP
// sendto/recvfrom carry their extra arguments in swiftos_udp_msg.
#define SOCKET_META_MAX 64
struct socket_meta { int used; int domain; int type; int protocol; int error; };
static struct socket_meta g_sockmeta[SOCKET_META_MAX];

struct swiftos_udp_msg {
    unsigned long buf;
    unsigned int len;
    unsigned int ip;       // host-order IPv4
    unsigned short port;   // host-order UDP port
    unsigned short pad;
};

struct __attribute__((packed)) swiftos_udp_msg_v6 {
    unsigned long buf;
    unsigned int len;
    unsigned char ip6[16];
    unsigned short port;   // host-order UDP port
    unsigned int scope;
};

struct compat_pollfd { int fd; short events; short revents; };

static int socket_type_base(int type) {
    return type & ~(SOCK_NONBLOCK | SOCK_CLOEXEC);
}

static void socket_meta_set(int fd, int domain, int type, int protocol) {
    if (fd < 0 || fd >= SOCKET_META_MAX) { return; }
    g_sockmeta[fd].used = 1;
    g_sockmeta[fd].domain = domain;
    g_sockmeta[fd].type = socket_type_base(type);
    g_sockmeta[fd].protocol = protocol;
    g_sockmeta[fd].error = 0;
}

static void socket_meta_copy(int dst, int src) {
    if (dst < 0 || dst >= SOCKET_META_MAX) { return; }
    if (src >= 0 && src < SOCKET_META_MAX && g_sockmeta[src].used) {
        g_sockmeta[dst] = g_sockmeta[src];
    } else {
        g_sockmeta[dst].used = 0;
    }
}

static struct socket_meta *socket_meta_get(int fd) {
    if (fd >= 0 && fd < SOCKET_META_MAX && g_sockmeta[fd].used) {
        return &g_sockmeta[fd];
    }
    return 0;
}

static int socket_protocol_ok(int type, int protocol) {
    if (protocol == 0) { return 1; }
    if (type == SOCK_STREAM) { return protocol == IPPROTO_TCP; }
    if (type == SOCK_DGRAM) { return protocol == IPPROTO_UDP; }
    return 0;
}

static int socket_ready_now(int fd, short events) {
    struct compat_pollfd p;
    p.fd = fd;
    p.events = events;
    p.revents = 0;
    long r = sys3(SYS_POLL, (long)&p, 1, 0);
    if (r < 0) { errno = (int)-r; return -1; }
    if (p.revents & COMPAT_POLLNVAL) { errno = EBADF; return -1; }
    if (p.revents & (events | COMPAT_POLLERR | COMPAT_POLLHUP)) { return 1; }
    errno = EAGAIN;
    return 0;
}

static int sockaddr_endpoint(const struct sockaddr *addr, socklen_t len,
                             unsigned int *ip, unsigned short *port) {
    if (!addr) { errno = EFAULT; return -1; }
    if (len < sizeof(sa_family_t)) { errno = EINVAL; return -1; }
    if (addr->sa_family == AF_INET) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)addr;
        if (len < sizeof(*in)) { errno = EINVAL; return -1; }
        if (ip) { *ip = ntohl(in->sin_addr.s_addr); }
        if (port) { *port = ntohs(in->sin_port); }
        return AF_INET;
    }
    if (addr->sa_family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)addr;
        if (len < sizeof(*in6)) { errno = EINVAL; return -1; }
        if (port) { *port = ntohs(in6->sin6_port); }
        return AF_INET6;
    }
    errno = EAFNOSUPPORT;
    return -1;
}

static void copy_sockaddr_out(struct sockaddr *addr, socklen_t *len,
                              const void *src, socklen_t srclen) {
    if (!addr || !len) { return; }
    socklen_t cap = *len < srclen ? *len : srclen;
    if (cap > 0) { memcpy(addr, src, cap); }
    *len = srclen;
}

static int write_sockopt_int(void *val, socklen_t *len, int value) {
    if (!val || !len) { errno = EFAULT; return -1; }
    if (*len < sizeof(int)) { errno = EINVAL; return -1; }
    *(int *)val = value;
    *len = sizeof(int);
    return 0;
}

W int socket(int domain, int type, int protocol) {
    int base = socket_type_base(type);
    if (domain != AF_INET && domain != AF_INET6) { errno = EAFNOSUPPORT; return -1; }
    if (base != SOCK_STREAM && base != SOCK_DGRAM) { errno = EPROTONOSUPPORT; return -1; }
    if (!socket_protocol_ok(base, protocol)) { errno = EPROTONOSUPPORT; return -1; }
    int fd = sysret(sys3(SYS_SOCKET, domain, base, protocol));
    if (fd >= 0) {
        socket_meta_set(fd, domain, base, protocol);
        if (compat_apply_fd_flags(fd, (type & SOCK_NONBLOCK) != 0,
                                  (type & SOCK_CLOEXEC) != 0) < 0) {
            return -1;
        }
    }
    return fd;
}

W int bind(int fd, const struct sockaddr *addr, socklen_t len) {
    unsigned short port = 0;
    int family = sockaddr_endpoint(addr, len, 0, &port);
    if (family < 0) { return -1; }
    long r = sys3(SYS_BIND, fd, (long)port, 0);
    // The kernel ABI uses Errno.addrInUse (98); newlib's EADDRINUSE is 112.
    // Translate at the libc boundary so callers such as nginx -t can classify it.
    if (r == -98) { errno = EADDRINUSE; return -1; }
    return sysret(r);
}

W int connect(int fd, const struct sockaddr *addr, socklen_t len) {
    unsigned int ip = 0;
    unsigned short port = 0;
    int family = sockaddr_endpoint(addr, len, &ip, &port);
    if (family < 0) { return -1; }
    if (family != AF_INET) { errno = EAFNOSUPPORT; return -1; }
    return sysret(sys3(SYS_CONNECT, fd, (long)ip, (long)port));
}

W int listen(int fd, int backlog) {
    return sysret(sys3(SYS_LISTEN, fd, backlog, 0));
}

W int accept(int fd, struct sockaddr *addr, socklen_t *len) {
    if (addr && !len) { errno = EFAULT; return -1; }
    int cfd = sysret(sys3(SYS_ACCEPT, fd, 0, 0));
    if (cfd < 0) { return -1; }

    struct socket_meta *m = socket_meta_get(fd);
    int family = m ? m->domain : AF_INET;
    socket_meta_set(cfd, family, SOCK_STREAM, IPPROTO_TCP);

    if (addr && len) {
        if (family == AF_INET6) {
            struct sockaddr_in6 sa6;
            memset(&sa6, 0, sizeof(sa6));
            sa6.sin6_family = AF_INET6;
            copy_sockaddr_out(addr, len, &sa6, sizeof(sa6));
        } else {
            struct sockaddr_in sa;
            memset(&sa, 0, sizeof(sa));
            sa.sin_family = AF_INET;
            copy_sockaddr_out(addr, len, &sa, sizeof(sa));
        }
    }
    return cfd;
}

W int accept4(int fd, struct sockaddr *addr, socklen_t *len, int flags) {
    if (flags & ~(SOCK_NONBLOCK | SOCK_CLOEXEC)) {
        errno = EINVAL;
        return -1;
    }
    int cfd = accept(fd, addr, len);
    if (cfd < 0) { return -1; }
    if (compat_apply_fd_flags(cfd, (flags & SOCK_NONBLOCK) != 0,
                              (flags & SOCK_CLOEXEC) != 0) < 0) {
        return -1;
    }
    return cfd;
}

W long send(int fd, const void *buf, size_t n, int flags) {
    if (flags & ~(MSG_NOSIGNAL | MSG_DONTWAIT)) { errno = EOPNOTSUPP; return -1; }
    if ((flags & MSG_DONTWAIT) && socket_ready_now(fd, COMPAT_POLLOUT) <= 0) { return -1; }
    return sysret_long(sys3(SYS_WRITE, fd, (long)buf, (long)n));
}

W long recv(int fd, void *buf, size_t n, int flags) {
    // MSG_DONTWAIT is honored; other flags (e.g. MSG_NOSIGNAL that TLS libraries
    // pass on stream reads during the handshake) are tolerated as no-ops rather
    // than rejected with EOPNOTSUPP. MSG_PEEK is not truly supported, but stream
    // reads here do not peek.
    if ((flags & MSG_DONTWAIT) && socket_ready_now(fd, COMPAT_POLLIN) <= 0) { return -1; }
    if (flags & MSG_PEEK) { return sysret_long(sys3(SYS_RECV, fd, (long)buf, (long)n)); }
    return sysret_long(sys3(SYS_READ, fd, (long)buf, (long)n));
}

W long sendto(int fd, const void *buf, size_t n, int flags,
              const struct sockaddr *addr, socklen_t len) {
    if (flags & ~(MSG_NOSIGNAL | MSG_DONTWAIT)) { errno = EOPNOTSUPP; return -1; }
    struct socket_meta *m = socket_meta_get(fd);
    if (m && m->type == SOCK_STREAM) {
        if (addr) { errno = EOPNOTSUPP; return -1; }
        return send(fd, buf, n, flags);
    }
    if (!addr) { errno = EDESTADDRREQ; return -1; }
    if (n > 65507) { errno = EINVAL; return -1; }
    if ((flags & MSG_DONTWAIT) && socket_ready_now(fd, COMPAT_POLLOUT) <= 0) { return -1; }

    unsigned int ip = 0;
    unsigned short port = 0;
    int family = sockaddr_endpoint(addr, len, &ip, &port);
    if (family < 0) { return -1; }
    if (family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)addr;
        struct swiftos_udp_msg_v6 msg;
        msg.buf = (unsigned long)buf;
        msg.len = (unsigned int)n;
        memcpy(msg.ip6, in6->sin6_addr.s6_addr, 16);
        msg.port = port;
        msg.scope = in6->sin6_scope_id;
        return sysret_long(sys3(SYS_SENDTO, fd, (long)&msg, 0));
    }

    struct swiftos_udp_msg msg;
    msg.buf = (unsigned long)buf;
    msg.len = (unsigned int)n;
    msg.ip = ip;
    msg.port = port;
    msg.pad = 0;
    return sysret_long(sys3(SYS_SENDTO, fd, (long)&msg, 0));
}

W long recvfrom(int fd, void *buf, size_t n, int flags,
                struct sockaddr *addr, socklen_t *len) {
    if (addr && !len) { errno = EFAULT; return -1; }
    struct socket_meta *m = socket_meta_get(fd);
    if (m && m->type == SOCK_STREAM) {
        long r = recv(fd, buf, n, flags);
        if (r >= 0 && len) { *len = 0; }
        return r;
    }
    if (n > 65507) { errno = EINVAL; return -1; }
    if ((flags & MSG_DONTWAIT) && socket_ready_now(fd, COMPAT_POLLIN) <= 0) { return -1; }

    if (m && m->domain == AF_INET6) {
        struct swiftos_udp_msg_v6 msg;
        msg.buf = (unsigned long)buf;
        msg.len = (unsigned int)n;
        memset(msg.ip6, 0, sizeof(msg.ip6));
        msg.port = 0;
        msg.scope = 0;
        long r = sysret_long(sys3(SYS_RECVFROM, fd, (long)&msg, 0));
        if (r >= 0 && addr && len) {
            struct sockaddr_in6 sa6;
            memset(&sa6, 0, sizeof(sa6));
            sa6.sin6_family = AF_INET6;
            sa6.sin6_port = htons(msg.port);
            memcpy(sa6.sin6_addr.s6_addr, msg.ip6, 16);
            sa6.sin6_scope_id = msg.scope;
            copy_sockaddr_out(addr, len, &sa6, sizeof(sa6));
        }
        return r;
    }

    struct swiftos_udp_msg msg;
    msg.buf = (unsigned long)buf;
    msg.len = (unsigned int)n;
    msg.ip = 0;
    msg.port = 0;
    msg.pad = 0;
    long r = sysret_long(sys3(SYS_RECVFROM, fd, (long)&msg, 0));
    if (r >= 0 && addr && len) {
        struct sockaddr_in sa;
        memset(&sa, 0, sizeof(sa));
        sa.sin_family = AF_INET;
        sa.sin_port = htons(msg.port);
        sa.sin_addr.s_addr = htonl(msg.ip);
        copy_sockaddr_out(addr, len, &sa, sizeof(sa));
    }
    return r;
}

W long sendmsg(int a, const struct msghdr *b, int c) { (void)a; (void)b; (void)c; errno = ENOSYS; return -1; }
W long recvmsg(int a, struct msghdr *b, int c) { (void)a; (void)b; (void)c; errno = ENOSYS; return -1; }

W int setsockopt(int fd, int level, int opt, const void *val, socklen_t len) {
    (void)fd; (void)val; (void)len;
    if (level == IPPROTO_TCP && opt == TCP_NODELAY) { return 0; }
    if (level != SOL_SOCKET) { errno = ENOPROTOOPT; return -1; }
    switch (opt) {
    case SO_REUSEADDR:
    case SO_REUSEPORT:
    case SO_KEEPALIVE:
    case SO_RCVBUF:
    case SO_SNDBUF:
    case SO_RCVLOWAT:
    case SO_SNDLOWAT:
    case SO_LINGER:
    case SO_BROADCAST:
        return 0;
    default:
        errno = ENOPROTOOPT;
        return -1;
    }
}

W int getsockopt(int fd, int level, int opt, void *val, socklen_t *len) {
    if (level != SOL_SOCKET) { errno = ENOPROTOOPT; return -1; }
    struct socket_meta *m = socket_meta_get(fd);
    switch (opt) {
    case SO_TYPE:
        if (!m) { errno = ENOTSOCK; return -1; }
        return write_sockopt_int(val, len, m->type);
    case SO_ERROR:
        return write_sockopt_int(val, len, m ? m->error : 0);
    default:
        errno = ENOPROTOOPT;
        return -1;
    }
}

W int getsockname(int fd, struct sockaddr *addr, socklen_t *len) {
    if (!addr || !len) { errno = EFAULT; return -1; }
    struct socket_meta *m = socket_meta_get(fd);
    if (m && m->domain == AF_INET6) {
        struct sockaddr_in6 sa6;
        memset(&sa6, 0, sizeof(sa6));
        sa6.sin6_family = AF_INET6;
        copy_sockaddr_out(addr, len, &sa6, sizeof(sa6));
        return 0;
    }
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    copy_sockaddr_out(addr, len, &sa, sizeof(sa));
    return 0;
}

W int getpeername(int fd, struct sockaddr *addr, socklen_t *len) {
    return getsockname(fd, addr, len);
}
W int shutdown(int a, int b) { (void)a; (void)b; return 0; }
W int socketpair(int domain, int type, int protocol, int fds[2]) {
    if (!fds) { errno = EFAULT; return -1; }
    int base = socket_type_base(type);
    if (domain != AF_UNIX) { errno = EAFNOSUPPORT; return -1; }
    if (base != SOCK_STREAM) { errno = EPROTONOSUPPORT; return -1; }
    if (protocol != 0) { errno = EPROTONOSUPPORT; return -1; }

    enum {
        SWOS_SOCKETPAIR_NONBLOCK = 1,
        SWOS_SOCKETPAIR_CLOEXEC = 2,
    };
    int flags = 0;
    if (type & SOCK_NONBLOCK) { flags |= SWOS_SOCKETPAIR_NONBLOCK; }
    if (type & SOCK_CLOEXEC) { flags |= SWOS_SOCKETPAIR_CLOEXEC; }
    int r = sysret(sys3(SYS_SOCKETPAIR, (long)fds, flags, 0));
    if (r == 0) {
        socket_meta_set(fds[0], domain, base, protocol);
        socket_meta_set(fds[1], domain, base, protocol);
    }
    return r;
}
W int h_errno;

static int c_isdigit(char c) { return c >= '0' && c <= '9'; }

static void copy_cstr(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) { return; }
    size_t i = 0;
    if (src) {
        while (src[i] && i + 1 < cap) { dst[i] = src[i]; i++; }
    }
    dst[i] = 0;
}

static char *dup_cstr(const char *src) {
    if (!src) { return 0; }
    size_t n = strlen(src);
    char *p = (char *)malloc(n + 1);
    if (!p) { return 0; }
    memcpy(p, src, n + 1);
    return p;
}

static int parse_ipv4_literal(const char *s, unsigned int *out_host) {
    if (!s || !*s) { return 0; }
    unsigned int part[4];
    const char *p = s;
    for (int i = 0; i < 4; i++) {
        if (!c_isdigit(*p)) { return 0; }
        unsigned int v = 0;
        while (c_isdigit(*p)) {
            v = v * 10u + (unsigned int)(*p - '0');
            if (v > 255u) { return 0; }
            p++;
        }
        part[i] = v;
        if (i != 3) {
            if (*p != '.') { return 0; }
            p++;
        }
    }
    if (*p != 0) { return 0; }
    if (out_host) {
        *out_host = (part[0] << 24) | (part[1] << 16) | (part[2] << 8) | part[3];
    }
    return 1;
}

static int parse_service_port(const char *service, unsigned short *port) {
    if (!service) { *port = 0; return 0; }
    if (c_isdigit(service[0])) {
        char *endp;
        long v = strtol(service, &endp, 10);
        if (*endp || v < 0 || v > 65535) { return EAI_SERVICE; }
        *port = (unsigned short)v;
        return 0;
    }
    if (strcmp(service, "http") == 0) { *port = 80; return 0; }
    if (strcmp(service, "https") == 0) { *port = 443; return 0; }
    if (strcmp(service, "domain") == 0 || strcmp(service, "dns") == 0) { *port = 53; return 0; }
    return EAI_SERVICE;
}

static int resolve_ipv4_host(const char *node, int numeric_only, unsigned int *ip) {
    if (!node || !*node) { return EAI_NONAME; }
    if (strcmp(node, "localhost") == 0) { *ip = INADDR_LOOPBACK; return 0; }
    if (parse_ipv4_literal(node, ip)) { return 0; }
    if (numeric_only) { return EAI_NONAME; }
    unsigned int resolved = (unsigned int)sys3(SYS_RESOLVE, (long)node, 0, 0);
    if (resolved == 0) { return EAI_NONAME; }
    *ip = resolved;
    return 0;
}

static struct hostent g_hostent;
static char g_host_name[256];
static char *g_host_aliases[1] = { 0 };
static char *g_host_addr_list[2] = { 0, 0 };
static struct in_addr g_host_addr;

static struct hostent *fill_hostent(const char *name, unsigned int host_order_ip) {
    copy_cstr(g_host_name, sizeof(g_host_name), name);
    g_host_addr.s_addr = htonl(host_order_ip);
    g_host_addr_list[0] = (char *)&g_host_addr;
    g_hostent.h_name = g_host_name;
    g_hostent.h_aliases = g_host_aliases;
    g_hostent.h_addrtype = AF_INET;
    g_hostent.h_length = 4;
    g_hostent.h_addr_list = g_host_addr_list;
    h_errno = 0;
    return &g_hostent;
}

W struct hostent *gethostbyname(const char *name) {
    unsigned int ip = 0;
    int rc = resolve_ipv4_host(name, 0, &ip);
    if (rc != 0) { h_errno = HOST_NOT_FOUND; return 0; }
    return fill_hostent(name, ip);
}

W struct servent *getservbyname(const char *name, const char *proto) {
    (void)name; (void)proto;
    return 0;
}

W struct hostent *gethostbyaddr(const void *addr, socklen_t len, int type) {
    if (!addr || len < 4 || type != AF_INET) { h_errno = HOST_NOT_FOUND; return 0; }
    struct in_addr in;
    memcpy(&in, addr, sizeof(in));
    if (!inet_ntop(AF_INET, &in, g_host_name, sizeof(g_host_name))) {
        h_errno = HOST_NOT_FOUND;
        return 0;
    }
    g_host_addr = in;
    g_host_addr_list[0] = (char *)&g_host_addr;
    g_hostent.h_name = g_host_name;
    g_hostent.h_aliases = g_host_aliases;
    g_hostent.h_addrtype = AF_INET;
    g_hostent.h_length = 4;
    g_hostent.h_addr_list = g_host_addr_list;
    h_errno = 0;
    return &g_hostent;
}

W int getaddrinfo(const char *node, const char *service,
                  const struct addrinfo *hints, struct addrinfo **res) {
    if (!res) { return EAI_FAIL; }
    *res = 0;
    if (hints) {
        int known = AI_PASSIVE | AI_CANONNAME | AI_NUMERICHOST | AI_NUMERICSERV |
                    AI_V4MAPPED | AI_ALL | AI_ADDRCONFIG;
        if (hints->ai_flags & ~known) { return EAI_BADFLAGS; }
        if (hints->ai_family != AF_UNSPEC && hints->ai_family != AF_INET) { return EAI_FAMILY; }
    }

    int socktype = hints && hints->ai_socktype ? hints->ai_socktype : SOCK_STREAM;
    if (socktype != SOCK_STREAM && socktype != SOCK_DGRAM) { return EAI_SOCKTYPE; }
    int protocol = hints && hints->ai_protocol ? hints->ai_protocol
        : (socktype == SOCK_DGRAM ? IPPROTO_UDP : IPPROTO_TCP);
    if (!socket_protocol_ok(socktype, protocol)) { return EAI_SERVICE; }

    unsigned short port = 0;
    int rc = parse_service_port(service, &port);
    if (rc != 0) { return rc; }
    if ((hints && (hints->ai_flags & AI_NUMERICSERV)) && service && !c_isdigit(service[0])) {
        return EAI_SERVICE;
    }

    unsigned int ip = 0;
    if (!node) {
        ip = (hints && (hints->ai_flags & AI_PASSIVE)) ? INADDR_ANY : INADDR_LOOPBACK;
    } else {
        rc = resolve_ipv4_host(node, hints && (hints->ai_flags & AI_NUMERICHOST), &ip);
        if (rc != 0) { return rc; }
    }

    struct addrinfo *ai = (struct addrinfo *)calloc(1, sizeof(*ai));
    struct sockaddr_in *sa = (struct sockaddr_in *)calloc(1, sizeof(*sa));
    if (!ai || !sa) {
        free(ai);
        free(sa);
        return EAI_MEMORY;
    }
    sa->sin_family = AF_INET;
    sa->sin_port = htons(port);
    sa->sin_addr.s_addr = htonl(ip);
    ai->ai_family = AF_INET;
    ai->ai_socktype = socktype;
    ai->ai_protocol = protocol;
    ai->ai_addrlen = sizeof(*sa);
    ai->ai_addr = (struct sockaddr *)sa;
    if (hints && (hints->ai_flags & AI_CANONNAME) && node) {
        ai->ai_canonname = dup_cstr(node);
        if (!ai->ai_canonname) {
            free(sa);
            free(ai);
            return EAI_MEMORY;
        }
    }
    *res = ai;
    return 0;
}

W void freeaddrinfo(struct addrinfo *res) {
    while (res) {
        struct addrinfo *next = res->ai_next;
        free(res->ai_addr);
        free(res->ai_canonname);
        free(res);
        res = next;
    }
}

W const char *gai_strerror(int errcode) {
    switch (errcode) {
    case 0: return "success";
    case EAI_BADFLAGS: return "bad flags";
    case EAI_NONAME: return "name not found";
    case EAI_AGAIN: return "temporary failure";
    case EAI_FAIL: return "resolver failure";
    case EAI_FAMILY: return "address family unsupported";
    case EAI_MEMORY: return "out of memory";
    case EAI_SERVICE: return "service unsupported";
    case EAI_SOCKTYPE: return "socket type unsupported";
    default: return "resolver error";
    }
}

W int getnameinfo(const struct sockaddr *addr, socklen_t addrlen,
                  char *host, socklen_t hostlen, char *serv, socklen_t servlen, int flags) {
    if (!addr) { return EAI_FAIL; }
    if (host && hostlen == 0) { return EAI_MEMORY; }
    if (serv && servlen == 0) { return EAI_MEMORY; }
    if (flags & NI_NAMEREQD) { return EAI_NONAME; }

    unsigned short port = 0;
    if (addr->sa_family == AF_INET) {
        if (addrlen < sizeof(struct sockaddr_in)) { return EAI_FAIL; }
        const struct sockaddr_in *sa = (const struct sockaddr_in *)addr;
        port = ntohs(sa->sin_port);
        if (host && !inet_ntop(AF_INET, &sa->sin_addr, host, hostlen)) { return EAI_MEMORY; }
    } else if (addr->sa_family == AF_INET6) {
        if (addrlen < sizeof(struct sockaddr_in6)) { return EAI_FAIL; }
        const struct sockaddr_in6 *sa6 = (const struct sockaddr_in6 *)addr;
        port = ntohs(sa6->sin6_port);
        if (host && !inet_ntop(AF_INET6, &sa6->sin6_addr, host, hostlen)) { return EAI_FAMILY; }
    } else {
        return EAI_FAMILY;
    }

    if (serv) {
        int n = snprintf(serv, servlen, "%u", (unsigned int)port);
        if (n < 0 || (unsigned int)n >= servlen) { return EAI_MEMORY; }
    }
    return 0;
}

W const char *hstrerror(int err) {
    switch (err) {
    case 0: return "success";
    case HOST_NOT_FOUND: return "host not found";
    case TRY_AGAIN: return "try again";
    case NO_RECOVERY: return "resolver failure";
    case NO_DATA: return "no address";
    default: return "host lookup error";
    }
}

W in_addr_t inet_addr(const char *cp) {
    unsigned int ip = 0;
    if (!parse_ipv4_literal(cp, &ip)) { return INADDR_NONE; }
    return htonl(ip);
}

W int inet_aton(const char *cp, struct in_addr *inp) {
    unsigned int ip = 0;
    if (!parse_ipv4_literal(cp, &ip)) { return 0; }
    if (inp) { inp->s_addr = htonl(ip); }
    return 1;
}

W char *inet_ntoa(struct in_addr in) {
    static char buf[INET_ADDRSTRLEN];
    return (char *)inet_ntop(AF_INET, &in, buf, sizeof(buf));
}

W int inet_pton(int af, const char *src, void *dst) {
    if (af != AF_INET) { errno = EAFNOSUPPORT; return -1; }
    if (!dst) { errno = EFAULT; return -1; }
    unsigned int ip = 0;
    if (!parse_ipv4_literal(src, &ip)) { return 0; }
    ((struct in_addr *)dst)->s_addr = htonl(ip);
    return 1;
}

W const char *inet_ntop(int af, const void *src, char *dst, socklen_t size) {
    if (!src || !dst) { errno = EFAULT; return 0; }
    if (af == AF_INET) {
        if (size < INET_ADDRSTRLEN) { errno = ENOSPC; return 0; }
        const unsigned char *b = (const unsigned char *)src;
        snprintf(dst, size, "%u.%u.%u.%u",
                 (unsigned int)b[0], (unsigned int)b[1],
                 (unsigned int)b[2], (unsigned int)b[3]);
        return dst;
    }
    if (af == AF_INET6) {
        if (size < INET6_ADDRSTRLEN) { errno = ENOSPC; return 0; }
        const unsigned char *b = (const unsigned char *)src;
        snprintf(dst, size, "%x:%x:%x:%x:%x:%x:%x:%x",
                 ((unsigned int)b[0] << 8) | b[1],
                 ((unsigned int)b[2] << 8) | b[3],
                 ((unsigned int)b[4] << 8) | b[5],
                 ((unsigned int)b[6] << 8) | b[7],
                 ((unsigned int)b[8] << 8) | b[9],
                 ((unsigned int)b[10] << 8) | b[11],
                 ((unsigned int)b[12] << 8) | b[13],
                 ((unsigned int)b[14] << 8) | b[15]);
        return dst;
    }
    errno = EAFNOSUPPORT;
    return 0;
}

W unsigned int if_nametoindex(const char *name) {
    if (!name) { return 0; }
    if (strcmp(name, "eth0") == 0) { return 1; }
    return 0;
}

W char *if_indextoname(unsigned int index, char *name) {
    if (index != 1 || !name) { return 0; }
    copy_cstr(name, IFNAMSIZ, "eth0");
    return name;
}

W FILE *setmntent(const char *f, const char *m) { (void)f; (void)m; return 0; }
W void *getmntent(FILE *fp) { (void)fp; return 0; }
W int addmntent(FILE *fp, const void *m) { (void)fp; (void)m; return 1; }
W int endmntent(FILE *fp) { (void)fp; return 1; }
W char *hasmntopt(const void *m, const char *o) { (void)m; (void)o; return 0; }

W void setutxent(void) {}
W void endutxent(void) {}
W void *getutxent(void) { return 0; }
W void *pututxline(const void *u) { (void)u; return 0; }
W struct spwd *getspnam(const char *n) { (void)n; return 0; }

// ---- fs / fd / signals additionally referenced by busybox ------------------
#define SYS_CHDIR 17
#define SYS_GETCWD 18
W int chdir(const char *p) { return (int)sys3(SYS_CHDIR, (long)p, 0, 0); }
W int fchdir(int fd) { (void)fd; errno = ENOSYS; return -1; }
W char *getcwd(char *buf, size_t n) {
    /* GNU extension (used by busybox ash getpwd()): getcwd(NULL, n) allocates
     * the result buffer; getcwd(NULL, 0) allocates one of sufficient size.
     * Without this ash got NULL -> empty $PWD until the first cd. */
    char *owned = 0;
    if (buf == 0) {
        if (n == 0) n = 4096;
        owned = buf = malloc(n);
        if (buf == 0) { errno = ENOMEM; return 0; }
    }
    long r = sys3(SYS_GETCWD, (long)buf, (long)n, 0);
    if (r < 0) {
        free(owned); /* free(NULL) is a no-op when the caller passed a buffer */
        errno = (r == -28) ? ERANGE : (int)-r; /* kernel ENOSPC -> POSIX ERANGE */
        return 0;
    }
    return buf;
}
W int chroot(const char *p) { (void)p; errno = ENOSYS; return -1; }
W int dup(int fd) {
    int nfd = sysret(sys3(SYS_DUP, fd, 0, 0));
    if (nfd >= 0) { socket_meta_copy(nfd, fd); }
    return nfd;
}
W int dup2(int o, int n) {
    int nfd = sysret(sys3(SYS_DUP2, o, n, 0));
    if (nfd >= 0) { socket_meta_copy(nfd, o); }
    return nfd;
}
W int pipe(int fds[2]) { return sysret(sys3(SYS_PIPE, (long)fds, 0, 0)); }
W int pipe2(int fds[2], int flags) {
    if (!fds) { errno = EFAULT; return -1; }
    if (flags & ~(O_NONBLOCK | O_CLOEXEC)) {
        errno = EINVAL;
        return -1;
    }
    if (pipe(fds) < 0) { return -1; }
    if (compat_apply_fd_flags(fds[0], (flags & O_NONBLOCK) != 0,
                              (flags & O_CLOEXEC) != 0) < 0) {
        return -1;
    }
    if (compat_apply_fd_flags(fds[1], (flags & O_NONBLOCK) != 0,
                              (flags & O_CLOEXEC) != 0) < 0) {
        return -1;
    }
    return 0;
}
W int unlink(const char *p) { return sysret(sys3(SYS_UNLINK, (long)p, 0, 0)); }
W int rename(const char *o, const char *n) { return sysret(sys3(SYS_RENAME, (long)o, (long)n, 0)); }
W int mkdir(const char *p, mode_t m) { return sysret(sys3(SYS_MKDIR, (long)p, m, 0)); }
W int rmdir(const char *p) { return sysret(sys3(SYS_RMDIR, (long)p, 0, 0)); }
W int chown(const char *p, uid_t owner, gid_t group) {
    (void)group;
    return sysret(sys3(SYS_CHOWN, (long)p, (long)owner, 0));
}
W int fchown(int fd, uid_t owner, gid_t group) { (void)fd; (void)owner; (void)group; return 0; }
W int fsync(int fd) { return sysret(sys3(SYS_FSYNC, fd, 0, 0)); }
W int fdatasync(int fd) { return sysret(sys3(SYS_FSYNC, fd, 0, 0)); }
W void sync(void) { (void)sys3(SYS_SYNC, 0, 0, 0); }
W int symlink(const char *target, const char *linkpath) {
    (void)target; (void)linkpath; errno = ENOSYS; return -1;
}
W int utimes(const char *p, const struct timeval tv[2]) { (void)p; (void)tv; return 0; }
W int utime(const char *p, const struct utimbuf *t) { (void)p; (void)t; return 0; }
W int creat(const char *p, mode_t m) { return open(p, O_WRONLY | O_CREAT | O_TRUNC, m); }
W int sched_yield(void) { return 0; }  // single EL0 CPU: cooperative, no-op yield
W pid_t getsid(pid_t p) { (void)p; return 0; }  // no sessions yet
W mode_t umask(mode_t m) { (void)m; return 0; }
W FILE *popen(const char *cmd, const char *mode) {
    (void)cmd; (void)mode; errno = ENOSYS; return 0;
}
W int pclose(FILE *fp) { (void)fp; errno = ENOSYS; return -1; }
W int settimeofday(const struct timeval *tv, const struct timezone *tz) {
    (void)tv; (void)tz; errno = ENOSYS; return -1;
}
W int setitimer(int which, const struct itimerval *value, struct itimerval *old) {
    (void)which; (void)value;
    if (old) { memset(old, 0, sizeof(*old)); }
    return 0;
}
W int gethostname(char *buf, size_t n) {
    const char *name = "swift-os";
    if (!buf || n == 0) { errno = EINVAL; return -1; }
    size_t i = 0;
    while (name[i] && i + 1 < n) { buf[i] = name[i]; i++; }
    buf[i] = 0;
    return 0;
}
W int ttyname_r(int fd, char *buf, size_t n) {
    (void)fd; const char *s = "/dev/console";
    size_t i = 0; while (s[i] && i + 1 < n) { buf[i] = s[i]; i++; } if (n) buf[i] = 0;
    return 0;
}
// newlib declares ttyname but aarch64-elf libc does not link it.
W char *ttyname(int fd) {
    static char buf[32];
    if (ttyname_r(fd, buf, sizeof(buf)) != 0) return 0;
    return buf;
}

// signals: dispositions and masks live in the kernel. sa_mask is only recorded: a
// second signal waits until the running handler is done anyway.
#define SWIFTOS_NSIG 64
static void (*swiftos_signal_handlers[SWIFTOS_NSIG])(int);
static void (*swiftos_siginfo_handlers[SWIFTOS_NSIG])(int, siginfo_t *, void *);
static sigset_t swiftos_signal_masks[SWIFTOS_NSIG];
static int swiftos_signal_flags[SWIFTOS_NSIG];

__attribute__((noreturn)) static void swiftos_sigreturn_trampoline(void) {
    (void)sys3(SYS_SIGRETURN, 0, 0, 0);
    for (;;) {}
}

static void swiftos_siginfo_trampoline(int sig) {
    if (sig > 0 && sig < SWIFTOS_NSIG && swiftos_siginfo_handlers[sig]) {
        swiftos_siginfo_handlers[sig](sig, NULL, NULL);
    }
}

W int sigaction(int sig, const struct sigaction *act, struct sigaction *old) {
    if (sig <= 0 || sig >= SWIFTOS_NSIG) {
        errno = EINVAL;
        return -1;
    }
    if (old) {
        memset(old, 0, sizeof(*old));
        old->sa_handler = swiftos_signal_handlers[sig];
        old->sa_mask = swiftos_signal_masks[sig];
        old->sa_flags = swiftos_signal_flags[sig];
    }
    if (act) {
        void (*handler)(int) = act->sa_handler;
        if ((act->sa_flags & SA_SIGINFO) && sig > 0 && sig < SWIFTOS_NSIG) {
            swiftos_siginfo_handlers[sig] = act->sa_sigaction;
            handler = swiftos_siginfo_trampoline;
        } else {
            swiftos_siginfo_handlers[sig] = NULL;
        }
        swiftos_signal_handlers[sig] = handler;
        swiftos_signal_masks[sig] = act->sa_mask;
        swiftos_signal_flags[sig] = act->sa_flags;
        if (sysret(sys3(SYS_SIGACTION, sig, (long)handler,
                        (long)swiftos_sigreturn_trampoline)) < 0) { return -1; }
    }
    return 0;
}
W void (*signal(int sig, void (*handler)(int)))(int) {
    struct sigaction act;
    struct sigaction old;
    memset(&act, 0, sizeof(act));
    act.sa_handler = handler;
    if (sigaction(sig, &act, &old) < 0) { return SIG_ERR; }
    return old.sa_handler;
}
W int raise(int sig) { return kill(getpid(), sig); }
// The kernel takes newlib's values for `how` and its bit layout (bit = signal number).
_Static_assert(SIG_SETMASK == 0 && SIG_BLOCK == 1 && SIG_UNBLOCK == 2, "sigprocmask ABI");
W int sigprocmask(int how, const sigset_t *set, sigset_t *old) {
    if (set && how != SIG_BLOCK && how != SIG_UNBLOCK && how != SIG_SETMASK) {
        errno = EINVAL;
        return -1;
    }
    long r = sys3(SYS_SIGPROCMASK, set ? how : SIG_BLOCK, set ? (long)*set : 0, 0);
    if (r < 0) { errno = (int)-r; return -1; }
    if (old) { *old = (sigset_t)r; }
    return 0;
}
W int pthread_sigmask(int how, const sigset_t *set, sigset_t *old) {
    int saved_errno = errno;
    if (sigprocmask(how, set, old) == 0) {
        errno = saved_errno;
        return 0;
    }
    return errno ? errno : EINVAL;
}
W int sigsuspend(const sigset_t *mask) { return sysret(sys3(SYS_SIGSUSPEND, (long)*mask, 0, 0)); }

// fnmatch / glob: minimal pattern matcher; glob is unsupported.
#define FNM_NOMATCH 1
W int fnmatch(const char *p, const char *s, int flags) {
    (void)flags;
    while (*p) {
        if (*p == '*') {
            p++;
            if (!*p) { return 0; }
            while (*s) { if (fnmatch(p, s, 0) == 0) { return 0; } s++; }
            return FNM_NOMATCH;
        } else if (*p == '?') {
            if (!*s) { return FNM_NOMATCH; }
            p++; s++;
        } else {
            if (*p != *s) { return FNM_NOMATCH; }
            p++; s++;
        }
    }
    return *s ? FNM_NOMATCH : 0;
}
#define GLOB_NOMATCH 3
W int glob(const char *pat, int flags, void *errfn, void *pglob) { (void)pat; (void)flags; (void)errfn; (void)pglob; return GLOB_NOMATCH; }
W void globfree(void *pglob) { (void)pglob; }

// ---- path helpers additionally referenced ---------------------------------
W int access(const char *p, int mode) { (void)mode; struct stat st; return stat(p, &st) == 0 ? 0 : -1; }
W ssize_t readlink(const char *p, char *buf, size_t n) { (void)p; (void)buf; (void)n; errno = EINVAL; return -1; }
W char *realpath(const char *p, char *resolved) {
    if (!p) { errno = EINVAL; return 0; }
    char *out = resolved ? resolved : (char *)malloc(1024);
    if (!out) { return 0; }
    size_t i = 0; while (p[i] && i < 1023) { out[i] = p[i]; i++; } out[i] = 0;
    return out;
}

// ---- iconv: minimal charset conversion (newlib's iconv is not built in) ----
// swift-os runs UTF-8 on the serial console; GLib/MC convert mostly UTF-8<->UTF-8
// (identity) or UTF-8<->Latin1/ASCII. We classify the charset names and handle
// those cases; anything unrecognized is a byte-for-byte passthrough. This is
// enough to build and run GLib (GL1); broader charset matrices can come later.
enum { CC_PASS = 0, CC_UTF8, CC_LATIN1, CC_ASCII };

static int compat_iconv_class(const char *name) {
    if (!name) return CC_PASS;
    char b[32]; size_t i = 0;
    for (; name[i] && name[i] != '/' && i < sizeof(b) - 1; i++) {
        char c = name[i];
        b[i] = (c >= 'a' && c <= 'z') ? (char)(c - 32) : c;
    }
    b[i] = 0;
    if (!strcmp(b, "UTF-8") || !strcmp(b, "UTF8")) return CC_UTF8;
    if (!strcmp(b, "ISO-8859-1") || !strcmp(b, "ISO8859-1") || !strcmp(b, "LATIN1")) return CC_LATIN1;
    if (!strcmp(b, "ASCII") || !strcmp(b, "US-ASCII") || !strcmp(b, "ANSI_X3.4-1968")) return CC_ASCII;
    return CC_PASS;
}

typedef struct { int from, to; } compat_iconv_state;

W iconv_t iconv_open(const char *tocode, const char *fromcode) {
    compat_iconv_state *s = (compat_iconv_state *)malloc(sizeof(*s));
    if (!s) { errno = ENOMEM; return (iconv_t)-1; }
    s->from = compat_iconv_class(fromcode);
    s->to = compat_iconv_class(tocode);
    return (iconv_t)s;
}

W int iconv_close(iconv_t cd) {
    if (cd && cd != (iconv_t)-1) free(cd);
    return 0;
}

W size_t iconv(iconv_t cd, char **inbuf, size_t *inleft, char **outbuf, size_t *outleft) {
    compat_iconv_state *s = (compat_iconv_state *)cd;
    if (!inbuf || !*inbuf) return 0;   // reset/flush request: stateless, nothing to do
    int from = s ? s->from : CC_PASS, to = s ? s->to : CC_PASS;
    int latin1_to_utf8 = (from == CC_LATIN1 && to == CC_UTF8);
    int utf8_to_8bit   = (from == CC_UTF8 && (to == CC_LATIN1 || to == CC_ASCII));
    const unsigned char *ip = (const unsigned char *)*inbuf;
    unsigned char *op = (unsigned char *)*outbuf;
    size_t nonrev = 0;
    int err = 0;
    while (*inleft > 0) {
        if (latin1_to_utf8) {
            unsigned c = ip[0];
            if (c < 0x80) {
                if (*outleft < 1) { err = E2BIG; break; }
                *op++ = (unsigned char)c; (*outleft)--;
            } else {
                if (*outleft < 2) { err = E2BIG; break; }
                *op++ = (unsigned char)(0xC0 | (c >> 6));
                *op++ = (unsigned char)(0x80 | (c & 0x3F));
                *outleft -= 2;
            }
            ip += 1; (*inleft)--;
        } else if (utf8_to_8bit) {
            unsigned char c = ip[0]; unsigned cp; size_t n;
            if (c < 0x80) { cp = c; n = 1; }
            else if ((c & 0xE0) == 0xC0) { if (*inleft < 2) { err = EINVAL; break; } cp = ((c & 0x1Fu) << 6) | (ip[1] & 0x3Fu); n = 2; }
            else if ((c & 0xF0) == 0xE0) { if (*inleft < 3) { err = EINVAL; break; } cp = 0xFFFD; n = 3; }
            else if ((c & 0xF8) == 0xF0) { if (*inleft < 4) { err = EINVAL; break; } cp = 0xFFFD; n = 4; }
            else { err = EILSEQ; break; }
            if (*outleft < 1) { err = E2BIG; break; }
            *op++ = (unsigned char)(cp < 0x100 ? cp : '?'); (*outleft)--;
            if (cp >= 0x100) nonrev++;
            ip += n; *inleft -= n;
        } else {
            if (*outleft < 1) { err = E2BIG; break; }
            *op++ = *ip++; (*outleft)--; (*inleft)--;
        }
    }
    *inbuf = (char *)ip; *outbuf = (char *)op;
    if (err) { errno = err; return (size_t)-1; }
    return nonrev;
}

// ---- nl_langinfo: report a UTF-8 locale so GLib treats text as UTF-8 -------
W char *nl_langinfo(nl_item item) {
    if (item == CODESET) return (char *)"UTF-8";
    return (char *)"";
}

// ---- gettext: passthrough no-ops (no message catalogs on swift-os) ---------
// GLib and other ports require the GNU gettext API at build time; we have no
// locale/catalog machinery, so translation functions just return the msgid.
W char *gettext(const char *msgid) { return (char *)msgid; }
W char *dgettext(const char *domain, const char *msgid) { (void)domain; return (char *)msgid; }
W char *dcgettext(const char *domain, const char *msgid, int category) {
    (void)domain; (void)category; return (char *)msgid;
}
W char *ngettext(const char *msgid1, const char *msgid2, unsigned long n) {
    return (char *)(n == 1 ? msgid1 : msgid2);
}
W char *dngettext(const char *domain, const char *msgid1, const char *msgid2, unsigned long n) {
    (void)domain; return (char *)(n == 1 ? msgid1 : msgid2);
}
W char *dcngettext(const char *domain, const char *msgid1, const char *msgid2,
                   unsigned long n, int category) {
    (void)domain; (void)category; return (char *)(n == 1 ? msgid1 : msgid2);
}
W char *textdomain(const char *domain) { return (char *)(domain ? domain : "messages"); }
W char *bindtextdomain(const char *domain, const char *dir) { (void)domain; return (char *)dir; }
W char *bind_textdomain_codeset(const char *domain, const char *codeset) {
    (void)domain; return (char *)codeset;
}

// ---- DNS resolver: stubs (swift-os has no in-kernel DNS resolver) ----------
// GLib's gio resolver requires res_query() etc. to link at configure time. We
// have no resolver, so these fail cleanly; gio's resolver is never exercised on
// swift-os (MC and friends use glib core, not gio name resolution).
W int res_init(void) { return 0; }
W int res_query(const char *dname, int klass, int type, unsigned char *answer, int anslen) {
    (void)dname; (void)klass; (void)type; (void)answer; (void)anslen; errno = ENOSYS; return -1;
}
W int res_search(const char *dname, int klass, int type, unsigned char *answer, int anslen) {
    (void)dname; (void)klass; (void)type; (void)answer; (void)anslen; errno = ENOSYS; return -1;
}
W int dn_expand(const unsigned char *msg, const unsigned char *eom,
                const unsigned char *comp_dn, char *exp_dn, int length) {
    (void)msg; (void)eom; (void)comp_dn; (void)exp_dn; (void)length; errno = ENOSYS; return -1;
}

/* ── bash / shell stubs ─────────────────────────────────────────────────── */

/* times() — used by bash's `time` builtin and POSIX shell timing.
   Newlib on bare metal may return -1/ENOSYS; provide a weak zero-filled
   fallback so the builtin compiles and shows 0s/0s rather than erroring. */
#include <sys/times.h>
W clock_t times(struct tms *buf) {
    if (buf) memset(buf, 0, sizeof(*buf));
    return 0;
}

/* confstr() — bash probes _CS_PATH for the default PATH string.
   Returning 0 (not found) is safe; bash falls back to its compiled-in PATH. */
#include <unistd.h>
W size_t confstr(int name, char *buf, size_t len) {
    (void)name; (void)buf; (void)len; errno = EINVAL; return 0;
}

/* getlogin / getlogin_r — zsh uses for $LOGNAME / $USER. No utmp on this
   platform; always report "root" which is the only user today. */
W char *getlogin(void) { return (char *)"root"; }
W int getlogin_r(char *buf, size_t bufsize) {
    if (!buf || bufsize < 5) { errno = ERANGE; return ERANGE; }
    memcpy(buf, "root", 5); return 0;
}
