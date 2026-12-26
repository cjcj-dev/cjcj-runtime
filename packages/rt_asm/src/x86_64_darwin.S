// Layer 0a Darwin x86_64 substrate.
// Mach-O uses a leading underscore and does not accept ELF .type/.size or
// GNU-stack directives.  The code preserves the SysV callee-saved contract.

    .section __DATA,__bss
    .p2align 3
    .globl  _g_cj_safepoint_handler
_g_cj_safepoint_handler:
    .space  8
    .p2align 6
    .globl  _cj_rt_root_slots_bss
_cj_rt_root_slots_bss:
    .space  64

    .section __TEXT,__text,regular,pure_instructions
    .p2align 4

    .globl _cj_sys_syscall6
_cj_sys_syscall6:
    movq $-38, %rax
    retq

_Lcj_ctx_trampoline:
    xorl %ebp, %ebp
    movq %r13, %rdi
    callq *%r12
    ud2

    .globl _cj_ctx_init
_cj_ctx_init:
    andq $-16, %rsi
    subq $16, %rsi
    movq $0, (%rsi)
    movq %rsi, 0x00(%rdi)
    movq $0, 0x08(%rdi)
    movq $0, 0x10(%rdi)
    leaq _Lcj_ctx_trampoline(%rip), %rax
    movq %rax, 0x18(%rdi)
    movq %rdx, 0x20(%rdi)
    movq %rcx, 0x28(%rdi)
    movq $0, 0x30(%rdi)
    movq %r15, 0x38(%rdi)
    stmxcsr 0x40(%rdi)
    fnstcw 0x44(%rdi)
    movq $0, 0x48(%rdi)
    retq

    .globl _cj_ctx_swap
_cj_ctx_swap:
    leaq 8(%rsp), %rax
    movq %rax, 0x00(%rdi)
    movq %rbp, 0x08(%rdi)
    movq %rbx, 0x10(%rdi)
    movq (%rsp), %rcx
    movq %rcx, 0x18(%rdi)
    movq %r12, 0x20(%rdi)
    movq %r13, 0x28(%rdi)
    movq %r14, 0x30(%rdi)
    movq %r15, 0x38(%rdi)
    stmxcsr 0x40(%rdi)
    fnstcw 0x44(%rdi)
    movq 0x00(%rsi), %rsp
    movq 0x08(%rsi), %rbp
    movq 0x10(%rsi), %rbx
    movq 0x20(%rsi), %r12
    movq 0x28(%rsi), %r13
    movq 0x30(%rsi), %r14
    movq 0x38(%rsi), %r15
    ldmxcsr 0x40(%rsi)
    fldcw 0x44(%rsi)
    movq 0x18(%rsi), %rax
    jmpq *%rax

    .globl _cj_stack_pivot_call
    .globl _cj_call_on_system_stack
_cj_stack_pivot_call:
    pushq %rbp
    movq %rsp, %rbp
    andq $-16, %rdi
    movq %rdi, %rsp
    movq %rsi, %rax
    movq %rdx, %rdi
    movq %rcx, %rsi
    callq *%rax
    movq %rbp, %rsp
    popq %rbp
    retq
_cj_call_on_system_stack:
    jmp _cj_stack_pivot_call

    .globl _cj_set_safepoint_handler
_cj_set_safepoint_handler:
    movq %rdi, _g_cj_safepoint_handler(%rip)
    retq

    .globl _cj_safepoint_poll_trampoline
    .globl _cj_safepoint_stub_entry
_cj_safepoint_poll_trampoline:
_cj_safepoint_stub_entry:
    pushq %rbp
    movq %rsp, %rbp
    subq $384, %rsp
    movq %rax, 0(%rsp); movq %rbx, 8(%rsp); movq %rcx, 16(%rsp); movq %rdx, 24(%rsp)
    movq %rdi, 32(%rsp); movq %rsi, 40(%rsp); movq %rbp, 48(%rsp); movq %r8, 56(%rsp)
    movq %r9, 64(%rsp); movq %r10, 72(%rsp); movq %r11, 80(%rsp); movq %r12, 88(%rsp)
    movq %r13, 96(%rsp); movq %r14, 104(%rsp); movq %r15, 112(%rsp)
    pushfq; popq %rax; movq %rax, 120(%rsp)
    movdqu %xmm0, 128(%rsp); movdqu %xmm1, 144(%rsp); movdqu %xmm2, 160(%rsp); movdqu %xmm3, 176(%rsp)
    movdqu %xmm4, 192(%rsp); movdqu %xmm5, 208(%rsp); movdqu %xmm6, 224(%rsp); movdqu %xmm7, 240(%rsp)
    movdqu %xmm8, 256(%rsp); movdqu %xmm9, 272(%rsp); movdqu %xmm10, 288(%rsp); movdqu %xmm11, 304(%rsp)
    movdqu %xmm12, 320(%rsp); movdqu %xmm13, 336(%rsp); movdqu %xmm14, 352(%rsp); movdqu %xmm15, 368(%rsp)
    movq _g_cj_safepoint_handler(%rip), %rax
    testq %rax, %rax
    jz 1f
    movq %rsp, %rdi
    movq %r15, %rsi
    callq *%rax
1:
    movdqu 128(%rsp), %xmm0; movdqu 144(%rsp), %xmm1; movdqu 160(%rsp), %xmm2; movdqu 176(%rsp), %xmm3
    movdqu 192(%rsp), %xmm4; movdqu 208(%rsp), %xmm5; movdqu 224(%rsp), %xmm6; movdqu 240(%rsp), %xmm7
    movdqu 256(%rsp), %xmm8; movdqu 272(%rsp), %xmm9; movdqu 288(%rsp), %xmm10; movdqu 304(%rsp), %xmm11
    movdqu 320(%rsp), %xmm12; movdqu 336(%rsp), %xmm13; movdqu 352(%rsp), %xmm14; movdqu 368(%rsp), %xmm15
    movq 120(%rsp), %rax; pushq %rax; popfq
    movq 0(%rsp), %rax; movq 8(%rsp), %rbx; movq 16(%rsp), %rcx; movq 24(%rsp), %rdx
    movq 32(%rsp), %rdi; movq 40(%rsp), %rsi; movq 56(%rsp), %r8; movq 64(%rsp), %r9
    movq 72(%rsp), %r10; movq 80(%rsp), %r11; movq 88(%rsp), %r12; movq 96(%rsp), %r13
    movq 104(%rsp), %r14; movq 112(%rsp), %r15
    movq %rbp, %rsp
    popq %rbp
    retq

    .globl _cj_read_sp
_cj_read_sp: leaq 8(%rsp), %rax; retq
    .globl _cj_read_fp
_cj_read_fp: movq %rbp, %rax; retq
    .globl _cj_tls_base
_cj_tls_base: movq %gs:0, %rax; retq
    .globl _cj_get_managed_tls
_cj_get_managed_tls: movq %r15, %rax; retq
    .globl _cj_cpu_pause
_cj_cpu_pause: pause; retq
    .globl _cj_cpu_ticks
_cj_cpu_ticks: rdtsc; shlq $32, %rdx; orq %rdx, %rax; retq

    .globl _cj_rt_root_slot
_cj_rt_root_slot:
    andq $7, %rdi
    leaq _cj_rt_root_slots_bss(%rip), %rax
    leaq (%rax,%rdi,8), %rax
    retq

    .globl _cj_atomic_load_u32
_cj_atomic_load_u32: movl (%rdi), %eax; retq
    .globl _cj_atomic_store_u32
_cj_atomic_store_u32: cmpl $5, %edx; je 1f; movl %esi, (%rdi); retq
1: xchgl %esi, (%rdi); retq
    .globl _cj_atomic_cas_u32
_cj_atomic_cas_u32: movl %esi, %eax; lock cmpxchgl %edx, (%rdi); retq
    .globl _cj_atomic_xchg_u32
_cj_atomic_xchg_u32: movl %esi, %eax; xchgl %eax, (%rdi); retq
    .globl _cj_atomic_fetch_add_u32
_cj_atomic_fetch_add_u32: movl %esi, %eax; lock xaddl %eax, (%rdi); retq
    .globl _cj_atomic_fetch_or_u32
_cj_atomic_fetch_or_u32: movl (%rdi), %eax
2: movl %eax, %ecx; orl %esi, %ecx; lock cmpxchgl %ecx, (%rdi); jnz 2b; retq
    .globl _cj_atomic_fetch_and_u32
_cj_atomic_fetch_and_u32: movl (%rdi), %eax
3: movl %eax, %ecx; andl %esi, %ecx; lock cmpxchgl %ecx, (%rdi); jnz 3b; retq
    .globl _cj_atomic_load_u64
_cj_atomic_load_u64: movq (%rdi), %rax; retq
    .globl _cj_atomic_store_u64
_cj_atomic_store_u64: cmpl $5, %edx; je 4f; movq %rsi, (%rdi); retq
4: xchgq %rsi, (%rdi); retq
    .globl _cj_atomic_cas_u64
_cj_atomic_cas_u64: movq %rsi, %rax; lock cmpxchgq %rdx, (%rdi); retq
    .globl _cj_atomic_xchg_u64
_cj_atomic_xchg_u64: movq %rsi, %rax; xchgq %rax, (%rdi); retq
    .globl _cj_atomic_fetch_add_u64
_cj_atomic_fetch_add_u64: movq %rsi, %rax; lock xaddq %rax, (%rdi); retq
    .globl _cj_atomic_fetch_or_u64
_cj_atomic_fetch_or_u64: movq (%rdi), %rax
5: movq %rax, %rcx; orq %rsi, %rcx; lock cmpxchgq %rcx, (%rdi); jnz 5b; retq
    .globl _cj_atomic_fetch_and_u64
_cj_atomic_fetch_and_u64: movq (%rdi), %rax
6: movq %rax, %rcx; andq %rsi, %rcx; lock cmpxchgq %rcx, (%rdi); jnz 6b; retq
    .globl _cj_atomic_fence_acq
_cj_atomic_fence_acq: retq
    .globl _cj_atomic_fence_rel
_cj_atomic_fence_rel: retq
    .globl _cj_atomic_fence_seqcst
_cj_atomic_fence_seqcst: mfence; retq
