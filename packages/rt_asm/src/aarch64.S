// Layer 0a AArch64 stack/CFI stubs. Leaf CPU, syscall, TLS and atomic
// primitives are implemented with Cangjie inline assembly in rt_asm.cj.

    .bss
    .p2align 3
    .globl  g_cj_safepoint_handler
g_cj_safepoint_handler:
    .quad   0
    .p2align 6
    .globl  cj_rt_root_slots_bss
cj_rt_root_slots_bss:
    .zero   64
    .globl  g_cj_sync_hooks
    .comm   g_cj_sync_hooks, 8, 8

    .text
    .p2align 2

.Lcj_ctx_trampoline:
    mov     x29, xzr
    mov     x30, xzr
    mov     x0,  x20
    blr     x19
    brk     #1

    .globl  cj_ctx_init
    .type   cj_ctx_init, %function
cj_ctx_init:
    .cfi_startproc
    and     x1, x1, #-16
    stp     xzr, x2,  [x0, #0x00]
    stp     x3,  xzr, [x0, #0x10]
    stp     xzr, xzr, [x0, #0x20]
    stp     xzr, xzr, [x0, #0x30]
    stp     xzr, xzr, [x0, #0x40]
    stp     x28, xzr, [x0, #0x50]
    adr     x4, .Lcj_ctx_trampoline
    stp     xzr, x4,  [x0, #0x60]
    str     x1,       [x0, #0x70]
    mrs     x4, fpcr
    str     x4,       [x0, #0xb8]
    ret
    .cfi_endproc
    .size   cj_ctx_init, .-cj_ctx_init

    .globl  cj_ctx_swap
    .type   cj_ctx_swap, %function
cj_ctx_swap:
    .cfi_startproc
    stp     x18, x19, [x0, #0x00]
    stp     x20, x21, [x0, #0x10]
    stp     x22, x23, [x0, #0x20]
    stp     x24, x25, [x0, #0x30]
    stp     x26, x27, [x0, #0x40]
    stp     x28, x29, [x0, #0x50]
    stp     x30, x30, [x0, #0x60]
    mov     x4, sp
    str     x4,       [x0, #0x70]
    stp     d8,  d9,  [x0, #0x78]
    stp     d10, d11, [x0, #0x88]
    stp     d12, d13, [x0, #0x98]
    stp     d14, d15, [x0, #0xa8]
    mrs     x4, fpcr
    str     x4,       [x0, #0xb8]
#if defined(__APPLE__)
    ldr     x19,      [x1, #0x08]
#else
    ldp     x18, x19, [x1, #0x00]
#endif
    ldp     x20, x21, [x1, #0x10]
    ldp     x22, x23, [x1, #0x20]
    ldp     x24, x25, [x1, #0x30]
    ldp     x26, x27, [x1, #0x40]
    ldp     x28, x29, [x1, #0x50]
    ldp     x30, x3,  [x1, #0x60]
    ldr     x4,       [x1, #0x70]
    mov     sp, x4
    ldr     x4,       [x1, #0xb8]
    msr     fpcr, x4
    ldp     d8,  d9,  [x1, #0x78]
    ldp     d10, d11, [x1, #0x88]
    ldp     d12, d13, [x1, #0x98]
    ldp     d14, d15, [x1, #0xa8]
    br      x3
    .cfi_endproc
    .size   cj_ctx_swap, .-cj_ctx_swap

    .globl  cj_stack_pivot_call
    .globl  cj_call_on_system_stack
    .set    cj_call_on_system_stack, cj_stack_pivot_call
    .type   cj_stack_pivot_call, %function
cj_stack_pivot_call:
    .cfi_startproc
    stp     x29, x30, [sp, #-32]!
    .cfi_def_cfa_offset 32
    .cfi_offset x29, -32
    .cfi_offset x30, -24
    str     x19, [sp, #16]
    mov     x29, sp
    mov     x19, sp
    and     x0, x0, #-16
    mov     sp, x0
    mov     x4, x1
    mov     x0, x2
    mov     x1, x3
    blr     x4
    mov     sp, x19
    ldr     x19, [sp, #16]
    ldp     x29, x30, [sp], #32
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc
    .size   cj_stack_pivot_call, .-cj_stack_pivot_call

    .globl  cj_safepoint_poll_trampoline
    .globl  cj_safepoint_stub_entry
    .type   cj_safepoint_poll_trampoline, %function
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    .cfi_startproc
    sub     sp, sp, #0x310
    .cfi_def_cfa_offset 0x310
    stp     x29, x30, [sp, #0x00]
    mov     x29, sp
    stp     x0,  x1,  [sp, #0x10]; stp x2,  x3,  [sp, #0x20]; stp x4,  x5,  [sp, #0x30]
    stp     x6,  x7,  [sp, #0x40]; stp x8,  x9,  [sp, #0x50]; stp x10, x11, [sp, #0x60]
    stp     x12, x13, [sp, #0x70]; stp x14, x15, [sp, #0x80]; stp x16, x17, [sp, #0x90]
    stp     x18, x19, [sp, #0xa0]; stp x20, x21, [sp, #0xb0]; stp x22, x23, [sp, #0xc0]
    stp     x24, x25, [sp, #0xd0]; stp x26, x27, [sp, #0xe0]; stp x28, x29, [sp, #0xf0]
    mrs     x30, nzcv; str x30, [sp, #0x100]
    stp     q0,  q1,  [sp, #0x110]; stp q2,  q3,  [sp, #0x130]; stp q4,  q5,  [sp, #0x150]
    stp     q6,  q7,  [sp, #0x170]; stp q8,  q9,  [sp, #0x190]; stp q10, q11, [sp, #0x1b0]
    stp     q12, q13, [sp, #0x1d0]; stp q14, q15, [sp, #0x1f0]; stp q16, q17, [sp, #0x210]
    stp     q18, q19, [sp, #0x230]; stp q20, q21, [sp, #0x250]; stp q22, q23, [sp, #0x270]
    stp     q24, q25, [sp, #0x290]; stp q26, q27, [sp, #0x2b0]; stp q28, q29, [sp, #0x2d0]
    stp     q30, q31, [sp, #0x2f0]
    adrp    x9, g_cj_safepoint_handler
    ldr     x9, [x9, :lo12:g_cj_safepoint_handler]
    cbz     x9, .Lsp_restore
    mov     x0, sp; mov x1, x28; blr x9
.Lsp_restore:
    ldp     q0,  q1,  [sp, #0x110]; ldp q2,  q3,  [sp, #0x130]; ldp q4,  q5,  [sp, #0x150]
    ldp     q6,  q7,  [sp, #0x170]; ldp q8,  q9,  [sp, #0x190]; ldp q10, q11, [sp, #0x1b0]
    ldp     q12, q13, [sp, #0x1d0]; ldp q14, q15, [sp, #0x1f0]; ldp q16, q17, [sp, #0x210]
    ldp     q18, q19, [sp, #0x230]; ldp q20, q21, [sp, #0x250]; ldp q22, q23, [sp, #0x270]
    ldp     q24, q25, [sp, #0x290]; ldp q26, q27, [sp, #0x2b0]; ldp q28, q29, [sp, #0x2d0]
    ldp     q30, q31, [sp, #0x2f0]
    ldr     x30, [sp, #0x100]; msr nzcv, x30
    ldp     x0,  x1,  [sp, #0x10]; ldp x2,  x3,  [sp, #0x20]; ldp x4,  x5,  [sp, #0x30]
    ldp     x6,  x7,  [sp, #0x40]; ldp x8,  x9,  [sp, #0x50]; ldp x10, x11, [sp, #0x60]
    ldp     x12, x13, [sp, #0x70]; ldp x14, x15, [sp, #0x80]; ldp x16, x17, [sp, #0x90]
    ldr     x19,      [sp, #0xa8]; ldp x20, x21, [sp, #0xb0]; ldp x22, x23, [sp, #0xc0]
    ldp     x24, x25, [sp, #0xd0]; ldp x26, x27, [sp, #0xe0]; ldr x28,      [sp, #0xf0]
    ldp     x29, x30, [sp, #0x00]
    add     sp, sp, #0x310
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc
    .size   cj_safepoint_poll_trampoline, .-cj_safepoint_poll_trampoline

    .section .note.GNU-stack,"",@progbits
