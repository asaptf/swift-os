// exceptions.S — EL1 exception vector table + entry trampolines.
//
// Each lower-EL entry saves a FULL trap frame — x0..x30, the EL0 return state
// SP_EL0/ELR_EL1/SPSR_EL1, and the EL0 FP/SIMD state q0..q31 + FPCR/FPSR — and
// restores it before `eret`. Saving the return state is what makes exceptions
// nestable; saving FP/SIMD is what makes preempted Float-heavy EL0 code (for
// example /bin/llmd) deterministic while other EL0 services run.
//
// Trap frame layout (816 bytes, 16-aligned), offsets:
//   0..240  x0..x30 (x0 at 0, x8 at 64, x30 at 240)
//   248     SP_EL0
//   256     ELR_EL1
//   264     SPSR_EL1
//   272     TPIDR_EL0 (user TLS base; must ride along on context switch)
//   288..799 q0..q31 (16 bytes each)
//   800     FPCR
//   808     FPSR

.set FRAME_SIZE, 816

.macro save_frame
    sub     sp, sp, #FRAME_SIZE
    stp     x0,  x1,  [sp, #0]
    stp     x2,  x3,  [sp, #16]
    stp     x4,  x5,  [sp, #32]
    stp     x6,  x7,  [sp, #48]
    stp     x8,  x9,  [sp, #64]
    stp     x10, x11, [sp, #80]
    stp     x12, x13, [sp, #96]
    stp     x14, x15, [sp, #112]
    stp     x16, x17, [sp, #128]
    stp     x18, x19, [sp, #144]
    stp     x20, x21, [sp, #160]
    stp     x22, x23, [sp, #176]
    stp     x24, x25, [sp, #192]
    stp     x26, x27, [sp, #208]
    stp     x28, x29, [sp, #224]
    str     x30,      [sp, #240]
    mrs     x9, sp_el0
    str     x9,       [sp, #248]
    mrs     x9, elr_el1
    str     x9,       [sp, #256]
    mrs     x9, spsr_el1
    str     x9,       [sp, #264]
    mrs     x9, tpidr_el0
    str     x9,       [sp, #272]
    stp     q0,  q1,  [sp, #288]
    stp     q2,  q3,  [sp, #320]
    stp     q4,  q5,  [sp, #352]
    stp     q6,  q7,  [sp, #384]
    stp     q8,  q9,  [sp, #416]
    stp     q10, q11, [sp, #448]
    stp     q12, q13, [sp, #480]
    stp     q14, q15, [sp, #512]
    stp     q16, q17, [sp, #544]
    stp     q18, q19, [sp, #576]
    stp     q20, q21, [sp, #608]
    stp     q22, q23, [sp, #640]
    stp     q24, q25, [sp, #672]
    stp     q26, q27, [sp, #704]
    stp     q28, q29, [sp, #736]
    stp     q30, q31, [sp, #768]
    mrs     x9, fpcr
    str     x9,       [sp, #800]
    mrs     x9, fpsr
    str     x9,       [sp, #808]
.endm

.macro restore_frame
    // Blocking syscalls and the IRQ handler can return here with IRQs enabled.
    // An exception taken between loading ELR/SPSR and the eret overwrites both:
    // the process then "returns" to EL0 at a kernel PC (SIGILL), or eret loops
    // in EL1 walking SP up through memory until it faults. eret restores the
    // interrupted context's DAIF from SPSR, so masking here is always correct.
    msr     daifset, #0xf
    ldp     q0,  q1,  [sp, #288]
    ldp     q2,  q3,  [sp, #320]
    ldp     q4,  q5,  [sp, #352]
    ldp     q6,  q7,  [sp, #384]
    ldp     q8,  q9,  [sp, #416]
    ldp     q10, q11, [sp, #448]
    ldp     q12, q13, [sp, #480]
    ldp     q14, q15, [sp, #512]
    ldp     q16, q17, [sp, #544]
    ldp     q18, q19, [sp, #576]
    ldp     q20, q21, [sp, #608]
    ldp     q22, q23, [sp, #640]
    ldp     q24, q25, [sp, #672]
    ldp     q26, q27, [sp, #704]
    ldp     q28, q29, [sp, #736]
    ldp     q30, q31, [sp, #768]
    ldr     x9,       [sp, #800]
    msr     fpcr, x9
    ldr     x9,       [sp, #808]
    msr     fpsr, x9
    ldr     x9,       [sp, #248]
    msr     sp_el0, x9
    ldr     x9,       [sp, #256]
    msr     elr_el1, x9
    ldr     x9,       [sp, #264]
    msr     spsr_el1, x9
    ldr     x9,       [sp, #272]
    msr     tpidr_el0, x9
    isb
    ldp     x0,  x1,  [sp, #0]
    ldp     x2,  x3,  [sp, #16]
    ldp     x4,  x5,  [sp, #32]
    ldp     x6,  x7,  [sp, #48]
    ldp     x8,  x9,  [sp, #64]
    ldp     x10, x11, [sp, #80]
    ldp     x12, x13, [sp, #96]
    ldp     x14, x15, [sp, #112]
    ldp     x16, x17, [sp, #128]
    ldp     x18, x19, [sp, #144]
    ldp     x20, x21, [sp, #160]
    ldp     x22, x23, [sp, #176]
    ldp     x24, x25, [sp, #192]
    ldp     x26, x27, [sp, #208]
    ldp     x28, x29, [sp, #224]
    ldr     x30,      [sp, #240]
    add     sp, sp, #FRAME_SIZE
    eret
.endm

.section ".text.exceptions", "ax"
.align 11
.global el1_vector_table

.macro ventry handler
    b       \handler
    .space 128 - 4
.endm

el1_vector_table:
    // Current EL, SP0.
    ventry exception_entry
    ventry irq_entry
    ventry exception_entry
    ventry exception_entry

    // Current EL, SPx.
    ventry el1_sync_entry
    ventry irq_entry
    ventry exception_entry
    ventry exception_entry

    // Lower EL, AArch64.
    ventry sync_lower_el_aarch64_entry
    ventry irq_entry
    ventry exception_entry
    ventry exception_entry

    // Lower EL, AArch32.
    ventry exception_entry
    ventry irq_entry
    ventry exception_entry
    ventry exception_entry

// Synchronous exception in the kernel. One kind is expected: user memory that went
// away while user_copy.S worked on it. Such a copy ends early and reports how much is
// left. Everything else is a kernel bug, also a fault of the same copy on its kernel
// side. x16 and x17 are free to use, because the copy routines leave them alone and
// nothing else is resumed. ELR and SPSR may be lost: a syscall keeps those of EL0 in
// its trap frame.
el1_sync_entry:
    mrs     x16, elr_el1
    adrp    x17, user_copy_start
    add     x17, x17, :lo12:user_copy_start
    cmp     x16, x17
    b.lo    exception_entry
    adrp    x17, user_copy_end
    add     x17, x17, :lo12:user_copy_end
    cmp     x16, x17
    b.hs    exception_entry
    mrs     x16, esr_el1
    ubfx    x17, x16, #26, #6
    cmp     x17, #0x25              // data abort taken from the same EL
    b.ne    exception_entry
    and     x16, x16, #0x3f
    sub     x16, x16, #4
    cmp     x16, #12                // 4...15: translation, access flag, permission
    b.hs    exception_entry
    mrs     x16, far_el1            // user window: 2 GiB ..< 16 GiB (user_access.swift)
    lsr     x16, x16, #31
    sub     x16, x16, #1
    cmp     x16, #7
    b.hs    exception_entry
    adrp    x16, user_copy_fault
    add     x16, x16, :lo12:user_copy_fault
    msr     elr_el1, x16
    eret

// Other current-EL exceptions are kernel bugs: report and halt (handler reads sysregs).
.global exception_entry
exception_entry:
    bl      exception_handler
1:
    wfe
    b       1b

// Synchronous exception from EL0 (syscalls + EL0 faults).
.global sync_lower_el_aarch64_entry
sync_lower_el_aarch64_entry:
    save_frame
    mov     x0, sp
    bl      sync_lower_el_aarch64_handler
    b       trap_return

// IRQ (from EL0 or EL1).
.global irq_entry
irq_entry:
    save_frame
    mov     x0, sp
    bl      irq_handler
    b       trap_return

// First run of a forked child. fork() crafts its kernel context so that it lands here
// with SP pointing at a copy of the parent's frame (x0=0), and the child "returns from
// the syscall" into EL0.
fork_child_return:
    bl      signal_before_first_run // does not return if it was killed already
    // fall through

// Shared trap return: restore the frame at SP and eret.
.global trap_return
trap_return:
    restore_frame

// uintptr_t fork_child_return_addr(void)
.global fork_child_return_addr
fork_child_return_addr:
    adrp    x0, fork_child_return
    add     x0, x0, :lo12:fork_child_return
    ret
