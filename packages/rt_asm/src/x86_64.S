// Layer 0a Irreducible x86_64 Bare-Metal Assembly Substrate (<300 LOC)
// Target ABI: System V AMD64 LP64 (%r15 = ThreadLocalData*)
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

// Baseline-ISA startup CPU gate. The caller passes a cjcj feature mask in
// %rdi. It uses CPUID/XGETBV plus raw Linux syscalls, so the gate itself never
// executes a target-only instruction before rejecting the process.
// Bits: 0 SSE3, 1 SSSE3, 2 SSE4.1, 3 SSE4.2, 4 POPCNT, 5 CX16,
// 6 AVX, 7 F16C, 8 FMA, 9 OSXSAVE, 10 BMI, 11 AVX2, 12 BMI2,
// 13 AVX512F, 14 AVX512BW, 15 AVX512CD, 16 AVX512DQ, 17 AVX512VL,
// 18 MOVBE.
    .section .rodata
.Lgate_head: .ascii "cjcj: CPU feature check failed; missing:"
.Lgate_head_end:
.Lgate_sep: .ascii " "
.Lgate_sep_end:
.Lgate_nl: .ascii "\n"
.Lgate_nl_end:
.Lgate_sse3: .ascii "SSE3"
.Lgate_sse3_end:
.Lgate_ssse3: .ascii "SSSE3"
.Lgate_ssse3_end:
.Lgate_sse41: .ascii "SSE4.1"
.Lgate_sse41_end:
.Lgate_sse42: .ascii "SSE4.2"
.Lgate_sse42_end:
.Lgate_popcnt: .ascii "POPCNT"
.Lgate_popcnt_end:
.Lgate_cx16: .ascii "CX16"
.Lgate_cx16_end:
.Lgate_avx: .ascii "AVX"
.Lgate_avx_end:
.Lgate_f16c: .ascii "F16C"
.Lgate_f16c_end:
.Lgate_fma: .ascii "FMA"
.Lgate_fma_end:
.Lgate_osxsave: .ascii "OSXSAVE"
.Lgate_osxsave_end:
.Lgate_bmi: .ascii "BMI"
.Lgate_bmi_end:
.Lgate_avx2: .ascii "AVX2"
.Lgate_avx2_end:
.Lgate_bmi2: .ascii "BMI2"
.Lgate_bmi2_end:
.Lgate_avx512f: .ascii "AVX512F"
.Lgate_avx512f_end:
.Lgate_avx512bw: .ascii "AVX512BW"
.Lgate_avx512bw_end:
.Lgate_avx512cd: .ascii "AVX512CD"
.Lgate_avx512cd_end:
.Lgate_avx512dq: .ascii "AVX512DQ"
.Lgate_avx512dq_end:
.Lgate_avx512vl: .ascii "AVX512VL"
.Lgate_avx512vl_end:
.Lgate_movbe: .ascii "MOVBE"
.Lgate_movbe_end:
    .text
    .p2align 4
.macro CJCJ_GATE_CHECK reqbit, reg, mask, name, name_end
    testq $(1 << \reqbit), %r15
    jz .Lgate_skip\@
    testl $\mask, \reg
    jnz .Lgate_skip\@
    testl %r14d, %r14d
    jnz .Lgate_have_head\@
    movl $1, %eax; movl $2, %edi; leaq .Lgate_head(%rip), %rsi
    movl $(.Lgate_head_end-.Lgate_head), %edx; syscall
.Lgate_have_head\@:
    movl $1, %eax; movl $2, %edi; leaq .Lgate_sep(%rip), %rsi
    movl $(.Lgate_sep_end-.Lgate_sep), %edx; syscall
    movl $1, %eax; movl $2, %edi; leaq \name(%rip), %rsi
    movl $(\name_end-\name), %edx; syscall
    movl $1, %r14d
.Lgate_skip\@:
.endm

    .globl  __cjcj_cpu_gate
    .type   __cjcj_cpu_gate, @function
__cjcj_cpu_gate:
    testq %rdi, %rdi
    jz .Lgate_return
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %rdi, %r15
    xorl %r14d, %r14d
    xorl %eax, %eax
    xorl %ecx, %ecx
    cpuid
    movl %eax, %r11d
    movl $1, %eax
    xorl %ecx, %ecx
    cpuid
    movl %ecx, %r12d
    xorl %r13d, %r13d
    cmpl $7, %r11d
    jb .Lgate_no_leaf7
    movl $7, %eax
    xorl %ecx, %ecx
    cpuid
    movl %ebx, %r13d
.Lgate_no_leaf7:
    // Bit 63 is reserved for the surgical negative test; production codegen
    // never emits it. It makes the requested AVX512F appear absent on any host.
    btq $63, %r15
    jnc .Lgate_no_forced_missing
    andl $~(1 << 16), %r13d
.Lgate_no_forced_missing:
    xorl %r11d, %r11d
    testl $((1 << 6) | (1 << 7) | (1 << 8) | (1 << 11) | (0x1f << 13)), %r15d
    jz .Lgate_no_xgetbv
    testl $(1 << 27), %r12d
    jne .Lgate_read_xgetbv
    jmp .Lgate_no_xgetbv
.Lgate_read_xgetbv:
    xorl %ecx, %ecx
    xgetbv
    movl %eax, %r11d
.Lgate_no_xgetbv:
    // Clear CPUID bits when the OS has not enabled the corresponding state.
    testl $6, %r11d
    jnz .Lgate_avx_os_ok
    andl $~((1 << 28) | (1 << 29) | (1 << 12)), %r12d
    andl $~(1 << 5), %r13d
.Lgate_avx_os_ok:
    testl $0xe6, %r11d
    jz .Lgate_avx512_os_bad
    jmp .Lgate_avx512_os_ok
.Lgate_avx512_os_bad:
    andl $~((1 << 16) | (1 << 17) | (1 << 28) | (1 << 30) | (1 << 31)), %r13d
.Lgate_avx512_os_ok:
    CJCJ_GATE_CHECK 0, %r12d, (1 << 0), .Lgate_sse3, .Lgate_sse3_end
    CJCJ_GATE_CHECK 1, %r12d, (1 << 9), .Lgate_ssse3, .Lgate_ssse3_end
    CJCJ_GATE_CHECK 2, %r12d, (1 << 19), .Lgate_sse41, .Lgate_sse41_end
    CJCJ_GATE_CHECK 3, %r12d, (1 << 20), .Lgate_sse42, .Lgate_sse42_end
    CJCJ_GATE_CHECK 4, %r12d, (1 << 23), .Lgate_popcnt, .Lgate_popcnt_end
    CJCJ_GATE_CHECK 5, %r12d, (1 << 13), .Lgate_cx16, .Lgate_cx16_end
    CJCJ_GATE_CHECK 6, %r12d, (1 << 28), .Lgate_avx, .Lgate_avx_end
    CJCJ_GATE_CHECK 7, %r12d, (1 << 29), .Lgate_f16c, .Lgate_f16c_end
    CJCJ_GATE_CHECK 8, %r12d, (1 << 12), .Lgate_fma, .Lgate_fma_end
    CJCJ_GATE_CHECK 9, %r12d, (1 << 27), .Lgate_osxsave, .Lgate_osxsave_end
    CJCJ_GATE_CHECK 10, %r13d, (1 << 3), .Lgate_bmi, .Lgate_bmi_end
    CJCJ_GATE_CHECK 11, %r13d, (1 << 5), .Lgate_avx2, .Lgate_avx2_end
    CJCJ_GATE_CHECK 12, %r13d, (1 << 8), .Lgate_bmi2, .Lgate_bmi2_end
    CJCJ_GATE_CHECK 13, %r13d, (1 << 16), .Lgate_avx512f, .Lgate_avx512f_end
    CJCJ_GATE_CHECK 14, %r13d, (1 << 30), .Lgate_avx512bw, .Lgate_avx512bw_end
    CJCJ_GATE_CHECK 15, %r13d, (1 << 28), .Lgate_avx512cd, .Lgate_avx512cd_end
    CJCJ_GATE_CHECK 16, %r13d, (1 << 17), .Lgate_avx512dq, .Lgate_avx512dq_end
    CJCJ_GATE_CHECK 17, %r13d, (1 << 31), .Lgate_avx512vl, .Lgate_avx512vl_end
    CJCJ_GATE_CHECK 18, %r12d, (1 << 22), .Lgate_movbe, .Lgate_movbe_end
    testl %r14d, %r14d
    jz .Lgate_ok
    movl $1, %eax; movl $2, %edi; leaq .Lgate_nl(%rip), %rsi
    movl $(.Lgate_nl_end-.Lgate_nl), %edx; syscall
    movl $231, %eax; movl $1, %edi; syscall
.Lgate_ok:
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
.Lgate_return:
    retq
    .size   __cjcj_cpu_gate, .-__cjcj_cpu_gate

// 1. Direct 6-arg Linux kernel syscall (returns raw Int64 in [-4095,-1] on err)
    .globl  cj_sys_syscall6
    .type   cj_sys_syscall6, @function
cj_sys_syscall6:
    .cfi_startproc
    movq %rdi, %rax; movq %rsi, %rdi; movq %rdx, %rsi; movq %rcx, %rdx
    movq %r8,  %r10; movq %r9,  %r8;  movq 8(%rsp), %r9
    syscall
    retq
    .cfi_endproc
    .size   cj_sys_syscall6, .-cj_sys_syscall6

// 2. Cooperative context init & symmetric swap (80B CjContextX64 / 72B CJThreadContext)
// Offsets: rsp@0, rbp@8, rbx@16, rip@24, r12@32, r13@40, r14@48, r15@56, mxcsr@64, fpucw@68
.macro CjCtxSave c
    leaq 8(%rsp), %r11; movq %r11, 0x00(\c); movq %rbp, 0x08(\c); movq %rbx, 0x10(\c)
    movq (%rsp), %r11;  movq %r11, 0x18(\c); movq %r12, 0x20(\c); movq %r13, 0x28(\c)
    movq %r14, 0x30(\c); movq %r15, 0x38(\c); stmxcsr 0x40(\c); fnstcw 0x44(\c)
.endm
.macro CjCtxResume c
    movq 0x00(\c), %rsp; movq 0x08(\c), %rbp; movq 0x10(\c), %rbx; movq 0x18(\c), %r11
    movq 0x20(\c), %r12; movq 0x28(\c), %r13; movq 0x30(\c), %r14; movq 0x38(\c), %r15
    ldmxcsr 0x40(\c); fldcw 0x44(\c); jmpq *%r11
.endm
.macro CjRebind cur, dst, thr, gslot
    movq $0, 0x10(\cur); movq \thr, 0x10(\dst); movq \dst, 0x10(\thr); movq \dst, (\gslot)
.endm

.Lcj_ctx_trampoline:
    xorl %ebp, %ebp; movq %r13, %rdi; callq *%r12; ud2

    .globl  cj_ctx_init
    .type   cj_ctx_init, @function
cj_ctx_init:
    .cfi_startproc
    andq $-16, %rsi; subq $16, %rsi; movq $0, (%rsi)
    movq %rsi, 0x00(%rdi); movq $0, 0x08(%rdi); movq $0, 0x10(%rdi)
    leaq .Lcj_ctx_trampoline(%rip), %rax; movq %rax, 0x18(%rdi)
    movq %rdx, 0x20(%rdi); movq %rcx, 0x28(%rdi); movq $0, 0x30(%rdi); movq %r15, 0x38(%rdi)
    stmxcsr 0x40(%rdi); fnstcw 0x44(%rdi); movq $0, 0x48(%rdi); retq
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
    .globl  CJThreadMcall
    .type   CJThreadMcall, @function
CJThreadMcall:
    .cfi_startproc
    movq %rdi, %r9; movq (%rsi), %rdi; leaq 0x18(%rdi), %rdx
    CjCtxSave %rdx
    movq 0x10(%rdi), %rdx; movq 0x18(%rdx), %rcx
    CjRebind %rdi, %rcx, %rdx, %rsi
    movq 0x18(%rcx), %rsp; ldmxcsr 0x58(%rcx); fldcw 0x5c(%rcx)
    jmpq *%r9
    .cfi_endproc
    .size   CJThreadMcall, .-CJThreadMcall

    .globl  CJThreadMcallNosave
    .type   CJThreadMcallNosave, @function
CJThreadMcallNosave:
    .cfi_startproc
    movq %rdi, %r9; movq (%rsi), %rdi
    movq 0x10(%rdi), %rdx; movq 0x18(%rdx), %rcx
    CjRebind %rdi, %rcx, %rdx, %rsi
    movq 0x18(%rcx), %rsp; ldmxcsr 0x58(%rcx); fldcw 0x5c(%rcx)
    jmpq *%r9
    .cfi_endproc
    .size   CJThreadMcallNosave, .-CJThreadMcallNosave

    .globl  CJThreadExecute
    .type   CJThreadExecute, @function
CJThreadExecute:
    .cfi_startproc
    movq (%rsi), %rcx; movq 0x10(%rcx), %rdx
    CjRebind %rcx, %rdi, %rdx, %rsi
    leaq 0x18(%rdi), %rdx
    CjCtxResume %rdx
    .cfi_endproc
    .size   CJThreadExecute, .-CJThreadExecute

    .globl  CJThreadContextInit
    .type   CJThreadContextInit, @function
CJThreadContextInit:
    .cfi_startproc
    movq %rsi, 0x18(%rdi); movq $0, 0x08(%rdi)
    subq $8, %rdx; movq $0, (%rdx); movq %rdx, 0x00(%rdi)
    stmxcsr 0x40(%rdi); fnstcw 0x44(%rdi); retq
    .cfi_endproc
    .size   CJThreadContextInit, .-CJThreadContextInit

    .globl  CJThreadContextGet
    .type   CJThreadContextGet, @function
CJThreadContextGet:
    .cfi_startproc
    CjCtxSave %rdi
    retq
    .cfi_endproc
    .size   CJThreadContextGet, .-CJThreadContextGet

    .globl  CJThreadContextSet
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
    pushq %rbp; .cfi_def_cfa_offset 16; .cfi_offset %rbp, -16
    movq %rsp, %rbp; .cfi_def_cfa_register %rbp
    andq $-16, %rdi; movq %rdi, %rsp
    movq %rsi, %rax; movq %rdx, %rdi; movq %rcx, %rsi
    callq *%rax
    movq %rbp, %rsp; popq %rbp; .cfi_def_cfa %rsp, 8; retq
    .cfi_endproc
    .size   cj_stack_pivot_call, .-cj_stack_pivot_call

// 4. Safepoint & ZGC barrier slow-path full-register preservation stub (384B CjSafepointFrameX64)
    .globl  cj_set_safepoint_handler
    .type   cj_set_safepoint_handler, @function
cj_set_safepoint_handler:
    movq %rdi, g_cj_safepoint_handler(%rip); retq
    .size   cj_set_safepoint_handler, .-cj_set_safepoint_handler

    .globl  cj_safepoint_poll_trampoline
    .globl  cj_safepoint_stub_entry
    .type   cj_safepoint_poll_trampoline, @function
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    .cfi_startproc
    pushq %rbp; .cfi_def_cfa_offset 16; .cfi_offset %rbp, -16
    movq %rsp, %rbp; .cfi_def_cfa_register %rbp
    subq $384, %rsp
    movq %rax,   0(%rsp); movq %rbx,   8(%rsp); movq %rcx,  16(%rsp); movq %rdx,  24(%rsp)
    movq %rdi,  32(%rsp); movq %rsi,  40(%rsp); movq %rbp,  48(%rsp); movq %r8,   56(%rsp)
    movq %r9,   64(%rsp); movq %r10,  72(%rsp); movq %r11,  80(%rsp); movq %r12,  88(%rsp)
    movq %r13,  96(%rsp); movq %r14, 104(%rsp); movq %r15, 112(%rsp)
    pushfq; popq %rax; movq %rax, 120(%rsp)
    movdqu %xmm0, 128(%rsp); movdqu %xmm1, 144(%rsp); movdqu %xmm2,  160(%rsp); movdqu %xmm3,  176(%rsp)
    movdqu %xmm4, 192(%rsp); movdqu %xmm5, 208(%rsp); movdqu %xmm6,  224(%rsp); movdqu %xmm7,  240(%rsp)
    movdqu %xmm8, 256(%rsp); movdqu %xmm9, 272(%rsp); movdqu %xmm10, 288(%rsp); movdqu %xmm11, 304(%rsp)
    movdqu %xmm12,320(%rsp); movdqu %xmm13,336(%rsp); movdqu %xmm14, 352(%rsp); movdqu %xmm15, 368(%rsp)
    movq g_cj_safepoint_handler(%rip), %rax; testq %rax, %rax; jz .Lsp_restore
    movq %rsp, %rdi; movq %r15, %rsi; callq *%rax
.Lsp_restore:
    movdqu 128(%rsp), %xmm0; movdqu 144(%rsp), %xmm1; movdqu 160(%rsp), %xmm2;  movdqu 176(%rsp), %xmm3
    movdqu 192(%rsp), %xmm4; movdqu 208(%rsp), %xmm5; movdqu 224(%rsp), %xmm6;  movdqu 240(%rsp), %xmm7
    movdqu 256(%rsp), %xmm8; movdqu 272(%rsp), %xmm9; movdqu 288(%rsp), %xmm10; movdqu 304(%rsp), %xmm11
    movdqu 320(%rsp), %xmm12;movdqu 336(%rsp), %xmm13;movdqu 352(%rsp), %xmm14; movdqu 368(%rsp), %xmm15
    movq 120(%rsp), %rax; pushq %rax; popfq
    movq   0(%rsp), %rax; movq   8(%rsp), %rbx; movq  16(%rsp), %rcx; movq  24(%rsp), %rdx
    movq  32(%rsp), %rdi; movq  40(%rsp), %rsi; movq  56(%rsp), %r8;  movq  64(%rsp), %r9
    movq  72(%rsp), %r10; movq  80(%rsp), %r11; movq  88(%rsp), %r12; movq  96(%rsp), %r13
    movq 104(%rsp), %r14; movq 112(%rsp), %r15
    movq %rbp, %rsp; popq %rbp; .cfi_def_cfa %rsp, 8; retq
    .cfi_endproc
    .size   cj_safepoint_poll_trampoline, .-cj_safepoint_poll_trampoline

// 5. Hardware TLS, SP/FP probes, pause, cycle counter & BSS root slots
    .globl  cj_read_sp
cj_read_sp:         leaq 8(%rsp), %rax; retq
    .globl  cj_read_fp
cj_read_fp:         movq %rbp, %rax; retq
    .globl  cj_tls_base
cj_tls_base:        movq %fs:0, %rax; retq
    .globl  cj_get_managed_tls
cj_get_managed_tls: movq %r15, %rax; retq
    .globl  cj_cpu_pause
cj_cpu_pause:       pause; retq
    .globl  cj_cpu_ticks
cj_cpu_ticks:       rdtsc; shlq $32, %rdx; orq %rdx, %rax; retq
    .globl  cj_rt_root_slot
cj_rt_root_slot:    andq $7, %rdi; leaq cj_rt_root_slots_bss(%rip), %rax; leaq (%rax,%rdi,8), %rax; retq

// 6. Hardware Lock-Free Atomics
    .globl  cj_atomic_load_u32
cj_atomic_load_u32:      movl (%rdi), %eax; retq
    .globl  cj_atomic_store_u32
cj_atomic_store_u32:     cmpl $5, %edx; je 1f; movl %esi, (%rdi); retq
1:                       xchgl %esi, (%rdi); retq
    .globl  cj_atomic_cas_u32
cj_atomic_cas_u32:       movl %esi, %eax; lock cmpxchgl %edx, (%rdi); retq
    .globl  cj_atomic_xchg_u32
cj_atomic_xchg_u32:      movl %esi, %eax; xchgl %eax, (%rdi); retq
    .globl  cj_atomic_fetch_add_u32
cj_atomic_fetch_add_u32: movl %esi, %eax; lock xaddl %eax, (%rdi); retq
    .globl  cj_atomic_fetch_or_u32
cj_atomic_fetch_or_u32:  movl (%rdi), %eax
1:                       movl %eax, %ecx; orl %esi, %ecx; lock cmpxchgl %ecx, (%rdi); jnz 1b; retq
    .globl  cj_atomic_fetch_and_u32
cj_atomic_fetch_and_u32: movl (%rdi), %eax
1:                       movl %eax, %ecx; andl %esi, %ecx; lock cmpxchgl %ecx, (%rdi); jnz 1b; retq
    .globl  cj_atomic_load_u64
cj_atomic_load_u64:      movq (%rdi), %rax; retq
    .globl  cj_atomic_store_u64
cj_atomic_store_u64:     cmpl $5, %edx; je 1f; movq %rsi, (%rdi); retq
1:                       xchgq %rsi, (%rdi); retq
    .globl  cj_atomic_cas_u64
cj_atomic_cas_u64:       movq %rsi, %rax; lock cmpxchgq %rdx, (%rdi); retq
    .globl  cj_atomic_xchg_u64
cj_atomic_xchg_u64:      movq %rsi, %rax; xchgq %rax, (%rdi); retq
    .globl  cj_atomic_fetch_add_u64
cj_atomic_fetch_add_u64: movq %rsi, %rax; lock xaddq %rax, (%rdi); retq
    .globl  cj_atomic_fetch_or_u64
cj_atomic_fetch_or_u64:  movq (%rdi), %rax
1:                       movq %rax, %rcx; orq %rsi, %rcx; lock cmpxchgq %rcx, (%rdi); jnz 1b; retq
    .globl  cj_atomic_fetch_and_u64
cj_atomic_fetch_and_u64: movq (%rdi), %rax
1:                       movq %rax, %rcx; andq %rsi, %rcx; lock cmpxchgq %rcx, (%rdi); jnz 1b; retq
    .globl  cj_atomic_fence_acq
    .globl  cj_atomic_fence_rel
cj_atomic_fence_acq:
cj_atomic_fence_rel:     retq
    .globl  cj_atomic_fence_seqcst
cj_atomic_fence_seqcst:  mfence; retq

// 7. Frame-preserving hook tables (sync & sched) and zero-C2N indirect C callback trampoline
    .globl  cj_sync_set_hooks
cj_sync_set_hooks:       movq %rdi, g_cj_sync_hooks(%rip); retq
    .globl  cj_sched_set_hooks
cj_sched_set_hooks:      movq %rdi, g_cj_sched_hooks(%rip); retq

    .globl  cj_sync_hook_call
cj_sync_hook_call:
    .cfi_startproc
    pushq %rbp; .cfi_def_cfa_offset 16; .cfi_offset %rbp, -16
    movq %rsp, %rbp; .cfi_def_cfa_register %rbp; andq $-16, %rsp
    movq g_cj_sync_hooks(%rip), %rax; testq %rax, %rax; je 1f
    movq (%rax,%rdi,8), %rax; movq %rsi, %rdi; movq %rdx, %rsi; movq %rcx, %rdx; callq *%rax
1:  movq %rbp, %rsp; popq %rbp; .cfi_def_cfa %rsp, 8; retq
    .cfi_endproc

    .globl  cj_sched_hook_call
cj_sched_hook_call:
    .cfi_startproc
    pushq %rbp; .cfi_def_cfa_offset 16; .cfi_offset %rbp, -16
    movq %rsp, %rbp; .cfi_def_cfa_register %rbp; andq $-16, %rsp
    movq g_cj_sched_hooks(%rip), %rax; testq %rax, %rax; je 1f
    movq (%rax,%rdi,8), %rax; movq %rsi, %rdi; movq %rdx, %rsi; movq %rcx, %rdx; movq %r8, %rcx; callq *%rax
1:  movq %rbp, %rsp; popq %rbp; .cfi_def_cfa %rsp, 8; retq
    .cfi_endproc

    .globl  cj_call_fn3
cj_call_fn3:
    .cfi_startproc
    pushq %rbp; .cfi_def_cfa_offset 16; .cfi_offset %rbp, -16
    movq %rsp, %rbp; .cfi_def_cfa_register %rbp; andq $-16, %rsp
    movq %rdi, %rax; testq %rax, %rax; je 1f
    movq %rsi, %rdi; movq %rdx, %rsi; movq %rcx, %rdx; callq *%rax
1:  movq %rbp, %rsp; popq %rbp; .cfi_def_cfa %rsp, 8; retq
    .cfi_endproc

    .globl  cj_api_set_hooks
cj_api_set_hooks:       movq %rdi, g_cj_api_hooks(%rip); retq
    .globl  cj_api_hook_call
cj_api_hook_call:
    .cfi_startproc
    pushq %rbp; .cfi_def_cfa_offset 16; .cfi_offset %rbp, -16
    movq %rsp, %rbp; .cfi_def_cfa_register %rbp; andq $-16, %rsp
    movq g_cj_api_hooks(%rip), %rax; testq %rax, %rax; je 1f
    movq (%rax,%rdi,8), %rax; testq %rax, %rax; je 1f
    movq %rsi, %rdi; movq %rdx, %rsi; movq %rcx, %rdx; movq %r8, %rcx; callq *%rax
1:  movq %rbp, %rsp; popq %rbp; .cfi_def_cfa %rsp, 8; retq
    .cfi_endproc

    .section .note.GNU-stack,"",@progbits
