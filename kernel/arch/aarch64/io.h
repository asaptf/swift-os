// io.h — volatile MMIO accessors, exposed to Swift via a bridging header.
//
// Embedded Swift has no `volatile`, and the optimizer is free to drop or
// reorder plain pointer stores. Memory-mapped device registers must use
// volatile access, so we route every MMIO read/write through these C
// inlines. Importing this header makes them callable from Swift at zero cost.

#ifndef SWIFT_OS_IO_H
#define SWIFT_OS_IO_H

#include <stdbool.h>
#include <stdint.h>

extern uint8_t __heap_start[];
extern uint8_t __heap_end[];
extern uint8_t __image_end[];

void swiftos_heap_init(void);
uintptr_t swiftos_kernel_heap_used_bytes(void);
void *swiftos_kernel_alloc(uintptr_t byte_count, uintptr_t alignment);
void swiftos_kernel_free(void *ptr);
_Noreturn void swiftos_kernel_heap_panic(uint32_t bad_free, uintptr_t detail);
_Noreturn void swiftos_kernel_stack_smashed(void);
uint64_t swiftos_heap_lock_acquire_count(void);
uint64_t swiftos_heap_lock_contention_count(void);
bool swiftos_heap_lock_boundary_self_test(void);
bool swiftos_heap_s4c_self_test(void);

// Physical memory manager (implemented in Swift, kernel/mm/pmm.swift).
// Frames are 4 KiB. Allocation returns a physical address, or 0 on failure
// (frame 0 never lies inside the managed region, so 0 is a safe sentinel).
void pmm_init(void);
uintptr_t pmm_alloc_page(void);
uintptr_t pmm_alloc_page_high(void);
uintptr_t pmm_alloc_pages(long count);
void pmm_free_page(uintptr_t addr);
void pmm_frame_ref(uintptr_t addr);
bool pmm_frame_unref(uintptr_t addr);
void pmm_frame_release(uintptr_t addr);
long pmm_frame_refcount(uintptr_t addr);
long pmm_free_count(void);
long pmm_total_count(void); // total managed frames (for /bin/top memory stats)

// Framebuffer text console (kernel/drivers/fb.c). The loader passes a GOP
// framebuffer; fb_init(0,...) leaves it disabled (serial-only, e.g. QEMU
// -nographic). uartPutc mirrors output through fb_putc.
void fb_init(uint64_t base, uint32_t width, uint32_t height, uint32_t stride_px);
void fb_putc(uint8_t c);
void fb_cursor_blink(void); // blink the on-screen text cursor (timer-driven)
int fb_available(void);
uint64_t fb_phys_base(void);
uint64_t fb_phys_size(void);

// The virtio-input keyboard and virtio-blk block device are now Swift drivers
// (kernel/drivers/virtio_input.swift, virtio_blk.swift). Called only from Swift,
// they need no bridging declaration here; like virtio_net.swift they use this
// header solely for MMIO and cache maintenance.

void mmu_init_identity_map(void);
void mmu_map_high_ram_window(uint64_t blocks);
void mmu_configure_translation(void);
void mmu_enable_sctlr(void);
void mmu_enable(void);
int mmu_is_enabled(void);
int vm_map_page(uintptr_t va, uintptr_t pa, uint32_t attr_index);
int vm_map_user_code_page(uintptr_t va, uintptr_t pa);
int vm_map_user_data_page(uintptr_t va, uintptr_t pa);
int vm_unmap_page(uintptr_t va);
uintptr_t vm_translate(uintptr_t va);

// Per-process address spaces. A TTBR0 value is the physical address of the L0
// table; every address space identity-maps the kernel/device 1 GiB blocks so
// kernel code keeps running with any process's tables installed.
uintptr_t mmu_kernel_ttbr0(void);
uintptr_t address_space_create(void);
int address_space_map(uintptr_t ttbr0, uintptr_t va, uintptr_t pa, int perm);
void address_space_switch(uintptr_t ttbr0);
uintptr_t address_space_translate(uintptr_t ttbr0, uintptr_t va);
uintptr_t address_space_clone(uintptr_t parent); // COW fork clone
void address_space_destroy(uintptr_t ttbr0);     // free a process's frames on teardown

// Track B: mmap/munmap/mprotect over the EL0 half of an address space. The
// caller (process.swift) owns the VA cursor + page accounting and passes an
// aligned base VA and a page count; these do the frame work and TLB flush.
// `prot` is a PROT_* bitmask (NONE=0, READ=1, WRITE=2, EXEC=4). W^X
// (WRITE|EXEC) is rejected. PROT_NONE reservations/decommit are handled in
// process.swift before calling these leaf-mapping helpers.
int address_space_mmap(uintptr_t ttbr0, uintptr_t va, uintptr_t page_count, int prot);
int address_space_munmap(uintptr_t ttbr0, uintptr_t va, uintptr_t page_count);
int address_space_mprotect(uintptr_t ttbr0, uintptr_t va, uintptr_t page_count, int prot);

void user_program_install(void *code_dst, void *data_dst);
void enter_el0(uintptr_t entry, uintptr_t stack_top);

// Kernel thread context switch (kernel/arch/aarch64/switch.S).
void cpu_switch_context(void *prev, void *next);
uintptr_t thread_trampoline_addr(void);
void thread_exit(void); // provided by kernel/sched/scheduler.swift
uintptr_t fork_child_return_addr(void); // exceptions.S — first run of a forked child

// Copies that stop at a user page they cannot access (user_copy.S). They return the
// number of bytes left. Only kernel/user/user_access.swift should call them.
uintptr_t user_copy_in(void *dst, uintptr_t user_src, uintptr_t count);
uintptr_t user_copy_out(uintptr_t user_dst, const void *src, uintptr_t count);

// EL0 entry trampoline (user_entry.S). The ELF64 loader and the initial-stack
// builder are now Swift (kernel/user/elf.swift, ustack.swift), called only from
// Swift, so they need no bridging declaration here.
uintptr_t user_thread_launch_addr(void);
// rt-a: EL0 thread first-run trampoline, entry(arg) — see user_entry.S.
uintptr_t user_thread_launch_arg_addr(void);

// Userland programs (busybox + demos) are no longer embedded in the kernel
// image (M11d). They live in the packed base image on disk and are loaded via
// the VFS (vfsDiskImageExtent) + virtioBlkReadRange — see kernel/user/exec.swift.

enum {
    VM_ATTR_NORMAL = 0,
    VM_ATTR_DEVICE = 1
};

enum {
    VM_PERM_KERNEL_RW = 0, // EL1 read/write, no EL0 access, executable.
    VM_PERM_USER_CODE = 1, // EL0 read/execute, EL1 no-execute.
    VM_PERM_USER_DATA = 2  // EL0 read/write, execute-never.
};

static inline void mmio_write32(uintptr_t addr, uint32_t value) {
    *(volatile uint32_t *)addr = value;
}

static inline uint32_t mmio_read32(uintptr_t addr) {
    return *(volatile uint32_t *)addr;
}

// 8/16/64-bit MMIO accessors. The GICv2/virtio-mmio paths only ever needed 32-bit
// access; PCIe config space (H2) and the virtio-pci common-config structure have
// byte/halfword/quadword fields (device_status u8, queue_size/select u16,
// queue_desc/driver/device u64), so the virtio-pci transport needs these widths.
static inline void mmio_write8(uintptr_t addr, uint8_t value) {
    *(volatile uint8_t *)addr = value;
}
static inline uint8_t mmio_read8(uintptr_t addr) {
    return *(volatile uint8_t *)addr;
}
static inline void mmio_write16(uintptr_t addr, uint16_t value) {
    *(volatile uint16_t *)addr = value;
}
static inline uint16_t mmio_read16(uintptr_t addr) {
    return *(volatile uint16_t *)addr;
}
static inline void mmio_write64(uintptr_t addr, uint64_t value) {
    *(volatile uint64_t *)addr = value;
}
static inline uint64_t mmio_read64(uintptr_t addr) {
    return *(volatile uint64_t *)addr;
}

// Cache maintenance for DMA. A Swift driver (kernel/drivers/virtio_net.swift)
// cleans (writes back) the cache lines a device reads and invalidates the lines
// a device writes, around each DMA. No-ops under TCG, real work under a caching
// accelerator — same discipline as the inline asm in virtio_blk.c.
static inline void dc_cvac(uintptr_t addr) {
    __asm__ volatile("dc cvac, %0" :: "r"(addr) : "memory");
}
static inline void dc_ivac(uintptr_t addr) {
    __asm__ volatile("dc ivac, %0" :: "r"(addr) : "memory");
}
static inline void dsb_sy(void) {
    __asm__ volatile("dsb sy" ::: "memory");
}

// S0b: SMP memory-order primitives exposed to Swift. The first users are
// self-tests and future PMM/VFS synchronization; no secondary CPU is released
// yet. Keep these as tiny C inlines so Embedded Swift does not need inline asm.
static inline void smp_dmb_ish(void) {
    __asm__ volatile("dmb ish" ::: "memory");
}
static inline void smp_dmb_ishld(void) {
    __asm__ volatile("dmb ishld" ::: "memory");
}
static inline void smp_dmb_ishst(void) {
    __asm__ volatile("dmb ishst" ::: "memory");
}
static inline uint64_t smp_atomic_load_u64(uint64_t *ptr) {
    return __atomic_load_n(ptr, __ATOMIC_ACQUIRE);
}
static inline void smp_atomic_store_u64(uint64_t *ptr, uint64_t value) {
    __atomic_store_n(ptr, value, __ATOMIC_RELEASE);
}
static inline uint64_t smp_atomic_fetch_add_u64(uint64_t *ptr, uint64_t value) {
    return __atomic_fetch_add(ptr, value, __ATOMIC_ACQ_REL);
}
static inline bool smp_atomic_compare_exchange_u64(uint64_t *ptr,
                                                   uint64_t *expected,
                                                   uint64_t desired) {
    return __atomic_compare_exchange_n(ptr, expected, desired, false,
                                       __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

// S1: secondary CPUs can either poll per-CPU mailbox slots in boot.S (eager
// QEMU `-kernel` starts) or enter through PSCI CPU_ON. The mailbox table lives
// in .data so pre-BSS parked CPUs can read it; CPU0 publishes entry/stack data
// with a release-store once the kernel translation regime is ready.
enum {
    SMP_SECONDARY_MAILBOX_COUNT = 8,
    SMP_SECONDARY_MAILBOX_STRIDE = 64,
    SMP_SECONDARY_STACK_SIZE = 32768
};

typedef struct {
    uint64_t release_flag;
    uint64_t entry;
    uint64_t stack_top;
    uint64_t argument;
    uint64_t reserved0;
    uint64_t reserved1;
    uint64_t reserved2;
    uint64_t reserved3;
} SMPSecondaryMailbox;

extern SMPSecondaryMailbox smp_secondary_mailboxes[SMP_SECONDARY_MAILBOX_COUNT];
extern uint8_t smp_secondary_stacks[SMP_SECONDARY_MAILBOX_COUNT][SMP_SECONDARY_STACK_SIZE];
void smp_secondary_entry(void);

static inline uint64_t smp_secondary_mailbox_count(void) {
    return SMP_SECONDARY_MAILBOX_COUNT;
}
static inline uint64_t smp_secondary_mailbox_stride(void) {
    return sizeof(SMPSecondaryMailbox);
}
static inline uintptr_t smp_secondary_mailbox_base(void) {
    return (uintptr_t)smp_secondary_mailboxes;
}
static inline uint64_t smp_secondary_release_flag_load(uint32_t cpu) {
    if (cpu >= SMP_SECONDARY_MAILBOX_COUNT) {
        return UINT64_MAX;
    }
    return __atomic_load_n(&smp_secondary_mailboxes[cpu].release_flag, __ATOMIC_ACQUIRE);
}
static inline uint64_t smp_secondary_release_entry_load(uint32_t cpu) {
    if (cpu >= SMP_SECONDARY_MAILBOX_COUNT) {
        return UINT64_MAX;
    }
    return __atomic_load_n(&smp_secondary_mailboxes[cpu].entry, __ATOMIC_ACQUIRE);
}
static inline uint64_t smp_secondary_release_stack_load(uint32_t cpu) {
    if (cpu >= SMP_SECONDARY_MAILBOX_COUNT) {
        return UINT64_MAX;
    }
    return __atomic_load_n(&smp_secondary_mailboxes[cpu].stack_top, __ATOMIC_ACQUIRE);
}
static inline uint64_t smp_secondary_release_argument_load(uint32_t cpu) {
    if (cpu >= SMP_SECONDARY_MAILBOX_COUNT) {
        return UINT64_MAX;
    }
    return __atomic_load_n(&smp_secondary_mailboxes[cpu].argument, __ATOMIC_ACQUIRE);
}
static inline uintptr_t smp_secondary_stack_top(uint32_t cpu) {
    if (cpu >= SMP_SECONDARY_MAILBOX_COUNT) {
        return 0;
    }
    return (uintptr_t)&smp_secondary_stacks[cpu][SMP_SECONDARY_STACK_SIZE];
}
static inline uintptr_t smp_secondary_entry_addr(void) {
    return (uintptr_t)smp_secondary_entry;
}
static inline void smp_secondary_prepare_release(uint32_t cpu,
                                                 uintptr_t entry,
                                                 uintptr_t stack_top,
                                                 uintptr_t argument) {
    if (cpu >= SMP_SECONDARY_MAILBOX_COUNT) {
        return;
    }
    __atomic_store_n(&smp_secondary_mailboxes[cpu].entry, entry, __ATOMIC_RELAXED);
    __atomic_store_n(&smp_secondary_mailboxes[cpu].stack_top, stack_top, __ATOMIC_RELAXED);
    __atomic_store_n(&smp_secondary_mailboxes[cpu].argument, argument, __ATOMIC_RELAXED);
    __atomic_store_n(&smp_secondary_mailboxes[cpu].release_flag, 1, __ATOMIC_RELEASE);
}

static inline void cpu_sev(void) {
    __asm__ volatile("sev" ::: "memory");
}

static inline int64_t psci_cpu_on_hvc(uint64_t function_id,
                                      uint64_t target_cpu,
                                      uint64_t entry,
                                      uint64_t context_id) {
    register uint64_t x0 __asm__("x0") = function_id;
    register uint64_t x1 __asm__("x1") = target_cpu;
    register uint64_t x2 __asm__("x2") = entry;
    register uint64_t x3 __asm__("x3") = context_id;
    __asm__ volatile("hvc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x3) : "memory");
    return (int64_t)x0;
}

static inline int64_t psci_cpu_on_smc(uint64_t function_id,
                                      uint64_t target_cpu,
                                      uint64_t entry,
                                      uint64_t context_id) {
    register uint64_t x0 __asm__("x0") = function_id;
    register uint64_t x1 __asm__("x1") = target_cpu;
    register uint64_t x2 __asm__("x2") = entry;
    register uint64_t x3 __asm__("x3") = context_id;
    __asm__ volatile("smc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x3) : "memory");
    return (int64_t)x0;
}

// Single-argument PSCI calls for SYSTEM_OFF/SYSTEM_RESET (kernel/power/power.swift).
// These never return on success (the platform powers off or resets); a negative
// PSCI error in x0 means the firmware refused the call, so the caller falls back
// to halting. QEMU virt routes PSCI through HVC (no EL3 monitor).
static inline int64_t psci_call0_hvc(uint64_t function_id) {
    register uint64_t x0 __asm__("x0") = function_id;
    __asm__ volatile("hvc #0" : "+r"(x0) :: "memory");
    return (int64_t)x0;
}

static inline int64_t psci_call0_smc(uint64_t function_id) {
    register uint64_t x0 __asm__("x0") = function_id;
    __asm__ volatile("smc #0" : "+r"(x0) :: "memory");
    return (int64_t)x0;
}

// --- C2: low-level barriers/TLB/TTBR0 bridges for the Swift VM port ---------
// kernel/mm/vm.swift (the per-process address-space half) drives stage-1 page
// tables but cannot emit `isb`/`tlbi`/`msr ttbr0_el1` directly in Embedded
// Swift, so it routes them through these inlines. tlbi_va/tlbi_all bundle the
// dsb;isb completion barriers, matching the originals in vm_early.c so the port
// is bit-exact.
static inline void isb(void) {
    __asm__ volatile("isb" ::: "memory");
}
static inline void tlbi_all(void) {
    __asm__ volatile("tlbi vmalle1" ::: "memory");
    dsb_sy();
    isb();
}
static inline void tlbi_va(uintptr_t va) {
    uintptr_t operand = va >> 12;
    __asm__ volatile("tlbi vae1, %0" :: "r"(operand) : "memory");
    dsb_sy();
    isb();
}
// The same for every CPU at once (Inner Shareable). The hardware delivers it, also to a
// CPU that runs with interrupts masked, and the dsb returns once all of them are done.
static inline void tlbi_all_cpus(void) {
    __asm__ volatile("tlbi vmalle1is" ::: "memory");
    dsb_sy();
    isb();
}
static inline void tlbi_va_all_cpus(uintptr_t va) {
    uintptr_t operand = va >> 12;
    __asm__ volatile("tlbi vae1is, %0" :: "r"(operand) : "memory");
    dsb_sy();
    isb();
}
static inline void write_ttbr0_el1(uint64_t value) {
    __asm__ volatile("msr ttbr0_el1, %0" :: "r"(value) : "memory");
}
// Kernel L0 table base (the identity map built by mmu_init_identity_map in
// vm_early.c). vm.swift returns it from mmu_kernel_ttbr0() and compares against
// it in address_space_destroy.
extern uint64_t l0_table[];
static inline uintptr_t vm_kernel_l0_table(void) {
    return (uintptr_t)l0_table;
}

static inline uintptr_t swiftos_heap_start(void) {
    return (uintptr_t)__heap_start;
}

static inline uintptr_t swiftos_heap_end(void) {
    return (uintptr_t)__heap_end;
}

static inline uintptr_t swiftos_image_end(void) {
    return (uintptr_t)__image_end;
}

static inline uint64_t read_esr_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, esr_el1" : "=r"(value));
    return value;
}

static inline uint64_t read_elr_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, elr_el1" : "=r"(value));
    return value;
}

static inline uint64_t read_spsr_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, spsr_el1" : "=r"(value));
    return value;
}

static inline uint64_t read_far_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, far_el1" : "=r"(value));
    return value;
}

static inline uint64_t read_sctlr_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, sctlr_el1" : "=r"(value));
    return value;
}

static inline uint64_t read_tcr_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, tcr_el1" : "=r"(value));
    return value;
}

static inline uint64_t read_ttbr0_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, ttbr0_el1" : "=r"(value));
    return value;
}

static inline uint64_t read_cpacr_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, cpacr_el1" : "=r"(value));
    return value;
}

// Multiprocessor affinity. The S0 Swift helper uses Aff0 as the QEMU virt CPU
// index; secondary CPUs still remain parked by boot.S.
static inline uint64_t read_mpidr_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, mpidr_el1" : "=r"(value));
    return value;
}

// H1: ID_AA64PFR0_EL1.GIC (bits [27:24]) is nonzero iff the GICv3+ system-
// register CPU interface is implemented. The GIC driver uses this to choose the
// GICv2 vs GICv3 path — fault-free, unlike probing the GICD_PIDR2 MMIO offset
// (the v2 distributor aborts on the v3 PIDR2 location).
static inline uint64_t read_id_aa64pfr0_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, id_aa64pfr0_el1" : "=r"(value));
    return value;
}

static inline uint64_t read_daif(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, daif" : "=r"(value));
    return value;
}

static inline void enable_irq(void) {
    __asm__ volatile("msr daifclr, #2" ::: "memory");
}

static inline void disable_irq(void) {
    __asm__ volatile("msr daifset, #2" ::: "memory");
}

// Save the current DAIF state and mask IRQs, returning the prior state so a
// later irq_restore() can put it back. Use to bracket a critical section that
// must not be re-entered by the timer IRQ (e.g. a context switch) without
// unconditionally enabling IRQs on the way out.
static inline uint64_t irq_save(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, daif" : "=r"(value));
    __asm__ volatile("msr daifset, #2" ::: "memory");
    return value;
}

static inline void irq_restore(uint64_t daif) {
    __asm__ volatile("msr daif, %0" :: "r"(daif) : "memory");
}

static inline void wfi(void) {
    __asm__ volatile("wfi" ::: "memory");
}

static inline uint64_t read_cntfrq_el0(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(value));
    return value;
}

static inline uint64_t read_cntpct_el0(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, cntpct_el0" : "=r"(value));
    return value;
}

static inline uint64_t read_cntp_ctl_el0(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, cntp_ctl_el0" : "=r"(value));
    return value;
}

static inline void write_cntp_ctl_el0(uint64_t value) {
    __asm__ volatile("msr cntp_ctl_el0, %0; isb" :: "r"(value) : "memory");
}

static inline void write_cntp_tval_el0(uint64_t value) {
    __asm__ volatile("msr cntp_tval_el0, %0; isb" :: "r"(value) : "memory");
}

static inline uint64_t read_cntkctl_el1(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, cntkctl_el1" : "=r"(value));
    return value;
}

static inline void write_cntkctl_el1(uint64_t value) {
    __asm__ volatile("msr cntkctl_el1, %0; isb" :: "r"(value) : "memory");
}

// --- H1: GICv3 system-register CPU interface (ICC_*_EL1) --------------------
// The GICv3 CPU interface is a set of system registers, not an MMIO window
// (that is the GICv2 model). Embedded Swift cannot emit `msr`/`mrs` directly,
// so the GICv3 driver (kernel/drivers/gic.swift) routes the CPU-interface
// accesses through these inlines. The named ICC_* encodings are part of the
// base AArch64 GIC system-register set, so the assembler accepts them without a
// CPU-feature flag. Used only on the GICv3 path (QEMU `-M virt,gic-version=3`
// and the Hetzner ARM cloud VM); the GICv2 path stays pure MMIO.
static inline uint64_t gicv3_read_sre(void) {
    uint64_t v;
    __asm__ volatile("mrs %0, ICC_SRE_EL1" : "=r"(v));
    return v;
}
static inline void gicv3_write_sre(uint64_t v) {
    __asm__ volatile("msr ICC_SRE_EL1, %0; isb" :: "r"(v) : "memory");
}
static inline void gicv3_write_pmr(uint64_t v) {
    __asm__ volatile("msr ICC_PMR_EL1, %0" :: "r"(v) : "memory");
}
static inline void gicv3_write_bpr1(uint64_t v) {
    __asm__ volatile("msr ICC_BPR1_EL1, %0" :: "r"(v) : "memory");
}
static inline void gicv3_write_ctlr(uint64_t v) {
    __asm__ volatile("msr ICC_CTLR_EL1, %0" :: "r"(v) : "memory");
}
static inline void gicv3_write_igrpen1(uint64_t v) {
    __asm__ volatile("msr ICC_IGRPEN1_EL1, %0; isb" :: "r"(v) : "memory");
}
static inline uint64_t gicv3_read_iar1(void) {
    uint64_t v;
    __asm__ volatile("mrs %0, ICC_IAR1_EL1" : "=r"(v));
    // Architecturally a DSB is required after reading IAR before the handler.
    __asm__ volatile("dsb sy" ::: "memory");
    return v;
}
static inline void gicv3_write_eoir1(uint64_t v) {
    __asm__ volatile("msr ICC_EOIR1_EL1, %0; isb" :: "r"(v) : "memory");
}
static inline void gicv3_write_sgi1r(uint64_t v) {
    __asm__ volatile("msr ICC_SGI1R_EL1, %0; isb" :: "r"(v) : "memory");
}

// I8: the Ed25519 public key the packed base image must be signed with,
// embedded at build time (kernel/security/trust_root.S). The VFS verifies the
// image's header/entry-table signature against it at mount.
extern const uint8_t image_trust_root[32];

#endif // SWIFT_OS_IO_H
