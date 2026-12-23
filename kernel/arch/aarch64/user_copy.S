// SPDX-License-Identifier: Apache-2.0
// user_copy.S — copies between kernel and user memory that survive a fault.
//
// Another thread can unmap or write-protect a user page at any moment, so an access
// to user memory may fault even right after a check. These two routines are the only
// kernel code where that is allowed: el1_sync_entry (exceptions.S) continues at
// user_copy_fault when the faulting instruction lies between user_copy_start and
// user_copy_end. It cannot be done for Swift code, because the compiler is free to
// turn a copy loop into a call to memcpy.
//
//   uintptr_t user_copy_in(void *dst, uintptr_t user_src, uintptr_t count)
//   uintptr_t user_copy_out(uintptr_t user_dst, const void *src, uintptr_t count)
//
// Both return the number of bytes NOT copied: 0 on success. They use the unprivileged
// ldtr/sttr on the user side, so the CPU applies the permissions of EL0.
//
// x2 is the number of bytes left and is only lowered after a successful copy, which is
// all that user_copy_fault needs. x16 and x17 belong to el1_sync_entry: do not use them.

// Copy \size bytes, then step over them.
.macro copy_unit direction, size
    .ifc \direction, in
        .if \size == 1
            ldtrb   w3, [x1]
            strb    w3, [x0]
        .elseif \size == 8
            ldtr    x3, [x1]
            str     x3, [x0]
        .else
            ldtr    x3, [x1]
            ldtr    x4, [x1, #8]
            ldtr    x5, [x1, #16]
            ldtr    x6, [x1, #24]
            stp     x3, x4, [x0]
            stp     x5, x6, [x0, #16]
        .endif
    .else
        .if \size == 1
            ldrb    w3, [x1]
            sttrb   w3, [x0]
        .elseif \size == 8
            ldr     x3, [x1]
            sttr    x3, [x0]
        .else
            ldp     x3, x4, [x1]
            ldp     x5, x6, [x1, #16]
            sttr    x3, [x0]
            sttr    x4, [x0, #8]
            sttr    x5, [x0, #16]
            sttr    x6, [x0, #24]
        .endif
    .endif
    add     x0, x0, #\size
    add     x1, x1, #\size
    sub     x2, x2, #\size
.endm

// The user address is aligned first. No access then crosses a page, so after a fault
// everything before the faulting page has been copied and x2 says exactly how much.
.macro user_copy direction, user
1:  cbz     x2, 6f
    tst     \user, #7
    b.eq    2f
    copy_unit \direction, 1
    b       1b
2:  cmp     x2, #8
    b.lo    5f
    tst     \user, #31
    b.ne    4f
    cmp     x2, #32
    b.lo    4f
3:  copy_unit \direction, 32
    cmp     x2, #32
    b.hs    3b
    b       2b
4:  copy_unit \direction, 8
    b       2b
5:  cbz     x2, 6f
    copy_unit \direction, 1
    b       5b
6:  mov     x0, #0
    ret
.endm

.section ".text.user_copy", "ax"
.global user_copy_start
user_copy_start:

.global user_copy_in
user_copy_in:
    user_copy in, x1

.global user_copy_out
user_copy_out:
    user_copy out, x0

.global user_copy_end
user_copy_end:

.global user_copy_fault
user_copy_fault:
    mov     x0, x2
    ret
