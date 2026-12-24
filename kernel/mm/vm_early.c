// vm_early.c — the translation tables that the kernel boots with.
//
// They map whole 1 GiB blocks one to one: low devices, the first 1 GiB of RAM,
// and the PCIe windows. RAM above that appears in a window of its own. The address
// spaces of processes are built later, in kernel/mm/vm.swift.
//
// This runs with the MMU off, so every access has to be aligned (+strict-align),
// which is awkward to guarantee in Embedded Swift.

#include <stdint.h>

#define PAGE_SIZE 4096ULL
#define ENTRIES_PER_TABLE 512U

#define DESC_VALID (1ULL << 0)
#define DESC_TABLE (1ULL << 1)
#define DESC_AF (1ULL << 10)
#define DESC_SH_INNER (3ULL << 8)
#define DESC_AP_EL1_RW (0ULL << 6)
#define DESC_ATTR_SHIFT 2
#define DESC_UXN (1ULL << 54)
#define DESC_PXN (1ULL << 53)

#define ATTR_NORMAL 0U
#define ATTR_DEVICE 1U

#define BLOCK_1G_MASK 0x0000ffffc0000000ULL
#define PAGE_4K_MASK 0x0000fffffffff000ULL

// l0_table has external linkage so the Swift per-process half (vm.swift) can
// read the kernel L0 base through the vm_kernel_l0_table() bridge in io.h
// (mmu_kernel_ttbr0 / address_space_destroy). The rest stay file-local.
uint64_t l0_table[ENTRIES_PER_TABLE] __attribute__((aligned(PAGE_SIZE)));
static uint64_t l1_table[ENTRIES_PER_TABLE] __attribute__((aligned(PAGE_SIZE)));
// H2: second L1 table for VA 512 GiB..1 TiB (L0[1]), covering the 64-bit PCIe
// MMIO window at 0x80_0000_0000 where UEFI firmware (edk2 on QEMU virt / the
// Hetzner VM) places modern virtio BARs.
static uint64_t l1_table_pci64[ENTRIES_PER_TABLE] __attribute__((aligned(PAGE_SIZE)));

static uint64_t table_desc(uint64_t table_addr) {
    return (table_addr & PAGE_4K_MASK) | DESC_TABLE | DESC_VALID;
}

static uint64_t block_desc_1g(uint64_t pa, uint32_t attr_index) {
    uint64_t desc = (pa & BLOCK_1G_MASK) | DESC_AF | DESC_AP_EL1_RW | DESC_VALID;
    desc |= ((uint64_t)attr_index) << DESC_ATTR_SHIFT;
    if (attr_index == ATTR_NORMAL) {
        desc |= DESC_SH_INNER;
    } else {
        desc |= DESC_UXN | DESC_PXN;
    }
    return desc;
}

static void zero_table(uint64_t *table) {
    for (unsigned i = 0; i < ENTRIES_PER_TABLE; i += 1) {
        table[i] = 0;
    }
}

static inline void dsb_sy(void) {
    __asm__ volatile("dsb sy" ::: "memory");
}

static inline void isb(void) {
    __asm__ volatile("isb" ::: "memory");
}

static inline void tlbi_all(void) {
    __asm__ volatile("tlbi vmalle1" ::: "memory");
    dsb_sy();
    isb();
}

void mmu_init_identity_map(void) {
    zero_table(l0_table);
    zero_table(l1_table);
    zero_table(l1_table_pci64);

    l0_table[0] = table_desc((uint64_t)(uintptr_t)l1_table);

#ifdef BOARD_VIRTUALBOX
    // VirtualBox ARM: RAM (incl. the kernel) lives in the first 1 GiB at
    // 0x0800_0000, and the UART/GIC sit in the top 1 GiB (PL011 0xFFDD_F000,
    // GIC 0xFCD3_0000). Map the low block as normal so the kernel executes, and
    // the high block as device for the MMIO. (Flash/PCI in the low block are
    // mapped normal but untouched during bring-up.)
    l1_table[0] = block_desc_1g(0x00000000ULL, ATTR_NORMAL);
    l1_table[3] = block_desc_1g(0xC0000000ULL, ATTR_DEVICE);
#else
    l1_table[0] = block_desc_1g(0x00000000ULL, ATTR_DEVICE);
    l1_table[1] = block_desc_1g(0x40000000ULL, ATTR_NORMAL);
    // H2: the PCIe ECAM config space sits in the high region — 0x40_1000_0000
    // (256 GiB) on QEMU virt (high ECAM) and on the Hetzner ARM VM. Identity-map
    // the containing 1 GiB block as Device so the kernel can enumerate PCI. (The
    // 32-bit PCI MMIO window at 0x1000_0000, where we assign BARs, is already
    // covered by l1_table[0].) L1 index = 0x40_0000_0000 >> 30 = 256.
    l1_table[256] = block_desc_1g(0x4000000000ULL, ATTR_DEVICE);
    // H2: the 64-bit PCIe MMIO window at 0x80_0000_0000 (512 GiB) — where UEFI
    // firmware assigns modern virtio BARs. Map L0[1] -> a second L1 table and
    // device-map its first 4 GiB (firmware packs the small virtio BARs at the
    // window base; FAR observed at 0x80_0000_8000).
    l0_table[1] = table_desc((uint64_t)(uintptr_t)l1_table_pci64);
    l1_table_pci64[0] = block_desc_1g(0x8000000000ULL, ATTR_DEVICE);
    l1_table_pci64[1] = block_desc_1g(0x8040000000ULL, ATTR_DEVICE);
    l1_table_pci64[2] = block_desc_1g(0x8080000000ULL, ATTR_DEVICE);
    l1_table_pci64[3] = block_desc_1g(0x80C0000000ULL, ATTR_DEVICE);
#endif
}

// LM4: high-RAM linear window. The low identity map (l1_table[1]) covers only the
// first 1 GiB of RAM, and userland is linked at 0x8000_0000, so RAM beyond 1 GiB
// cannot be identity-mapped without colliding with user VA. Instead map it at a
// high kernel VA — HIGH_WINDOW_BASE = 64 GiB (l1 index 64), well above the user
// mmap arena (≤ 16 GiB) and below the PCIe ECAM (l1[256]) — as normal-cacheable
// 1 GiB blocks over physical 0x8000_0000.. The kernel reaches a high frame at
// frameVA(pa) = HIGH_WINDOW_BASE + (pa - 0x8000_0000) (kernel/mm/vm.swift); the
// same blocks are mirrored into every process address space (addressSpaceCreate)
// so the window works under any TTBR0. `blocks` is ceil(high-RAM / 1 GiB); 0 (RAM
// ≤ 1 GiB) leaves the table untouched. Built MMU-off, before mmu_enable_sctlr.
#define HIGH_WINDOW_L1_INDEX 64
void mmu_map_high_ram_window(uint64_t blocks) {
    for (uint64_t k = 0; k < blocks && (HIGH_WINDOW_L1_INDEX + k) < ENTRIES_PER_TABLE; k += 1) {
        l1_table[HIGH_WINDOW_L1_INDEX + k] =
            block_desc_1g(0x80000000ULL + k * 0x40000000ULL, ATTR_NORMAL);
    }
}

void mmu_configure_translation(void) {
    uint64_t mair = (0xffULL << 0) | (0x00ULL << 8);
    uint64_t tcr =
        16ULL |          // T0SZ: 48-bit TTBR0 VA space.
        (1ULL << 8) |    // IRGN0: normal memory inner WB/WA.
        (1ULL << 10) |   // ORGN0: normal memory outer WB/WA.
        (3ULL << 12) |   // SH0: inner shareable.
        (1ULL << 23) |   // EPD1: disable TTBR1 walks for now.
        (2ULL << 32);    // IPS: 40-bit PA — reaches the high PCIe ECAM at
                         // 0x40_1000_0000 (256 GiB). cortex-a72 and `max` both
                         // support ≥40-bit PARange; 36-bit could not address it.

    __asm__ volatile("msr mair_el1, %0" :: "r"(mair) : "memory");
    __asm__ volatile("msr tcr_el1, %0" :: "r"(tcr) : "memory");
    __asm__ volatile("msr ttbr0_el1, %0" :: "r"((uint64_t)(uintptr_t)l0_table) : "memory");
    dsb_sy();
    isb();
    tlbi_all();
}

void mmu_enable_sctlr(void) {
    uint64_t sctlr;
    __asm__ volatile("mrs %0, sctlr_el1" : "=r"(sctlr));
    sctlr &= ~((1ULL << 1) | (1ULL << 3) | (1ULL << 4)); // A, SA, SA0 off.
    sctlr |= (1ULL << 0) | (1ULL << 2) | (1ULL << 12);   // M, C, I on.
    __asm__ volatile("msr sctlr_el1, %0" :: "r"(sctlr) : "memory");
    isb();
}

int mmu_is_enabled(void) {
    uint64_t sctlr;
    __asm__ volatile("mrs %0, sctlr_el1" : "=r"(sctlr));
    return (sctlr & 1ULL) != 0;
}
