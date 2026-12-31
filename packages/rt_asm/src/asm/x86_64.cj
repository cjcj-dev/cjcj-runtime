// Layer 0a Irreducible x86_64 Bare-Metal Assembly Substrate
// Target ABI: System V AMD64 LP64 (%r15 = ThreadLocalData*)

package rt_asm

@When[asm_os == "linux"]
globalAsm(".equ .Llinux, 1", options(att_syntax))

@When[asm_arch == "x86_64" && (asm_os == "linux" || asm_os == "ohos" || asm_os == "android")]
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
    .p2align 4

// 1. Direct 6-arg Linux kernel syscall (returns raw Int64 in [-4095,-1] on err)
    .globl  cj_sys_syscall6
    .type   cj_sys_syscall6, @function
cj_sys_syscall6:
    .cfi_startproc
    movq %rdi, %rax
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    movq %r8,  %r10
    movq %r9,  %r8
    movq 8(%rsp), %r9
    syscall
    retq
    .cfi_endproc
    .size   cj_sys_syscall6, .-cj_sys_syscall6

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

    .globl  cj_ctx_init
    .type   cj_ctx_init, @function
cj_ctx_init:
    .cfi_startproc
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
    .cfi_endproc
    .size   cj_ctx_init, .-cj_ctx_init

    .globl  cj_ctx_swap
    .type   cj_ctx_swap, @function
cj_ctx_swap:
    .cfi_startproc
    CjCtxSave %rdi
    CjCtxResume %rsi
    .cfi_endproc
    .size   cj_ctx_swap, .-cj_ctx_swap

// 2b. M:N CJThread scheduler context-switch stubs (thread@0x10, context@0x18, Thread.cjthread@0x10, cjthread0@0x18)
    .globl  CJThreadMcall, CJ_CJThreadMcall
    .set CJ_CJThreadMcall, CJThreadMcall
    .type   CJThreadMcall, @function
CJThreadMcall:
    .cfi_startproc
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
    .cfi_endproc
    .size   CJThreadMcall, .-CJThreadMcall

    .globl  CJThreadMcallNosave, CJ_CJThreadMcallNosave
    .set CJ_CJThreadMcallNosave, CJThreadMcallNosave
    .type   CJThreadMcallNosave, @function
CJThreadMcallNosave:
    .cfi_startproc
    movq %rdi, %r9
    movq (%rsi), %rdi
    movq LCJT_OFF_THREAD(%rdi), %rdx
    movq LTHR_OFF_CJTHREAD0(%rdx), %rcx
    CjRebind %rdi, %rcx, %rdx, %rsi
    movq LCJT_OFF_CONTEXT(%rcx), %rsp
    ldmxcsr LCJT_OFF_CONTEXT+LX64_CTX_MXCSR(%rcx)
    fldcw LCJT_OFF_CONTEXT+LX64_CTX_FPU_CW(%rcx)
    jmpq *%r9
    .cfi_endproc
    .size   CJThreadMcallNosave, .-CJThreadMcallNosave

    .globl  CJThreadExecute, CJ_CJThreadExecute
    .set CJ_CJThreadExecute, CJThreadExecute
    .type   CJThreadExecute, @function
CJThreadExecute:
    .cfi_startproc
    movq (%rsi), %rcx
    movq LCJT_OFF_THREAD(%rcx), %rdx
    CjRebind %rcx, %rdi, %rdx, %rsi
    leaq LCJT_OFF_CONTEXT(%rdi), %rdx
    CjCtxResume %rdx
    .cfi_endproc
    .size   CJThreadExecute, .-CJThreadExecute

    .globl  CJThreadContextInit, CJ_CJThreadContextInit
    .set CJ_CJThreadContextInit, CJThreadContextInit
    .type   CJThreadContextInit, @function
CJThreadContextInit:
    .cfi_startproc
    movq %rsi, LX64_CTX_RIP(%rdi)
    movq $0, LX64_CTX_RBP(%rdi)
    subq $8, %rdx
    movq $0, (%rdx)
    movq %rdx, LX64_CTX_RSP(%rdi)
    stmxcsr LX64_CTX_MXCSR(%rdi)
    fnstcw LX64_CTX_FPU_CW(%rdi)
    retq
    .cfi_endproc
    .size   CJThreadContextInit, .-CJThreadContextInit

    .globl  CJThreadContextGet, CJ_CJThreadContextGet
    .set CJ_CJThreadContextGet, CJThreadContextGet
    .type   CJThreadContextGet, @function
CJThreadContextGet:
    .cfi_startproc
    CjCtxSave %rdi
    retq
    .cfi_endproc
    .size   CJThreadContextGet, .-CJThreadContextGet

    .globl  CJThreadContextSet, CJ_CJThreadContextSet
    .set CJ_CJThreadContextSet, CJThreadContextSet
    .type   CJThreadContextSet, @function
CJThreadContextSet:
    .cfi_startproc
    CjCtxResume %rdi
    .cfi_endproc
    .size   CJThreadContextSet, .-CJThreadContextSet

// 3. Stack-pivot trampoline (cjthread0 mcall, StackGrow & @SystemStack)
    .globl  cj_stack_pivot_call
    .globl  cj_call_on_system_stack
    .set    cj_call_on_system_stack, cj_stack_pivot_call
    .type   cj_stack_pivot_call, @function
cj_stack_pivot_call:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq $-16, %rdi
    movq %rdi, %rsp
    movq %rsi, %rax
    movq %rdx, %rdi
    movq %rcx, %rsi
    callq *%rax
    movq %rbp, %rsp
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   cj_stack_pivot_call, .-cj_stack_pivot_call

// 4. Safepoint & ZGC barrier slow-path full-register preservation stub (384B CjSafepointFrameX64)
    .globl  cj_set_safepoint_handler
    .type   cj_set_safepoint_handler, @function
cj_set_safepoint_handler:
    movq %rdi, g_cj_safepoint_handler(%rip)
    retq
    .size   cj_set_safepoint_handler, .-cj_set_safepoint_handler

    .globl  cj_safepoint_poll_trampoline
    .globl  cj_safepoint_stub_entry
    .type   cj_safepoint_poll_trampoline, @function
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    leaq -384(%rsp), %rsp
    movq %rax,   0(%rsp)
    movq %rbx,   8(%rsp)
    movq %rcx,  16(%rsp)
    movq %rdx,  24(%rsp)
    movq %rdi,  32(%rsp)
    movq %rsi,  40(%rsp)
    movq %rbp,  48(%rsp)
    movq %r8,   56(%rsp)
    movq %r9,   64(%rsp)
    movq %r10,  72(%rsp)
    movq %r11,  80(%rsp)
    movq %r12,  88(%rsp)
    movq %r13,  96(%rsp)
    movq %r14, 104(%rsp)
    movq %r15, 112(%rsp)
    pushfq
    popq %rax
    movq %rax, 120(%rsp)
    movdqu %xmm0, 128(%rsp)
    movdqu %xmm1, 144(%rsp)
    movdqu %xmm2,  160(%rsp)
    movdqu %xmm3,  176(%rsp)
    movdqu %xmm4, 192(%rsp)
    movdqu %xmm5, 208(%rsp)
    movdqu %xmm6,  224(%rsp)
    movdqu %xmm7,  240(%rsp)
    movdqu %xmm8, 256(%rsp)
    movdqu %xmm9, 272(%rsp)
    movdqu %xmm10, 288(%rsp)
    movdqu %xmm11, 304(%rsp)
    movdqu %xmm12,320(%rsp)
    movdqu %xmm13,336(%rsp)
    movdqu %xmm14, 352(%rsp)
    movdqu %xmm15, 368(%rsp)
    movq g_cj_safepoint_handler(%rip), %rax
    testq %rax, %rax
    jz .Lsp_restore
    movq %rsp, %rdi
    movq %r15, %rsi
    callq *%rax
.Lsp_restore:
    movdqu 128(%rsp), %xmm0
    movdqu 144(%rsp), %xmm1
    movdqu 160(%rsp), %xmm2
    movdqu 176(%rsp), %xmm3
    movdqu 192(%rsp), %xmm4
    movdqu 208(%rsp), %xmm5
    movdqu 224(%rsp), %xmm6
    movdqu 240(%rsp), %xmm7
    movdqu 256(%rsp), %xmm8
    movdqu 272(%rsp), %xmm9
    movdqu 288(%rsp), %xmm10
    movdqu 304(%rsp), %xmm11
    movdqu 320(%rsp), %xmm12
    movdqu 336(%rsp), %xmm13
    movdqu 352(%rsp), %xmm14
    movdqu 368(%rsp), %xmm15
    movq 120(%rsp), %rax
    pushq %rax
    popfq
    movq   0(%rsp), %rax
    movq   8(%rsp), %rbx
    movq  16(%rsp), %rcx
    movq  24(%rsp), %rdx
    movq  32(%rsp), %rdi
    movq  40(%rsp), %rsi
    movq  56(%rsp), %r8
    movq  64(%rsp), %r9
    movq  72(%rsp), %r10
    movq  80(%rsp), %r11
    movq  88(%rsp), %r12
    movq  96(%rsp), %r13
    movq 104(%rsp), %r14
    movq 112(%rsp), %r15
    movq %rbp, %rsp
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   cj_safepoint_poll_trampoline, .-cj_safepoint_poll_trampoline

// 5. Hardware TLS, SP/FP probes, pause, cycle counter & BSS root slots
    .globl  cj_read_sp
cj_read_sp:         leaq 8(%rsp), %rax
    retq
    .globl  cj_read_fp
cj_read_fp:         movq %rbp, %rax
    retq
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

    .globl  cj_tls_base
cj_tls_base:        movq %fs:0, %rax
    retq
    .globl  cj_get_managed_tls
cj_get_managed_tls: movq %r15, %rax
    retq
    .globl  cj_cpu_pause
cj_cpu_pause:       pause
    retq
    .globl  cj_cpu_ticks
cj_cpu_ticks:       rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    retq
    .globl  cj_rt_root_slot
cj_rt_root_slot:    andq $7, %rdi
    leaq cj_rt_root_slots_bss(%rip), %rax
    leaq (%rax,%rdi,8), %rax
    retq

// 6. Hardware Lock-Free Atomics
    .globl  cj_atomic_load_u32
cj_atomic_load_u32:      movl (%rdi), %eax
    retq
    .globl  cj_atomic_store_u32
cj_atomic_store_u32:     cmpl $5, %edx
    je 1f
    movl %esi, (%rdi)
    retq
1:                       xchgl %esi, (%rdi)
    retq
    .globl  cj_atomic_cas_u32
cj_atomic_cas_u32:       movl %esi, %eax
    lock cmpxchgl %edx, (%rdi)
    retq
    .globl  cj_atomic_xchg_u32
cj_atomic_xchg_u32:      movl %esi, %eax
    xchgl %eax, (%rdi)
    retq
    .globl  cj_atomic_fetch_add_u32
cj_atomic_fetch_add_u32: movl %esi, %eax
    lock xaddl %eax, (%rdi)
    retq
    .globl  cj_atomic_fetch_or_u32
cj_atomic_fetch_or_u32:  movl (%rdi), %eax
1:                       movl %eax, %ecx
    orl %esi, %ecx
    lock cmpxchgl %ecx, (%rdi)
    jnz 1b
    retq
    .globl  cj_atomic_fetch_and_u32
cj_atomic_fetch_and_u32: movl (%rdi), %eax
1:                       movl %eax, %ecx
    andl %esi, %ecx
    lock cmpxchgl %ecx, (%rdi)
    jnz 1b
    retq
    .globl  cj_atomic_load_u64
cj_atomic_load_u64:      movq (%rdi), %rax
    retq
    .globl  cj_atomic_store_u64
cj_atomic_store_u64:     cmpl $5, %edx
    je 1f
    movq %rsi, (%rdi)
    retq
1:                       xchgq %rsi, (%rdi)
    retq
    .globl  cj_atomic_cas_u64
cj_atomic_cas_u64:       movq %rsi, %rax
    lock cmpxchgq %rdx, (%rdi)
    retq
    .globl  cj_atomic_xchg_u64
cj_atomic_xchg_u64:      movq %rsi, %rax
    xchgq %rax, (%rdi)
    retq
    .globl  cj_atomic_fetch_add_u64
cj_atomic_fetch_add_u64: movq %rsi, %rax
    lock xaddq %rax, (%rdi)
    retq
    .globl  cj_atomic_fetch_or_u64
cj_atomic_fetch_or_u64:  movq (%rdi), %rax
1:                       movq %rax, %rcx
    orq %rsi, %rcx
    lock cmpxchgq %rcx, (%rdi)
    jnz 1b
    retq
    .globl  cj_atomic_fetch_and_u64
cj_atomic_fetch_and_u64: movq (%rdi), %rax
1:                       movq %rax, %rcx
    andq %rsi, %rcx
    lock cmpxchgq %rcx, (%rdi)
    jnz 1b
    retq
    .globl  cj_atomic_fence_acq
    .globl  cj_atomic_fence_rel
cj_atomic_fence_acq:
cj_atomic_fence_rel:     retq
    .globl  cj_atomic_fence_seqcst
cj_atomic_fence_seqcst:  mfence
    retq

// 7. Frame-preserving hook tables (sync & sched) and zero-C2N indirect C callback trampoline
    .globl  cj_sync_set_hooks
cj_sync_set_hooks:       movq %rdi, g_cj_sync_hooks(%rip)
    retq
    .globl  cj_sched_set_hooks
cj_sched_set_hooks:      movq %rdi, g_cj_sched_hooks(%rip)
    retq

    .globl  cj_sync_hook_call
cj_sync_hook_call:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq $-16, %rsp
    movq g_cj_sync_hooks(%rip), %rax
    testq %rax, %rax
    je 1f
    movq (%rax,%rdi,8), %rax
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    callq *%rax
1:  movq %rbp, %rsp
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl  cj_sched_hook_call
cj_sched_hook_call:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq $-16, %rsp
    movq g_cj_sched_hooks(%rip), %rax
    testq %rax, %rax
    je 1f
    movq (%rax,%rdi,8), %rax
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    movq %r8, %rcx
    callq *%rax
1:  movq %rbp, %rsp
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl  cj_call_fn3
cj_call_fn3:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq $-16, %rsp
    movq %rdi, %rax
    testq %rax, %rax
    je 1f
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    callq *%rax
1:  movq %rbp, %rsp
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl  cj_call_fn3_with_tls
cj_call_fn3_with_tls:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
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
1:  addq $8, %rsp
    popq %r15
    .cfi_restore %r15
    movq %rbp, %rsp
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    // Exact managed-to-native boundary for an escaping initializer exception.
    .globl cj_tls_call_return_pc
cj_tls_call_return_pc:
    leaq .Ltls_call_return(%rip), %rax
    ret

    .globl  cj_api_set_hooks
cj_api_set_hooks:       movq %rdi, g_cj_api_hooks(%rip)
    retq
    .globl  cj_api_hook_call
cj_api_hook_call:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq $-16, %rsp
    movq g_cj_api_hooks(%rip), %rax
    testq %rax, %rax
    je 1f
    movq (%rax,%rdi,8), %rax
    testq %rax, %rax
    je 1f
    movq %rsi, %rdi
    movq %rdx, %rsi
    movq %rcx, %rdx
    movq %r8, %rcx
    callq *%rax
1:  movq %rbp, %rsp
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .section .note.GNU-stack,"",@progbits
"#, options(att_syntax))
