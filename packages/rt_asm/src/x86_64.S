// Layer 0a Irreducible x86_64 Bare-Metal Assembly Substrate (<300 LOC)
// Target ABI: System V AMD64 LP64 (Linux / macOS / BSD; %r15 = ThreadLocalData*)
// Replaces ~2,596 LOC across runtime/src/arch/x86_64_linux/*.S & CJThread/*.S.

    .bss
    .p2align 3
g_cj_safepoint_handler:
    .quad   0

    .text
    .p2align 4

// 1. Direct 6-arg Linux kernel syscall (returns raw Int64 in [-4095,-1] on err)
// SysV: rdi=nr, rsi=a0, rdx=a1, rcx=a2, r8=a3, r9=a4, 8(%rsp)=a5
    .globl  cj_sys_syscall6
    .type   cj_sys_syscall6, @function
cj_sys_syscall6:
    .cfi_startproc
    movq    %rdi, %rax
    movq    %rsi, %rdi
    movq    %rdx, %rsi
    movq    %rcx, %rdx
    movq    %r8,  %r10
    movq    %r9,  %r8
    movq    8(%rsp), %r9
    syscall
    retq
    .cfi_endproc
    .size   cj_sys_syscall6, .-cj_sys_syscall6

// 2. Cooperative M:N CJThread context init & symmetric context switch (80B CjContextX64)
// Offsets (context_offset.h:13-22): rsp@0, rbp@8, rbx@16, rip@24, r12@32, r13@40, r14@48, r15@56, mxcsr@64, fpucw@68
.Lcj_ctx_trampoline:
    xorl    %ebp, %ebp
    movq    %r13, %rdi
    callq   *%r12
    ud2

    .globl  cj_ctx_init
    .type   cj_ctx_init, @function
cj_ctx_init:
    .cfi_startproc
    andq    $-16, %rsi
    subq    $16, %rsi
    movq    $0, (%rsi)
    movq    %rsi, 0x00(%rdi)
    movq    $0,   0x08(%rdi)
    movq    $0,   0x10(%rdi)
    leaq    .Lcj_ctx_trampoline(%rip), %rax
    movq    %rax, 0x18(%rdi)
    movq    %rdx, 0x20(%rdi)
    movq    %rcx, 0x28(%rdi)
    movq    $0,   0x30(%rdi)
    movq    %r15, 0x38(%rdi)
    stmxcsr 0x40(%rdi)
    fnstcw  0x44(%rdi)
    movq    $0,   0x48(%rdi)
    retq
    .cfi_endproc
    .size   cj_ctx_init, .-cj_ctx_init

    .globl  cj_ctx_swap
    .type   cj_ctx_swap, @function
cj_ctx_swap:
    .cfi_startproc
    leaq    8(%rsp), %rax
    movq    %rax, 0x00(%rdi)
    movq    %rbp, 0x08(%rdi)
    movq    %rbx, 0x10(%rdi)
    movq    (%rsp), %rcx
    movq    %rcx, 0x18(%rdi)
    movq    %r12, 0x20(%rdi)
    movq    %r13, 0x28(%rdi)
    movq    %r14, 0x30(%rdi)
    movq    %r15, 0x38(%rdi)
    stmxcsr 0x40(%rdi)
    fnstcw  0x44(%rdi)
    movq    0x00(%rsi), %rsp
    movq    0x08(%rsi), %rbp
    movq    0x10(%rsi), %rbx
    movq    0x20(%rsi), %r12
    movq    0x28(%rsi), %r13
    movq    0x30(%rsi), %r14
    movq    0x38(%rsi), %r15
    ldmxcsr 0x40(%rsi)
    fldcw   0x44(%rsi)
    movq    0x18(%rsi), %rax
    jmpq    *%rax
    .cfi_endproc
    .size   cj_ctx_swap, .-cj_ctx_swap

// 3. Stack-pivot trampoline (cjthread0 mcall, StackGrow & @SystemStack)
    .globl  cj_stack_pivot_call
    .globl  cj_call_on_system_stack
    .set    cj_call_on_system_stack, cj_stack_pivot_call
    .type   cj_stack_pivot_call, @function
cj_stack_pivot_call:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq    $-16, %rdi
    movq    %rdi, %rsp
    movq    %rsi, %rax
    movq    %rdx, %rdi
    movq    %rcx, %rsi
    callq   *%rax
    movq    %rbp, %rsp
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   cj_stack_pivot_call, .-cj_stack_pivot_call

// 4. Safepoint & ZGC barrier slow-path full-register preservation stub (384B CjSafepointFrameX64)
    .globl  cj_set_safepoint_handler
    .type   cj_set_safepoint_handler, @function
cj_set_safepoint_handler:
    movq    %rdi, g_cj_safepoint_handler(%rip)
    retq
    .size   cj_set_safepoint_handler, .-cj_set_safepoint_handler

    .globl  cj_safepoint_poll_trampoline
    .globl  cj_safepoint_stub_entry
    .type   cj_safepoint_poll_trampoline, @function
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $384, %rsp
    movq    %rax,   0(%rsp);  movq %rbx,   8(%rsp);  movq %rcx,  16(%rsp); movq %rdx,  24(%rsp)
    movq    %rdi,  32(%rsp);  movq %rsi,  40(%rsp);  movq %rbp,  48(%rsp); movq %r8,   56(%rsp)
    movq    %r9,   64(%rsp);  movq %r10,  72(%rsp);  movq %r11,  80(%rsp); movq %r12,  88(%rsp)
    movq    %r13,  96(%rsp);  movq %r14, 104(%rsp);  movq %r15, 112(%rsp)
    pushfq; popq %rax; movq %rax, 120(%rsp)
    movdqu  %xmm0, 128(%rsp); movdqu %xmm1, 144(%rsp); movdqu %xmm2,  160(%rsp); movdqu %xmm3,  176(%rsp)
    movdqu  %xmm4, 192(%rsp); movdqu %xmm5, 208(%rsp); movdqu %xmm6,  224(%rsp); movdqu %xmm7,  240(%rsp)
    movdqu  %xmm8, 256(%rsp); movdqu %xmm9, 272(%rsp); movdqu %xmm10, 288(%rsp); movdqu %xmm11, 304(%rsp)
    movdqu  %xmm12,320(%rsp); movdqu %xmm13,336(%rsp); movdqu %xmm14, 352(%rsp); movdqu %xmm15, 368(%rsp)
    movq    g_cj_safepoint_handler(%rip), %rax
    testq   %rax, %rax
    jz      .Lsp_restore
    movq    %rsp, %rdi
    movq    %r15, %rsi
    callq   *%rax
.Lsp_restore:
    movdqu  128(%rsp), %xmm0; movdqu 144(%rsp), %xmm1; movdqu 160(%rsp), %xmm2;  movdqu 176(%rsp), %xmm3
    movdqu  192(%rsp), %xmm4; movdqu 208(%rsp), %xmm5; movdqu 224(%rsp), %xmm6;  movdqu 240(%rsp), %xmm7
    movdqu  256(%rsp), %xmm8; movdqu 272(%rsp), %xmm9; movdqu 288(%rsp), %xmm10; movdqu 304(%rsp), %xmm11
    movdqu  320(%rsp), %xmm12;movdqu 336(%rsp), %xmm13;movdqu 352(%rsp), %xmm14; movdqu 368(%rsp), %xmm15
    movq    120(%rsp), %rax; pushq %rax; popfq
    movq      0(%rsp), %rax;  movq   8(%rsp), %rbx;  movq  16(%rsp), %rcx; movq  24(%rsp), %rdx
    movq     32(%rsp), %rdi;  movq  40(%rsp), %rsi;  movq  56(%rsp), %r8;  movq  64(%rsp), %r9
    movq     72(%rsp), %r10;  movq  80(%rsp), %r11;  movq  88(%rsp), %r12; movq  96(%rsp), %r13
    movq    104(%rsp), %r14;  movq 112(%rsp), %r15
    movq    %rbp, %rsp
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   cj_safepoint_poll_trampoline, .-cj_safepoint_poll_trampoline

// 5. Hardware TLS, SP probe, pause & monotonic cycle counter
    .globl  cj_read_sp
cj_read_sp:      leaq 8(%rsp), %rax; retq
    .globl  cj_read_fp
cj_read_fp:      movq %rbp, %rax; retq
    .globl  cj_tls_base
cj_tls_base:     movq %fs:0, %rax; retq
    .globl  cj_get_managed_tls
cj_get_managed_tls: movq %r15, %rax; retq
    .globl  cj_cpu_pause
cj_cpu_pause:    pause; retq
    .globl  cj_cpu_ticks
cj_cpu_ticks:    rdtsc; shlq $32, %rdx; orq %rdx, %rax; retq

// 5b. Lock-free global singleton root slots (8 x 8B in .bss, zero-initialized)
    .globl  cj_rt_root_slot
cj_rt_root_slot:
    andq    $7, %rdi
    leaq    cj_rt_root_slots_bss(%rip), %rax
    leaq    (%rax,%rdi,8), %rax
    retq
    .bss
    .p2align 6
cj_rt_root_slots_bss:
    .zero   64
    .text

// 6. Stage-A/B Hardware Lock-Free Atomics (inlined by LLVM intrinsics in Stage C)
    .globl  cj_atomic_load_u32
cj_atomic_load_u32: movl (%rdi), %eax; retq
    .globl  cj_atomic_store_u32
cj_atomic_store_u32: cmpl $5, %edx; je 1f; movl %esi, (%rdi); retq
1:  xchgl %esi, (%rdi); retq
    .globl  cj_atomic_cas_u32
cj_atomic_cas_u32: movl %esi, %eax; lock cmpxchgl %edx, (%rdi); retq
    .globl  cj_atomic_xchg_u32
cj_atomic_xchg_u32: movl %esi, %eax; xchgl %eax, (%rdi); retq
    .globl  cj_atomic_fetch_add_u32
cj_atomic_fetch_add_u32: movl %esi, %eax; lock xaddl %eax, (%rdi); retq
    .globl  cj_atomic_fetch_or_u32
cj_atomic_fetch_or_u32: movl (%rdi), %eax
1:  movl %eax, %ecx; orl %esi, %ecx; lock cmpxchgl %ecx, (%rdi); jnz 1b; retq
    .globl  cj_atomic_fetch_and_u32
cj_atomic_fetch_and_u32: movl (%rdi), %eax
1:  movl %eax, %ecx; andl %esi, %ecx; lock cmpxchgl %ecx, (%rdi); jnz 1b; retq
    .globl  cj_atomic_load_u64
cj_atomic_load_u64: movq (%rdi), %rax; retq
    .globl  cj_atomic_store_u64
cj_atomic_store_u64: cmpl $5, %edx; je 1f; movq %rsi, (%rdi); retq
1:  xchgq %rsi, (%rdi); retq
    .globl  cj_atomic_cas_u64
cj_atomic_cas_u64: movq %rsi, %rax; lock cmpxchgq %rdx, (%rdi); retq
    .globl  cj_atomic_xchg_u64
cj_atomic_xchg_u64: movq %rsi, %rax; xchgq %rax, (%rdi); retq
    .globl  cj_atomic_fetch_add_u64
cj_atomic_fetch_add_u64: movq %rsi, %rax; lock xaddq %rax, (%rdi); retq
    .globl  cj_atomic_fetch_or_u64
cj_atomic_fetch_or_u64: movq (%rdi), %rax
1:  movq %rax, %rcx; orq %rsi, %rcx; lock cmpxchgq %rcx, (%rdi); jnz 1b; retq
    .globl  cj_atomic_fetch_and_u64
cj_atomic_fetch_and_u64: movq (%rdi), %rax
1:  movq %rax, %rcx; andq %rsi, %rcx; lock cmpxchgq %rcx, (%rdi); jnz 1b; retq
    .globl  cj_atomic_fence_acq
    .globl  cj_atomic_fence_rel
cj_atomic_fence_acq:
cj_atomic_fence_rel: retq
    .globl  cj_atomic_fence_seqcst
cj_atomic_fence_seqcst: mfence; retq

// 7. Indirect C++ subsystem hook tables (`rt_sync`, `rt_api`) with walkable %rbp frame
    .globl  cj_sync_set_hooks
cj_sync_set_hooks: movq %rdi, g_cj_sync_hooks(%rip); retq
    .globl  cj_sync_hook_call
cj_sync_hook_call:
    .cfi_startproc
    pushq %rbp; .cfi_def_cfa_offset 16; .cfi_offset %rbp, -16; movq %rsp, %rbp; .cfi_def_cfa_register %rbp
    andq $-16, %rsp
    movq g_cj_sync_hooks(%rip), %rax; testq %rax, %rax; je 1f
    movq (%rax,%rdi,8), %rax
    movq %rsi, %rdi; movq %rdx, %rsi; movq %rcx, %rdx
    callq *%rax
1:  movq %rbp, %rsp; popq %rbp; .cfi_def_cfa %rsp, 8; retq
    .cfi_endproc
    .globl  cj_api_set_hooks
cj_api_set_hooks: movq %rdi, g_cj_api_hooks(%rip); retq
    .globl  cj_api_hook_call
cj_api_hook_call:
    .cfi_startproc
    pushq %rbp; .cfi_def_cfa_offset 16; .cfi_offset %rbp, -16; movq %rsp, %rbp; .cfi_def_cfa_register %rbp
    andq $-16, %rsp
    movq g_cj_api_hooks(%rip), %rax; testq %rax, %rax; je 1f
    movq (%rax,%rdi,8), %rax; testq %rax, %rax; je 1f
    movq %rsi, %rdi; movq %rdx, %rsi; movq %rcx, %rdx; movq %r8, %rcx
    callq *%rax
1:  movq %rbp, %rsp; popq %rbp; .cfi_def_cfa %rsp, 8; retq
    .cfi_endproc
    .lcomm  g_cj_sync_hooks, 8
    .lcomm  g_cj_api_hooks, 8

    .section .note.GNU-stack,"",%progbits
