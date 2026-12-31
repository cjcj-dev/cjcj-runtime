// Layer 0a Irreducible x86_64 Bare-Metal Assembly Substrate
// Target ABI: System V AMD64 LP64 (%r15 = ThreadLocalData*)

package rt_asm

@When[asm_arch == "x86_64" && asm_os != "windows"]
globalAsm(#"
    BssSection
    .p2align 3
    DataLabel g_cj_safepoint_handler
    .zero   8
g_cj_sync_hooks:
    .zero   8
g_cj_sched_hooks:
    .zero   8
g_cj_api_hooks:
    .zero   8
    .ifdef .Ldarwin
g_cj_darwin_syscall_handler:
    .zero   8
    .endif
    .p2align 6
    DataLabel cj_rt_root_slots_bss
    .zero   64

    TextSection
    .p2align 4

// 1. Direct 6-arg Linux kernel syscall (returns raw Int64 in [-4095,-1] on err)
    .ifdef .Ldarwin
    // Darwin has no stable raw syscall ABI: use the installed handler or libSystem.
    LeafOp  cj_darwin_set_syscall_handler, movq %rdi, g_cj_darwin_syscall_handler(%rip)
    Func    cj_sys_syscall6
    movq    g_cj_darwin_syscall_handler(%rip), %rax
    testq   %rax, %rax
    jz      1f
    jmpq    *%rax
1:  jmp     cjDarwinSyscall6@PLT
    EndFunc cj_sys_syscall6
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

// 5. Hardware TLS, SP/FP probes, pause, cycle counter & BSS root slots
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
    Leaf    cj_rt_root_slot
    andq $7, %rdi
    leaq cj_rt_root_slots_bss(%rip), %rax
    leaq (%rax,%rdi,8), %rax
    retq
    EndLeaf

// 6. Hardware Lock-Free Atomics
// Atomics for one operand width. Order 5 is seq_cst.
.macro Atomics bits, s, a, c, d, src
    LeafOp  cj_atomic_load_u\bits, mov\s (%rdi), %\a
    Leaf    cj_atomic_store_u\bits
    AtomicStore \s, \src
    EndLeaf
    Leaf    cj_atomic_cas_u\bits
    mov\s   %\src, %\a
    lock cmpxchg\s %\d, (%rdi)
    retq
    EndLeaf
    Leaf    cj_atomic_xchg_u\bits
    mov\s   %\src, %\a
    xchg\s  %\a, (%rdi)
    retq
    EndLeaf
    Leaf    cj_atomic_fetch_add_u\bits
    mov\s   %\src, %\a
    lock xadd\s %\a, (%rdi)
    retq
    EndLeaf
    AtomicFetch or, \bits, \s, \a, \c, \src
    AtomicFetch and, \bits, \s, \a, \c, \src
.endm
.macro AtomicFetch op, bits, s, a, c, src
    Leaf    cj_atomic_fetch_\op\()_u\bits
    mov\s   (%rdi), %\a
1:  mov\s   %\a, %\c
    \op\s   %\src, %\c
    lock cmpxchg\s %\c, (%rdi)
    jnz     1b
    retq
    EndLeaf
.endm
.macro AtomicStore s, src
    cmpl    $5, %edx
    je      1f
    mov\s   %\src, (%rdi)
    retq
1:  xchg\s  %\src, (%rdi)
    retq
.endm
    Atomics 32, l, eax, ecx, edx, esi
    Atomics 64, q, rax, rcx, rdx, rsi
    Leaf    cj_atomic_fence_acq
    Alias   cj_atomic_fence_rel, cj_atomic_fence_acq
    retq
    EndLeaf
    LeafOp  cj_atomic_fence_seqcst, mfence

// 7. Frame-preserving hook tables (sync & sched) and zero-C2N indirect C callback trampoline
    LeafOp  cj_sync_set_hooks, movq %rdi, g_cj_sync_hooks(%rip)
    LeafOp  cj_sched_set_hooks, movq %rdi, g_cj_sched_hooks(%rip)

// Call hooks[%rdi] with the remaining arguments shifted down. Return 0 if unset.
.macro HookCall name, table, nullable, fourth
    Func    \name
    Enter
    andq    $-16, %rsp
    movq    \table(%rip), %rax
    testq   %rax, %rax
    je      1f
    movq    (%rax,%rdi,8), %rax
    .if \nullable
    testq   %rax, %rax
    je      1f
    .endif
    movq    %rsi, %rdi
    movq    %rdx, %rsi
    movq    %rcx, %rdx
    .if \fourth
    movq    %r8, %rcx
    .endif
    callq   *%rax
1:  movq    %rbp, %rsp
    Leave
    EndFunc \name
.endm
    .equ .Lnullable_hooks, 0
    .ifdef .Ldarwin
    .equ .Lnullable_hooks, 1
    .endif
    HookCall cj_sync_hook_call, g_cj_sync_hooks, .Lnullable_hooks, 0
    HookCall cj_sched_hook_call, g_cj_sched_hooks, .Lnullable_hooks, 1

    Func    cj_call_fn3
    Enter
    andq $-16, %rsp
    movq %rdi, %rax
    testq %rax, %rax
    je 1f
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    callq *%rax
1:
    movq %rbp, %rsp
    Leave
    EndFunc cj_call_fn3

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

    LeafOp  cj_api_set_hooks, movq %rdi, g_cj_api_hooks(%rip)
    HookCall cj_api_hook_call, g_cj_api_hooks, 1, 1

    .ifdef .Ldarwin
    // compiler-rt entry points that the Mach-O runtime must supply itself.
    LeafOp  __atomic_load_2, movzwl (%rdi), %eax
    LeafOp  __atomic_load_4, movl (%rdi), %eax
    LeafOp  __atomic_load_8, movq (%rdi), %rax
    LeafOp  __atomic_store_2, xchgw %si, (%rdi)
    Leaf    __atomic_store_4
    AtomicStore l, esi
    EndLeaf
    Leaf    __atomic_store_8
    AtomicStore q, rsi
    EndLeaf
    .irp op, or, and
    Leaf    __atomic_fetch_\op\()_2
    movzwl  (%rdi), %eax
1:  movl    %eax, %ecx
    \op\()l  %esi, %ecx
    lock cmpxchgw %cx, (%rdi)
    jne     1b
    movzwl  %ax, %eax
    retq
    EndLeaf
    .endr

    // Freestanding packages reference initializers that have nothing to do.
.macro PkgInitStubs prefix
    .irp sig, iiHv, ilHv, ifHv
    .p2align 4
    Leaf    _CGP\prefix\sig
    retq
    EndLeaf
    .endr
.endm
    .irp pkg, 6rt_obj, 6rt_asm, 6rt_sys, 6rt_mem, 9rt_loader, 6rt_zgc, 8rt_sched
    PkgInitStubs \pkg
    .endr
    .irp pkg, 12rt_zgc_cycle, 7rt_sync, 5rt_eh, 6rt_api, 7rt_diag, 6rt_net
    PkgInitStubs \pkg
    .endr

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
