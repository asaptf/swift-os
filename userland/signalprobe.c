// signalprobe.c - C/newlib signal lifecycle probe for SwiftOS.

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static void fail(const char *msg) {
    printf("signalprobe: FAIL: %s errno=%d\n", msg, errno);
    _exit(1);
}

static void tiny_sleep(void) {
    struct timespec ts;
    ts.tv_sec = 0;
    ts.tv_nsec = 20000000;
    nanosleep(&ts, NULL);
}

static volatile sig_atomic_t custom_handler_seen = 0;

static void custom_handler(int sig) {
    if (sig == SIGTERM) { custom_handler_seen++; }
}

// Fork a child that blocks in nanosleep, kill it with `sig`, and confirm the
// default action terminated it with the matching 128+signo wait status. Returns
// 1 on the expected result, 0 on a wrong status, negative on a setup failure.
static int kill_sleeping_child(int sig) {
    pid_t child = fork();
    if (child < 0) { return -1; }
    if (child == 0) {
        struct timespec ts;
        ts.tv_sec = 10;
        ts.tv_nsec = 0;
        for (;;) { nanosleep(&ts, NULL); }
    }
    tiny_sleep();   // let the child settle into nanosleep (not on-CPU)
    if (kill(child, sig) != 0) { return -2; }
    int status = 0;
    if (waitpid(child, &status, 0) != child) { return -3; }
    if (!WIFSIGNALED(status) || WTERMSIG(status) != sig) { return 0; }
    return 1;
}

// --- sigreturn must not trust the signal frame -------------------------------
// The kernel saves the interrupted registers on the user stack before it enters a
// handler, so a program can change them before sigreturn loads them back. Layout:
// magic, signal number, then the trap frame (kernel/arch/aarch64/exceptions.S).
// In C because it needs newlib's sigaction with its sigreturn trampoline (the Swift
// bridge has neither), the handler's entry SP, and NZCV right after a syscall.
#define FRAME_MAGIC 0x5349474652414D45UL // "SIGFRAME"
#define FRAME_SP    (2 + 31)
#define FRAME_PC    (2 + 32)
#define FRAME_PSTATE (2 + 33)

#define PSTATE_NZCV     0xF0000000UL
#define PSTATE_DAIF     0x000003C0UL
#define PSTATE_EL1H     0x00000005UL
#define PSTATE_AARCH32  0x00000010UL
#define KERNEL_ADDRESS  0x40080000UL
#define PAST_USER_SPACE 0x400000000UL

static int edit_index;
static unsigned long edit_value;

static void edit_frame_handler(int sig) {
    (void)sig;
    // SP on entry is where the kernel put the frame.
    unsigned long *frame = __builtin_dwarf_cfa();
    if (frame[0] != FRAME_MAGIC) { _exit(2); }
    frame[edit_index] = edit_value;
}

// Send SIGTERM to ourselves and return the condition flags right after the
// syscall, which are the ones sigreturn restored.
static unsigned long raise_and_read_flags(void) {
    register long x0 __asm__("x0") = getpid();
    register long x1 __asm__("x1") = SIGTERM;
    register long x8 __asm__("x8") = 10; // SYS_KILL
    unsigned long flags;
    __asm__ volatile("svc #0\n mrs %0, nzcv"
                     : "=r"(flags), "+r"(x0) : "r"(x1), "r"(x8) : "memory", "cc");
    return flags;
}

// Fork a child that changes one word of its signal frame. Returns the wait status.
// The child exits with 0 if it came back in user mode with `flags` set.
static int run_frame_edit(int index, unsigned long value, unsigned long flags) {
    pid_t child = fork();
    if (child < 0) { fail("fork frame edit"); }
    if (child == 0) {
        struct sigaction act;
        memset(&act, 0, sizeof(act));
        act.sa_handler = edit_frame_handler;
        if (sigaction(SIGTERM, &act, NULL) != 0) { _exit(3); }
        edit_index = index;
        edit_value = value;
        _exit(raise_and_read_flags() == flags ? 0 : 4);
    }
    int status = -1;
    if (waitpid(child, &status, 0) != child) { fail("waitpid frame edit"); }
    return status;
}

static void check_frame_flags(const char *what, unsigned long pstate) {
    printf("signalprobe: sigreturn with %s\n", what);
    int status = run_frame_edit(FRAME_PSTATE, pstate, pstate & PSTATE_NZCV);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        printf("signalprobe: FAIL: sigreturn with %s: status=0x%x\n", what, status);
        _exit(1);
    }
}

static void check_frame_address(const char *what, int index, unsigned long value) {
    printf("signalprobe: sigreturn with %s\n", what);
    int status = run_frame_edit(index, value, 0);
    if (!WIFSIGNALED(status) || WTERMSIG(status) != SIGSEGV) {
        printf("signalprobe: FAIL: sigreturn with %s: status=0x%x\n", what, status);
        _exit(1);
    }
}

int main(void) {
    errno = 0;
    if (kill(getpid(), 0) != 0) { fail("kill self probe"); }
    if (kill(9999, 0) != -1 || errno != ESRCH) { fail("kill missing pid errno"); }
    printf("signalprobe: kill self probe OK\n");

    struct sigaction act;
    struct sigaction old;
    memset(&act, 0, sizeof(act));
    memset(&old, 0, sizeof(old));
    act.sa_handler = SIG_IGN;
    if (sigaction(SIGTERM, &act, &old) != 0) { fail("sigaction ignore"); }
    if (old.sa_handler != SIG_DFL) { fail("sigaction old default"); }
    if (raise(SIGTERM) != 0) { fail("raise ignored SIGTERM"); }

    memset(&act, 0, sizeof(act));
    act.sa_handler = SIG_DFL;
    if (sigaction(SIGTERM, &act, &old) != 0) { fail("sigaction restore"); }
    if (old.sa_handler != SIG_IGN) { fail("sigaction old ignore"); }
    printf("signalprobe: sigaction ignore/old OK\n");

    memset(&act, 0, sizeof(act));
    act.sa_handler = custom_handler;
    if (sigaction(SIGTERM, &act, &old) != 0) { fail("sigaction custom handler"); }
    if (old.sa_handler != SIG_DFL) { fail("sigaction old default before custom"); }
    if (raise(SIGTERM) != 0) { fail("raise custom SIGTERM"); }
    if (custom_handler_seen != 1) { fail("custom handler delivery"); }

    memset(&act, 0, sizeof(act));
    act.sa_handler = SIG_DFL;
    if (sigaction(SIGTERM, &act, &old) != 0) { fail("sigaction restore after custom"); }
    if (old.sa_handler != custom_handler) { fail("sigaction old custom handler"); }
    printf("signalprobe: custom handler frame OK\n");

    check_frame_flags("condition flags", 0xA0000000UL);
    printf("signalprobe: sigreturn condition flags OK\n");
    check_frame_flags("EL1 state", 0x50000000UL | PSTATE_DAIF | PSTATE_EL1H);
    check_frame_flags("AArch32 state", 0x90000000UL | PSTATE_AARCH32);
    printf("signalprobe: sigreturn privileged state OK\n");
    check_frame_address("kernel PC", FRAME_PC, KERNEL_ADDRESS);
    check_frame_address("PC past user space", FRAME_PC, PAST_USER_SPACE);
    check_frame_address("kernel SP", FRAME_SP, KERNEL_ADDRESS);
    check_frame_address("SP past user space", FRAME_SP, PAST_USER_SPACE + 16);
    printf("signalprobe: sigreturn kernel addresses OK\n");

    pid_t child = fork();
    if (child < 0) { fail("fork"); }
    if (child == 0) {
        struct timespec ts;
        ts.tv_sec = 10;
        ts.tv_nsec = 0;
        for (;;) { nanosleep(&ts, NULL); }
    }

    tiny_sleep();
    if (kill(child, 0) != 0) { fail("kill child probe"); }
    if (kill(child, SIGTERM) != 0) { fail("kill child SIGTERM"); }

    int status = 0;
    pid_t reaped = waitpid(child, &status, 0);
    if (reaped != child) { fail("waitpid child"); }
    if (!WIFSIGNALED(status) || WTERMSIG(status) != SIGTERM) {
        fail("waitpid signaled status");
    }
    printf("signalprobe: child SIGTERM status OK\n");

    // WNOHANG: 0 while the child runs, its pid once it has ended, then ECHILD. A
    // kernel that ignores the option blocks in the first call.
    child = fork();
    if (child < 0) { fail("fork for WNOHANG"); }
    if (child == 0) {
        struct timespec ts;
        ts.tv_sec = 10;
        ts.tv_nsec = 0;
        for (;;) { nanosleep(&ts, NULL); }
    }
    status = 12345;
    if (waitpid(child, &status, WNOHANG) != 0) { fail("WNOHANG pid, child runs"); }
    if (waitpid(-1, &status, WNOHANG) != 0) { fail("WNOHANG any, child runs"); }
    if (waitpid(-1, &status, WNOHANG | WUNTRACED) != 0) { fail("WNOHANG|WUNTRACED"); }
    if (status != 12345) { fail("WNOHANG touched the status"); }
    if (kill(child, SIGTERM) != 0) { fail("kill WNOHANG child"); }
    reaped = 0;
    for (int i = 0; i < 250 && reaped == 0; i++) {
        reaped = waitpid(-1, &status, WNOHANG);
        if (reaped == 0) { tiny_sleep(); }
    }
    if (reaped != child) { fail("WNOHANG did not reap"); }
    if (!WIFSIGNALED(status) || WTERMSIG(status) != SIGTERM) { fail("WNOHANG status"); }
    errno = 0;
    if (waitpid(-1, &status, WNOHANG) != -1 || errno != ECHILD) { fail("WNOHANG no child"); }
    printf("signalprobe: waitpid WNOHANG OK\n");

    // Default-action terminate is not special to SIGTERM: kill a sleeping child
    // with SIGINT, SIGKILL, and SIGSEGV and confirm each reports the matching
    // 128+signo status. (SIGKILL in particular must always terminate.)
    static const int fatal_sigs[] = { SIGINT, SIGKILL, SIGSEGV };
    static const char *const fatal_names[] = { "SIGINT", "SIGKILL", "SIGSEGV" };
    for (int i = 0; i < 3; i++) {
        int r = kill_sleeping_child(fatal_sigs[i]);
        if (r != 1) {
            printf("signalprobe: FAIL %s default terminate (r=%d)\n", fatal_names[i], r);
            _exit(1);
        }
    }
    printf("signalprobe: multi-signal default terminate OK\n");

    printf("SIGNALPROBE-OK\n");
    return 0;
}
