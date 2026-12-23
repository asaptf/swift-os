// heap.c — kernel heap and Swift allocation hooks.
//
// The exported swift_* names are runtime ABI hooks, so keep them in C rather
// than declaring reserved Swift runtime symbols from Swift code.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "../arch/aarch64/io.h"

void *memset(void *dst, int value, size_t count);

extern uint8_t __heap_start[];
extern uint8_t __heap_end[];

static uintptr_t heap_cursor;
static uintptr_t heap_limit;
static bool heap_initialized;
static uint64_t heap_lock_word;
static uint64_t heap_lock_acquire_count;
static uint64_t heap_lock_contention_count;

uintptr_t __stack_chk_guard = 0x21534654534f5357ULL;

// ---- block layout ----------------------------------------------------------
//
// Blocks come from the cursor and go back to a free list of their size class, so
// memory a long-running system allocates per exec, per connection or per lookup
// is reused. Classes are 16 bytes apart up to 128, then four per doubling: a
// block is at most a quarter larger than asked. Blocks are never split or merged,
// so each class keeps what its own peak needed.
//
// The 16-byte header sits right before the pointer the caller gets.
#define HEAP_LIVE 0x4C495645u  // "LIVE"
#define HEAP_FREED 0x46524545u // "FREE"
#define HEAP_CLASSES 96

struct heap_header {
    uint32_t state;
    uint32_t size_class;
    uintptr_t link; // live: start of the block; free: next free block
};

_Static_assert(sizeof(struct heap_header) == 16, "header keeps 16-byte alignment");

static struct heap_header *heap_free_blocks[HEAP_CLASSES];
static uintptr_t heap_live_bytes;

static uintptr_t align_up(uintptr_t value, uintptr_t alignment) {
    return (value + alignment - 1) & ~(alignment - 1);
}

static uint64_t heap_lock(void) {
    uint64_t daif = irq_save();
    bool contended = false;
    for (;;) {
        uint64_t expected = 0;
        if (smp_atomic_compare_exchange_u64(&heap_lock_word, &expected, 1)) {
            if (contended) {
                smp_atomic_fetch_add_u64(&heap_lock_contention_count, 1);
            }
            smp_atomic_fetch_add_u64(&heap_lock_acquire_count, 1);
            smp_dmb_ish();
            return daif;
        }
        contended = true;
        smp_dmb_ishld();
    }
}

static void heap_unlock(uint64_t daif) {
    smp_dmb_ish();
    smp_atomic_store_u64(&heap_lock_word, 0);
    irq_restore(daif);
}

static void heap_init_unlocked(void) {
    heap_cursor = (uintptr_t)__heap_start;
    heap_limit = (uintptr_t)__heap_end;
    heap_initialized = true;
}

void swiftos_heap_init(void) {
    uint64_t daif = heap_lock();
    if (!heap_initialized) {
        heap_init_unlocked();
    }
    heap_unlock(daif);
}

uintptr_t swiftos_kernel_heap_used_bytes(void) {
    uint64_t daif = heap_lock();
    if (!heap_initialized) {
        heap_unlock(daif);
        return 0;
    }
    uintptr_t used = heap_live_bytes;
    heap_unlock(daif);
    return used;
}

// Round `bytes` (at least 17) up to its class size and return the class.
static uint32_t heap_size_class(uintptr_t bytes, uintptr_t *block_bytes) {
    if (bytes <= 128) {
        *block_bytes = align_up(bytes, 16);
        return (uint32_t)(*block_bytes / 16);
    }
    uint32_t top = 63 - (uint32_t)__builtin_clzll(bytes - 1);
    uint32_t shift = top - 2;
    *block_bytes = align_up(bytes, (uintptr_t)1 << shift);
    return 8 + (top - 7) * 4 + (uint32_t)(*block_bytes >> shift) - 4;
}

static uintptr_t heap_class_bytes(uint32_t size_class) {
    if (size_class <= 8) {
        return (uintptr_t)size_class * 16;
    }
    uint32_t step = size_class - 9;
    return (uintptr_t)(5 + step % 4) << (5 + step / 4);
}

static void *heap_alloc(uintptr_t byte_count, uintptr_t alignment, bool zero) {
    if (byte_count > (uintptr_t)__heap_end - (uintptr_t)__heap_start ||
        alignment > (uintptr_t)__heap_end - (uintptr_t)__heap_start) {
        return NULL;
    }
    uintptr_t slack = alignment > 16 ? alignment : 0;
    uintptr_t payload = byte_count < 16 ? 16 : byte_count;
    uintptr_t block_bytes;
    uint32_t size_class =
        heap_size_class(sizeof(struct heap_header) + payload + slack, &block_bytes);

    uint64_t daif = heap_lock();
    if (!heap_initialized) {
        heap_init_unlocked();
    }

    uintptr_t start;
    struct heap_header *reused = heap_free_blocks[size_class];
    if (reused != NULL) {
        heap_free_blocks[size_class] = (struct heap_header *)reused->link;
        start = (uintptr_t)reused;
    } else {
        start = align_up(heap_cursor, 16);
        if (start > heap_limit || block_bytes > heap_limit - start) {
            heap_unlock(daif);
            return NULL;
        }
        heap_cursor = start + block_bytes;
    }

    uintptr_t result = start + sizeof(struct heap_header);
    if (slack != 0) {
        result = align_up(result, alignment);
    }
    struct heap_header *header = (struct heap_header *)result - 1;
    header->state = HEAP_LIVE;
    header->size_class = size_class;
    header->link = start;
    heap_live_bytes += block_bytes;
    heap_unlock(daif);

    if (zero && reused != NULL) {
        memset((void *)result, 0, byte_count);
    }
    return (void *)result;
}

// Fresh heap memory reads as zero and callers grew used to it, so a reused block
// is cleared before it is handed out again.
void *swiftos_kernel_alloc(uintptr_t byte_count, uintptr_t alignment) {
    return heap_alloc(byte_count, alignment, true);
}

// Give a block back. Pointers outside the heap are ignored: the Swift runtime
// may release storage the compiler placed statically.
void swiftos_kernel_free(void *ptr) {
    uintptr_t address = (uintptr_t)ptr;
    if (address < (uintptr_t)__heap_start + sizeof(struct heap_header) ||
        address >= (uintptr_t)__heap_end) {
        return;
    }
    struct heap_header *header = (struct heap_header *)address - 1;

    uint64_t daif = heap_lock();
    if ((address & 15) != 0 || header->state != HEAP_LIVE ||
        header->size_class >= HEAP_CLASSES || header->link > (uintptr_t)header) {
        heap_unlock(daif);
        swiftos_kernel_heap_panic(1, address);
    }
    uint32_t size_class = header->size_class;
    struct heap_header *block = (struct heap_header *)header->link;
    header->state = HEAP_FREED;
    block->state = HEAP_FREED;
    block->size_class = size_class;
    block->link = (uintptr_t)heap_free_blocks[size_class];
    heap_free_blocks[size_class] = block;
    heap_live_bytes -= heap_class_bytes(size_class);
    heap_unlock(daif);
}

uint64_t swiftos_heap_lock_acquire_count(void) {
    return smp_atomic_load_u64(&heap_lock_acquire_count);
}

uint64_t swiftos_heap_lock_contention_count(void) {
    return smp_atomic_load_u64(&heap_lock_contention_count);
}

bool swiftos_heap_lock_boundary_self_test(void) {
    if (smp_atomic_load_u64(&heap_lock_word) != 0 ||
        swiftos_heap_lock_acquire_count() == 0) {
        return false;
    }

    uint64_t daif = heap_lock();
    bool ok = heap_initialized &&
              heap_limit == (uintptr_t)__heap_end &&
              heap_cursor >= (uintptr_t)__heap_start &&
              heap_cursor <= heap_limit;
    heap_unlock(daif);
    return ok && smp_atomic_load_u64(&heap_lock_word) == 0;
}

bool swiftos_heap_s4c_self_test(void) {
    uintptr_t before = swiftos_kernel_heap_used_bytes();
    void *a = swiftos_kernel_alloc(24, 16);
    void *b = swiftos_kernel_alloc(24, 64);
    uintptr_t after = swiftos_kernel_heap_used_bytes();
    if (a == NULL || b == NULL) {
        return false;
    }
    if (((uintptr_t)a & 15) != 0 || ((uintptr_t)b & 63) != 0) {
        return false;
    }
    if (after <= before) {
        return false;
    }

    // A freed block comes back for the next request of its size, cleared, and
    // the heap ends where it started.
    *(uint64_t *)a = UINT64_MAX;
    swiftos_kernel_free(a);
    uint64_t *again = swiftos_kernel_alloc(24, 16);
    if (again != a || *again != 0) {
        return false;
    }
    swiftos_kernel_free(again);
    swiftos_kernel_free(b);
    for (uintptr_t size = 1; size < 70000; size += size / 3 + 1) {
        uintptr_t block_bytes;
        uint32_t size_class = heap_size_class(size + 16, &block_bytes);
        if (size_class >= HEAP_CLASSES || block_bytes < size + 16 ||
            heap_class_bytes(size_class) != block_bytes) {
            return false;
        }
    }
    return swiftos_kernel_heap_used_bytes() == before &&
           swiftos_heap_lock_boundary_self_test();
}

void *swift_slowAlloc(uintptr_t byte_count, uintptr_t align_mask) {
    uintptr_t alignment = align_mask == UINTPTR_MAX ? 16 : align_mask + 1;
    void *ptr = heap_alloc(byte_count, alignment, false);
    if (ptr == NULL) {
        swiftos_kernel_heap_panic(0, byte_count);
    }
    return ptr;
}

void swift_slowDealloc(void *ptr, uintptr_t byte_count, uintptr_t align_mask) {
    (void)byte_count;
    (void)align_mask;
    swiftos_kernel_free(ptr);
}

int posix_memalign(void **memptr, size_t alignment, size_t size) {
    void *ptr = heap_alloc((uintptr_t)size, (uintptr_t)alignment, false);
    if (ptr == NULL) {
        // The Swift runtime cannot recover from this: it would trap without a word.
        swiftos_kernel_heap_panic(0, (uintptr_t)size);
    }
    *memptr = ptr;
    return 0;
}

void free(void *ptr) {
    swiftos_kernel_free(ptr);
}

void __stack_chk_fail(void) {
    swiftos_kernel_stack_smashed();
}

bool swift_stdlib_isStackAllocationSafe(uintptr_t byte_count, uintptr_t alignment) {
    (void)byte_count;
    (void)alignment;
    return true;
}
