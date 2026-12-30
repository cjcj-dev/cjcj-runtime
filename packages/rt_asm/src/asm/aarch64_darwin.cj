// Layer 0a (`rt_asm`) — Complete Pure-Cangjie Darwin AArch64 (macOS arm64 & iOS arm64/sim)
// Irreducible Assembly Substrate & Runtime Stubs.
//
// Target ABI: Apple AAPCS64 LP64 (Mach-O leading `_` symbol prefix):
//   - `x28` = ThreadLocalData*
//   - `x18` = platform-reserved on Darwin (NEVER overwritten on context resume or safepoint restore)
//   - `tpidrro_el0 & ~7` = Apple arm64 pthread TSD base
//   - `.subsections_via_symbols` for ld64 atom dead-stripping

// =============================================================================
// 0. BSS Root & Hook Tables
// =============================================================================

package rt_asm

@When[asm_arch == "aarch64" && asm_os == "darwin"]
globalAsm(#"
    .section __DATA,__bss
    .p2align 3
    .globl _g_cj_safepoint_handler
_g_cj_safepoint_handler:
    .space 8
_g_cj_sync_hooks:
    .space 8
_g_cj_sched_hooks:
    .space 8
_g_cj_api_hooks:
    .space 8
_g_cj_darwin_syscall_handler:
    .space 8
    .p2align 6
    .globl _cj_rt_root_slots_bss
_cj_rt_root_slots_bss:
    .space 64

    .section __TEXT,__const
Lgate_head:
    .ascii "cjcj: CPU feature check failed; missing: LSE\n"
Lgate_head_end:

    .section __TEXT,__text,regular,pure_instructions
    .p2align 2

// =============================================================================
// 1. Darwin Syscall Bridge Hook (`cj_sys_syscall6`)
// =============================================================================

    .globl _cj_darwin_set_syscall_handler
_cj_darwin_set_syscall_handler:
    .cfi_startproc
    adrp x1, _g_cj_darwin_syscall_handler@PAGE
    str  x0, [x1, _g_cj_darwin_syscall_handler@PAGEOFF]
    ret
    .cfi_endproc

    .globl _cj_sys_syscall6
_cj_sys_syscall6:
    .cfi_startproc
    adrp x9, _g_cj_darwin_syscall_handler@PAGE
    ldr  x9, [x9, _g_cj_darwin_syscall_handler@PAGEOFF]
    cbz  x9, Lsys6_default
    br   x9
Lsys6_default:
    b    _cjDarwinSyscall6
    .cfi_endproc

// Darwin arm64 passes the variadic third fcntl argument on the stack.
    .globl _cj_darwin_fcntl
_cj_darwin_fcntl:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    .cfi_def_cfa_register x29
    str x2, [sp, #-16]!
    bl _fcntl
    add sp, sp, #16
    ldp x29, x30, [sp], #16
    .cfi_def_cfa sp, 0
    ret
    .cfi_endproc

// =============================================================================
// 2. Cooperative Context Switch & M:N CJThread Scheduler Stubs (192B CjContextA64)
//    Apple arm64 reserves x18: saved for ABI slot parity, NEVER restored.
// =============================================================================

.macro CjCtxSave c
    stp x18, x19, [\c, #LA64_CTX_X18]
    stp x20, x21, [\c, #LA64_CTX_X20]
    stp x22, x23, [\c, #LA64_CTX_X22]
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
    ldr x19, [\c, #LA64_CTX_X19]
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
    br  x3
.endm

.macro CjRebind cur, dst, thr, gslot
    str xzr, [\cur, #LCJT_OFF_THREAD]
    str \thr, [\dst, #LCJT_OFF_THREAD]
    str \dst, [\thr, #LTHR_OFF_CJTHREAD]
    str \dst, [\gslot]
.endm

Lcj_ctx_trampoline:
    mov x29, xzr
    mov x30, xzr
    mov x0, x20
    blr x19
    brk #1

    .globl _cj_ctx_init
_cj_ctx_init:
    .cfi_startproc
    and x1, x1, #-16
    stp xzr, x2,  [x0, #LA64_CTX_X18]
    stp x3,  xzr, [x0, #LA64_CTX_X20]
    stp xzr, xzr, [x0, #LA64_CTX_X22]
    stp xzr, xzr, [x0, #LA64_CTX_X24]
    stp xzr, xzr, [x0, #LA64_CTX_X26]
    stp x28, xzr, [x0, #LA64_CTX_X28]
    adrp x4, Lcj_ctx_trampoline@PAGE
    add  x4, x4, Lcj_ctx_trampoline@PAGEOFF
    stp xzr, x4,  [x0, #LA64_CTX_X30_LR]
    str x1,       [x0, #LA64_CTX_SP]
    mrs x4, fpcr
    str x4,       [x0, #LA64_CTX_FPCR]
    ret
    .cfi_endproc

    .globl _cj_ctx_swap
_cj_ctx_swap:
    .cfi_startproc
    CjCtxSave x0
    CjCtxResume x1
    .cfi_endproc

    .globl _CJThreadMcall
_CJThreadMcall:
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
    br  x3
    .cfi_endproc

    .globl _CJThreadMcallNosave
_CJThreadMcallNosave:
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
    br  x3
    .cfi_endproc

    .globl _CJThreadExecute
_CJThreadExecute:
    .cfi_startproc
    ldr x5, [x1]
    ldr x4, [x5, #LCJT_OFF_THREAD]
    CjRebind x5, x0, x4, x1
    add x2, x0, #LCJT_OFF_CONTEXT
    CjCtxResume x2
    .cfi_endproc

    .globl _CJThreadContextInit
_CJThreadContextInit:
    .cfi_startproc
    str xzr, [x0, #LA64_CTX_X29_FP]
    stp xzr, x1, [x0, #LA64_CTX_X30_LR]
    str x2,  [x0, #LA64_CTX_SP]
    mrs x17, fpcr
    str x17, [x0, #LA64_CTX_FPCR]
    ret
    .cfi_endproc

    .globl _CJThreadContextGet
_CJThreadContextGet:
    .cfi_startproc
    CjCtxSave x0
    ret
    .cfi_endproc

    .globl _CJThreadContextSet
_CJThreadContextSet:
    .cfi_startproc
    CjCtxResume x0
    .cfi_endproc

// =============================================================================
// 3. Stack-Pivot Trampoline (`cj_stack_pivot_call` / `cj_call_on_system_stack`)
// =============================================================================

    .globl _cj_stack_pivot_call
    .globl _cj_call_on_system_stack
_cj_stack_pivot_call:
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
_cj_call_on_system_stack:
    b _cj_stack_pivot_call

// =============================================================================
// 4. Safepoint Poll Trampoline (784B full-register frame, preserves x18 & q0..q31)
// =============================================================================

    .globl _cj_set_safepoint_handler
_cj_set_safepoint_handler:
    .cfi_startproc
    adrp x1, _g_cj_safepoint_handler@PAGE
    str  x0, [x1, _g_cj_safepoint_handler@PAGEOFF]
    ret
    .cfi_endproc

    .globl _cj_safepoint_poll_trampoline
    .globl _cj_safepoint_stub_entry
_cj_safepoint_poll_trampoline:
_cj_safepoint_stub_entry:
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
    adrp x9, _g_cj_safepoint_handler@PAGE
    ldr  x9, [x9, _g_cj_safepoint_handler@PAGEOFF]
    cbz  x9, Lsp_tramp_restore
    mov  x0, sp
    mov  x1, x28
    blr  x9
Lsp_tramp_restore:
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
    // Preserve Apple platform register x18, restore x19 only.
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

// =============================================================================
// 5. Hardware TLS, SP/FP Probes, Pause, Cycle Counter & BSS Root Slots
// =============================================================================

    .globl _cj_read_sp
_cj_read_sp:
    mov x0, sp
    ret

    .globl _cj_read_fp
_cj_read_fp:
    mov x0, x29
    ret

    .globl _cj_tls_base
_cj_tls_base:
    // Apple arm64 stores pthread TSD base in TPIDRRO_EL0 with low 3 bits = CPU number.
    mrs x0, tpidrro_el0
    bic x0, x0, #7
    ret

    .globl _cj_get_managed_tls
_cj_get_managed_tls:
    mov x0, x28
    ret

    .globl _cj_cpu_pause
_cj_cpu_pause:
    yield
    ret

    .globl _cj_cpu_ticks
_cj_cpu_ticks:
    mrs x0, cntvct_el0
    ret

    .globl _cj_rt_root_slot
_cj_rt_root_slot:
    and  x0, x0, #7
    adrp x1, _cj_rt_root_slots_bss@PAGE
    add  x1, x1, _cj_rt_root_slots_bss@PAGEOFF
    add  x0, x1, x0, lsl #3
    ret

// =============================================================================
// 6. Hardware Lock-Free Atomics (ARMv8.0-A LDXR/STXR + LDAR/STLR)
// =============================================================================

    .globl _cj_atomic_load_u32
_cj_atomic_load_u32:
    ldar w0, [x0]
    ret

    .globl _cj_atomic_store_u32
_cj_atomic_store_u32:
    stlr w1, [x0]
    ret

    .globl _cj_atomic_cas_u32
_cj_atomic_cas_u32:
1:  ldaxr w3, [x0]
    cmp   w3, w1
    b.ne  2f
    stlxr w4, w2, [x0]
    cbnz  w4, 1b
    mov   w0, w3
    ret
2:  clrex
    mov   w0, w3
    ret

    .globl _cj_atomic_xchg_u32
_cj_atomic_xchg_u32:
1:  ldaxr w3, [x0]
    stlxr w4, w1, [x0]
    cbnz  w4, 1b
    mov   w0, w3
    ret

    .globl _cj_atomic_fetch_add_u32
_cj_atomic_fetch_add_u32:
1:  ldaxr w3, [x0]
    add   w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz  w4, 1b
    mov   w0, w3
    ret

    .globl _cj_atomic_fetch_or_u32
_cj_atomic_fetch_or_u32:
1:  ldaxr w3, [x0]
    orr   w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz  w4, 1b
    mov   w0, w3
    ret

    .globl _cj_atomic_fetch_and_u32
_cj_atomic_fetch_and_u32:
1:  ldaxr w3, [x0]
    and   w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz  w4, 1b
    mov   w0, w3
    ret

    .globl _cj_atomic_load_u64
_cj_atomic_load_u64:
    ldar x0, [x0]
    ret

    .globl _cj_atomic_store_u64
_cj_atomic_store_u64:
    stlr x1, [x0]
    ret

    .globl _cj_atomic_cas_u64
_cj_atomic_cas_u64:
1:  ldaxr x3, [x0]
    cmp   x3, x1
    b.ne  2f
    stlxr w4, x2, [x0]
    cbnz  w4, 1b
    mov   x0, x3
    ret
2:  clrex
    mov   x0, x3
    ret

    .globl _cj_atomic_xchg_u64
_cj_atomic_xchg_u64:
1:  ldaxr x3, [x0]
    stlxr w4, x1, [x0]
    cbnz  w4, 1b
    mov   x0, x3
    ret

    .globl _cj_atomic_fetch_add_u64
_cj_atomic_fetch_add_u64:
1:  ldaxr x3, [x0]
    add   x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz  w4, 1b
    mov   x0, x3
    ret

    .globl _cj_atomic_fetch_or_u64
_cj_atomic_fetch_or_u64:
1:  ldaxr x3, [x0]
    orr   x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz  w4, 1b
    mov   x0, x3
    ret

    .globl _cj_atomic_fetch_and_u64
_cj_atomic_fetch_and_u64:
1:  ldaxr x3, [x0]
    and   x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz  w4, 1b
    mov   x0, x3
    ret

    .globl _cj_atomic_fence_acq
_cj_atomic_fence_acq:
    dmb ishld
    ret

    .globl _cj_atomic_fence_rel
    .globl _cj_atomic_fence_seqcst
_cj_atomic_fence_rel:
_cj_atomic_fence_seqcst:
    dmb ish
    ret

// Internal `rt_obj` atomic helpers (Mach-O leading `_` on `__atomic_*`)
    .globl ___atomic_load_2
___atomic_load_2:
    .cfi_startproc
    ldarh w0, [x0]
    ret
    .cfi_endproc

    .globl ___atomic_load_4
___atomic_load_4:
    .cfi_startproc
    ldar w0, [x0]
    ret
    .cfi_endproc

    .globl ___atomic_load_8
___atomic_load_8:
    .cfi_startproc
    ldar x0, [x0]
    ret
    .cfi_endproc

    .globl ___atomic_store_2
___atomic_store_2:
    .cfi_startproc
    stlrh w1, [x0]
    ret
    .cfi_endproc

    .globl ___atomic_store_4
___atomic_store_4:
    .cfi_startproc
    stlr w1, [x0]
    ret
    .cfi_endproc

    .globl ___atomic_store_8
___atomic_store_8:
    .cfi_startproc
    stlr x1, [x0]
    ret
    .cfi_endproc

    .globl ___atomic_fetch_or_2
___atomic_fetch_or_2:
    .cfi_startproc
1:  ldaxrh w2, [x0]
    orr    w3, w2, w1
    stlxrh w4, w3, [x0]
    cbnz   w4, 1b
    mov    w0, w2
    ret
    .cfi_endproc

    .globl ___atomic_fetch_and_2
___atomic_fetch_and_2:
    .cfi_startproc
1:  ldaxrh w2, [x0]
    and    w3, w2, w1
    stlxrh w4, w3, [x0]
    cbnz   w4, 1b
    mov    w0, w2
    ret
    .cfi_endproc

// =============================================================================
// 7. Frame-Preserving Hook Tables (sync / sched / api) & Indirect Trampoline
// =============================================================================

    .globl _cj_sync_set_hooks
_cj_sync_set_hooks:
    adrp x9, _g_cj_sync_hooks@PAGE
    str  x0, [x9, _g_cj_sync_hooks@PAGEOFF]
    ret

    .globl _cj_sched_set_hooks
_cj_sched_set_hooks:
    adrp x9, _g_cj_sched_hooks@PAGE
    str  x0, [x9, _g_cj_sched_hooks@PAGEOFF]
    ret

    .globl _cj_api_set_hooks
_cj_api_set_hooks:
    adrp x9, _g_cj_api_hooks@PAGE
    str  x0, [x9, _g_cj_api_hooks@PAGEOFF]
    ret

    .globl _cj_sync_hook_call
_cj_sync_hook_call:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    adrp x9, _g_cj_sync_hooks@PAGE
    ldr  x9, [x9, _g_cj_sync_hooks@PAGEOFF]
    cbz  x9, 1f
    ldr  x9, [x9, x0, lsl #3]
    cbz  x9, 1f
    mov  x0, x1
    mov  x1, x2
    mov  x2, x3
    blr  x9
    b    2f
1:  mov  x0, #0
2:  ldp  x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc

    .globl _cj_sched_hook_call
_cj_sched_hook_call:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    adrp x9, _g_cj_sched_hooks@PAGE
    ldr  x9, [x9, _g_cj_sched_hooks@PAGEOFF]
    cbz  x9, 1f
    ldr  x9, [x9, x0, lsl #3]
    cbz  x9, 1f
    mov  x0, x1
    mov  x1, x2
    mov  x2, x3
    mov  x3, x4
    blr  x9
    b    2f
1:  mov  x0, #0
2:  ldp  x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc

    .globl _cj_api_hook_call
_cj_api_hook_call:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    adrp x9, _g_cj_api_hooks@PAGE
    ldr  x9, [x9, _g_cj_api_hooks@PAGEOFF]
    cbz  x9, 1f
    ldr  x9, [x9, x0, lsl #3]
    cbz  x9, 1f
    mov  x0, x1
    mov  x1, x2
    mov  x2, x3
    mov  x3, x4
    blr  x9
    b    2f
1:  mov  x0, #0
2:  ldp  x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc

    .globl  _cj_call_fn3_with_tls
_cj_call_fn3_with_tls:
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
L_tls_call_return:
1:  ldr x28, [sp], #16
    .cfi_restore x28
    .cfi_def_cfa_offset 16
    ldp x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    .cfi_restore x29
    .cfi_restore x30
    ret
    .cfi_endproc

    .globl _cj_tls_call_return_pc
_cj_tls_call_return_pc:
    adr x0, L_tls_call_return
    ret

    .globl _cj_call_fn3
_cj_call_fn3:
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
    b   2f
1:  mov x0, #0
2:  ldp x29, x30, [sp], #16
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc

// =============================================================================
// 8. Freestanding Package Lifecycle Stubs (`__CGP*`) & CPU Gate (`__CGP_cjcj_cpu_gate`)
// =============================================================================

.macro FreestandingPkgInitStub symName
    .p2align 2
    .globl _\symName
_\symName:
    .cfi_startproc
    ret
    .cfi_endproc
.endm

.macro FreestandingPkgInitStubs pkgLen, pkgName
    FreestandingPkgInitStub _CGP\pkgLen\pkgName\()iiHv
    FreestandingPkgInitStub _CGP\pkgLen\pkgName\()ilHv
    FreestandingPkgInitStub _CGP\pkgLen\pkgName\()ifHv
.endm

    FreestandingPkgInitStubs 6, rt_obj
    FreestandingPkgInitStubs 6, rt_asm
    FreestandingPkgInitStubs 6, rt_sys
    FreestandingPkgInitStubs 6, rt_mem
    FreestandingPkgInitStubs 9, rt_loader
    FreestandingPkgInitStubs 6, rt_zgc
    FreestandingPkgInitStubs 8, rt_sched
    FreestandingPkgInitStubs 12, rt_zgc_cycle
    FreestandingPkgInitStubs 7, rt_sync
    FreestandingPkgInitStubs 5, rt_eh
    FreestandingPkgInitStubs 6, rt_api
    FreestandingPkgInitStubs 7, rt_diag
    FreestandingPkgInitStubs 6, rt_net

// Apple Silicon (ARMv8.1+ A11/M1 and newer) unconditionally implements LSE atomics.
// Bit 63 is reserved for the surgical negative test path.
    .p2align 2
    .globl __CGP_cjcj_cpu_gate
__CGP_cjcj_cpu_gate:
    .cfi_startproc
    tbz  x0, #63, Lgate_a64_ok
    stp  x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov  x29, sp
    mov  x0, #2
    adrp x1, Lgate_head@PAGE
    add  x1, x1, Lgate_head@PAGEOFF
    mov  x2, #(Lgate_head_end - Lgate_head)
    bl   _write
    mov  x0, #1
    bl   __exit
Lgate_a64_ok:
    ret
    .cfi_endproc

// =============================================================================
// 9. Irreducible Cangjie Runtime Stubs (AArch64 Mach-O)
//    Ported from `arch/aarch64_macos/*.S` & `arch/aarch64_ios/I2NStub.S`.
// =============================================================================

// 9a. _CJ_MCC_C2NStub
    .p2align 2
    .globl _CJ_MCC_C2NStub
_CJ_MCC_C2NStub:
    ldp  x9, x10, [sp]
    add  sp, sp, #16
    .cfi_startproc
    stp  x29, x30, [sp, #-256]!
    .cfi_adjust_cfa_offset 256
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov  x29, sp
    .cfi_def_cfa_register x29
    stp  x19, x20, [sp, #0x20]
    .cfi_rel_offset x19, 0x20
    .cfi_rel_offset x20, 0x28
    stp  x21, x22, [sp, #0x30]
    .cfi_rel_offset x21, 0x30
    .cfi_rel_offset x22, 0x38
    stp  x23, x24, [sp, #0x40]
    .cfi_rel_offset x23, 0x40
    .cfi_rel_offset x24, 0x48
    stp  x25, x26, [sp, #0x50]
    .cfi_rel_offset x25, 0x50
    .cfi_rel_offset x26, 0x58
    stp  x27, x28, [sp, #0x60]
    .cfi_rel_offset x27, 0x60
    .cfi_rel_offset x28, 0x68
    stp  x8,  x9,  [sp, #0x70]
    stp  q0,  q1,  [sp, #0x80]
    stp  q2,  q3,  [sp, #0xa0]
    stp  q4,  q5,  [sp, #0xc0]
    stp  q6,  q7,  [sp, #0xe0]
L_unwindPCForC2NStubStart:
    mov  x20, x0
    mov  x21, x1
    mov  x22, x2
    mov  x23, x3
    mov  x24, x4
    mov  x25, x5
    mov  x26, x6
    mov  x27, x7
    mov  x19, x10
    bl   _CJ_CJThreadStackGuardGet
    add  x0, x19, x0
    mov  x1, sp
    cmp  x1, x0
    ble  L_c2n_stack_check_fail
L_c2n_stack_ok:
    mov  x2, x28
    add  x28, sp, #256
    add  x19, x28, x19
    mov  x1, x29
    adr  x0, L_unwindPCForC2NStub
L_unwindPCForC2NStub:
    bl   _MRT_C2N_Enter
    str  x0, [sp, #0x10]
    ldp  x8,  x9,  [sp, #0x70]
    ldp  q0,  q1,  [sp, #0x80]
    ldp  q2,  q3,  [sp, #0xa0]
    ldp  q4,  q5,  [sp, #0xc0]
    ldp  q6,  q7,  [sp, #0xe0]
L_c2n_copy:
    cmp  x19, x28
    ble  L_c2n_copy_end
    ldp  x1, x2, [x19, #-16]!
    stp  x1, x2, [sp,  #-16]!
    b    L_c2n_copy
L_c2n_copy_end:
    mov  x0, x20
    mov  x1, x21
    mov  x2, x22
    mov  x3, x23
    mov  x4, x24
    mov  x5, x25
    mov  x6, x26
    mov  x7, x27
    blr  x9
    mov  x21, x0
    mov  x22, x1
    mov  x23, x2
    mov  x24, x3
    mov  x25, x8
    mov  sp, x29
    .cfi_def_cfa_register sp
    stp  d0, d1, [sp, #0x80]
    stp  d2, d3, [sp, #0x90]
    ldr  x0, [x29, #0x10]
    mov  x1, xzr
    bl   _MRT_C2N_Leave
    str  x0, [sp, #0x68]
    mov  x0, x21
    mov  x1, x22
    mov  x2, x23
    mov  x3, x24
    mov  x8, x25
L_unwindPCForC2NStubEnd:
    .cfi_remember_state
    ldp  d0, d1, [sp, #0x80]
    ldp  d2, d3, [sp, #0x90]
L_c2n_stack_restore:
    ldp  x19, x20, [sp, #0x20]
    .cfi_restore x19
    .cfi_restore x20
    ldp  x21, x22, [sp, #0x30]
    .cfi_restore x21
    .cfi_restore x22
    ldp  x23, x24, [sp, #0x40]
    .cfi_restore x23
    .cfi_restore x24
    ldp  x25, x26, [sp, #0x50]
    .cfi_restore x25
    .cfi_restore x26
    ldp  x27, x28, [sp, #0x60]
    .cfi_restore x27
    .cfi_restore x28
    ldp  x29, x30, [sp], #256
    .cfi_adjust_cfa_offset -256
    .cfi_restore x29
    .cfi_restore x30
    ret
    .cfi_restore_state
L_unwindPCForC2NFailureStart:
L_c2n_stack_check_fail:
    mov  x0, sp
    mov  x1, x19
    bl   _MRT_C2N_TryGrowStack
    cbnz x0, L_c2n_stack_ok
    mov  w0, #0
    bl   _MCC_ThrowStackOverflowError
    cbnz x0, L_c2n_throw_sof
    bl   _MRT_GetThreadLocalData
    str  x0, [sp, #0x68]
    b    L_c2n_stack_restore
L_c2n_throw_sof:
    ldp  x19, x20, [sp, #0x20]
    ldp  x21, x22, [sp, #0x30]
    ldp  x23, x24, [sp, #0x40]
    ldp  x25, x26, [sp, #0x50]
    ldp  x27, x28, [sp, #0x60]
    ldp  x29, x30, [sp], #256
    b    _CJ_MCC_ThrowException
L_unwindPCForC2NFailureEnd:
    .cfi_endproc

    .globl _unwindPCForC2NStub
_unwindPCForC2NStub = L_unwindPCForC2NStub
    .globl _unwindPCForC2NStubStart
_unwindPCForC2NStubStart = L_unwindPCForC2NStubStart
    .globl _unwindPCForC2NStubEnd
_unwindPCForC2NStubEnd = L_unwindPCForC2NStubEnd
    .globl _unwindPCForC2NFailureStart
_unwindPCForC2NFailureStart = L_unwindPCForC2NFailureStart
    .globl _unwindPCForC2NFailureEnd
_unwindPCForC2NFailureEnd = L_unwindPCForC2NFailureEnd

// 9b. _CJ_MCC_I2NStub (interpreter-to-native bridge, `aarch64_ios/I2NStub.S`)
    .p2align 2
    .globl _CJ_MCC_I2NStub
_CJ_MCC_I2NStub:
    .cfi_startproc
    stp  x29, x30, [sp, #-208]!
    .cfi_adjust_cfa_offset 208
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov  x29, sp
    .cfi_def_cfa_register x29
    str  x28, [sp, #0x10]
    .cfi_rel_offset x28, 0x10
    str  x4,  [sp, #0x18]
    stp  x0,  x1, [sp, #0x20]
    stp  x2,  x3, [sp, #0x30]
    stp  q0,  q1, [sp, #0x40]
    stp  q2,  q3, [sp, #0x60]
    stp  q4,  q5, [sp, #0x80]
    stp  q6,  q7, [sp, #0xa0]
    mov  x28, x5
    mov  x1,  x29
    adr  x0,  L_i2n_unwind_pc
L_i2n_unwind_pc:
    mov  x2,  x28
    bl   _MRT_SaveC2NContext
    mov  x0,  #0
    bl   _MRT_EnterSaferegion
    and  x0,  x0, #0xff
    str  x0,  [sp, #0xc0]
    ldp  x0,  x1, [sp, #0x20]
    ldp  x2,  x3, [sp, #0x30]
    ldp  q0,  q1, [sp, #0x40]
    ldp  q2,  q3, [sp, #0x60]
    ldp  q4,  q5, [sp, #0x80]
    ldp  q6,  q7, [sp, #0xa0]
    ldr  x9,  [sp, #0x18]
    blr  x9
    stp  x0,  x1, [sp, #0x20]
    stp  x2,  x3, [sp, #0x30]
    str  x8,  [sp, #0x18]
    stp  d0,  d1, [sp, #0x40]
    stp  d2,  d3, [sp, #0x50]
    ldr  x9,  [sp, #0xc0]
    cbz  x9,  L_i2n_no_leave
    bl   _MRT_LeaveNative
L_i2n_no_leave:
    bl   _MRT_GetThreadLocalData
    bl   _MRT_DeleteC2NContext
    mov  x0,  #0
    bl   _MRT_ThrowPendingException
    ldp  x0,  x1, [sp, #0x20]
    ldp  x2,  x3, [sp, #0x30]
    ldr  x8,  [sp, #0x18]
    ldp  d0,  d1, [sp, #0x40]
    ldp  d2,  d3, [sp, #0x50]
    ldr  x28, [sp, #0x10]
    .cfi_restore x28
    ldp  x29, x30, [sp], #208
    .cfi_adjust_cfa_offset -208
    .cfi_restore x29
    .cfi_restore x30
    ret
    .cfi_endproc

    .globl _CJ_MCC_I2NStubEnd
_CJ_MCC_I2NStubEnd:
    nop

// 9c. _CJ_MCC_N2CStub, _ExecuteCangjieStub, _ApplyCangjieMethodStub*, personality stubs
    .p2align 2
    .globl _CJ_MCC_N2CStub
_CJ_MCC_N2CStub:
L_n2c_range_start:
    ldp  x9, x10, [sp]
    add  sp, sp, #16
    .cfi_startproc
    add  x30, x30, #2
    stp  x29, x30, [sp, #-304]!
    .cfi_adjust_cfa_offset 304
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    stp  x19, x20, [sp, #0x50]
    .cfi_rel_offset x19, 0x50
    .cfi_rel_offset x20, 0x58
    stp  x21, x22, [sp, #0x60]
    .cfi_rel_offset x21, 0x60
    .cfi_rel_offset x22, 0x68
    stp  x23, x24, [sp, #0x70]
    .cfi_rel_offset x23, 0x70
    .cfi_rel_offset x24, 0x78
    stp  x25, x26, [sp, #0x80]
    .cfi_rel_offset x25, 0x80
    .cfi_rel_offset x26, 0x88
    stp  x27, x28, [sp, #0x90]
    .cfi_rel_offset x27, 0x90
    .cfi_rel_offset x28, 0x98
    stp  x8,  x9,  [sp, #0xa0]
    stp  q0,  q1,  [sp, #0xb0]
    stp  q2,  q3,  [sp, #0xd0]
    stp  q4,  q5,  [sp, #0xf0]
    stp  q6,  q7,  [sp, #0x110]
    mov  x20, x0
    mov  x21, x1
    mov  x22, x2
    mov  x23, x3
    mov  x24, x4
    mov  x25, x5
    mov  x26, x6
    mov  x27, x7
    add  x28, sp, #304
    add  x19, x28, x10
    mov  x29, sp
    .cfi_def_cfa_register x29
    bl   _MRT_NewForeignCJThread
    str  x0, [sp, #0x48]
    bl   _MRT_LeaveSaferegion
    str  x0, [sp, #0x40]
    mov  x0, x29
    bl   _MRT_SaveTopManagedContextToN2CStub
    mov  x0, #0
    bl   _MRT_SetNativeStackPin
    bl   _MRT_GetThreadLocalData
    ldp  x8,  x9,  [sp, #0xa0]
    ldp  q0,  q1,  [sp, #0xb0]
    ldp  q2,  q3,  [sp, #0xd0]
    ldp  q4,  q5,  [sp, #0xf0]
    ldp  q6,  q7,  [sp, #0x110]
    sub  x10, x19, x28
L_n2c_copy:
    cmp  x19, x28
    ble  L_n2c_copy_end
    ldp  x1, x2, [x19, #-16]!
    stp  x1, x2, [sp,  #-16]!
    b    L_n2c_copy
L_n2c_copy_end:
    mov  x19, x10
    mov  x28, x0
    mov  x0, x20
    mov  x1, x21
    mov  x2, x22
    mov  x3, x23
    mov  x4, x24
    mov  x5, x25
    mov  x6, x26
    mov  x7, x27
    blr  x9
L_unwindPCForN2CStub:
    adr  x16, L_n2c_range_start
    cmp  x0, x16
    b.lo L_n2c_ret_ok
    adr  x16, L_n2c_range_end
    cmp  x0, x16
    b.hs L_n2c_ret_ok
    mov  x0, xzr
    mov  x1, xzr
L_n2c_ret_ok:
    mov  x21, x0
    mov  x22, x1
    mov  x23, x2
    mov  x24, x3
    mov  x25, x8
    stp  d0, d1, [x29, #0xb0]
    stp  d2, d3, [x29, #0xc0]
    mov  sp, x29
    mov  x0, #1
    bl   _MRT_SetNativeStackPin
    mov  x0, x29
    bl   _MRT_RestoreTopManagedContextFromN2CStub
    ldr  x0, [x29, #0x48]
    cbz  x0, L_n2c_no_need_end
    bl   _MRT_EndForeignCJThread
    cmp  x0, #1
    beq  L_n2c_none_enter
L_n2c_no_need_end:
    ldr  x0, [x29, #0x40]
    cbz  x0, L_n2c_none_enter
    mov  x0, #0
    bl   _MRT_EnterSaferegion
L_n2c_none_enter:
    mov  x0, x21
    mov  x1, x22
    mov  x2, x23
    mov  x3, x24
    mov  x8, x25
    ldp  d0, d1, [sp, #0xb0]
    ldp  d2, d3, [sp, #0xc0]
    mov  sp, x29
    .cfi_def_cfa_register sp
    ldp  x19, x20, [sp, #0x50]
    .cfi_restore x19
    .cfi_restore x20
    ldp  x21, x22, [sp, #0x60]
    .cfi_restore x21
    .cfi_restore x22
    ldp  x23, x24, [sp, #0x70]
    .cfi_restore x23
    .cfi_restore x24
    ldp  x25, x26, [sp, #0x80]
    .cfi_restore x25
    .cfi_restore x26
    ldp  x27, x28, [sp, #0x90]
    .cfi_restore x27
    .cfi_restore x28
    ldp  x29, x30, [sp], #304
    .cfi_adjust_cfa_offset -304
    .cfi_restore x29
    .cfi_restore x30
    sub  x30, x30, #2
    ret
L_n2c_range_end:
    .cfi_endproc

    .globl _unwindPCForN2CStub
_unwindPCForN2CStub = L_unwindPCForN2CStub

    .p2align 2
    .globl _ExecuteCangjieStub
_ExecuteCangjieStub:
    .cfi_startproc
    stp x28, x30, [sp, #-16]!
    mov x28, x4
    mov x8,  x5
    blr x3
    ldp x28, x30, [sp], #16
    ret
    .cfi_endproc

    .p2align 2
    .globl _ApplyCangjieMethodStub
    .globl _ApplyCangjieMethodStubFloat32
    .globl _ApplyCangjieMethodStubFloat64
_ApplyCangjieMethodStub:
_ApplyCangjieMethodStubFloat32:
_ApplyCangjieMethodStubFloat64:
    .cfi_startproc
    stp  x29, x30, [sp, #-304]!
    .cfi_adjust_cfa_offset 304
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    stp  x19, x20, [sp, #0x50]
    stp  x21, x22, [sp, #0x60]
    stp  x23, x24, [sp, #0x70]
    stp  x25, x26, [sp, #0x80]
    stp  x27, x28, [sp, #0x90]
    stp  x8,  x9,  [sp, #0xa0]
    stp  q0,  q1,  [sp, #0xb0]
    stp  q2,  q3,  [sp, #0xd0]
    stp  q4,  q5,  [sp, #0xf0]
    stp  q6,  q7,  [sp, #0x110]
    mov  x29, sp
    .cfi_def_cfa_register x29
    mov  x20, x0
    mov  x21, x1
    mov  x22, x2
    mov  x23, x3
    mov  x8,  x4
    add  x21, x21, #15
    and  x21, x21, #-16
    add  x0, x20, #128
    add  x1, x0, x21
L_apply_copy_args:
    cmp  x1, x0
    ble  L_apply_copy_args_end
    sub  x1, x1, #16
    ldp  x2, x3, [x1]
    stp  x2, x3, [sp, #-16]!
    b    L_apply_copy_args
L_apply_copy_args_end:
    ldp  x0, x1, [x20]
    ldp  x2, x3, [x20, #16]
    ldp  x4, x5, [x20, #32]
    ldp  x6, x7, [x20, #48]
    add  x20, x20, #64
    ldp  d0, d1, [x20]
    ldp  d2, d3, [x20, #16]
    ldp  d4, d5, [x20, #32]
    ldp  d6, d7, [x20, #48]
    mov  x28, x23
    blr  x22
    mov  x21, x0
    mov  x22, x1
    mov  x23, x2
    mov  x24, x3
    mov  x25, x8
    stp  d0, d1, [x29, #0xb0]
    stp  d2, d3, [x29, #0xc0]
    mov  x0, x21
    mov  x1, x22
    mov  x2, x23
    mov  x3, x24
    mov  x8, x25
    ldp  d0, d1, [x29, #0xb0]
    ldp  d2, d3, [x29, #0xc0]
    mov  sp, x29
    .cfi_def_cfa_register sp
    ldp  x19, x20, [sp, #0x50]
    ldp  x21, x22, [sp, #0x60]
    ldp  x23, x24, [sp, #0x70]
    ldp  x25, x26, [sp, #0x80]
    ldp  x27, x28, [sp, #0x90]
    ldp  x29, x30, [sp], #304
    .cfi_adjust_cfa_offset -304
    ret
    .cfi_endproc

    .p2align 4
    .globl ___cj_personality_v0$
___cj_personality_v0$:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
    .cfi_endproc

    .p2align 4
    .globl l___cj_personality_v0$
l___cj_personality_v0$:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
    .cfi_endproc

// 9d. _CJ_MCC_HandleSafepoint & _CJ_MCC_HandleReturnSafepoint (0x310 frame, x18 preserved)
.macro SaveAllRegsA64
    sub  sp, sp, #0x310
    .cfi_adjust_cfa_offset 0x310
    stp  x29, x30, [sp]
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov  x29, sp
    .cfi_def_cfa_register x29
    stp  x0,  x1,  [sp, #0x10]
    stp  x2,  x3,  [sp, #0x20]
    stp  x4,  x5,  [sp, #0x30]
    stp  x6,  x7,  [sp, #0x40]
    stp  x8,  x9,  [sp, #0x50]
    stp  x10, x11, [sp, #0x60]
    stp  x12, x13, [sp, #0x70]
    stp  x14, x15, [sp, #0x80]
    stp  x16, x17, [sp, #0x90]
    stp  x18, x19, [sp, #0xa0]
    stp  x20, x21, [sp, #0xb0]
    stp  x22, x23, [sp, #0xc0]
    stp  x24, x25, [sp, #0xd0]
    stp  x26, x27, [sp, #0xe0]
    stp  x28, x29, [sp, #0xf0]
    mrs  x30, nzcv
    str  x30, [sp, #0x100]
    stp  q0,  q1,  [sp, #0x110]
    stp  q2,  q3,  [sp, #0x130]
    stp  q4,  q5,  [sp, #0x150]
    stp  q6,  q7,  [sp, #0x170]
    stp  q8,  q9,  [sp, #0x190]
    stp  q10, q11, [sp, #0x1b0]
    stp  q12, q13, [sp, #0x1d0]
    stp  q14, q15, [sp, #0x1f0]
    stp  q16, q17, [sp, #0x210]
    stp  q18, q19, [sp, #0x230]
    stp  q20, q21, [sp, #0x250]
    stp  q22, q23, [sp, #0x270]
    stp  q24, q25, [sp, #0x290]
    stp  q26, q27, [sp, #0x2b0]
    stp  q28, q29, [sp, #0x2d0]
    stp  q30, q31, [sp, #0x2f0]
.endm

.macro RestoreAllRegsA64
    ldp  q0,  q1,  [sp, #0x110]
    ldp  q2,  q3,  [sp, #0x130]
    ldp  q4,  q5,  [sp, #0x150]
    ldp  q6,  q7,  [sp, #0x170]
    ldp  q8,  q9,  [sp, #0x190]
    ldp  q10, q11, [sp, #0x1b0]
    ldp  q12, q13, [sp, #0x1d0]
    ldp  q14, q15, [sp, #0x1f0]
    ldp  q16, q17, [sp, #0x210]
    ldp  q18, q19, [sp, #0x230]
    ldp  q20, q21, [sp, #0x250]
    ldp  q22, q23, [sp, #0x270]
    ldp  q24, q25, [sp, #0x290]
    ldp  q26, q27, [sp, #0x2b0]
    ldp  q28, q29, [sp, #0x2d0]
    ldp  q30, q31, [sp, #0x2f0]
    ldr  x30, [sp, #0x100]
    msr  nzcv, x30
    ldp  x0,  x1,  [sp, #0x10]
    ldp  x2,  x3,  [sp, #0x20]
    ldp  x4,  x5,  [sp, #0x30]
    ldp  x6,  x7,  [sp, #0x40]
    ldp  x8,  x9,  [sp, #0x50]
    ldp  x10, x11, [sp, #0x60]
    ldp  x12, x13, [sp, #0x70]
    ldp  x14, x15, [sp, #0x80]
    ldp  x16, x17, [sp, #0x90]
    ldr  x19,      [sp, #0xa8]
    ldp  x20, x21, [sp, #0xb0]
    ldp  x22, x23, [sp, #0xc0]
    ldp  x24, x25, [sp, #0xd0]
    ldp  x26, x27, [sp, #0xe0]
    ldr  x28,      [sp, #0xf0]
    ldp  x29, x30, [sp]
    .cfi_restore x29
    .cfi_restore x30
    add  sp, sp, #0x310
    .cfi_adjust_cfa_offset -0x310
.endm

    .p2align 2
    .globl _CJ_MCC_HandleSafepoint
_CJ_MCC_HandleSafepoint:
    .cfi_startproc
    SaveAllRegsA64
L_unwindPCForSafepointHandlerStubStart:
    mov  x1, x29
    mov  x2, #3
    adr  x0, L_unwindPCForSafepointHandlerStub
    mov  x3, x28
    bl   _MRT_UpdateUwContext
    mov  x0, x28
    bl   _HandleSafepoint
L_unwindPCForSafepointHandlerStub:
    bl   _MRT_GetThreadLocalData
    str  x0, [sp, #0xf0]
    bl   _MRT_DeleteC2NContext
L_unwindPCForSafepointHandlerStubEnd:
    RestoreAllRegsA64
    ret
L_unwindPCForSafepointStubEnd:
    .cfi_endproc

    .globl _unwindPCForSafepointHandlerStub
_unwindPCForSafepointHandlerStub = L_unwindPCForSafepointHandlerStub
    .globl _unwindPCForSafepointStubEnd
_unwindPCForSafepointStubEnd = L_unwindPCForSafepointStubEnd
    .globl _unwindPCForSafepointHandlerStubStart
_unwindPCForSafepointHandlerStubStart = L_unwindPCForSafepointHandlerStubStart
    .globl _unwindPCForSafepointHandlerStubEnd
_unwindPCForSafepointHandlerStubEnd = L_unwindPCForSafepointHandlerStubEnd

    .p2align 2
    .globl _CJ_MCC_HandleReturnSafepoint
_CJ_MCC_HandleReturnSafepoint:
    .cfi_startproc
    SaveAllRegsA64
L_unwindPCForReturnSafepointHandlerStubStart:
    mov  x1, x29
    mov  x2, #3
    adr  x0, L_unwindPCForReturnSafepointHandlerStub
    mov  x3, x28
    bl   _MRT_UpdateUwContext
    mov  x0, x28
    bl   _HandleReturnSafepoint
L_unwindPCForReturnSafepointHandlerStub:
    bl   _MRT_GetThreadLocalData
    str  x0, [sp, #0xf0]
    bl   _MRT_DeleteC2NContext
L_unwindPCForReturnSafepointHandlerStubEnd:
    RestoreAllRegsA64
    ret
L_unwindPCForReturnSafepointStubEnd:
    .cfi_endproc

    .globl _unwindPCForReturnSafepointHandlerStub
_unwindPCForReturnSafepointHandlerStub = L_unwindPCForReturnSafepointHandlerStub
    .globl _unwindPCForReturnSafepointStubEnd
_unwindPCForReturnSafepointStubEnd = L_unwindPCForReturnSafepointStubEnd
    .globl _unwindPCForReturnSafepointHandlerStubStart
_unwindPCForReturnSafepointHandlerStubStart = L_unwindPCForReturnSafepointHandlerStubStart
    .globl _unwindPCForReturnSafepointHandlerStubEnd
_unwindPCForReturnSafepointHandlerStubEnd = L_unwindPCForReturnSafepointHandlerStubEnd

// 9e. _CJ_MCC_StackGrowStub
    .p2align 2
    .globl _CJ_MCC_StackGrowStub
_CJ_MCC_StackGrowStub:
    .cfi_startproc
    .cfi_return_column x30
    SaveAllRegsA64
L_unwindPCForStackGrowStubStart:
    mov  x1, x29
    mov  x2, #1
    adr  x0, L_unwindPCForStackGrowStub
    mov  x3, x28
    bl   _MRT_UpdateUwContext
    mov  x0, x29
    ldur x1, [sp, #0x58]
    ldr  x2, [sp, #0x08]
    bl   _MRT_StackGrow
L_unwindPCForStackGrowStub:
    cmn  x0, #1
    b.eq L_stack_grow_overflow
    add  x29, x29, x0
    add  sp, sp, x0
    bl   _MRT_FreeOldStack
    bl   _MRT_GetThreadLocalData
    str  x0, [sp, #0xf0]
    bl   _MRT_DeleteC2NContext
L_unwindPCForStackGrowStubEnd:
    RestoreAllRegsA64
    ret
L_stack_grow_overflow:
    bl   _rtCarrierTls
    str  x0, [sp, #0xf0]
    bl   _rtDeleteC2N
    bl   __CN5rt_eh25ehTakeStackOverflowObjectHv
    str  x0, [sp, #0x10]
    RestoreAllRegsA64
    b    _CJ_MCC_ThrowException
    .cfi_endproc

    .globl _unwindPCForStackGrowStub
_unwindPCForStackGrowStub = L_unwindPCForStackGrowStub
    .globl _unwindPCForStackGrowStubStart
_unwindPCForStackGrowStubStart = L_unwindPCForStackGrowStubStart
    .globl _unwindPCForStackGrowStubEnd
_unwindPCForStackGrowStubEnd = L_unwindPCForStackGrowStubEnd

// 9f. _CJ_MCC_ExclusiveScope & _ExecuteExclusiveCangjieStub
    .p2align 2
    .globl _CJ_MCC_ExclusiveScope
_CJ_MCC_ExclusiveScope:
    .cfi_startproc
    stp  x29, x30, [sp, #-256]!
    .cfi_adjust_cfa_offset 256
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov  x29, sp
    .cfi_def_cfa_register x29
    stp  x19, x20, [x29, #0x20]
    stp  x21, x22, [x29, #0x30]
    stp  x23, x24, [x29, #0x40]
    stp  x25, x26, [x29, #0x50]
    stp  x27, x28, [x29, #0x60]
    stp  d8,  d9,  [x29, #0x70]
    stp  d10, d11, [x29, #0x80]
    stp  d12, d13, [x29, #0x90]
    stp  d14, d15, [x29, #0xa0]
L_unwindPCForExclusiveStubStart:
    mov  x19, x0
    mov  x20, x1
    bl   _CJ_CJThreadGetHandle
    cbz  x0, L_exc_direct
    str  x0, [x29, #0xe8]
    ldr  x1, [x0, #LCJT_OFF_THREAD]
    cbz  x1, L_exc_direct
    str  x1, [x29, #0xf0]
    ldr  x2, [x1, #LTHR_OFF_PROCESSOR]
    str  x2, [x29, #0xf8]
    mov  x0, x19
    mov  x1, x20
    mov  x2, xzr
    bl   _MCC_NewExclusiveCJThread
    cbz  x0, L_exc_direct
    str  x0, [x29, #0xe0]
L_unwindPCForExclusiveStub:
    adr  x0, L_unwindPCForExclusiveStub
    mov  x1, x29
    mov  x2, x28
    bl   _MRT_SaveC2NContext
    mov  x0, #0
    bl   _MRT_EnterSaferegion
    str  x0, [x29, #0xc0]
    mov  x0, sp
    str  x0, [x29, #0xc8]
    ldr  x22, [x29, #0xe8]
    ldr  x23, [x29, #0xf0]
    add  x26, x22, #LCJT_OFF_CONTEXT
    stp  x18, x19, [x26, #LA64_CTX_X18]
    stp  x20, x21, [x26, #LA64_CTX_X20]
    stp  x22, x23, [x26, #LA64_CTX_X22]
    stp  x24, x25, [x26, #LA64_CTX_X24]
    stp  x26, x27, [x26, #LA64_CTX_X26]
    stp  x28, x29, [x26, #LA64_CTX_X28]
    adr  x0, L_exc_return_point
    stp  x30, x0,  [x26, #LA64_CTX_X30_LR]
    mov  x0, sp
    str  x0,       [x26, #LA64_CTX_SP]
    stp  d8,  d9,  [x26, #LA64_CTX_D8]
    stp  d10, d11, [x26, #LA64_CTX_D10]
    stp  d12, d13, [x26, #LA64_CTX_D12]
    stp  d14, d15, [x26, #LA64_CTX_D14]
    mrs  x0, fpcr
    str  w0,       [x26, #LA64_CTX_FPCR]
    ldr  x0, [x29, #0xe8]
    bl   _IsExclusiveCJThread
    cbnz w0, L_exc_skip_switch
    mov  x0, x23
    bl   _ExclusiveGetThreadContext
    cbz  x0, L_exc_skip_switch
    mov  x27, x0
    ldr  x0, [x27, #LA64_CTX_SP]
    cbz  x0, L_exc_skip_switch
    tst  x0, x0
    bmi  L_exc_skip_switch
    cmp  x0, #0x1000
    b.lo L_exc_skip_switch
    mov  sp, x0
    ldr  w0, [x27, #LA64_CTX_FPCR]
    msr  fpcr, x0
    sub  sp, sp, #128
    mov  x0, sp
    bic  x0, x0, #0xf
    mov  sp, x0
L_exc_skip_switch:
    ldr  x0, [x29, #0xf0]
    ldr  x1, [x29, #0xe0]
    bl   _ExclusiveExecutor
    ldr  x0, [x29, #0xc8]
    mov  sp, x0
    ldr  x0, [x29, #0xe8]
    ldr  x1, [x29, #0xf0]
    ldr  x2, [x29, #0xe0]
    ldr  x3, [x29, #0xf8]
    bl   _ExclusiveRestore
L_exc_return_point:
    ldr  x0, [x29, #0xc8]
    mov  sp, x0
    ldr  x0, [x29, #0xc0]
    cbz  x0, L_exc_skip_leave
    bl   _MRT_LeaveNative
    bl   _MRT_GetThreadLocalData
    mov  x19, x0
    b    L_exc_do_delete
L_exc_skip_leave:
    mov  x19, x28
L_exc_do_delete:
    mov  x0, x19
    bl   _MRT_DeleteC2NContext
    b    L_exc_return_zero
L_exc_direct:
    // Standalone carrier: AArch64 passes (closureObj, 0, executeClosure, tls, sret).
    bl   _MRT_GetThreadLocalData
    cbz  x0, L_unwindPCForExclusiveStubEnd
    mov  x3, x0
    mov  x0, x20
    mov  x1, xzr
    mov  x2, x19
    add  x4, x29, #0xc0            // sret slot points to 16-byte Unit scratch
    add  x9, x29, #0xb0
    str  x9, [x4]
    bl   _ExecuteExclusiveCangjieStub
L_exc_return_zero:
    mov  x0, xzr
L_unwindPCForExclusiveStubEnd:
    ldp  d8,  d9,  [x29, #0x70]
    ldp  d10, d11, [x29, #0x80]
    ldp  d12, d13, [x29, #0x90]
    ldp  d14, d15, [x29, #0xa0]
    ldp  x19, x20, [x29, #0x20]
    ldp  x21, x22, [x29, #0x30]
    ldp  x23, x24, [x29, #0x40]
    ldp  x25, x26, [x29, #0x50]
    ldp  x27, x28, [x29, #0x60]
    ldp  x29, x30, [sp], #256
    .cfi_adjust_cfa_offset -256
    ret
    .cfi_endproc

    .globl _unwindPCForExclusiveStub
_unwindPCForExclusiveStub = L_unwindPCForExclusiveStub
    .globl _unwindPCForExclusiveStubStart
_unwindPCForExclusiveStubStart = L_unwindPCForExclusiveStubStart
    .globl _unwindPCForExclusiveStubEnd
_unwindPCForExclusiveStubEnd = L_unwindPCForExclusiveStubEnd

    .p2align 2
    .globl _ExecuteExclusiveCangjieStub
_ExecuteExclusiveCangjieStub:
    .cfi_startproc
    stp  x29, x30, [sp, #-112]!
    .cfi_adjust_cfa_offset 112
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov  x29, sp
    .cfi_def_cfa_register x29
    stp  x19, x20, [sp, #0x48]
    str  x21,      [sp, #0x58]
    stp  x27, x28, [sp, #0x60]
    str  x0, [sp, #0x30]
    str  x2, [sp, #0x38]
    str  x4, [sp, #0x40]
    mov  x28, x3
    mov  x0, x29
    bl   _MRT_SaveTopManagedContextToN2CStub
    ldr  x19, [sp, #0x30]
    ldr  x20, [sp, #0x38]
    ldr  x21, [sp, #0x40]
    mov  x8, x21
    mov  x0, x21
    mov  x1, x19
    ldr  x9, [x20, #8]
    blr  x9
L_unwindPCForExclusiveStubFull:
    mov  x19, x0
    mov  x0, x29
    bl   _MRT_RestoreTopManagedContextFromN2CStub
    mov  x0, x19
    ldp  x19, x20, [sp, #0x48]
    ldr  x21,      [sp, #0x58]
    ldp  x27, x28, [sp, #0x60]
    ldp  x29, x30, [sp], #112
    .cfi_adjust_cfa_offset -112
    ret
    .cfi_endproc

    .globl _unwindPCForExclusiveStubFull
_unwindPCForExclusiveStubFull = L_unwindPCForExclusiveStubFull

// 9g. _RestoreContextForEH
    .p2align 2
    .globl _RestoreContextForEH
_RestoreContextForEH:
    .cfi_startproc
    mov  x1, sp
    sub  sp, sp, #224
    stp  x29, x1, [sp, #208]
    .cfi_def_cfa sp, 224
    .cfi_offset x30, -8
    bl   _MRT_GetTopManagedPC
    ldr  x1, [sp, #216]
    str  x0, [sp, #216]
    stp  x19, x20, [sp, #0]
    stp  x21, x22, [sp, #16]
    stp  x23, x24, [sp, #32]
    stp  x25, x26, [sp, #48]
    stp  x27, x28, [sp, #64]
    stp  x29, x30, [sp, #80]
    stp  d8,  d9,  [sp, #96]
    stp  d10, d11, [sp, #112]
    stp  d12, d13, [sp, #128]
    stp  d14, d15, [sp, #144]
    str  x1,       [sp, #160]
    mov  x0, sp
    bl   _MRT_RestoreContext
    mov  x9, x0
    ldp  x19, x20, [sp, #0]
    ldp  x21, x22, [sp, #16]
    ldp  x23, x24, [sp, #32]
    ldp  x25, x26, [sp, #48]
    ldp  x27, x28, [sp, #64]
    ldp  x29, x30, [sp, #80]
    ldp  d8,  d9,  [sp, #96]
    ldp  d10, d11, [sp, #112]
    ldp  d12, d13, [sp, #128]
    ldp  d14, d15, [sp, #144]
    ldr  x1,       [sp, #160]
    mov  sp, x1
    mov  x0, xzr
    mov  x1, xzr
    mov  x2, xzr
    mov  x3, xzr
    mov  x8, xzr
    fmov d0, xzr
    fmov d1, xzr
    br   x9
    .cfi_endproc

// 9h. CalleeSavedStub family (`_unwindPCForC2RStubStart` .. `_unwindPCForC2RStubEnd`)
.macro CalleeSavedStubA64 pubSym, targetSym, allocation=0, throwRet=0
    .p2align 2
    .globl _\pubSym
_\pubSym:
    .cfi_startproc
    stp  x29, x30, [sp, #-112]!
    .cfi_adjust_cfa_offset 112
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov  x29, sp
    stp  x19, x20, [sp, #0x20]
    stp  x21, x22, [sp, #0x30]
    stp  x23, x24, [sp, #0x40]
    stp  x25, x26, [sp, #0x50]
    stp  x27, x28, [sp, #0x60]
    bl   _\targetSym
    str  x0,  [sp, #0x68]
    bl   _MRT_GetThreadLocalData
    mov  x28, x0
    ldp  x19, x20, [sp, #0x20]
    ldp  x21, x22, [sp, #0x30]
    ldp  x23, x24, [sp, #0x40]
    ldp  x25, x26, [sp, #0x50]
    ldr  x27, [sp, #0x60]
    ldr  x0,  [sp, #0x68]
    ldp  x29, x30, [sp], #112
    .cfi_adjust_cfa_offset -112
    .if \allocation
    cbnz x0, 9f
    stp  x29, x30, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    bl   __CN5rt_eh19ehAllocationFailureHv
    ldp  x29, x30, [sp], #16
    .cfi_adjust_cfa_offset -16
    b    _CJ_MCC_ThrowException
9:
    .endif
    .if \throwRet
    cbz  x0, 9f
    b    _CJ_MCC_ThrowException
9:
    .endif
    ret
    .cfi_endproc
.endm

.macro LocalRegionStubA64 pubSym, targetSym
    .p2align 2
    .globl _\pubSym
_\pubSym:
    .cfi_startproc
    stp  x29, x30, [sp, #-112]!
    .cfi_adjust_cfa_offset 112
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov  x29, sp
    stp  x19, x20, [sp, #0x20]
    stp  x21, x22, [sp, #0x30]
    stp  x23, x24, [sp, #0x40]
    stp  x25, x26, [sp, #0x50]
    stp  x27, x28, [sp, #0x60]
    ldr  x0,  [x29]
    bl   _\targetSym
    bl   _MRT_GetThreadLocalData
    mov  x28, x0
    ldp  x19, x20, [sp, #0x20]
    ldp  x21, x22, [sp, #0x30]
    ldp  x23, x24, [sp, #0x40]
    ldp  x25, x26, [sp, #0x50]
    ldr  x27, [sp, #0x60]
    ldp  x29, x30, [sp], #112
    .cfi_adjust_cfa_offset -112
    ret
    .cfi_endproc
.endm

    .globl _unwindPCForC2RStubStart
_unwindPCForC2RStubStart:
    CalleeSavedStubA64 CJ_MCC_PackageInitBegin,              MCC_PackageInitBegin
    CalleeSavedStubA64 CJ_MCC_PackageInitComplete,           MCC_PackageInitComplete
    CalleeSavedStubA64 CJ_MCC_PackageInitFail,               MCC_PackageInitFail
    CalleeSavedStubA64 CJ_MCC_PackageInitAbort,              MCC_PackageInitAbort
    CalleeSavedStubA64 CJ_MCC_NewObject,                     MCC_NewObject, 1
    CalleeSavedStubA64 CJ_MCC_NewWeakRefObject,              MCC_NewWeakRefObject, 1
    CalleeSavedStubA64 CJ_MCC_NewObjArray,                   MCC_NewObjArray, 1
    CalleeSavedStubA64 CJ_MCC_NewArray,                      MCC_NewArray, 1
    CalleeSavedStubA64 CJ_MCC_NewArray8,                     MCC_NewArray8, 1
    CalleeSavedStubA64 CJ_MCC_NewArray16,                    MCC_NewArray16, 1
    CalleeSavedStubA64 CJ_MCC_NewArray32,                    MCC_NewArray32, 1
    CalleeSavedStubA64 CJ_MCC_NewArray64,                    MCC_NewArray64, 1
    CalleeSavedStubA64 CJ_MCC_InvokeGC,                      MCC_InvokeGCImpl
    CalleeSavedStubA64 CJ_MCC_ReferenceInvokeFinalize,       MCC_ReferenceInvokeFinalize
    CalleeSavedStubA64 CJ_MCC_ReferenceWaitPending,          MCC_ReferenceWaitPending
    CalleeSavedStubA64 CJ_MCC_OnFinalizerCreated,            MCC_OnFinalizerCreated
    CalleeSavedStubA64 CJ_MCC_FillInStackTrace,              MCC_FillInStackTraceImpl
    .globl _CJ_MCC_FillInStackTraceImpl
    .set _CJ_MCC_FillInStackTraceImpl, _CJ_MCC_FillInStackTrace
    CalleeSavedStubA64 CJ_MCC_StringDedupCanonical,          MCC_StringDedupCanonicalImpl
    .globl _CJ_MCC_StringDedupCanonicalImpl
    .set _CJ_MCC_StringDedupCanonicalImpl, _CJ_MCC_StringDedupCanonical
    CalleeSavedStubA64 CJ_MCC_DecodeStackTrace,              MCC_DecodeStackTraceImpl
    CalleeSavedStubA64 CJ_MCC_GetAllThreadSnapshot,          MCC_GetAllThreadSnapshotImpl
    CalleeSavedStubA64 CJ_MCC_GetCurrentThreadSnapshot,      MCC_GetCurrentThreadSnapshotImpl
    CalleeSavedStubA64 CJ_SchedulePreemptCheckStub,          CJ_SchedulePreemptCheck
    CalleeSavedStubA64 CJ_MCC_AcquireRawData,                MCC_AcquireRawData
    CalleeSavedStubA64 CJ_MCC_FutureWait,                    MRT_FutureWait
    CalleeSavedStubA64 CJ_MCC_MutexLock,                     MCC_MutexLock
    CalleeSavedStubA64 CJ_MCC_MutexLockSlowPath,             MCC_MutexLockSlowPath
    CalleeSavedStubA64 CJ_MCC_MonitorWait,                   MCC_MonitorWait
    CalleeSavedStubA64 CJ_MCC_MultiConditionMonitorWait,     MCC_MultiConditionMonitorWait
    CalleeSavedStubA64 CJ_MRT_Sleep,                         MRT_Sleep
    CalleeSavedStubA64 CJ_MRT_ThreadWait,                    MRT_ThreadWait
    CalleeSavedStubA64 CJ_MRT_ThreadResumeAndWait,           MRT_ThreadResumeAndWait
    CalleeSavedStubA64 CJ_MRT_ThreadReady,                   MRT_ThreadReady
    CalleeSavedStubA64 CJ_MCC_NewPinnedObject,               MCC_NewPinnedObject, 1
    CalleeSavedStubA64 CJ_MCC_NewCJThread,                   MCC_NewCJThread
    CalleeSavedStubA64 CJ_MCC_NewCJThreadNoReturn,           MCC_NewCJThreadNoReturn
    CalleeSavedStubA64 CJ_MCC_ApplyCJInstanceMethod,         MCC_ApplyCJInstanceMethod
    CalleeSavedStubA64 CJ_MCC_ApplyCJStaticMethod,           MCC_ApplyCJStaticMethod
    CalleeSavedStubA64 CJ_MCC_ApplyCJGenericInstanceMethod,  MCC_ApplyCJGenericInstanceMethod
    CalleeSavedStubA64 CJ_MCC_ApplyCJGenericStaticMethod,    MCC_ApplyCJGenericStaticMethod
    CalleeSavedStubA64 CJ_MCC_GetMethodAnnotations,          MCC_GetMethodAnnotations
    CalleeSavedStubA64 CJ_MCC_GetInstanceFieldAnnotations,   MCC_GetInstanceFieldAnnotations
    CalleeSavedStubA64 CJ_MCC_GetStaticFieldAnnotations,     MCC_GetStaticFieldAnnotations
    CalleeSavedStubA64 CJ_MCC_GetParameterAnnotations,       MCC_GetParameterAnnotations
    CalleeSavedStubA64 CJ_MCC_GetTypeInfoAnnotations,        MCC_GetTypeInfoAnnotations
    CalleeSavedStubA64 CJ_MCC_GetInstanceFieldValue,         MCC_GetInstanceFieldValue
    CalleeSavedStubA64 CJ_MCC_GetStaticFieldValue,           MCC_GetStaticFieldValue
    CalleeSavedStubA64 CJ_MCC_NewArrayGeneric,               MCC_NewArrayGeneric, 1
    CalleeSavedStubA64 CJ_MCC_DumpCJHeapData,                MCC_DumpCJHeapData
    CalleeSavedStubA64 CJ_MCC_NewAndInitEnumTupleObject,     MCC_NewAndInitEnumTupleObject, 1
    CalleeSavedStubA64 CJ_MCC_GetAssociatedValues,           MCC_GetAssociatedValues
    LocalRegionStubA64 CJ_MCC_StartLocalRegion,              MCC_StartLocalRegion
    LocalRegionStubA64 CJ_MCC_EndLocalRegion,                MCC_EndLocalRegion
    CalleeSavedStubA64 CJ_MCC_NewLocalObject,                MCC_NewLocalObject
    CalleeSavedStubA64 CJ_MCC_NewLocalFinalizer,             MCC_NewLocalFinalizer
    CalleeSavedStubA64 CJ_MCC_NewLocalArray,                 MCC_NewLocalArray
    CalleeSavedStubA64 CJ_MCC_NewLocalObjArray,              MCC_NewLocalObjArray
    CalleeSavedStubA64 CJ_MCC_NewLocalArray8,                MCC_NewLocalArray8
    CalleeSavedStubA64 CJ_MCC_NewLocalArray16,               MCC_NewLocalArray16
    CalleeSavedStubA64 CJ_MCC_NewLocalArray32,               MCC_NewLocalArray32
    CalleeSavedStubA64 CJ_MCC_NewLocalArray64,               MCC_NewLocalArray64
    CalleeSavedStubA64 CJ_MCC_NewLocalGenericObject,         MCC_NewLocalGenericObject
    CalleeSavedStubA64 CJ_MCC_NewLocalGenericArray,          MCC_NewLocalGenericArray
    CalleeSavedStubA64 CJ_MCC_NewLocalWeakRefObject,         MCC_NewLocalWeakRefObject
    CalleeSavedStubA64 CJ_MCC_AddLocalFinalizer,             MCC_AddLocalFinalizer
    CalleeSavedStubA64 CJ_MCC_RemoveLocalFinalizer,          MCC_RemoveLocalFinalizer
    .p2align 2
    .globl _CJ_MCC_ThrowException
_CJ_MCC_ThrowException:
    .cfi_startproc
    mov  x2, sp
    sub  sp, sp, #192
    .cfi_adjust_cfa_offset 192
    stp  x30, x2, [sp]
    .cfi_offset x30, -192
    str  x29, [sp, #16]
    stp  x19, x20, [sp, #24]
    stp  x21, x22, [sp, #40]
    stp  x23, x24, [sp, #56]
    stp  x25, x26, [sp, #72]
    stp  x27, x28, [sp, #88]
    stp  d8, d9, [sp, #120]
    stp  d10, d11, [sp, #136]
    stp  d12, d13, [sp, #152]
    stp  d14, d15, [sp, #168]
    mov  x1, sp
    bl   __CN5rt_eh17ehPrepareTransferHmm
    cbz  x0, L_darwin_a64_throw_abort
    ldp  x2, x29, [sp, #8]
    ldp  x19, x20, [sp, #24]
    ldp  x21, x22, [sp, #40]
    ldp  x23, x24, [sp, #56]
    ldp  x25, x26, [sp, #72]
    ldp  x27, x28, [sp, #88]
    ldp  d8, d9, [sp, #120]
    ldp  d10, d11, [sp, #136]
    ldp  d12, d13, [sp, #152]
    ldp  d14, d15, [sp, #168]
    mov  sp, x2
    br   x0
L_darwin_a64_throw_abort:
    brk #1
    .cfi_endproc
    CalleeSavedStubA64 CJ_MCC_ThrowStackOverflowError,       MCC_ThrowStackOverflowError, 0, 1
    CalleeSavedStubA64 CJ_MCC_LoadPackage,                   MCC_LoadPackage
    CalleeSavedStubA64 CJ_MCC_GetSubPackages,                MCC_GetSubPackages
    CalleeSavedStubA64 CJ_MCC_StartCpuProfiling,             MCC_StartCpuProfiling
    CalleeSavedStubA64 CJ_MCC_StopCpuProfiling,              MCC_StopCpuProfiling
    CalleeSavedStubA64 CJ_MCC_SetReferenceMethods,           MCC_SetReferenceMethods
    CalleeSavedStubA64 CJ_MRT_PreInitializePackage,          MRT_PreInitializePackage
    .globl _unwindPCForC2RStubEnd
_unwindPCForC2RStubEnd:

    .subsections_via_symbols
"#, options(att_syntax))
