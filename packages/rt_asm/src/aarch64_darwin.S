// Layer 0a Darwin arm64 substrate.  Mach-O symbol names carry a leading
// underscore; Apple arm64 also reserves x18, so the context switch preserves it.

    .section __DATA,__bss
    .p2align 3
    .globl _g_cj_safepoint_handler
_g_cj_safepoint_handler:
    .space 8
    .p2align 6
    .globl _cj_rt_root_slots_bss
_cj_rt_root_slots_bss:
    .space 64

    .section __TEXT,__text,regular,pure_instructions
    .p2align 2

    .globl _cj_sys_syscall6
_cj_sys_syscall6:
    mov x0, #-38
    ret

_Lcj_ctx_trampoline:
    mov x29, xzr
    mov x30, xzr
    mov x0, x20
    blr x19
    brk #1

    .globl _cj_ctx_init
_cj_ctx_init:
    and x1, x1, #-16
    stp xzr, x2, [x0, #0x00]
    stp x3, xzr, [x0, #0x10]
    stp xzr, xzr, [x0, #0x20]
    stp xzr, xzr, [x0, #0x30]
    stp xzr, xzr, [x0, #0x40]
    stp x28, xzr, [x0, #0x50]
    adrp x4, _Lcj_ctx_trampoline@PAGE
    add x4, x4, _Lcj_ctx_trampoline@PAGEOFF
    stp xzr, x4, [x0, #0x60]
    str x1, [x0, #0x70]
    mrs x4, fpcr
    str x4, [x0, #0xb8]
    ret

    .globl _cj_ctx_swap
_cj_ctx_swap:
    stp x18, x19, [x0, #0x00]
    stp x20, x21, [x0, #0x10]
    stp x22, x23, [x0, #0x20]
    stp x24, x25, [x0, #0x30]
    stp x26, x27, [x0, #0x40]
    stp x28, x29, [x0, #0x50]
    stp x30, x30, [x0, #0x60]
    mov x4, sp
    str x4, [x0, #0x70]
    stp d8, d9, [x0, #0x78]
    stp d10, d11, [x0, #0x88]
    stp d12, d13, [x0, #0x98]
    stp d14, d15, [x0, #0xa8]
    mrs x4, fpcr
    str x4, [x0, #0xb8]
    ldp x18, x19, [x1, #0x00]
    ldp x20, x21, [x1, #0x10]
    ldp x22, x23, [x1, #0x20]
    ldp x24, x25, [x1, #0x30]
    ldp x26, x27, [x1, #0x40]
    ldp x28, x29, [x1, #0x50]
    ldp x30, x3, [x1, #0x60]
    ldr x4, [x1, #0x70]
    mov sp, x4
    ldr x4, [x1, #0xb8]
    msr fpcr, x4
    ldp d8, d9, [x1, #0x78]
    ldp d10, d11, [x1, #0x88]
    ldp d12, d13, [x1, #0x98]
    ldp d14, d15, [x1, #0xa8]
    br x3

    .globl _cj_stack_pivot_call
    .globl _cj_call_on_system_stack
_cj_stack_pivot_call:
    stp x29, x30, [sp, #-32]!
    str x19, [sp, #16]
    mov x29, sp
    mov x19, sp
    and x0, x0, #-16
    mov sp, x0
    mov x4, x1
    mov x0, x2
    mov x1, x3
    blr x4
    mov sp, x19
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret
_cj_call_on_system_stack:
    b _cj_stack_pivot_call

    .globl _cj_set_safepoint_handler
_cj_set_safepoint_handler:
    adrp x1, _g_cj_safepoint_handler@PAGE
    add x1, x1, _g_cj_safepoint_handler@PAGEOFF
    str x0, [x1]
    ret

    .globl _cj_safepoint_poll_trampoline
    .globl _cj_safepoint_stub_entry
_cj_safepoint_poll_trampoline:
_cj_safepoint_stub_entry:
    sub sp, sp, #0x310
    stp x29, x30, [sp, #0x00]
    mov x29, sp
    stp x0, x1, [sp, #0x10]; stp x2, x3, [sp, #0x20]; stp x4, x5, [sp, #0x30]
    stp x6, x7, [sp, #0x40]; stp x8, x9, [sp, #0x50]; stp x10, x11, [sp, #0x60]
    stp x12, x13, [sp, #0x70]; stp x14, x15, [sp, #0x80]; stp x16, x17, [sp, #0x90]
    stp x18, x19, [sp, #0xa0]; stp x20, x21, [sp, #0xb0]; stp x22, x23, [sp, #0xc0]
    stp x24, x25, [sp, #0xd0]; stp x26, x27, [sp, #0xe0]; stp x28, x29, [sp, #0xf0]
    mrs x30, nzcv; str x30, [sp, #0x100]
    stp q0, q1, [sp, #0x110]; stp q2, q3, [sp, #0x130]; stp q4, q5, [sp, #0x150]
    stp q6, q7, [sp, #0x170]; stp q8, q9, [sp, #0x190]; stp q10, q11, [sp, #0x1b0]
    stp q12, q13, [sp, #0x1d0]; stp q14, q15, [sp, #0x1f0]
    adrp x16, _g_cj_safepoint_handler@PAGE
    add x16, x16, _g_cj_safepoint_handler@PAGEOFF
    ldr x16, [x16]
    cbz x16, 1f
    mov x0, sp
    mov x1, x28
    blr x16
1:
    ldp q0, q1, [sp, #0x110]; ldp q2, q3, [sp, #0x130]; ldp q4, q5, [sp, #0x150]
    ldp q6, q7, [sp, #0x170]; ldp q8, q9, [sp, #0x190]; ldp q10, q11, [sp, #0x1b0]
    ldp q12, q13, [sp, #0x1d0]; ldp q14, q15, [sp, #0x1f0]
    ldp x0, x1, [sp, #0x10]; ldp x2, x3, [sp, #0x20]; ldp x4, x5, [sp, #0x30]
    ldp x6, x7, [sp, #0x40]; ldp x8, x9, [sp, #0x50]; ldp x10, x11, [sp, #0x60]
    ldp x12, x13, [sp, #0x70]; ldp x14, x15, [sp, #0x80]; ldp x16, x17, [sp, #0x90]
    ldp x18, x19, [sp, #0xa0]; ldp x20, x21, [sp, #0xb0]; ldp x22, x23, [sp, #0xc0]
    ldp x24, x25, [sp, #0xd0]; ldp x26, x27, [sp, #0xe0]
    ldr x30, [sp, #0x100]; msr nzcv, x30
    // Restore x28 from its dedicated slot, then restore the caller's original
    // x29/x30 pair from the frame header; x29 at #0xf8 is only the temporary
    // safepoint frame pointer and must never escape this trampoline.
    ldr x28, [sp, #0xf0]
    ldp x29, x30, [sp, #0x00]
    add sp, sp, #0x310
    ret

    .globl _cj_read_sp
_cj_read_sp: mov x0, sp; ret
    .globl _cj_read_fp
_cj_read_fp: mov x0, x29; ret
    .globl _cj_tls_base
_cj_tls_base: mrs x0, TPIDRRO_EL0; ret
    .globl _cj_get_managed_tls
_cj_get_managed_tls: mov x0, x28; ret
    .globl _cj_cpu_pause
_cj_cpu_pause: yield; ret
    .globl _cj_cpu_ticks
_cj_cpu_ticks: mrs x0, CNTVCT_EL0; ret

    .globl _cj_rt_root_slot
_cj_rt_root_slot:
    and x0, x0, #7
    adrp x1, _cj_rt_root_slots_bss@PAGE
    add x1, x1, _cj_rt_root_slots_bss@PAGEOFF
    add x0, x1, x0, lsl #3
    ret

    .globl _cj_atomic_load_u32
_cj_atomic_load_u32: ldr w0, [x0]; ret
    .globl _cj_atomic_store_u32
_cj_atomic_store_u32: cmp w2, #5; b.eq 1f; str w1, [x0]; ret
1: swp w1, w1, [x0]; ret
    .globl _cj_atomic_cas_u32
_cj_atomic_cas_u32: mov w3, w1; casal w3, w2, [x0]; mov w0, w3; ret
    .globl _cj_atomic_xchg_u32
_cj_atomic_xchg_u32: swp w1, w0, [x0]; ret
    .globl _cj_atomic_fetch_add_u32
_cj_atomic_fetch_add_u32: ldaddal w1, w0, [x0]; ret
    .globl _cj_atomic_fetch_or_u32
_cj_atomic_fetch_or_u32: ldsetal w1, w0, [x0]; ret
    .globl _cj_atomic_fetch_and_u32
_cj_atomic_fetch_and_u32: mvn w1, w1; ldclral w1, w0, [x0]; ret
    .globl _cj_atomic_load_u64
_cj_atomic_load_u64: ldr x0, [x0]; ret
    .globl _cj_atomic_store_u64
_cj_atomic_store_u64: cmp w2, #5; b.eq 2f; str x1, [x0]; ret
2: swp x1, x1, [x0]; ret
    .globl _cj_atomic_cas_u64
_cj_atomic_cas_u64: mov x3, x1; casal x3, x2, [x0]; mov x0, x3; ret
    .globl _cj_atomic_xchg_u64
_cj_atomic_xchg_u64: swp x1, x0, [x0]; ret
    .globl _cj_atomic_fetch_add_u64
_cj_atomic_fetch_add_u64: ldaddal x1, x0, [x0]; ret
    .globl _cj_atomic_fetch_or_u64
_cj_atomic_fetch_or_u64: ldsetal x1, x0, [x0]; ret
    .globl _cj_atomic_fetch_and_u64
_cj_atomic_fetch_and_u64: mvn x1, x1; ldclral x1, x0, [x0]; ret
    .globl _cj_atomic_fence_acq
_cj_atomic_fence_acq: dmb ishld; ret
    .globl _cj_atomic_fence_rel
_cj_atomic_fence_rel: dmb ish; ret
    .globl _cj_atomic_fence_seqcst
_cj_atomic_fence_seqcst: dmb ish; ret
