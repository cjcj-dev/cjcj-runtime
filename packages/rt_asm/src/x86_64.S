// Layer 0a x86_64 stack/CFI stubs. Leaf CPU, syscall, TLS and atomic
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
    .comm   g_cj_sync_hooks, 8, 8

    .text
    .p2align 4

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

    .section .note.GNU-stack,"",@progbits
