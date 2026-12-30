// Layer 0a Irreducible AArch64 Bare-Metal Assembly Substrate
// Target ABI: AAPCS64 LP64 (x28 = ThreadLocalData*, x18 preserved on Apple)

package rt_asm

@When[asm_os == "linux"]
globalAsm(".equ .Llinux, 1", options(att_syntax))

@When[asm_os == "android" || asm_os == "ohos"]
globalAsm(".equ .Lskip_x18, 1", options(att_syntax))

@When[asm_arch == "aarch64" && (asm_os == "linux" || asm_os == "ohos" || asm_os == "android")]
globalAsm(#"
    .bss
    .p2align 3
g_cj_safepoint_handler: .quad 0
g_cj_sync_hooks:        .quad 0
g_cj_sched_hooks:       .quad 0
g_cj_api_hooks:         .quad 0
    .p2align 6
cj_rt_root_slots_bss:   .zero 64
    .text
    .p2align 2
// 1. Direct 6-arg Linux kernel syscall (returns raw Int64 in [-4095,-1] on err)
    .globl  cj_sys_syscall6
    .type   cj_sys_syscall6, %function
cj_sys_syscall6:
    .cfi_startproc
    mov x8, x0
    mov x0, x1
    mov x1, x2
    mov x2, x3
    mov x3, x4
    mov x4, x5
    mov x5, x6
    svc #0
    ret
    .cfi_endproc
    .size   cj_sys_syscall6, .-cj_sys_syscall6
// 2. Cooperative context init & symmetric swap (192B CjContextA64 / CJThreadContext)
.macro CjCtxSave c
    .ifdef .Lskip_x18
    str x19, [\c, #LA64_CTX_X19]
    stp x20, x21, [\c, #LA64_CTX_X20]
    stp x22, x23, [\c, #LA64_CTX_X22]
    .else
    stp x18, x19, [\c, #LA64_CTX_X18]
    stp x20, x21, [\c, #LA64_CTX_X20]
    stp x22, x23, [\c, #LA64_CTX_X22]
    .endif
    stp x24, x25, [\c, #LA64_CTX_X24]
    stp x26, x27, [\c, #LA64_CTX_X26]
    stp x28, x29, [\c, #LA64_CTX_X28]
    stp x30, x30, [\c, #LA64_CTX_X30_LR]
    mov x17, sp
    str x17, [\c, #LA64_CTX_SP]
    stp d8,  d9,  [\c, #LA64_CTX_D8]
    stp d10, d11, [\c, #LA64_CTX_D10]
    stp d12, d13, [\c, #LA64_CTX_D12]
    stp d14, d15, [\c, #LA64_CTX_D14]
    mrs x17, fpcr
    str x17, [\c, #LA64_CTX_FPCR]
.endm
.macro CjCtxResume c
    .ifdef .Lskip_x18
    ldr x19, [\c, #LA64_CTX_X19]
    .else
    ldp x18, x19, [\c, #LA64_CTX_X18]
    .endif
    ldp x20, x21, [\c, #LA64_CTX_X20]
    ldp x22, x23, [\c, #LA64_CTX_X22]
    ldp x24, x25, [\c, #LA64_CTX_X24]
    ldp x26, x27, [\c, #LA64_CTX_X26]
    ldp x28, x29, [\c, #LA64_CTX_X28]
    ldp x30, x3,  [\c, #LA64_CTX_X30_LR]
    ldr x17, [\c, #LA64_CTX_SP]
    mov sp, x17
    ldr x17, [\c, #LA64_CTX_FPCR]
    msr fpcr, x17
    ldp d8,  d9,  [\c, #LA64_CTX_D8]
    ldp d10, d11, [\c, #LA64_CTX_D10]
    ldp d12, d13, [\c, #LA64_CTX_D12]
    ldp d14, d15, [\c, #LA64_CTX_D14]
    br x3
.endm
.macro CjRebind cur, dst, thr, gslot
    str xzr, [\cur, #LCJT_OFF_THREAD]
    str \thr, [\dst, #LCJT_OFF_THREAD]
    str \dst, [\thr, #LTHR_OFF_CJTHREAD]
    str \dst, [\gslot]
.endm
.Lcj_ctx_trampoline:
    mov x29, xzr
    mov x30, xzr
    mov x0, x20
    blr x19
    brk #1
    .globl  cj_ctx_init
    .type   cj_ctx_init, %function
cj_ctx_init:
    .cfi_startproc
    and x1, x1, #-16
    stp xzr, x2,  [x0, #LA64_CTX_X18]
    stp x3,  xzr, [x0, #LA64_CTX_X20]
    stp xzr, xzr, [x0, #LA64_CTX_X22]
    stp xzr, xzr, [x0, #LA64_CTX_X24]
    stp xzr, xzr, [x0, #LA64_CTX_X26]
    stp x28, xzr, [x0, #LA64_CTX_X28]
    adr x4, .Lcj_ctx_trampoline
    stp xzr, x4, [x0, #LA64_CTX_X30_LR]
    str x1, [x0, #LA64_CTX_SP]
    mrs x4, fpcr
    str x4, [x0, #LA64_CTX_FPCR]
    ret
    .cfi_endproc
    .size   cj_ctx_init, .-cj_ctx_init
    .globl  cj_ctx_swap
    .type   cj_ctx_swap, %function
cj_ctx_swap:
    .cfi_startproc
    CjCtxSave x0
    CjCtxResume x1
    .cfi_endproc
    .size   cj_ctx_swap, .-cj_ctx_swap
// 2b. M:N CJThread scheduler context-switch stubs (thread@0x10, context@0x18, Thread.cjthread@0x10, cjthread0@0x18)
    .globl  CJThreadMcall, CJ_CJThreadMcall
    .set CJ_CJThreadMcall, CJThreadMcall
    .type   CJThreadMcall, %function
CJThreadMcall:
    .cfi_startproc
    mov x3, x0
    ldr x0, [x1]
    add x2, x0, #LCJT_OFF_CONTEXT
    CjCtxSave x2
    ldr x4, [x0, #LCJT_OFF_THREAD]
    ldr x5, [x4, #LTHR_OFF_CJTHREAD0]
    CjRebind x0, x5, x4, x1
    add x2, x5, #LCJT_OFF_CONTEXT
    ldr x17, [x2, #LA64_CTX_SP]
    mov sp, x17
    mov x30, xzr
    ldr x17, [x2, #LA64_CTX_FPCR]
    msr fpcr, x17
    br x3
    .cfi_endproc
    .size   CJThreadMcall, .-CJThreadMcall
    .globl  CJThreadMcallNosave, CJ_CJThreadMcallNosave
    .set CJ_CJThreadMcallNosave, CJThreadMcallNosave
    .type   CJThreadMcallNosave, %function
CJThreadMcallNosave:
    .cfi_startproc
    mov x3, x0
    ldr x0, [x1]
    ldr x4, [x0, #LCJT_OFF_THREAD]
    ldr x5, [x4, #LTHR_OFF_CJTHREAD0]
    CjRebind x0, x5, x4, x1
    add x2, x5, #LCJT_OFF_CONTEXT
    ldr x17, [x2, #LA64_CTX_SP]
    mov sp, x17
    mov x30, xzr
    ldr x17, [x2, #LA64_CTX_FPCR]
    msr fpcr, x17
    br x3
    .cfi_endproc
    .size   CJThreadMcallNosave, .-CJThreadMcallNosave
    .globl  CJThreadExecute, CJ_CJThreadExecute
    .set CJ_CJThreadExecute, CJThreadExecute
    .type   CJThreadExecute, %function
CJThreadExecute:
    .cfi_startproc
    ldr x5, [x1]
    ldr x4, [x5, #LCJT_OFF_THREAD]
    CjRebind x5, x0, x4, x1
    add x2, x0, #LCJT_OFF_CONTEXT
    CjCtxResume x2
    .cfi_endproc
    .size   CJThreadExecute, .-CJThreadExecute

    .globl  CJThreadContextInit, CJ_CJThreadContextInit
    .set CJ_CJThreadContextInit, CJThreadContextInit
    .type   CJThreadContextInit, %function
CJThreadContextInit:
    .cfi_startproc
    str xzr, [x0, #LA64_CTX_X29_FP]
    stp xzr, x1, [x0, #LA64_CTX_X30_LR]
    str x2, [x0, #LA64_CTX_SP]
    mrs x17, fpcr
    str x17, [x0, #LA64_CTX_FPCR]
    ret
    .cfi_endproc
    .size   CJThreadContextInit, .-CJThreadContextInit

    .globl  CJThreadContextGet, CJ_CJThreadContextGet
    .set CJ_CJThreadContextGet, CJThreadContextGet
    .type   CJThreadContextGet, %function
CJThreadContextGet:
    .cfi_startproc
    CjCtxSave x0
    ret
    .cfi_endproc
    .size   CJThreadContextGet, .-CJThreadContextGet

    .globl  CJThreadContextSet, CJ_CJThreadContextSet
    .set CJ_CJThreadContextSet, CJThreadContextSet
    .type   CJThreadContextSet, %function
CJThreadContextSet:
    .cfi_startproc
    CjCtxResume x0
    .cfi_endproc
    .size   CJThreadContextSet, .-CJThreadContextSet

// 3. Stack-pivot trampoline (cjthread0 mcall, StackGrow & @SystemStack)
    .globl  cj_stack_pivot_call
    .globl  cj_call_on_system_stack
    .set    cj_call_on_system_stack, cj_stack_pivot_call
    .type   cj_stack_pivot_call, %function
cj_stack_pivot_call:
    .cfi_startproc
    stp x29, x30, [sp, #-32]!
    .cfi_def_cfa_offset 32
    .cfi_offset x29, -32
    .cfi_offset x30, -24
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
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc
    .size   cj_stack_pivot_call, .-cj_stack_pivot_call

// 4. Safepoint & ZGC barrier slow-path full-register preservation stub (784B frame)
    .globl  cj_set_safepoint_handler
    .type   cj_set_safepoint_handler, %function
cj_set_safepoint_handler:
    adrp x1, g_cj_safepoint_handler
    str x0, [x1, :lo12:g_cj_safepoint_handler]
    ret
    .size   cj_set_safepoint_handler, .-cj_set_safepoint_handler

    .globl  cj_safepoint_poll_trampoline
    .globl  cj_safepoint_stub_entry
    .type   cj_safepoint_poll_trampoline, %function
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    .cfi_startproc
    sub sp, sp, #0x310
    .cfi_def_cfa_offset 0x310
    stp x29, x30, [sp, #0x00]
    mov x29, sp
    stp x0,  x1,  [sp, #0x10]
    stp x2,  x3,  [sp, #0x20]
    stp x4,  x5,  [sp, #0x30]
    stp x6,  x7,  [sp, #0x40]
    stp x8,  x9,  [sp, #0x50]
    stp x10, x11, [sp, #0x60]
    stp x12, x13, [sp, #0x70]
    stp x14, x15, [sp, #0x80]
    stp x16, x17, [sp, #0x90]
    stp x18, x19, [sp, #0xa0]
    stp x20, x21, [sp, #0xb0]
    stp x22, x23, [sp, #0xc0]
    stp x24, x25, [sp, #0xd0]
    stp x26, x27, [sp, #0xe0]
    stp x28, x29, [sp, #0xf0]
    mrs x30, nzcv
    str x30, [sp, #0x100]
    stp q0,  q1,  [sp, #0x110]
    stp q2,  q3,  [sp, #0x130]
    stp q4,  q5,  [sp, #0x150]
    stp q6,  q7,  [sp, #0x170]
    stp q8,  q9,  [sp, #0x190]
    stp q10, q11, [sp, #0x1b0]
    stp q12, q13, [sp, #0x1d0]
    stp q14, q15, [sp, #0x1f0]
    stp q16, q17, [sp, #0x210]
    stp q18, q19, [sp, #0x230]
    stp q20, q21, [sp, #0x250]
    stp q22, q23, [sp, #0x270]
    stp q24, q25, [sp, #0x290]
    stp q26, q27, [sp, #0x2b0]
    stp q28, q29, [sp, #0x2d0]
    stp q30, q31, [sp, #0x2f0]
    adrp x9, g_cj_safepoint_handler
    ldr x9, [x9, :lo12:g_cj_safepoint_handler]
    cbz x9, .Lsp_restore
    mov x0, sp
    mov x1, x28
    blr x9
.Lsp_restore:
    ldp q0,  q1,  [sp, #0x110]
    ldp q2,  q3,  [sp, #0x130]
    ldp q4,  q5,  [sp, #0x150]
    ldp q6,  q7,  [sp, #0x170]
    ldp q8,  q9,  [sp, #0x190]
    ldp q10, q11, [sp, #0x1b0]
    ldp q12, q13, [sp, #0x1d0]
    ldp q14, q15, [sp, #0x1f0]
    ldp q16, q17, [sp, #0x210]
    ldp q18, q19, [sp, #0x230]
    ldp q20, q21, [sp, #0x250]
    ldp q22, q23, [sp, #0x270]
    ldp q24, q25, [sp, #0x290]
    ldp q26, q27, [sp, #0x2b0]
    ldp q28, q29, [sp, #0x2d0]
    ldp q30, q31, [sp, #0x2f0]
    ldr x30, [sp, #0x100]
    msr nzcv, x30
    ldp x0,  x1,  [sp, #0x10]
    ldp x2,  x3,  [sp, #0x20]
    ldp x4,  x5,  [sp, #0x30]
    ldp x6,  x7,  [sp, #0x40]
    ldp x8,  x9,  [sp, #0x50]
    ldp x10, x11, [sp, #0x60]
    ldp x12, x13, [sp, #0x70]
    ldp x14, x15, [sp, #0x80]
    ldp x16, x17, [sp, #0x90]
    ldr x19,      [sp, #0xa8]
    ldp x20, x21, [sp, #0xb0]
    ldp x22, x23, [sp, #0xc0]
    ldp x24, x25, [sp, #0xd0]
    ldp x26, x27, [sp, #0xe0]
    ldr x28,      [sp, #0xf0]
    ldp x29, x30, [sp, #0x00]
    add sp, sp, #0x310
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc
    .size   cj_safepoint_poll_trampoline, .-cj_safepoint_poll_trampoline

// 5. Hardware TLS, SP/FP probes, pause, cycle counter & BSS root slots
    .globl  cj_read_sp
cj_read_sp:          mov x0, sp
    ret
    .globl  cj_read_fp
cj_read_fp:          mov x0, x29
    ret
    .ifdef .Llinux
// One initial-exec TLS word per native thread, private to this runtime image.
    .section .tbss,"awT",%nobits
    .p2align 3
    .globl  cj_carrier_tls_slot
    .hidden cj_carrier_tls_slot
    .type   cj_carrier_tls_slot, %tls_object
cj_carrier_tls_slot:
    .zero   8
    .size   cj_carrier_tls_slot, 8
    .text

    .globl  cj_tls_get_carrier
    .type   cj_tls_get_carrier, %function
cj_tls_get_carrier:
    adrp    x9, :gottprel:cj_carrier_tls_slot
    ldr     x9, [x9, #:gottprel_lo12:cj_carrier_tls_slot]
    mrs     x10, tpidr_el0
    ldr     x0, [x10, x9]
    ret
    .size   cj_tls_get_carrier, .-cj_tls_get_carrier

    .globl  cj_tls_set_carrier
    .type   cj_tls_set_carrier, %function
cj_tls_set_carrier:
    adrp    x9, :gottprel:cj_carrier_tls_slot
    ldr     x9, [x9, #:gottprel_lo12:cj_carrier_tls_slot]
    mrs     x10, tpidr_el0
    str     x0, [x10, x9]
    ret
    .size   cj_tls_set_carrier, .-cj_tls_set_carrier
    .endif

    .globl  cj_tls_base
cj_tls_base:         mrs x0, tpidr_el0
    ret
    .globl  cj_get_managed_tls
cj_get_managed_tls:  mov x0, x28
    ret
    .globl  cj_cpu_pause
cj_cpu_pause:        yield
    ret
    .globl  cj_cpu_ticks
cj_cpu_ticks:        mrs x0, cntvct_el0
    ret
    .globl  cj_rt_root_slot
cj_rt_root_slot:
    and x0, x0, #7
    adrp x1, cj_rt_root_slots_bss
    add x1, x1, :lo12:cj_rt_root_slots_bss
    add x0, x1, x0, lsl #3
    ret

// 6. Hardware Lock-Free Atomics (ARMv8.0-A LDXR/STXR + LDAR/STLR)
    .globl  cj_atomic_load_u32
cj_atomic_load_u32:      ldar w0, [x0]
    ret
    .globl  cj_atomic_store_u32
cj_atomic_store_u32:     stlr w1, [x0]
    ret
    .globl  cj_atomic_cas_u32
cj_atomic_cas_u32:
1:  ldaxr w3, [x0]
    cmp w3, w1
    b.ne 2f
    stlxr w4, w2, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret
2:  clrex
    mov w0, w3
    ret
    .globl  cj_atomic_xchg_u32
cj_atomic_xchg_u32:
1:  ldaxr w3, [x0]
    stlxr w4, w1, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret
    .globl  cj_atomic_fetch_add_u32
cj_atomic_fetch_add_u32:
1:  ldaxr w3, [x0]
    add w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret
    .globl  cj_atomic_fetch_or_u32
cj_atomic_fetch_or_u32:
1:  ldaxr w3, [x0]
    orr w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret
    .globl  cj_atomic_fetch_and_u32
cj_atomic_fetch_and_u32:
1:  ldaxr w3, [x0]
    and w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret
    .globl  cj_atomic_load_u64
cj_atomic_load_u64:      ldar x0, [x0]
    ret
    .globl  cj_atomic_store_u64
cj_atomic_store_u64:     stlr x1, [x0]
    ret
    .globl  cj_atomic_cas_u64
cj_atomic_cas_u64:
1:  ldaxr x3, [x0]
    cmp x3, x1
    b.ne 2f
    stlxr w4, x2, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret
2:  clrex
    mov x0, x3
    ret
    .globl  cj_atomic_xchg_u64
cj_atomic_xchg_u64:
1:  ldaxr x3, [x0]
    stlxr w4, x1, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret
    .globl  cj_atomic_fetch_add_u64
cj_atomic_fetch_add_u64:
1:  ldaxr x3, [x0]
    add x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret
    .globl  cj_atomic_fetch_or_u64
cj_atomic_fetch_or_u64:
1:  ldaxr x3, [x0]
    orr x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret
    .globl  cj_atomic_fetch_and_u64
cj_atomic_fetch_and_u64:
1:  ldaxr x3, [x0]
    and x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret
    .globl  cj_atomic_fence_acq
cj_atomic_fence_acq:     dmb ishld
    ret
    .globl  cj_atomic_fence_rel
    .globl  cj_atomic_fence_seqcst
cj_atomic_fence_rel:
cj_atomic_fence_seqcst:  dmb ish
    ret

// 7. Frame-preserving hook tables (sync & sched) and zero-C2N indirect C callback trampoline
    .globl  cj_sync_set_hooks
cj_sync_set_hooks:       adrp x9, g_cj_sync_hooks
    str x0, [x9, :lo12:g_cj_sync_hooks]
    ret
    .globl  cj_sched_set_hooks
cj_sched_set_hooks:      adrp x9, g_cj_sched_hooks
    str x0, [x9, :lo12:g_cj_sched_hooks]
    ret

    .globl  cj_sync_hook_call
cj_sync_hook_call:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    adrp x9, g_cj_sync_hooks
    ldr x9, [x9, :lo12:g_cj_sync_hooks]
    cbz x9, 1f
    ldr x9, [x9, x0, lsl #3]
    mov x0, x1
    mov x1, x2
    mov x2, x3
    blr x9
    b 2f
1:  mov x0, #0
2:  ldp x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc

    .globl  cj_sched_hook_call
cj_sched_hook_call:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    adrp x9, g_cj_sched_hooks
    ldr x9, [x9, :lo12:g_cj_sched_hooks]
    cbz x9, 1f
    ldr x9, [x9, x0, lsl #3]
    mov x0, x1
    mov x1, x2
    mov x2, x3
    mov x3, x4
    blr x9
    b 2f
1:  mov x0, #0
2:  ldp x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc

    .globl  cj_call_fn3
cj_call_fn3:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    cbz x0, 1f
    mov x9, x0
    mov x0, x1
    mov x1, x2
    mov x2, x3
    blr x9
    b 2f
1:  mov x0, #0
2:  ldp x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc

    .globl  cj_call_fn3_with_tls
cj_call_fn3_with_tls:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    str x28, [sp, #-16]!
    .cfi_def_cfa_offset 32
    .cfi_offset x28, -32
    cbz x0, 1f
    mov x9, x0
    mov x28, x4
    mov x0, x1
    mov x1, x2
    mov x2, x3
    blr x9
.Ltls_call_return:
1:  ldr x28, [sp], #16
    .cfi_restore x28
    .cfi_def_cfa_offset 16
    ldp x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    .cfi_restore x29
    .cfi_restore x30
    ret
    .cfi_endproc

    // Exact managed-to-native boundary for an escaping initializer exception.
    .globl cj_tls_call_return_pc
cj_tls_call_return_pc:
    adr x0, .Ltls_call_return
    ret

    .globl  cj_api_set_hooks
cj_api_set_hooks: adrp x9, g_cj_api_hooks
    str x0, [x9, :lo12:g_cj_api_hooks]
    ret
    .globl  cj_api_hook_call
cj_api_hook_call:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    adrp x9, g_cj_api_hooks
    ldr x9, [x9, :lo12:g_cj_api_hooks]
    cbz x9, 1f
    ldr x9, [x9, x0, lsl #3]
    cbz x9, 1f
    mov x0, x1
    mov x1, x2
    mov x2, x3
    mov x3, x4
    blr x9
    b 2f
1:  mov x0, #0
2:  ldp x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc

    .section .note.GNU-stack,"",@progbits
"#, options(att_syntax))
