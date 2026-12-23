// SPDX-License-Identifier: Apache-2.0
// ptysigprobe.c — HC36 PTY job-control SIGINT self-test (C/newlib).
//
// Written in C rather than Embedded Swift because it needs newlib's working
// sigaction + sigreturn trampoline (proven by signalprobe.c); the Swift userland
// bridge has no signal-handler machinery yet. openpty() and the new
// pty_set_foreground() syscall are issued via a small raw `svc #0` helper.
//
// Each test allocates a PTY pair, forks a child that adopts the slave as its
// controlling terminal (stdin) and is named the PTY's foreground process, then
// the parent writes Ctrl-C (0x03) to the master and asserts the child observed
// SIGINT:
//   1) default disposition  -> child is terminated with WTERMSIG == SIGINT,
//      and the "^C" echo appears on the master-readable side;
//   2) installed handler     -> the handler runs, read() returns EINTR, and the
//      child exits 42;
//   3) interrupted sleep     -> nanosleep and sleep end early and report the time
//      that was left;
//   4) handler left with longjmp -> the next Ctrl-C still arrives, even if the
//      child has gone deeper into its stack than where the first one caught it.
// Prints one "ptysigprobe: ... OK" line per check and a final "PTYSIGPROBE-OK";
// tests/ptysig_test.sh asserts on these markers.

#include <errno.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define SYS_OPENPTY            84
#define SYS_PTY_SET_FOREGROUND 85

static long sys3(long n, long a0, long a1, long a2) {
    register long x8 __asm__("x8") = n;
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2) : "memory");
    return x0;
}

static void fail(const char *msg) {
    printf("ptysigprobe: FAIL: %s errno=%d\n", msg, errno);
    fflush(stdout);
    _exit(1);
}

static void tiny_sleep(void) {
    struct timespec ts;
    ts.tv_sec = 0;
    ts.tv_nsec = 80000000; // 80ms — let the child reach its blocking read()
    nanosleep(&ts, NULL);
}

static volatile sig_atomic_t handler_seen = 0;
static void on_sigint(int sig) { if (sig == SIGINT) { handler_seen++; } }

static jmp_buf handler_exit;
static void leaving_handler(int sig) { (void)sig; longjmp(handler_exit, 1); }

static void handle_sigint(void (*handler)(int)) {
    struct sigaction act;
    memset(&act, 0, sizeof(act));
    act.sa_handler = handler;
    if (sigaction(SIGINT, &act, NULL) != 0) { _exit(44); }
}

// What the child does until Ctrl-C arrives. Exit code 42 means success.

static void child_reads(void) {
    char buf[8];
    long n = read(0, buf, sizeof(buf));
    // With a handler installed, the interrupted read returns EINTR and we
    // report whether the handler actually ran. Without a handler the default
    // action terminates us before read() ever returns.
    _exit(n < 0 && handler_seen ? 42 : 45);
}

static void child_reads_with_handler(void) {
    handle_sigint(on_sigint);
    child_reads();
}

static void child_sleeps(void) {
    handle_sigint(on_sigint);
    struct timespec want = { 3, 0 }, rem = { 0, 0 };
    if (nanosleep(&want, &rem) != -1 || errno != EINTR) { _exit(46); }
    if (rem.tv_sec < 1 || rem.tv_sec > 2) { _exit(47); }
    if (sleep(3) == 0) { _exit(48); }
    _exit(handler_seen == 2 ? 42 : 45);
}

static __attribute__((noinline)) int deep_sleep_interrupted(void) {
    volatile char pad[16384];
    struct timespec ts = { 3, 0 };
    pad[0] = pad[sizeof(pad) - 1] = 1;
    return nanosleep(&ts, NULL) == -1 && errno == EINTR && pad[0] == 1;
}

static void child_leaves_handler(void) {
    handle_sigint(leaving_handler);
    if (setjmp(handler_exit) == 0) {
        struct timespec ts = { 3, 0 };
        nanosleep(&ts, NULL);
        _exit(46); // the handler never ran
    }
    handle_sigint(on_sigint);
    _exit(deep_sleep_interrupted() && handler_seen == 1 ? 42 : 47);
}

// Fork a child running `body` on the PTY slave, press Ctrl-C on the master
// `presses` times, and return the child's wait status via *status.
static int run_case(void (*body)(void), int presses, int *status) {
    int m = -1, s = -1;
    if (sys3(SYS_OPENPTY, (long)&m, (long)&s, 0) != 0 || m < 0 || s < 0) {
        fail("openpty");
    }

    pid_t child = fork();
    if (child < 0) { fail("fork"); }
    if (child == 0) {
        // Child: become the controlling-tty reader on the slave end.
        close(m);
        if (dup2(s, 0) < 0) { _exit(43); }
        body();
        _exit(49);
    }

    // Parent: name the child the PTY's foreground process, then interrupt it.
    if (sys3(SYS_PTY_SET_FOREGROUND, m, child, 0) != 0) { fail("pty_set_foreground"); }
    for (int i = 0; i < presses; i++) {
        tiny_sleep();
        char ctrlc = 0x03;
        if (write(m, &ctrlc, 1) != 1) { fail("write Ctrl-C"); }

        // The "^C" echo is queued synchronously on the master-readable side.
        char echo[4];
        long e = read(m, echo, sizeof(echo));
        if (e < 2 || echo[0] != '^' || echo[1] != 'C') { fail("missing ^C echo"); }
    }

    if (waitpid(child, status, 0) != child) { fail("waitpid"); }
    close(m);
    close(s);
    return 0;
}

int main(void) {
    int status = 0;

    // 1) Default disposition: Ctrl-C terminates the foreground child with SIGINT.
    run_case(child_reads, 1, &status);
    if (!WIFSIGNALED(status) || WTERMSIG(status) != SIGINT) {
        fail("default-terminate status");
    }
    printf("ptysigprobe: default terminate OK\n");

    // 2) Installed handler: Ctrl-C runs the handler; read() returns EINTR.
    run_case(child_reads_with_handler, 1, &status);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 42) {
        fail("handler delivery status");
    }
    printf("ptysigprobe: handler delivered OK\n");

    // 3) A handler that returns ends a sleep early, and the rest is reported.
    run_case(child_sleeps, 2, &status);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 42) {
        printf("ptysigprobe: sleep status %d\n", status);
        fail("interrupted sleep");
    }
    printf("ptysigprobe: interrupted sleep OK\n");

    // 4) A handler left with longjmp is over.
    run_case(child_leaves_handler, 2, &status);
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 42) {
        printf("ptysigprobe: longjmp status %d\n", status);
        fail("Ctrl-C after longjmp");
    }
    printf("ptysigprobe: Ctrl-C after longjmp OK\n");

    printf("PTYSIGPROBE-OK\n");
    fflush(stdout);
    return 0;
}
