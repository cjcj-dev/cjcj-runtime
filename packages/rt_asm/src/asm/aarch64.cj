// Layer 0a Irreducible AArch64 Bare-Metal Assembly Substrate
// Target ABI: AAPCS64 LP64 (x28 = ThreadLocalData*, x18 preserved on Apple)

package rt_asm

@When[asm_os == "linux"]
globalAsm(".equ .Llinux, 1", options(att_syntax))

@When[asm_os == "android" || asm_os == "ohos"]
globalAsm(".equ .Lskip_x18, 1", options(att_syntax))

@When[asm_arch == "aarch64"]
globalAsm(#"
    .ifdef .Ldarwin
    .section __DATA,__bss
    A64Entry g_cj_safepoint_handler, 3
    .space 8
_g_cj_sync_hooks:
    .space 8
_g_cj_sched_hooks:
    .space 8
_g_cj_api_hooks:
    .space 8
_g_cj_darwin_syscall_handler:
    .space 8
    .else
    .bss
    .p2align 3
g_cj_safepoint_handler:
    .quad 0
g_cj_sync_hooks:
    .quad 0
g_cj_sched_hooks:
    .quad 0
g_cj_api_hooks:
    .quad 0
    .p2align 6
cj_rt_root_slots_bss:
    .zero 64
    .text
    .endif

    .ifdef .Ldarwin
    A64Entry cj_rt_root_slots_bss, 6
    .space 64

    .section __TEXT,__const
.Lgate_head:
    .ascii "cjcj: CPU feature check failed; missing: LSE\n"
.Lgate_head_end:

    .section __TEXT,__text,regular,pure_instructions

// =============================================================================
// 1. Darwin Syscall Bridge Hook (`cj_sys_syscall6`)
// =============================================================================

    A64Func cj_darwin_set_syscall_handler
    A64Store x0, x1, g_cj_darwin_syscall_handler
    ret
    A64End cj_darwin_set_syscall_handler
    .endif

    .ifdef .Ldarwin
    A64Func cj_sys_syscall6, 0
    A64Load x9, x9, g_cj_darwin_syscall_handler
    cbz  x9, .Lsys6_default
    br   x9
.Lsys6_default:
    A64Jump cjDarwinSyscall6
    .else
// 1. Direct 6-arg Linux kernel syscall (returns raw Int64 in [-4095,-1] on err)
    A64Func cj_sys_syscall6
    mov x8, x0
    mov x0, x1
    mov x1, x2
    mov x2, x3
    mov x3, x4
    mov x4, x5
    mov x5, x6
    svc #0
    ret
    .endif
    A64End cj_sys_syscall6

    .ifdef .Ldarwin
// Darwin arm64 passes the variadic third fcntl argument on the stack.
    A64Func cj_darwin_fcntl, 0
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    .cfi_def_cfa_register x29
    str x2, [sp, #-16]!
    A64Call fcntl
    add sp, sp, #16
    ldp x29, x30, [sp], #16
    .cfi_def_cfa sp, 0
    ret
    A64End cj_darwin_fcntl
    .endif

.macro CjCtxSave c
    .ifdef .Lskip_x18
    str x19, [\c, #LA64_CTX_X19]
    .else
    stp x18, x19, [\c, #LA64_CTX_X18]
    .endif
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

// x18 is platform-reserved everywhere except Linux and is never restored there.
.macro CjCtxResume c
    .ifdef .Llinux
    ldp x18, x19, [\c, #LA64_CTX_X18]
    .else
    ldr x19, [\c, #LA64_CTX_X19]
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
    A64Func cj_ctx_init, 0
    and x1, x1, #-16
    stp xzr, x2,  [x0, #LA64_CTX_X18]
    stp x3,  xzr, [x0, #LA64_CTX_X20]
    stp xzr, xzr, [x0, #LA64_CTX_X22]
    stp xzr, xzr, [x0, #LA64_CTX_X24]
    stp xzr, xzr, [x0, #LA64_CTX_X26]
    stp x28, xzr, [x0, #LA64_CTX_X28]
    .ifdef .Ldarwin
    adrp x4, .Lcj_ctx_trampoline@PAGE
    add  x4, x4, .Lcj_ctx_trampoline@PAGEOFF
    .else
    adr x4, .Lcj_ctx_trampoline
    .endif
    stp xzr, x4, [x0, #LA64_CTX_X30_LR]
    str x1, [x0, #LA64_CTX_SP]
    mrs x4, fpcr
    str x4, [x0, #LA64_CTX_FPCR]
    ret
    A64End cj_ctx_init

    A64Func cj_ctx_swap, 0
    CjCtxSave x0
    CjCtxResume x1
    A64End cj_ctx_swap

// 2b. M:N CJThread scheduler context-switch stubs (thread@0x10, context@0x18, Thread.cjthread@0x10, cjthread0@0x18)
    A64Func CJThreadMcall, 0
    A64ElfAlias CJ_CJThreadMcall, CJThreadMcall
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
    A64End CJThreadMcall

    A64Func CJThreadMcallNosave, 0
    A64ElfAlias CJ_CJThreadMcallNosave, CJThreadMcallNosave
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
    A64End CJThreadMcallNosave

    A64Func CJThreadExecute, 0
    A64ElfAlias CJ_CJThreadExecute, CJThreadExecute
    ldr x5, [x1]
    ldr x4, [x5, #LCJT_OFF_THREAD]
    CjRebind x5, x0, x4, x1
    add x2, x0, #LCJT_OFF_CONTEXT
    CjCtxResume x2
    A64End CJThreadExecute

    A64Func CJThreadContextInit, 0
    A64ElfAlias CJ_CJThreadContextInit, CJThreadContextInit
    str xzr, [x0, #LA64_CTX_X29_FP]
    stp xzr, x1, [x0, #LA64_CTX_X30_LR]
    str x2, [x0, #LA64_CTX_SP]
    mrs x17, fpcr
    str x17, [x0, #LA64_CTX_FPCR]
    ret
    A64End CJThreadContextInit

    A64Func CJThreadContextGet, 0
    A64ElfAlias CJ_CJThreadContextGet, CJThreadContextGet
    CjCtxSave x0
    ret
    A64End CJThreadContextGet

    A64Func CJThreadContextSet, 0
    A64ElfAlias CJ_CJThreadContextSet, CJThreadContextSet
    CjCtxResume x0
    A64End CJThreadContextSet

    .ifdef .Ldarwin
// =============================================================================
// 3. Stack-Pivot Trampoline (`cj_stack_pivot_call` / `cj_call_on_system_stack`)
// =============================================================================

    .globl _cj_stack_pivot_call
    .globl _cj_call_on_system_stack
_cj_stack_pivot_call:
    .else
// 3. Stack-pivot trampoline (cjthread0 mcall, StackGrow & @SystemStack)
    .globl  cj_stack_pivot_call
    .globl  cj_call_on_system_stack
    .set    cj_call_on_system_stack, cj_stack_pivot_call
    .type   cj_stack_pivot_call, %function
cj_stack_pivot_call:
    .endif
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
    A64Size cj_stack_pivot_call

    .ifdef .Ldarwin
_cj_call_on_system_stack:
    A64Jump cj_stack_pivot_call
    .endif

// 4. Safepoint & ZGC barrier slow-path full-register preservation stub (784B frame)
    A64Leaf cj_set_safepoint_handler, 0
    A64Store x0, x1, g_cj_safepoint_handler
    ret
    A64LeafEnd cj_set_safepoint_handler

    .ifdef .Ldarwin
    .globl _cj_safepoint_poll_trampoline
    .globl _cj_safepoint_stub_entry
_cj_safepoint_poll_trampoline:
_cj_safepoint_stub_entry:
    .else
    .globl  cj_safepoint_poll_trampoline
    .globl  cj_safepoint_stub_entry
    .type   cj_safepoint_poll_trampoline, %function
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    .endif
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
    A64QRegs stp
    A64Load x9, x9, g_cj_safepoint_handler
    cbz x9, .Lsp_restore
    mov x0, sp
    mov x1, x28
    blr x9
.Lsp_restore:
    A64QRegs ldp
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
    A64Size cj_safepoint_poll_trampoline

// 5. Hardware TLS, SP/FP probes, pause, cycle counter & BSS root slots
    A64Raw cj_read_sp
    mov x0, sp
    ret

    A64Raw cj_read_fp
    mov x0, x29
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

    A64Raw cj_tls_base
    .ifdef .Ldarwin
    // Apple arm64 stores pthread TSD base in TPIDRRO_EL0 with low 3 bits = CPU number.
    mrs x0, tpidrro_el0
    bic x0, x0, #7
    .else
    mrs x0, tpidr_el0
    .endif
    ret

    A64Raw cj_get_managed_tls
    mov x0, x28
    ret

    A64Raw cj_cpu_pause
    yield
    ret

    A64Raw cj_cpu_ticks
    mrs x0, cntvct_el0
    ret

    A64Raw cj_rt_root_slot
    and x0, x0, #7
    A64Addr x1, cj_rt_root_slots_bss
    add x0, x1, x0, lsl #3
    ret

// 6. Hardware Lock-Free Atomics (ARMv8.0-A LDXR/STXR + LDAR/STLR)
    A64Raw cj_atomic_load_u32
    ldar w0, [x0]
    ret

    A64Raw cj_atomic_store_u32
    stlr w1, [x0]
    ret

    A64Raw cj_atomic_cas_u32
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

    A64Raw cj_atomic_xchg_u32
1:  ldaxr w3, [x0]
    stlxr w4, w1, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret

    A64Raw cj_atomic_fetch_add_u32
1:  ldaxr w3, [x0]
    add w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret

    A64Raw cj_atomic_fetch_or_u32
1:  ldaxr w3, [x0]
    orr w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret

    A64Raw cj_atomic_fetch_and_u32
1:  ldaxr w3, [x0]
    and w5, w3, w1
    stlxr w4, w5, [x0]
    cbnz w4, 1b
    mov w0, w3
    ret

    A64Raw cj_atomic_load_u64
    ldar x0, [x0]
    ret

    A64Raw cj_atomic_store_u64
    stlr x1, [x0]
    ret

    A64Raw cj_atomic_cas_u64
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

    A64Raw cj_atomic_xchg_u64
1:  ldaxr x3, [x0]
    stlxr w4, x1, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret

    A64Raw cj_atomic_fetch_add_u64
1:  ldaxr x3, [x0]
    add x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret

    A64Raw cj_atomic_fetch_or_u64
1:  ldaxr x3, [x0]
    orr x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret

    A64Raw cj_atomic_fetch_and_u64
1:  ldaxr x3, [x0]
    and x5, x3, x1
    stlxr w4, x5, [x0]
    cbnz w4, 1b
    mov x0, x3
    ret

    A64Raw cj_atomic_fence_acq
    dmb ishld
    ret
    .ifdef .Ldarwin
    .globl _cj_atomic_fence_rel
    .globl _cj_atomic_fence_seqcst
_cj_atomic_fence_rel:
_cj_atomic_fence_seqcst:
    .else
    .globl  cj_atomic_fence_rel
    .globl  cj_atomic_fence_seqcst
cj_atomic_fence_rel:
cj_atomic_fence_seqcst:
    .endif
    dmb ish
    ret

    .ifdef .Ldarwin
// Internal `rt_obj` atomic helpers (Mach-O leading `_` on `__atomic_*`)
    A64Func __atomic_load_2, 0
    ldarh w0, [x0]
    ret
    A64End __atomic_load_2

    A64Func __atomic_load_4, 0
    ldar w0, [x0]
    ret
    A64End __atomic_load_4

    A64Func __atomic_load_8, 0
    ldar x0, [x0]
    ret
    A64End __atomic_load_8

    A64Func __atomic_store_2, 0
    stlrh w1, [x0]
    ret
    A64End __atomic_store_2

    A64Func __atomic_store_4, 0
    stlr w1, [x0]
    ret
    A64End __atomic_store_4

    A64Func __atomic_store_8, 0
    stlr x1, [x0]
    ret
    A64End __atomic_store_8

    A64Func __atomic_fetch_or_2, 0
1:  ldaxrh w2, [x0]
    orr    w3, w2, w1
    stlxrh w4, w3, [x0]
    cbnz   w4, 1b
    mov    w0, w2
    ret
    A64End __atomic_fetch_or_2

    A64Func __atomic_fetch_and_2, 0
1:  ldaxrh w2, [x0]
    and    w3, w2, w1
    stlxrh w4, w3, [x0]
    cbnz   w4, 1b
    mov    w0, w2
    ret
    A64End __atomic_fetch_and_2
    .endif

// 7. Frame-preserving hook tables (sync & sched) and zero-C2N indirect C callback trampoline
    A64Raw cj_sync_set_hooks
    A64Store x0, x9, g_cj_sync_hooks
    ret

    A64Raw cj_sched_set_hooks
    A64Store x0, x9, g_cj_sched_hooks
    ret

    A64Raw cj_sync_hook_call
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    A64Load x9, x9, g_cj_sync_hooks
    cbz x9, 1f
    ldr x9, [x9, x0, lsl #3]
    .ifdef .Ldarwin
    cbz  x9, 1f
    .endif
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

    A64Raw cj_sched_hook_call
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    A64Load x9, x9, g_cj_sched_hooks
    cbz x9, 1f
    ldr x9, [x9, x0, lsl #3]
    .ifdef .Ldarwin
    cbz  x9, 1f
    .endif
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

    A64Raw cj_call_fn3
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

    A64Raw cj_call_fn3_with_tls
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
    A64Raw cj_tls_call_return_pc
    adr x0, .Ltls_call_return
    ret

    .ifdef .Ldarwin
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
    A64Func _CGP_cjcj_cpu_gate
    tbz  x0, #63, .Lgate_a64_ok
    stp  x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov  x29, sp
    mov  x0, #2
    adrp x1, .Lgate_head@PAGE
    add  x1, x1, .Lgate_head@PAGEOFF
    mov  x2, #(.Lgate_head_end - .Lgate_head)
    A64Call write
    mov  x0, #1
    A64Call _exit
.Lgate_a64_ok:
    ret
    A64End _CGP_cjcj_cpu_gate
    .endif

    A64Raw cj_api_set_hooks
    A64Store x0, x9, g_cj_api_hooks
    ret

    A64Raw cj_api_hook_call
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    A64Load x9, x9, g_cj_api_hooks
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

    .ifndef .Ldarwin
    .section .note.GNU-stack,"",@progbits
    .endif
"#, options(att_syntax))
