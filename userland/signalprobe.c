// signalprobe.c - C/newlib signal lifecycle probe for SwiftOS.

#include <errno.h>
#include <pthread.h>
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

// --- SIGCHLD, signal masks, sigsuspend ---------------------------------------
static volatile sig_atomic_t term_seen;
static volatile sig_atomic_t child_seen;
static volatile sig_atomic_t child_reaped;  // what waitpid said inside the handler

static void count_term(int sig) { (void)sig; term_seen++; }
static void count_child(int sig) { (void)sig; child_seen++; }

static void reap_child(int sig) {
    (void)sig;
    int saved_errno = errno;
    child_reaped = waitpid(-1, NULL, WNOHANG);
    child_seen++;
    errno = saved_errno;
}

static void set_action(int sig, void (*handler)(int)) {
    struct sigaction act;
    memset(&act, 0, sizeof(act));
    act.sa_handler = handler;
    if (sigaction(sig, &act, NULL) != 0) { fail("sigaction"); }
}

// Sleep in one call. Returns 1 if it lasted to the end, 0 if a signal ended it.
static int sleep_ms(int ms) {
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    return nanosleep(&ts, NULL) == 0;
}

// Fork a child that waits `ms`, sends us `sig` unless it is 0, and exits.
static pid_t child_after(int ms, int sig) {
    pid_t parent = getpid(); // the compat getppid() always says 1
    pid_t child = fork();
    if (child < 0) { fail("fork"); }
    if (child == 0) {
        if (ms > 0) { sleep_ms(ms); }
        if (sig != 0) { kill(parent, sig); }
        _exit(0);
    }
    return child;
}

static void collect(pid_t child) {
    if (waitpid(child, NULL, 0) != child) { fail("waitpid"); }
}

static sigset_t current_mask(void) {
    sigset_t mask;
    if (sigprocmask(SIG_BLOCK, NULL, &mask) != 0) { fail("sigprocmask query"); }
    return mask;
}

static void check_sigchld(void) {
    // Default and ignored: the parent notices nothing, not even in a blocking call.
    void (*const quiet[])(int) = { SIG_DFL, SIG_IGN };
    for (int i = 0; i < 2; i++) {
        set_action(SIGCHLD, quiet[i]);
        pid_t child = child_after(50, 0);
        if (!sleep_ms(300)) { fail("an ignored SIGCHLD ended nanosleep"); }
        collect(child);
        if (kill(getpid(), SIGCHLD) != 0) { fail("kill self SIGCHLD"); }
    }
    printf("signalprobe: ignored SIGCHLD is silent OK\n");

    // Caught: it ends a blocking call, and the handler can collect the child.
    set_action(SIGCHLD, reap_child);
    child_seen = 0;
    pid_t child = child_after(50, 0);
    if (sleep_ms(3000)) { fail("SIGCHLD did not end nanosleep"); }
    if (child_seen != 1) { fail("SIGCHLD handler count"); }
    if (child_reaped != child) { fail("the SIGCHLD handler did not find the child"); }

    // A child that is killed counts as well.
    child_seen = 0;
    child = child_after(10000, 0);
    tiny_sleep();
    if (kill(child, SIGKILL) != 0) { fail("kill child"); }
    for (int i = 0; i < 50 && child_seen == 0; i++) { sleep_ms(20); }
    if (child_seen != 1 || child_reaped != child) { fail("SIGCHLD for a killed child"); }
    printf("signalprobe: SIGCHLD handler collects the child OK\n");
}

static void check_mask(const char *self) {
    set_action(SIGTERM, count_term);
    set_action(SIGCHLD, count_child);
    term_seen = child_seen = 0;

    sigset_t block;
    sigset_t old;
    sigemptyset(&block);
    sigaddset(&block, SIGTERM);
    sigaddset(&block, SIGCHLD);
    if (sigprocmask(SIG_SETMASK, &block, &old) != 0 || old != 0) { fail("first mask"); }
    if (current_mask() != block) { fail("mask read back"); }

    // Blocked: nothing runs and nothing is interrupted, whoever sends it.
    if (raise(SIGTERM) != 0) { fail("raise blocked SIGTERM"); }
    pid_t child = child_after(30, SIGTERM);
    if (!sleep_ms(300)) { fail("a blocked signal ended nanosleep"); }
    if (term_seen != 0 || child_seen != 0) { fail("a blocked signal was delivered"); }
    // Unblocked: it runs before sigprocmask returns, once however often it was sent.
    sigset_t only_term;
    sigemptyset(&only_term);
    sigaddset(&only_term, SIGTERM);
    if (sigprocmask(SIG_UNBLOCK, &only_term, NULL) != 0) { fail("unblock SIGTERM"); }
    if (term_seen != 1 || child_seen != 0) { fail("unblocking SIGTERM"); }
    if (sigprocmask(SIG_SETMASK, &old, NULL) != 0) { fail("restore mask"); }
    if (term_seen != 1 || child_seen != 1) { fail("unblocking SIGCHLD"); }
    collect(child);

    // Ignoring a signal drops the one that is waiting.
    sigprocmask(SIG_BLOCK, &only_term, NULL);
    raise(SIGTERM);
    set_action(SIGTERM, SIG_IGN);
    set_action(SIGTERM, count_term);
    sigprocmask(SIG_UNBLOCK, &only_term, NULL);
    if (term_seen != 1) { fail("an ignored pending signal came back"); }

    // SIGKILL and SIGSTOP cannot be blocked.
    sigset_t all;
    sigfillset(&all);
    if (sigprocmask(SIG_SETMASK, &all, NULL) != 0) { fail("block all"); }
    sigset_t got = current_mask();
    if (sigismember(&got, SIGKILL) || sigismember(&got, SIGSTOP)) { fail("SIGKILL blocked"); }
    if (!sigismember(&got, SIGINT) || !sigismember(&got, SIGCHLD)) { fail("block all bits"); }
    sigprocmask(SIG_SETMASK, &old, NULL);
    errno = 0;
    if (sigprocmask(99, &all, NULL) != -1 || errno != EINVAL) { fail("bad how"); }
    printf("signalprobe: sigprocmask holds signals back OK\n");

    // The default action waits for the mask too, and another process cannot cut in.
    set_action(SIGCHLD, SIG_DFL);
    child = fork();
    if (child < 0) { fail("fork"); }
    if (child == 0) {
        set_action(SIGTERM, SIG_DFL);
        sigprocmask(SIG_BLOCK, &only_term, NULL);
        if (!sleep_ms(400)) { _exit(2); }
        sigprocmask(SIG_UNBLOCK, &only_term, NULL);
        _exit(3);
    }
    sleep_ms(150);
    if (kill(child, SIGTERM) != 0) { fail("kill masked child"); }
    if (waitpid(child, NULL, WNOHANG) != 0) { fail("the mask did not protect the child"); }
    int status = 0;
    if (waitpid(child, &status, 0) != child) { fail("waitpid masked child"); }
    if (!WIFSIGNALED(status) || WTERMSIG(status) != SIGTERM) { fail("masked child status"); }

    // fork and exec keep the mask.
    child = fork();
    if (child < 0) { fail("fork"); }
    if (child == 0) {
        sigprocmask(SIG_BLOCK, &only_term, NULL);
        pid_t grandchild = fork();
        if (grandchild == 0) {
            char *argv[] = { (char *)self, "mask", NULL };
            execv(self, argv);
            _exit(4);
        }
        _exit(waitpid(grandchild, &status, 0) == grandchild ? WEXITSTATUS(status) : 5);
    }
    if (waitpid(child, &status, 0) != child) { fail("waitpid exec child"); }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) { fail("mask across fork and exec"); }
    printf("signalprobe: mask and default action, fork, exec OK\n");
}

static void check_sigsuspend(void) {
    sigset_t block;
    sigset_t old;
    sigemptyset(&block);
    sigaddset(&block, SIGTERM);
    sigaddset(&block, SIGCHLD);
    sigprocmask(SIG_BLOCK, &block, &old);

    // It sleeps through a SIGCHLD nobody handles, and ends with the caught signal of
    // another process. The mask is the old one afterwards.
    set_action(SIGTERM, count_term);
    set_action(SIGCHLD, SIG_DFL);
    term_seen = 0;
    pid_t quiet = child_after(50, 0);
    pid_t sender = child_after(300, SIGTERM);
    errno = 0;
    if (sigsuspend(&old) != -1 || errno != EINTR) { fail("sigsuspend result"); }
    if (term_seen != 1) { fail("sigsuspend returned without the signal"); }
    if ((current_mask() & block) != block) { fail("mask after sigsuspend"); }
    collect(quiet);
    collect(sender);

    // A signal that is already waiting ends it at once.
    raise(SIGTERM);
    if (term_seen != 1) { fail("blocked before sigsuspend"); }
    sigsuspend(&old);
    if (term_seen != 2) { fail("sigsuspend with a pending signal"); }
    set_action(SIGTERM, SIG_DFL);
    sigprocmask(SIG_SETMASK, &old, NULL);
    printf("signalprobe: sigsuspend OK\n");
}

// Many children that end at any moment. A process lives on CPU 0 like its children;
// only a thread can fork a child that ends on another CPU than its parent runs on.
static void *many_children(void *arg) {
    int rounds = *(const int *)arg;

    // The signal must not come before waitpid can find the child. A sleeping parent
    // would hardly notice, it wakes a tick later. One that keeps entering the kernel
    // takes the signal as soon as it is sent.
    set_action(SIGCHLD, reap_child);
    for (int i = 0; i < rounds; i++) {
        child_seen = 0;
        pid_t child = child_after(0, 0);
        while (child_seen == 0) { (void)getpid(); }
        if (child_reaped != child) { fail("SIGCHLD came before the child could be collected"); }
    }

    // What a shell's `wait` does. A lost signal would leave us asleep for good.
    set_action(SIGCHLD, count_child);
    sigset_t block;
    sigset_t old;
    sigemptyset(&block);
    sigaddset(&block, SIGCHLD);
    sigprocmask(SIG_BLOCK, &block, &old);
    if (sigismember(&old, SIGCHLD)) { fail("another thread's mask leaked"); }
    child_seen = 0;
    for (int i = 0; i < rounds; i++) {
        int before = child_seen;
        pid_t child = fork();
        if (child < 0) { fail("fork"); }
        if (child == 0) {
            for (volatile int spin = (i * 7919) % 60000; spin > 0; spin--) {}
            _exit(0);
        }
        while (child_seen == before) { sigsuspend(&old); }
        if (waitpid(-1, NULL, WNOHANG) != child) { fail("no child after SIGCHLD"); }
    }
    if (child_seen != rounds) { fail("one SIGCHLD per child"); }
    return NULL; // with SIGCHLD still blocked, in this thread only
}

static void check_many_children(void) {
    sigset_t before = current_mask();
    static const int thread_rounds = 60;
    for (int i = 0; i < 4; i++) { // threads take turns on the CPUs
        pthread_t thread;
        if (pthread_create(&thread, NULL, many_children, (void *)&thread_rounds) != 0) { fail("pthread_create"); }
        if (pthread_join(thread, NULL) != 0) { fail("pthread_join"); }
    }
    if (current_mask() != before) { fail("a thread changed the mask of the process"); }
    static const int main_rounds = 100;
    many_children((void *)&main_rounds);
    sigprocmask(SIG_SETMASK, &before, NULL);
    set_action(SIGCHLD, SIG_DFL);
    printf("signalprobe: no SIGCHLD lost or early OK\n");
}

static pid_t thread_child;

// Fork a child that lives `arg[0]` ms, and end this thread after `arg[1]` ms.
static void *fork_and_leave(void *arg) {
    const int *ms = arg;
    sigset_t block;
    sigemptyset(&block);
    sigaddset(&block, SIGCHLD);
    sigprocmask(SIG_BLOCK, &block, NULL); // so only the main thread can count it
    thread_child = child_after(ms[0], 0);
    sleep_ms(ms[1]);
    return NULL;
}

static void *ignore_and_catch_term(void *arg) {
    (void)arg;
    set_action(SIGTERM, SIG_IGN);
    set_action(SIGTERM, count_term);
    return NULL;
}

// Threads share their handlers, so ignoring a signal in one of them drops it where it
// is waiting in another.
static void check_shared_ignore(void) {
    sigset_t block;
    sigset_t old;
    sigemptyset(&block);
    sigaddset(&block, SIGTERM);
    set_action(SIGTERM, count_term);
    term_seen = 0;
    sigprocmask(SIG_BLOCK, &block, &old);
    if (kill(getpid(), SIGTERM) != 0) { fail("kill self SIGTERM"); }
    pthread_t thread;
    if (pthread_create(&thread, NULL, ignore_and_catch_term, NULL) != 0) { fail("pthread_create"); }
    if (pthread_join(thread, NULL) != 0) { fail("pthread_join"); }
    sigprocmask(SIG_SETMASK, &old, NULL);
    if (term_seen != 0) { fail("a signal ignored by another thread came back"); }
    set_action(SIGTERM, SIG_DFL);
    printf("signalprobe: threads share an ignored signal OK\n");
}

// The children of a thread belong to its process: once the thread is gone, the main
// thread hears about them and can collect them.
static void check_thread_children(void) {
    static const int times[2][2] = { { 200, 0 }, { 0, 200 } }; // either may end first
    set_action(SIGCHLD, count_child);
    for (int i = 0; i < 2; i++) {
        child_seen = 0;
        pthread_t thread;
        if (pthread_create(&thread, NULL, fork_and_leave, (void *)times[i]) != 0) { fail("pthread_create"); }
        if (pthread_join(thread, NULL) != 0) { fail("pthread_join"); }
        for (int n = 0; n < 100 && child_seen == 0; n++) { sleep_ms(20); }
        if (child_seen != 1) { fail("no SIGCHLD for the child of an ended thread"); }
        if (waitpid(thread_child, NULL, WNOHANG) != thread_child) { fail("the child of an ended thread is lost"); }
    }
    set_action(SIGCHLD, SIG_DFL);
    printf("signalprobe: child outlives its thread OK\n");
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "mask") == 0) { // run by check_mask
        sigset_t mask = current_mask();
        return sigismember(&mask, SIGTERM) && !sigismember(&mask, SIGCHLD) ? 0 : 6;
    }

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
    static const int fixed[] = { SIGKILL, SIGSTOP }; // can be neither caught nor ignored
    act.sa_handler = SIG_IGN;
    for (int i = 0; i < 2; i++) {
        errno = 0;
        if (sigaction(fixed[i], &act, NULL) != -1 || errno != EINVAL) { fail("sigaction SIGKILL/SIGSTOP"); }
    }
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

    check_sigchld();
    check_mask("/bin/signalprobe");
    check_sigsuspend();
    check_many_children();
    check_thread_children();
    check_shared_ignore();

    printf("SIGNALPROBE-OK\n");
    return 0;
}
