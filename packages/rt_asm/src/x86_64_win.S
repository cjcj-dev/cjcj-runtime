// Layer 0a Win64 substrate.
// Win64 uses RCX/RDX/R8/R9 for the first four arguments, requires 32 bytes of
// caller shadow space, and treats RSI/RDI plus XMM6-XMM15 as non-volatile.

    .bss
    .p2align 3
g_cj_safepoint_handler:
    .zero 8
    .p2align 6
cj_rt_root_slots_bss:
    .zero 64

    .text
    .p2align 4

.Lcj_ctx_trampoline:
    xorl %ebp, %ebp
    movq %r13, %rcx
    # Entry RSP is 0 mod 16. Reserve 32 bytes of Win64 shadow space, so the
    # call site remains RSP = 0 mod 16; callq then pushes the return address.
    subq $32, %rsp
    callq *%r12
    ud2

    .globl cj_ctx_init
cj_ctx_init:
    andq $-16, %rdx
    # (stackTop & -16) is 0 mod 16; subtracting 32 keeps the fresh entry RSP
    # at 0 mod 16. The trampoline's separate subq $32 reserves shadow space.
    subq $32, %rdx
    movq $0, (%rdx)
    movq %rdx, 0x00(%rcx)
    movq $0, 0x08(%rcx)
    movq $0, 0x10(%rcx)
    movq $0, 0x18(%rcx)
    movq $0, 0x20(%rcx)
    movq %r8, 0x28(%rcx)
    movq %r9, 0x30(%rcx)
    movq $0, 0x38(%rcx)
    movq $0, 0x40(%rcx)
    leaq .Lcj_ctx_trampoline(%rip), %rax
    movq %rax, 0x48(%rcx)
    stmxcsr 0x50(%rcx)
    fnstcw 0x54(%rcx)
    movq $0, 0xf8(%rcx)
    retq
    .globl cj_ctx_swap
cj_ctx_swap:
    leaq 8(%rsp), %rax
    movq %rax, 0x00(%rcx)
    movq %rbp, 0x08(%rcx)
    movq %rbx, 0x10(%rcx)
    movq %rsi, 0x18(%rcx)
    movq %rdi, 0x20(%rcx)
    movq %r12, 0x28(%rcx)
    movq %r13, 0x30(%rcx)
    movq %r14, 0x38(%rcx)
    movq %r15, 0x40(%rcx)
    movq (%rsp), %rax
    movq %rax, 0x48(%rcx)
    stmxcsr 0x50(%rcx)
    fnstcw 0x54(%rcx)
    movdqu %xmm6, 0x58(%rcx); movdqu %xmm7, 0x68(%rcx)
    movdqu %xmm8, 0x78(%rcx); movdqu %xmm9, 0x88(%rcx)
    movdqu %xmm10, 0x98(%rcx); movdqu %xmm11, 0xa8(%rcx)
    movdqu %xmm12, 0xb8(%rcx); movdqu %xmm13, 0xc8(%rcx)
    movdqu %xmm14, 0xd8(%rcx); movdqu %xmm15, 0xe8(%rcx)
    movq 0x00(%rdx), %rsp
    movq 0x08(%rdx), %rbp
    movq 0x10(%rdx), %rbx
    movq 0x18(%rdx), %rsi
    movq 0x20(%rdx), %rdi
    movq 0x28(%rdx), %r12
    movq 0x30(%rdx), %r13
    movq 0x38(%rdx), %r14
    movq 0x40(%rdx), %r15
    ldmxcsr 0x50(%rdx)
    fldcw 0x54(%rdx)
    movdqu 0x58(%rdx), %xmm6; movdqu 0x68(%rdx), %xmm7
    movdqu 0x78(%rdx), %xmm8; movdqu 0x88(%rdx), %xmm9
    movdqu 0x98(%rdx), %xmm10; movdqu 0xa8(%rdx), %xmm11
    movdqu 0xb8(%rdx), %xmm12; movdqu 0xc8(%rdx), %xmm13
    movdqu 0xd8(%rdx), %xmm14; movdqu 0xe8(%rdx), %xmm15
    movq 0x48(%rdx), %rax
    jmpq *%rax

    .globl cj_stack_pivot_call
    .globl cj_call_on_system_stack
cj_stack_pivot_call:
    pushq %rbp
    movq %rsp, %rbp
    andq $-16, %rcx
    movq %rcx, %rsp
    subq $32, %rsp
    movq %rdx, %rax
    movq %r8, %rcx
    movq %r9, %rdx
    callq *%rax
    movq %rbp, %rsp
    popq %rbp
    retq
cj_call_on_system_stack:
    jmp cj_stack_pivot_call

    .globl cj_safepoint_poll_trampoline
    .globl cj_safepoint_stub_entry
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    pushq %rbp
    movq %rsp, %rbp
    subq $384, %rsp
    movq %rax, 0(%rsp); movq %rbx, 8(%rsp); movq %rcx, 16(%rsp); movq %rdx, 24(%rsp)
    movq %rsi, 32(%rsp); movq %rdi, 40(%rsp); movq %rbp, 48(%rsp); movq %r8, 56(%rsp)
    movq %r9, 64(%rsp); movq %r10, 72(%rsp); movq %r11, 80(%rsp); movq %r12, 88(%rsp)
    movq %r13, 96(%rsp); movq %r14, 104(%rsp); movq %r15, 112(%rsp)
    pushfq; popq %rax; movq %rax, 120(%rsp)
    movdqu %xmm0, 128(%rsp); movdqu %xmm1, 144(%rsp); movdqu %xmm2, 160(%rsp); movdqu %xmm3, 176(%rsp)
    movdqu %xmm4, 192(%rsp); movdqu %xmm5, 208(%rsp); movdqu %xmm6, 224(%rsp); movdqu %xmm7, 240(%rsp)
    movdqu %xmm8, 256(%rsp); movdqu %xmm9, 272(%rsp); movdqu %xmm10, 288(%rsp); movdqu %xmm11, 304(%rsp)
    movdqu %xmm12, 320(%rsp); movdqu %xmm13, 336(%rsp); movdqu %xmm14, 352(%rsp); movdqu %xmm15, 368(%rsp)
    movq g_cj_safepoint_handler(%rip), %rax
    testq %rax, %rax
    jz 1f
    movq %rsp, %rcx
    movq %r15, %rdx
    subq $32, %rsp
    callq *%rax
    addq $32, %rsp
1:
    movdqu 128(%rsp), %xmm0; movdqu 144(%rsp), %xmm1; movdqu 160(%rsp), %xmm2; movdqu 176(%rsp), %xmm3
    movdqu 192(%rsp), %xmm4; movdqu 208(%rsp), %xmm5; movdqu 224(%rsp), %xmm6; movdqu 240(%rsp), %xmm7
    movdqu 256(%rsp), %xmm8; movdqu 272(%rsp), %xmm9; movdqu 288(%rsp), %xmm10; movdqu 304(%rsp), %xmm11
    movdqu 320(%rsp), %xmm12; movdqu 336(%rsp), %xmm13; movdqu 352(%rsp), %xmm14; movdqu 368(%rsp), %xmm15
    movq 120(%rsp), %rax; pushq %rax; popfq
    movq 0(%rsp), %rax; movq 8(%rsp), %rbx; movq 16(%rsp), %rcx; movq 24(%rsp), %rdx
    movq 32(%rsp), %rsi; movq 40(%rsp), %rdi; movq 56(%rsp), %r8; movq 64(%rsp), %r9
    movq 72(%rsp), %r10; movq 80(%rsp), %r11; movq 88(%rsp), %r12; movq 96(%rsp), %r13
    movq 104(%rsp), %r14; movq 112(%rsp), %r15
    movq %rbp, %rsp
    popq %rbp
    retq
