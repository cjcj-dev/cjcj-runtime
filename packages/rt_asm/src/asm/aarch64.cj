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
    .else
    .bss
    .p2align 3
g_cj_safepoint_handler:
    .quad 0
    .text
    .endif

    .ifdef .Ldarwin
    .section __TEXT,__const
.Lgate_head:
    .ascii "cjcj: CPU feature check failed; missing: LSE\n"
.Lgate_head_end:

    .section __TEXT,__text,regular,pure_instructions

// 1. Darwin variadic fcntl bridge (passes the third argument on the stack).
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
    .else
// 1. Direct 6-arg Linux kernel syscall (returns raw Int64 in [-4095,-1] on err)
    A64Func cj_sys_syscall6
    A64Mov x8, x0, x0, x1, x1, x2, x2, x3, x3, x4, x4, x5, x5, x6
    svc #0
    ret
    A64End cj_sys_syscall6
    .endif

.macro CjCtxSave c
    .ifdef .Lskip_x18
    str x19, [\c, #LA64_CTX_X19]
    .else
    stp x18, x19, [\c, #LA64_CTX_X18]
    .endif
    A64Regs stp, \c, LA64_CTX_X20, 16, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29
    stp x30, x30, [\c, #LA64_CTX_X30_LR]
    mov x17, sp
    str x17, [\c, #LA64_CTX_SP]
    A64Regs stp, \c, LA64_CTX_D8, 16, d8, d9, d10, d11, d12, d13, d14, d15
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
    A64Regs ldp, \c, LA64_CTX_X20, 16, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29
    ldp x30, x3,  [\c, #LA64_CTX_X30_LR]
    ldr x17, [\c, #LA64_CTX_SP]
    mov sp, x17
    ldr x17, [\c, #LA64_CTX_FPCR]
    msr fpcr, x17
    A64Regs ldp, \c, LA64_CTX_D8, 16, d8, d9, d10, d11, d12, d13, d14, d15
    br x3
.endm

.macro CjRebind cur, dst, thr, gslot
    str xzr, [\cur, #LCJT_OFF_THREAD]
    str \thr, [\dst, #LCJT_OFF_THREAD]
    str \dst, [\thr, #LTHR_OFF_CJTHREAD]
    str \dst, [\gslot]
.endm
// Resume the scheduler thread's stack and tail-call x3 on it.
.macro CjToThread0 cur
    ldr     x4, [\cur, #LCJT_OFF_THREAD]
    ldr     x5, [x4, #LTHR_OFF_CJTHREAD0]
    CjRebind \cur, x5, x4, x1
    add     x2, x5, #LCJT_OFF_CONTEXT
    ldr     x17, [x2, #LA64_CTX_SP]
    mov     sp, x17
    mov     x30, xzr
    ldr     x17, [x2, #LA64_CTX_FPCR]
    msr     fpcr, x17
    br      x3
.endm

.Lcj_ctx_trampoline:
    mov x29, xzr
    mov x30, xzr
    mov x0, x20
    blr x19
    brk #1
    A64Func cj_ctx_init, 0
    and x1, x1, #-16
    A64Regs stp, x0, LA64_CTX_X18, 16, xzr, x2, x3, xzr, xzr, xzr, xzr, xzr, xzr, xzr, x28, xzr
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
    CjToThread0 x0
    A64End CJThreadMcall

    A64Func CJThreadMcallNosave, 0
    A64ElfAlias CJ_CJThreadMcallNosave, CJThreadMcallNosave
    mov x3, x0
    ldr x0, [x1]
    CjToThread0 x0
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
    A64Mov x4, x1, x0, x2, x1, x3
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
    A64Regs stp, sp, 0x10, 16, x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15
    A64Regs stp, sp, 0x90, 16, x16, x17, x18, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29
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
    A64Regs ldp, sp, 0x10, 16, x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15, x16, x17
    ldr x19,      [sp, #0xa8]
    A64Regs ldp, sp, 0xb0, 16, x20, x21, x22, x23, x24, x25, x26, x27
    ldr x28,      [sp, #0xf0]
    ldp x29, x30, [sp, #0x00]
    add sp, sp, #0x310
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc
    A64Size cj_safepoint_poll_trampoline

// 5. Hardware TLS, SP/FP probes, pause, cycle counter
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

// The TLS variant switches the pinned register and exposes an exact return PC.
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
// 6. CPU Gate (`__CGP_cjcj_cpu_gate`)
// =============================================================================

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
    .else
    .section .note.GNU-stack,"",@progbits
    .endif
"#, options(att_syntax))
