// pthreadprobe.c - C/newlib pthread compatibility proof.

#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
static pthread_once_t once;
static pthread_key_t worker_key;
static int once_count;
static int done_count;
static int counter;

static void init_once(void) {
    once_count++;
}

static void *worker(void *arg) {
    intptr_t id = (intptr_t)arg;
    if (pthread_once(&once, init_once) != 0) {
        return (void *)(intptr_t)-10;
    }
    if (pthread_setspecific(worker_key, arg) != 0) {
        return (void *)(intptr_t)-11;
    }
    for (int i = 0; i < 1000; i++) {
        int r = pthread_mutex_lock(&lock);
        if (r != 0) { return (void *)(intptr_t)-20; }
        counter++;
        r = pthread_mutex_unlock(&lock);
        if (r != 0) { return (void *)(intptr_t)-21; }
    }
    int r = pthread_mutex_lock(&lock);
    if (r != 0) { return (void *)(intptr_t)-30; }
    done_count++;
    r = pthread_cond_signal(&cond);
    if (r != 0) { return (void *)(intptr_t)-31; }
    r = pthread_mutex_unlock(&lock);
    if (r != 0) { return (void *)(intptr_t)-32; }
    void *specific = pthread_getspecific(worker_key);
    return specific == arg ? (void *)(id + 100) : (void *)(intptr_t)-40;
}

static pthread_t seen_self[2];
static pid_t seen_tid[2]; // kernel ids (getpid() in a thread); set after seen_self

static void *early(void *arg) {
    intptr_t id = (intptr_t)arg;
    seen_self[id & 1] = pthread_self();
    __atomic_store_n(&seen_tid[id & 1], getpid(), __ATOMIC_RELEASE);
    return (void *)id;
}

// A thread that exits before it is joined frees its kernel id, and a later thread
// gets that id. Both must keep their own handle and return value. Thread b is
// created again until it really has a's kernel id, which also proves a is gone.
static int check_exit_before_join(void) {
    const struct timespec pause = { 0, 10 * 1000 * 1000 };
    for (int round = 0; round < 6; round++) {
        intptr_t want_a = 200 + round * 2, want_b = want_a + 1;
        pthread_t a, b;
        void *ra = 0, *rb = 0;
        seen_tid[0] = 0;
        if (pthread_create(&a, 0, early, (void *)want_a) != 0) { return 1; }
        int reused = 0;
        for (int tries = 0; tries < 500 && !reused; tries++) {
            (void)nanosleep(&pause, 0);
            if (pthread_create(&b, 0, early, (void *)want_b) != 0) { return 2; }
            if (pthread_equal(a, b)) { return 3; }
            if (pthread_join(b, &rb) != 0 || (intptr_t)rb != want_b) { return 4; }
            if (!pthread_equal(seen_self[1], b)) { return 5; }
            pid_t tid_a = __atomic_load_n(&seen_tid[0], __ATOMIC_ACQUIRE);
            reused = tid_a != 0 && seen_tid[1] == tid_a;
        }
        if (!reused) { return 6; }
        if (!pthread_equal(seen_self[0], a)) { return 7; }
        if (round & 1) {
            if (pthread_detach(a) != 0) { return 8; }
        } else {
            if (pthread_join(a, &ra) != 0 || (intptr_t)ra != want_a) { return 9; }
        }
        if (pthread_join(a, 0) != ESRCH) { return 10; }
    }
    return 0;
}

int main(void) {
    pthread_attr_t attr;
    pthread_t t0, t1;
    void *r0 = 0;
    void *r1 = 0;

    if (pthread_key_create(&worker_key, 0) != 0) {
        printf("pthreadprobe: key create failed\n");
        return 1;
    }
    if (pthread_attr_init(&attr) != 0 ||
        pthread_attr_setstacksize(&attr, 32768) != 0 ||
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_JOINABLE) != 0) {
        printf("pthreadprobe: attr setup failed\n");
        return 1;
    }

    if (pthread_mutex_lock(&lock) != 0) {
        printf("pthreadprobe: initial lock failed\n");
        return 1;
    }
    int busy = pthread_mutex_trylock(&lock);
    if (busy != EBUSY) {
        printf("pthreadprobe: trylock expected EBUSY got %d\n", busy);
        return 1;
    }
    if (pthread_mutex_unlock(&lock) != 0) {
        printf("pthreadprobe: initial unlock failed\n");
        return 1;
    }
    printf("pthreadprobe: trylock busy OK\n");

    if (pthread_create(&t0, &attr, worker, (void *)(intptr_t)1) != 0 ||
        pthread_create(&t1, &attr, worker, (void *)(intptr_t)2) != 0) {
        printf("pthreadprobe: create failed\n");
        return 1;
    }
    if (pthread_equal(t0, t1) || pthread_equal(pthread_self(), t0)) {
        printf("pthreadprobe: pthread_equal/self failed\n");
        return 1;
    }

    if (pthread_mutex_lock(&lock) != 0) {
        printf("pthreadprobe: wait lock failed\n");
        return 1;
    }
    while (done_count < 2) {
        int r = pthread_cond_wait(&cond, &lock);
        if (r != 0) {
            printf("pthreadprobe: cond wait failed %d\n", r);
            return 1;
        }
    }
    if (pthread_mutex_unlock(&lock) != 0) {
        printf("pthreadprobe: wait unlock failed\n");
        return 1;
    }

    if (pthread_join(t0, &r0) != 0 || pthread_join(t1, &r1) != 0) {
        printf("pthreadprobe: join failed\n");
        return 1;
    }
    if ((intptr_t)r0 != 101 || (intptr_t)r1 != 102) {
        printf("pthreadprobe: return mismatch r0=%ld r1=%ld\n", (long)(intptr_t)r0, (long)(intptr_t)r1);
        return 1;
    }
    if (counter != 2000 || done_count != 2 || once_count != 1) {
        printf("pthreadprobe: counters bad counter=%d done=%d once=%d\n", counter, done_count, once_count);
        return 1;
    }
    if (pthread_key_delete(worker_key) != 0 ||
        pthread_attr_destroy(&attr) != 0 ||
        pthread_cond_destroy(&cond) != 0 ||
        pthread_mutex_destroy(&lock) != 0) {
        printf("pthreadprobe: cleanup failed\n");
        return 1;
    }

    int reuse = check_exit_before_join();
    if (reuse != 0) {
        printf("pthreadprobe: exit before join failed, step %d\n", reuse);
        return 1;
    }
    printf("pthreadprobe: exit before join OK\n");

    printf("pthreadprobe: once=%d\n", once_count);
    printf("pthreadprobe: worker returns=%ld,%ld\n", (long)(intptr_t)r0, (long)(intptr_t)r1);
    printf("pthreadprobe: counter=%d\n", counter);
    printf("PTHREADPROBE-OK\n");
    return 0;
}
