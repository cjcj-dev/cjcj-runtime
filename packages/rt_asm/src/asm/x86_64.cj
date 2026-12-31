// Layer 0a Irreducible x86_64 Bare-Metal Assembly Substrate
// Target ABI: System V AMD64 LP64 (%r15 = ThreadLocalData*)

package rt_asm

@When[asm_arch == "x86_64" && asm_os != "windows"]
globalAsm(#"
    BssSection
    .p2align 3
    DataLabel g_cj_safepoint_handler
    .zero   8

    TextSection
    .p2align 4

// 1. Direct 6-arg Linux kernel syscall (returns raw Int64 in [-4095,-1] on err)
    .ifdef .Ldarwin
    // fcntl is variadic, so %al must hold the number of vector arguments.
    Func    cj_darwin_fcntl
    xorl    %eax, %eax
    jmp     fcntl@PLT
    EndFunc cj_darwin_fcntl
    .else
    Func    cj_sys_syscall6
    movq %rdi, %rax
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    movq %r8,  %r10
    movq %r9,  %r8
    movq 8(%rsp), %r9
    syscall
    retq
    EndFunc cj_sys_syscall6
    .endif

// 2. Cooperative context init & symmetric swap (80B CjContextX64 / 72B CJThreadContext)
// Offsets: rsp@0, rbp@8, rbx@16, rip@24, r12@32, r13@40, r14@48, r15@56, mxcsr@64, fpucw@68
.macro CjCtxSave c
    leaq 8(%rsp), %r11
    movq %r11, LX64_CTX_RSP(\c)
    movq %rbp, LX64_CTX_RBP(\c)
    movq %rbx, LX64_CTX_RBX(\c)
    movq (%rsp), %r11
    movq %r11, LX64_CTX_RIP(\c)
    movq %r12, LX64_CTX_R12(\c)
    movq %r13, LX64_CTX_R13(\c)
    movq %r14, LX64_CTX_R14(\c)
    movq %r15, LX64_CTX_R15(\c)
    stmxcsr LX64_CTX_MXCSR(\c)
    fnstcw LX64_CTX_FPU_CW(\c)
.endm
.macro CjCtxResume c
    movq LX64_CTX_RSP(\c), %rsp
    movq LX64_CTX_RBP(\c), %rbp
    movq LX64_CTX_RBX(\c), %rbx
    movq LX64_CTX_RIP(\c), %r11
    movq LX64_CTX_R12(\c), %r12
    movq LX64_CTX_R13(\c), %r13
    movq LX64_CTX_R14(\c), %r14
    movq LX64_CTX_R15(\c), %r15
    ldmxcsr LX64_CTX_MXCSR(\c)
    fldcw LX64_CTX_FPU_CW(\c)
    jmpq *%r11
.endm
.macro CjRebind cur, dst, thr, gslot
    movq $0, LCJT_OFF_THREAD(\cur)
    movq \thr, LCJT_OFF_THREAD(\dst)
    movq \dst, LTHR_OFF_CJTHREAD(\thr)
    movq \dst, (\gslot)
.endm

.Lcj_ctx_trampoline:
    xorl %ebp, %ebp
    movq %r13, %rdi
    callq *%r12
    ud2

    Func    cj_ctx_init
    andq $-16, %rsi
    subq $16, %rsi
    movq $0, (%rsi)
    movq %rsi, LX64_CTX_RSP(%rdi)
    movq $0, LX64_CTX_RBP(%rdi)
    movq $0, LX64_CTX_RBX(%rdi)
    leaq .Lcj_ctx_trampoline(%rip), %rax
    movq %rax, LX64_CTX_RIP(%rdi)
    movq %rdx, LX64_CTX_R12(%rdi)
    movq %rcx, LX64_CTX_R13(%rdi)
    movq $0, LX64_CTX_R14(%rdi)
    movq %r15, LX64_CTX_R15(%rdi)
    stmxcsr LX64_CTX_MXCSR(%rdi)
    fnstcw LX64_CTX_FPU_CW(%rdi)
    movq $0, LX64_CTX_SIZE(%rdi)
    retq
    EndFunc cj_ctx_init

    Func    cj_ctx_swap
    CjCtxSave %rdi
    CjCtxResume %rsi
    EndFunc cj_ctx_swap

// 2b. M:N CJThread scheduler context-switch stubs (thread@0x10, context@0x18, Thread.cjthread@0x10, cjthread0@0x18)
    Func    CJThreadMcall
    Alias   CJ_CJThreadMcall, CJThreadMcall
    movq %rdi, %r9
    movq (%rsi), %rdi
    leaq LCJT_OFF_CONTEXT(%rdi), %rdx
    CjCtxSave %rdx
    movq LCJT_OFF_THREAD(%rdi), %rdx
    movq LTHR_OFF_CJTHREAD0(%rdx), %rcx
    CjRebind %rdi, %rcx, %rdx, %rsi
    movq LCJT_OFF_CONTEXT(%rcx), %rsp
    ldmxcsr LCJT_OFF_CONTEXT+LX64_CTX_MXCSR(%rcx)
    fldcw LCJT_OFF_CONTEXT+LX64_CTX_FPU_CW(%rcx)
    jmpq *%r9
    EndFunc CJThreadMcall

    Func    CJThreadMcallNosave
    Alias   CJ_CJThreadMcallNosave, CJThreadMcallNosave
    movq %rdi, %r9
    movq (%rsi), %rdi
    movq LCJT_OFF_THREAD(%rdi), %rdx
    movq LTHR_OFF_CJTHREAD0(%rdx), %rcx
    CjRebind %rdi, %rcx, %rdx, %rsi
    movq LCJT_OFF_CONTEXT(%rcx), %rsp
    ldmxcsr LCJT_OFF_CONTEXT+LX64_CTX_MXCSR(%rcx)
    fldcw LCJT_OFF_CONTEXT+LX64_CTX_FPU_CW(%rcx)
    jmpq *%r9
    EndFunc CJThreadMcallNosave

    Func    CJThreadExecute
    Alias   CJ_CJThreadExecute, CJThreadExecute
    movq (%rsi), %rcx
    movq LCJT_OFF_THREAD(%rcx), %rdx
    CjRebind %rcx, %rdi, %rdx, %rsi
    leaq LCJT_OFF_CONTEXT(%rdi), %rdx
    CjCtxResume %rdx
    EndFunc CJThreadExecute

    Func    CJThreadContextInit
    Alias   CJ_CJThreadContextInit, CJThreadContextInit
    movq %rsi, LX64_CTX_RIP(%rdi)
    movq $0, LX64_CTX_RBP(%rdi)
    subq $8, %rdx
    movq $0, (%rdx)
    movq %rdx, LX64_CTX_RSP(%rdi)
    stmxcsr LX64_CTX_MXCSR(%rdi)
    fnstcw LX64_CTX_FPU_CW(%rdi)
    retq
    EndFunc CJThreadContextInit

    Func    CJThreadContextGet
    Alias   CJ_CJThreadContextGet, CJThreadContextGet
    CjCtxSave %rdi
    retq
    EndFunc CJThreadContextGet

    Func    CJThreadContextSet
    Alias   CJ_CJThreadContextSet, CJThreadContextSet
    CjCtxResume %rdi
    EndFunc CJThreadContextSet

// 3. Stack-pivot trampoline (cjthread0 mcall, StackGrow & @SystemStack)
    Func    cj_stack_pivot_call
    Alias   cj_call_on_system_stack, cj_stack_pivot_call
    Enter
    andq $-16, %rdi
    movq %rdi, %rsp
    movq %rsi, %rax
    movq %rdx, %rdi
    movq %rcx, %rsi
    callq *%rax
    movq %rbp, %rsp
    Leave
    EndFunc cj_stack_pivot_call

// 4. Safepoint & ZGC barrier slow-path full-register preservation stub (384B CjSafepointFrameX64)
    LeafOp  cj_set_safepoint_handler, movq %rdi, g_cj_safepoint_handler(%rip)

    Func    cj_safepoint_poll_trampoline
    Alias   cj_safepoint_stub_entry, cj_safepoint_poll_trampoline
    Enter
    leaq -384(%rsp), %rsp
    SpillAt 0, 8, rsp, rax, rbx, rcx, rdx, rdi, rsi, rbp, r8, r9, r10, r11, r12, r13, r14, r15
    pushfq
    popq %rax
    movq %rax, 120(%rsp)
    SpillXMM 0, 15, 128, 16, rsp, movdqu
    movq g_cj_safepoint_handler(%rip), %rax
    testq %rax, %rax
    jz .Lsp_restore
    movq %rsp, %rdi
    movq %r15, %rsi
    callq *%rax
.Lsp_restore:
    ReloadXMM 0, 15, 128, 16, rsp, movdqu
    movq 120(%rsp), %rax
    pushq %rax
    popfq
    ReloadAt 0, 8, rsp, rax, rbx, rcx, rdx, rdi, rsi
    ReloadAt 56, 8, rsp, r8, r9, r10, r11, r12, r13, r14, r15
    movq %rbp, %rsp
    Leave
    EndFunc cj_safepoint_poll_trampoline

// 5. Hardware TLS, SP/FP probes, pause, cycle counter
    LeafOp  cj_read_sp, leaq 8(%rsp), %rax
    LeafOp  cj_read_fp, movq %rbp, %rax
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
    movq    cj_carrier_tls_slot@GOTTPOFF(%rip), %rax
    movq    %fs:(%rax), %rax
    retq
    .size   cj_tls_get_carrier, .-cj_tls_get_carrier

    .globl  cj_tls_set_carrier
    .type   cj_tls_set_carrier, %function
cj_tls_set_carrier:
    movq    cj_carrier_tls_slot@GOTTPOFF(%rip), %rax
    movq    %rdi, %fs:(%rax)
    retq
    .size   cj_tls_set_carrier, .-cj_tls_set_carrier
    .endif

    Leaf    cj_tls_base
    ReadThreadBase rax
    retq
    EndLeaf
    LeafOp  cj_get_managed_tls, movq %r15, %rax
    LeafOp  cj_cpu_pause, pause
    Leaf    cj_cpu_ticks
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    retq
    EndLeaf

// The TLS variant switches the pinned register and exposes an exact return PC.
    Func    cj_call_fn3_with_tls
    Enter
    andq $-16, %rsp
    pushq %r15
    .cfi_offset %r15, -24
    subq $8, %rsp
    movq %rdi, %rax
    movq %r8, %r15
    testq %rax, %rax
    je 1f
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    callq *%rax
.Ltls_call_return:
1:
    addq $8, %rsp
    popq %r15
    .cfi_restore %r15
    movq %rbp, %rsp
    Leave
    EndFunc cj_call_fn3_with_tls

    // Exact managed-to-native boundary for an escaping initializer exception.
    Leaf    cj_tls_call_return_pc
    leaq .Ltls_call_return(%rip), %rax
    ret
    EndLeaf

    .ifdef .Ldarwin
    // cjc emits both spellings of the personality routine.
    .p2align 4, 0x90
    .globl  ___cj_personality_v0$
    .globl  l___cj_personality_v0$
___cj_personality_v0$:
l___cj_personality_v0$:
    .cfi_startproc
    Enter
    xorl    %eax, %eax
    Leave
    .cfi_endproc
    .endif

    EndAsm
"#, options(att_syntax))
