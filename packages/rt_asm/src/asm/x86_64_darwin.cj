// Layer 0a (`rt_asm`) — Complete Pure-Cangjie Darwin x86_64 (macOS x64 & iOS Simulator x64)
// Irreducible Assembly Substrate & Runtime Stubs.
//
// Target ABI: System V AMD64 LP64 on Darwin Mach-O (leading `_` symbol prefix):
//   - `%r15` = ThreadLocalData*
//   - `%gs:0` = Darwin x86_64 pthread TSD self pointer
//   - `.subsections_via_symbols` for ld64 atom dead-stripping

// =============================================================================
// 0. BSS Root & Hook Tables
// =============================================================================

package rt_asm

@When[asm_arch == "x86_64" && asm_os == "darwin"]
globalAsm(#"
    .section __DATA,__bss
    .p2align 3
    .globl _g_cj_safepoint_handler
_g_cj_safepoint_handler:
    .space 8
_g_cj_sync_hooks:
    .space 8
_g_cj_sched_hooks:
    .space 8
_g_cj_api_hooks:
    .space 8
_g_cj_darwin_syscall_handler:
    .space 8
    .p2align 6
    .globl _cj_rt_root_slots_bss
_cj_rt_root_slots_bss:
    .space 64

    .section __TEXT,__const
Lgate_head:      .ascii "cjcj: CPU feature check failed; missing:"
Lgate_head_end:
Lgate_sep:       .ascii " "
Lgate_sep_end:
Lgate_nl:        .ascii "\n"
Lgate_nl_end:
Lgate_sse3:      .ascii "SSE3"
Lgate_sse3_end:
Lgate_ssse3:     .ascii "SSSE3"
Lgate_ssse3_end:
Lgate_sse41:     .ascii "SSE4.1"
Lgate_sse41_end:
Lgate_sse42:     .ascii "SSE4.2"
Lgate_sse42_end:
Lgate_popcnt:    .ascii "POPCNT"
Lgate_popcnt_end:
Lgate_cx16:      .ascii "CX16"
Lgate_cx16_end:
Lgate_avx:       .ascii "AVX"
Lgate_avx_end:
Lgate_f16c:      .ascii "F16C"
Lgate_f16c_end:
Lgate_fma:       .ascii "FMA"
Lgate_fma_end:
Lgate_osxsave:   .ascii "OSXSAVE"
Lgate_osxsave_end:
Lgate_bmi:       .ascii "BMI"
Lgate_bmi_end:
Lgate_avx2:      .ascii "AVX2"
Lgate_avx2_end:
Lgate_bmi2:      .ascii "BMI2"
Lgate_bmi2_end:
Lgate_avx512f:   .ascii "AVX512F"
Lgate_avx512f_end:
Lgate_avx512bw:  .ascii "AVX512BW"
Lgate_avx512bw_end:
Lgate_avx512cd:  .ascii "AVX512CD"
Lgate_avx512cd_end:
Lgate_avx512dq:  .ascii "AVX512DQ"
Lgate_avx512dq_end:
Lgate_avx512vl:  .ascii "AVX512VL"
Lgate_avx512vl_end:
Lgate_movbe:     .ascii "MOVBE"
Lgate_movbe_end:

    .section __TEXT,__text,regular,pure_instructions
    .p2align 4

// =============================================================================
// 1. Darwin Syscall Bridge Hook (`cj_sys_syscall6`)
// =============================================================================

    .globl _cj_darwin_set_syscall_handler
_cj_darwin_set_syscall_handler:
    .cfi_startproc
    movq %rdi, _g_cj_darwin_syscall_handler(%rip)
    retq
    .cfi_endproc

    .globl _cj_sys_syscall6
_cj_sys_syscall6:
    .cfi_startproc
    movq _g_cj_darwin_syscall_handler(%rip), %rax
    testq %rax, %rax
    jz   Lsys6_default
    jmpq *%rax
Lsys6_default:
    jmp _cjDarwinSyscall6
    .cfi_endproc

// SysV variadic calls report the number of vector arguments in AL.
    .globl _cj_darwin_fcntl
_cj_darwin_fcntl:
    .cfi_startproc
    xorl %eax, %eax
    jmp _fcntl
    .cfi_endproc

// =============================================================================
// 2. Cooperative Context Switch & M:N CJThread Scheduler Stubs (80B CjContextX64)
// =============================================================================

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
    fnstcw  LX64_CTX_FPU_CW(\c)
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
    fldcw   LX64_CTX_FPU_CW(\c)
    jmpq *%r11
.endm

.macro CjRebind cur, dst, thr, gslot
    movq $0,   LCJT_OFF_THREAD(\cur)
    movq \thr, LCJT_OFF_THREAD(\dst)
    movq \dst, LTHR_OFF_CJTHREAD(\thr)
    movq \dst, (\gslot)
.endm

Lcj_ctx_trampoline:
    xorl %ebp, %ebp
    movq %r13, %rdi
    callq *%r12
    ud2

    .globl _cj_ctx_init
_cj_ctx_init:
    .cfi_startproc
    andq $-16, %rsi
    subq $16, %rsi
    movq $0, (%rsi)
    movq %rsi, LX64_CTX_RSP(%rdi)
    movq $0,   LX64_CTX_RBP(%rdi)
    movq $0,   LX64_CTX_RBX(%rdi)
    leaq Lcj_ctx_trampoline(%rip), %rax
    movq %rax, LX64_CTX_RIP(%rdi)
    movq %rdx, LX64_CTX_R12(%rdi)
    movq %rcx, LX64_CTX_R13(%rdi)
    movq $0,   LX64_CTX_R14(%rdi)
    movq %r15, LX64_CTX_R15(%rdi)
    stmxcsr LX64_CTX_MXCSR(%rdi)
    fnstcw  LX64_CTX_FPU_CW(%rdi)
    movq $0,   LX64_CTX_SIZE(%rdi)
    retq
    .cfi_endproc

    .globl _cj_ctx_swap
_cj_ctx_swap:
    .cfi_startproc
    CjCtxSave %rdi
    CjCtxResume %rsi
    .cfi_endproc

    .globl _CJThreadMcall
_CJThreadMcall:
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
    fldcw   LCJT_OFF_CONTEXT+LX64_CTX_FPU_CW(%rcx)
    jmpq *%r9
    .cfi_endproc

    .globl _CJThreadMcallNosave
_CJThreadMcallNosave:
    .cfi_startproc
    movq %rdi, %r9
    movq (%rsi), %rdi
    movq LCJT_OFF_THREAD(%rdi), %rdx
    movq LTHR_OFF_CJTHREAD0(%rdx), %rcx
    CjRebind %rdi, %rcx, %rdx, %rsi
    movq LCJT_OFF_CONTEXT(%rcx), %rsp
    ldmxcsr LCJT_OFF_CONTEXT+LX64_CTX_MXCSR(%rcx)
    fldcw   LCJT_OFF_CONTEXT+LX64_CTX_FPU_CW(%rcx)
    jmpq *%r9
    .cfi_endproc

    .globl _CJThreadExecute
_CJThreadExecute:
    .cfi_startproc
    movq (%rsi), %rcx
    movq LCJT_OFF_THREAD(%rcx), %rdx
    CjRebind %rcx, %rdi, %rdx, %rsi
    leaq LCJT_OFF_CONTEXT(%rdi), %rdx
    CjCtxResume %rdx
    .cfi_endproc

    .globl _CJThreadContextInit
_CJThreadContextInit:
    .cfi_startproc
    movq %rsi, LX64_CTX_RIP(%rdi)
    movq $0,   LX64_CTX_RBP(%rdi)
    subq $8,   %rdx
    movq $0,   (%rdx)
    movq %rdx, LX64_CTX_RSP(%rdi)
    stmxcsr LX64_CTX_MXCSR(%rdi)
    fnstcw  LX64_CTX_FPU_CW(%rdi)
    retq
    .cfi_endproc

    .globl _CJThreadContextGet
_CJThreadContextGet:
    .cfi_startproc
    CjCtxSave %rdi
    retq
    .cfi_endproc

    .globl _CJThreadContextSet
_CJThreadContextSet:
    .cfi_startproc
    CjCtxResume %rdi
    .cfi_endproc

// =============================================================================
// 3. Stack-Pivot Trampoline (`cj_stack_pivot_call` / `cj_call_on_system_stack`)
// =============================================================================

    .globl _cj_stack_pivot_call
    .globl _cj_call_on_system_stack
_cj_stack_pivot_call:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq  $-16, %rdi
    movq  %rdi, %rsp
    movq  %rsi, %rax
    movq  %rdx, %rdi
    movq  %rcx, %rsi
    callq *%rax
    movq  %rbp, %rsp
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
_cj_call_on_system_stack:
    jmp _cj_stack_pivot_call

// =============================================================================
// 4. Safepoint Poll Trampoline (384B CjSafepointFrameX64)
// =============================================================================

    .globl _cj_set_safepoint_handler
_cj_set_safepoint_handler:
    .cfi_startproc
    movq %rdi, _g_cj_safepoint_handler(%rip)
    retq
    .cfi_endproc

    .globl _cj_safepoint_poll_trampoline
    .globl _cj_safepoint_stub_entry
_cj_safepoint_poll_trampoline:
_cj_safepoint_stub_entry:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    leaq  -384(%rsp), %rsp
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
    movdqu %xmm0,  128(%rsp)
    movdqu %xmm1,  144(%rsp)
    movdqu %xmm2,  160(%rsp)
    movdqu %xmm3,  176(%rsp)
    movdqu %xmm4,  192(%rsp)
    movdqu %xmm5,  208(%rsp)
    movdqu %xmm6,  224(%rsp)
    movdqu %xmm7,  240(%rsp)
    movdqu %xmm8,  256(%rsp)
    movdqu %xmm9,  272(%rsp)
    movdqu %xmm10, 288(%rsp)
    movdqu %xmm11, 304(%rsp)
    movdqu %xmm12, 320(%rsp)
    movdqu %xmm13, 336(%rsp)
    movdqu %xmm14, 352(%rsp)
    movdqu %xmm15, 368(%rsp)
    movq _g_cj_safepoint_handler(%rip), %rax
    testq %rax, %rax
    jz   Lsp_tramp_restore
    movq %rsp, %rdi
    movq %r15, %rsi
    callq *%rax
Lsp_tramp_restore:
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

// =============================================================================
// 5. Hardware TLS (`%gs:0` on Darwin x86_64), SP/FP Probes, Pause, Ticks & BSS
// =============================================================================

    .globl _cj_read_sp
_cj_read_sp:
    leaq 8(%rsp), %rax
    retq

    .globl _cj_read_fp
_cj_read_fp:
    movq %rbp, %rax
    retq

    .globl _cj_tls_base
_cj_tls_base:
    // Darwin x86_64 uses %gs (not %fs) for pthread TSD base.
    movq %gs:0, %rax
    retq

    .globl _cj_get_managed_tls
_cj_get_managed_tls:
    movq %r15, %rax
    retq

    .globl _cj_cpu_pause
_cj_cpu_pause:
    pause
    retq

    .globl _cj_cpu_ticks
_cj_cpu_ticks:
    rdtsc
    shlq $32, %rdx
    orq  %rdx, %rax
    retq

    .globl _cj_rt_root_slot
_cj_rt_root_slot:
    andq $7, %rdi
    leaq _cj_rt_root_slots_bss(%rip), %rax
    leaq (%rax, %rdi, 8), %rax
    retq

// =============================================================================
// 6. Hardware Lock-Free Atomics (x86_64 TSO + LOCK CMPXCHG / XADD)
// =============================================================================

    .globl _cj_atomic_load_u32
_cj_atomic_load_u32:
    movl (%rdi), %eax
    retq

    .globl _cj_atomic_store_u32
_cj_atomic_store_u32:
    cmpl $5, %edx
    je   1f
    movl %esi, (%rdi)
    retq
1:  xchgl %esi, (%rdi)
    retq

    .globl _cj_atomic_cas_u32
_cj_atomic_cas_u32:
    movl %esi, %eax
    lock cmpxchgl %edx, (%rdi)
    retq

    .globl _cj_atomic_xchg_u32
_cj_atomic_xchg_u32:
    movl %esi, %eax
    xchgl %eax, (%rdi)
    retq

    .globl _cj_atomic_fetch_add_u32
_cj_atomic_fetch_add_u32:
    movl %esi, %eax
    lock xaddl %eax, (%rdi)
    retq

    .globl _cj_atomic_fetch_or_u32
_cj_atomic_fetch_or_u32:
    movl (%rdi), %eax
1:  movl %eax, %ecx
    orl  %esi, %ecx
    lock cmpxchgl %ecx, (%rdi)
    jnz  1b
    retq

    .globl _cj_atomic_fetch_and_u32
_cj_atomic_fetch_and_u32:
    movl (%rdi), %eax
1:  movl %eax, %ecx
    andl %esi, %ecx
    lock cmpxchgl %ecx, (%rdi)
    jnz  1b
    retq

    .globl _cj_atomic_load_u64
_cj_atomic_load_u64:
    movq (%rdi), %rax
    retq

    .globl _cj_atomic_store_u64
_cj_atomic_store_u64:
    cmpl $5, %edx
    je   1f
    movq %rsi, (%rdi)
    retq
1:  xchgq %rsi, (%rdi)
    retq

    .globl _cj_atomic_cas_u64
_cj_atomic_cas_u64:
    movq %rsi, %rax
    lock cmpxchgq %rdx, (%rdi)
    retq

    .globl _cj_atomic_xchg_u64
_cj_atomic_xchg_u64:
    movq %rsi, %rax
    xchgq %rax, (%rdi)
    retq

    .globl _cj_atomic_fetch_add_u64
_cj_atomic_fetch_add_u64:
    movq %rsi, %rax
    lock xaddq %rax, (%rdi)
    retq

    .globl _cj_atomic_fetch_or_u64
_cj_atomic_fetch_or_u64:
    movq (%rdi), %rax
1:  movq %rax, %rcx
    orq  %rsi, %rcx
    lock cmpxchgq %rcx, (%rdi)
    jnz  1b
    retq

    .globl _cj_atomic_fetch_and_u64
_cj_atomic_fetch_and_u64:
    movq (%rdi), %rax
1:  movq %rax, %rcx
    andq %rsi, %rcx
    lock cmpxchgq %rcx, (%rdi)
    jnz  1b
    retq

    .globl _cj_atomic_fence_acq
    .globl _cj_atomic_fence_rel
_cj_atomic_fence_acq:
_cj_atomic_fence_rel:
    retq

    .globl _cj_atomic_fence_seqcst
_cj_atomic_fence_seqcst:
    mfence
    retq

// Internal `rt_obj` atomic helpers (Mach-O leading `_` on `__atomic_*`)
    .globl ___atomic_load_2
___atomic_load_2:
    .cfi_startproc
    movzwl (%rdi), %eax
    retq
    .cfi_endproc

    .globl ___atomic_load_4
___atomic_load_4:
    .cfi_startproc
    movl (%rdi), %eax
    retq
    .cfi_endproc

    .globl ___atomic_load_8
___atomic_load_8:
    .cfi_startproc
    movq (%rdi), %rax
    retq
    .cfi_endproc

    .globl ___atomic_store_2
___atomic_store_2:
    .cfi_startproc
    xchgw %si, (%rdi)
    retq
    .cfi_endproc

    .globl ___atomic_store_4
___atomic_store_4:
    .cfi_startproc
    cmpl $5, %edx
    je   1f
    movl %esi, (%rdi)
    retq
1:  xchgl %esi, (%rdi)
    retq
    .cfi_endproc

    .globl ___atomic_store_8
___atomic_store_8:
    .cfi_startproc
    cmpl $5, %edx
    je   1f
    movq %rsi, (%rdi)
    retq
1:  xchgq %rsi, (%rdi)
    retq
    .cfi_endproc

    .globl ___atomic_fetch_or_2
___atomic_fetch_or_2:
    .cfi_startproc
    movzwl (%rdi), %eax
1:  movl %eax, %ecx
    orl  %esi, %ecx
    lock cmpxchgw %cx, (%rdi)
    jne  1b
    movzwl %ax, %eax
    retq
    .cfi_endproc

    .globl ___atomic_fetch_and_2
___atomic_fetch_and_2:
    .cfi_startproc
    movzwl (%rdi), %eax
1:  movl %eax, %ecx
    andl %esi, %ecx
    lock cmpxchgw %cx, (%rdi)
    jne  1b
    movzwl %ax, %eax
    retq
    .cfi_endproc

// =============================================================================
// 7. Frame-Preserving Hook Tables (sync / sched / api) & Indirect Trampoline
// =============================================================================

    .globl _cj_sync_set_hooks
_cj_sync_set_hooks:
    movq %rdi, _g_cj_sync_hooks(%rip)
    retq

    .globl _cj_sched_set_hooks
_cj_sched_set_hooks:
    movq %rdi, _g_cj_sched_hooks(%rip)
    retq

    .globl _cj_api_set_hooks
_cj_api_set_hooks:
    movq %rdi, _g_cj_api_hooks(%rip)
    retq

    .globl _cj_sync_hook_call
_cj_sync_hook_call:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq  $-16, %rsp
    movq  _g_cj_sync_hooks(%rip), %rax
    testq %rax, %rax
    je    1f
    movq  (%rax, %rdi, 8), %rax
    testq %rax, %rax
    je    1f
    movq  %rsi, %rdi
    movq  %rdx, %rsi
    movq  %rcx, %rdx
    callq *%rax
    jmp   2f
1:  xorl  %eax, %eax
2:  movq  %rbp, %rsp
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl _cj_sched_hook_call
_cj_sched_hook_call:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq  $-16, %rsp
    movq  _g_cj_sched_hooks(%rip), %rax
    testq %rax, %rax
    je    1f
    movq  (%rax, %rdi, 8), %rax
    testq %rax, %rax
    je    1f
    movq  %rsi, %rdi
    movq  %rdx, %rsi
    movq  %rcx, %rdx
    movq  %r8,  %rcx
    callq *%rax
    jmp   2f
1:  xorl  %eax, %eax
2:  movq  %rbp, %rsp
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl _cj_api_hook_call
_cj_api_hook_call:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq  $-16, %rsp
    movq  _g_cj_api_hooks(%rip), %rax
    testq %rax, %rax
    je    1f
    movq  (%rax, %rdi, 8), %rax
    testq %rax, %rax
    je    1f
    movq  %rsi, %rdi
    movq  %rdx, %rsi
    movq  %rcx, %rdx
    movq  %r8,  %rcx
    callq *%rax
    jmp   2f
1:  xorl  %eax, %eax
2:  movq  %rbp, %rsp
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl  _cj_call_fn3_with_tls
_cj_call_fn3_with_tls:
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
L_tls_call_return:
1:  addq $8, %rsp
    popq %r15
    .cfi_restore %r15
    movq %rbp, %rsp
    popq %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl _cj_tls_call_return_pc
_cj_tls_call_return_pc:
    leaq L_tls_call_return(%rip), %rax
    retq

    .globl _cj_call_fn3
_cj_call_fn3:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    andq  $-16, %rsp
    movq  %rdi, %rax
    testq %rax, %rax
    je    1f
    movq  %rsi, %rdi
    movq  %rdx, %rsi
    movq  %rcx, %rdx
    callq *%rax
    jmp   2f
1:  xorl  %eax, %eax
2:  movq  %rbp, %rsp
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

// =============================================================================
// 8. Freestanding Package Lifecycle Stubs (`__CGP*`) & CPU Gate (`__CGP_cjcj_cpu_gate`)
// =============================================================================

.macro FreestandingPkgInitStub symName
    .p2align 4
    .globl _\symName
_\symName:
    .cfi_startproc
    retq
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

// Baseline-ISA startup CPU gate for Darwin x86_64 (CPUID/XGETBV + libSystem `_write`/`__exit`).
.macro CJCJ_DARWIN_GATE_CHECK reqbit, reg, mask, name, name_end
    testq $(1 << \reqbit), %r15
    jz    Lgate_skip_\@
    testl $\mask, \reg
    jnz   Lgate_skip_\@
    testl %r14d, %r14d
    jnz   Lgate_have_head_\@
    movl  $2, %edi
    leaq  Lgate_head(%rip), %rsi
    movl  $(Lgate_head_end - Lgate_head), %edx
    callq _write
Lgate_have_head_\@:
    movl  $2, %edi
    leaq  Lgate_sep(%rip), %rsi
    movl  $(Lgate_sep_end - Lgate_sep), %edx
    callq _write
    movl  $2, %edi
    leaq  \name(%rip), %rsi
    movl  $(\name_end - \name), %edx
    callq _write
    movl  $1, %r14d
Lgate_skip_\@:
.endm

    .p2align 4
    .globl __CGP_cjcj_cpu_gate
__CGP_cjcj_cpu_gate:
    .cfi_startproc
    testq %rdi, %rdi
    jz    Lgate_x64_return
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq  %rdi, %r15
    xorl  %r14d, %r14d
    xorl  %eax, %eax
    xorl  %ecx, %ecx
    cpuid
    movl  %eax, %r11d
    xorl  %r12d, %r12d
    cmpl  $1, %r11d
    jb    Lgate_x64_no_leaf1
    movl  $1, %eax
    xorl  %ecx, %ecx
    cpuid
    movl  %ecx, %r12d
Lgate_x64_no_leaf1:
    xorl  %r13d, %r13d
    cmpl  $7, %r11d
    jb    Lgate_x64_no_leaf7
    movl  $7, %eax
    xorl  %ecx, %ecx
    cpuid
    movl  %ebx, %r13d
Lgate_x64_no_leaf7:
    btq   $63, %r15
    jnc   Lgate_x64_no_forced
    andl  $~(1 << 16), %r13d
Lgate_x64_no_forced:
    xorl  %r11d, %r11d
    testl $((1 << 6) | (1 << 7) | (1 << 8) | (1 << 11) | (0x1f << 13)), %r15d
    jz    Lgate_x64_no_xgetbv
    testl $(1 << 27), %r12d
    jz    Lgate_x64_no_xgetbv
    xorl  %ecx, %ecx
    xgetbv
    movl  %eax, %r11d
Lgate_x64_no_xgetbv:
    testl $6, %r11d
    jnz   Lgate_x64_avx_ok
    andl  $~((1 << 28) | (1 << 29) | (1 << 12)), %r12d
    andl  $~(1 << 5), %r13d
Lgate_x64_avx_ok:
    testl $0xe6, %r11d
    jnz   Lgate_x64_avx512_ok
    andl  $~((1 << 16) | (1 << 17) | (1 << 28) | (1 << 30) | (1 << 31)), %r13d
Lgate_x64_avx512_ok:
    CJCJ_DARWIN_GATE_CHECK 0,  %r12d, (1 << 0),  Lgate_sse3,     Lgate_sse3_end
    CJCJ_DARWIN_GATE_CHECK 1,  %r12d, (1 << 9),  Lgate_ssse3,    Lgate_ssse3_end
    CJCJ_DARWIN_GATE_CHECK 2,  %r12d, (1 << 19), Lgate_sse41,    Lgate_sse41_end
    CJCJ_DARWIN_GATE_CHECK 3,  %r12d, (1 << 20), Lgate_sse42,    Lgate_sse42_end
    CJCJ_DARWIN_GATE_CHECK 4,  %r12d, (1 << 23), Lgate_popcnt,   Lgate_popcnt_end
    CJCJ_DARWIN_GATE_CHECK 5,  %r12d, (1 << 13), Lgate_cx16,     Lgate_cx16_end
    CJCJ_DARWIN_GATE_CHECK 6,  %r12d, (1 << 28), Lgate_avx,      Lgate_avx_end
    CJCJ_DARWIN_GATE_CHECK 7,  %r12d, (1 << 29), Lgate_f16c,     Lgate_f16c_end
    CJCJ_DARWIN_GATE_CHECK 8,  %r12d, (1 << 12), Lgate_fma,      Lgate_fma_end
    CJCJ_DARWIN_GATE_CHECK 9,  %r12d, (1 << 27), Lgate_osxsave,  Lgate_osxsave_end
    CJCJ_DARWIN_GATE_CHECK 10, %r13d, (1 << 3),  Lgate_bmi,      Lgate_bmi_end
    CJCJ_DARWIN_GATE_CHECK 11, %r13d, (1 << 5),  Lgate_avx2,     Lgate_avx2_end
    CJCJ_DARWIN_GATE_CHECK 12, %r13d, (1 << 8),  Lgate_bmi2,     Lgate_bmi2_end
    CJCJ_DARWIN_GATE_CHECK 13, %r13d, (1 << 16), Lgate_avx512f,  Lgate_avx512f_end
    CJCJ_DARWIN_GATE_CHECK 14, %r13d, (1 << 30), Lgate_avx512bw, Lgate_avx512bw_end
    CJCJ_DARWIN_GATE_CHECK 15, %r13d, (1 << 28), Lgate_avx512cd, Lgate_avx512cd_end
    CJCJ_DARWIN_GATE_CHECK 16, %r13d, (1 << 17), Lgate_avx512dq, Lgate_avx512dq_end
    CJCJ_DARWIN_GATE_CHECK 17, %r13d, (1 << 31), Lgate_avx512vl, Lgate_avx512vl_end
    CJCJ_DARWIN_GATE_CHECK 18, %r12d, (1 << 22), Lgate_movbe,    Lgate_movbe_end
    testl %r14d, %r14d
    jz    Lgate_x64_ok
    movl  $2, %edi
    leaq  Lgate_nl(%rip), %rsi
    movl  $(Lgate_nl_end - Lgate_nl), %edx
    callq _write
    movl  $1, %edi
    callq __exit
Lgate_x64_ok:
    popq  %r15
    popq  %r14
    popq  %r13
    popq  %r12
    popq  %rbx
Lgate_x64_return:
    retq
    .cfi_endproc

// =============================================================================
// 9. Irreducible Cangjie Runtime Stubs (x86_64 Mach-O)
//    Ported from `arch/x86_64_macos/*.S` (with Mach-O `_` prefix fixed on StackGrowStub).
// =============================================================================

// 9a. _CJ_MCC_C2NStub
    .p2align 4
    .globl _CJ_MCC_C2NStub
_CJ_MCC_C2NStub:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq  $240, %rsp
    movq  %r15, -8(%rbp)
    movq  %r14, -16(%rbp)
    movq  %r13, -24(%rbp)
    movq  %r12, -32(%rbp)
    movq  %rbx, -40(%rbp)
    .cfi_rel_offset %rbx, -40
    .cfi_rel_offset %r12, -32
    .cfi_rel_offset %r13, -24
    .cfi_rel_offset %r14, -16
    .cfi_rel_offset %r15, -8
    movq  %rdi,  -48(%rbp)
    movq  %rsi,  -56(%rbp)
    movq  %rdx,  -64(%rbp)
    movq  %rcx,  -72(%rbp)
    movq  %r8,   -80(%rbp)
    movq  %r9,   -88(%rbp)
    movq  %rax,  -96(%rbp)
    movapd %xmm0, -112(%rbp)
    movapd %xmm1, -128(%rbp)
    movapd %xmm2, -144(%rbp)
    movapd %xmm3, -160(%rbp)
    movapd %xmm4, -176(%rbp)
    movapd %xmm5, -192(%rbp)
    movapd %xmm6, -208(%rbp)
    movapd %xmm7, -224(%rbp)
L_unwindPCForC2NStubStart:
    callq _CJ_CJThreadStackGuardGet
    movq  16(%rbp), %rbx
    addq  %rbx, %rax
    cmpq  %rax, %rsp
    jbe   L_c2n_stack_check_fail
L_c2n_stack_ok:
    movq  %rbp, %rsi
    leaq  L_unwindPCForC2NStub(%rip), %rdi
L_unwindPCForC2NStub:
    movq  %r15, %rdx
    callq _MRT_C2N_Enter
    movq  %rax, -232(%rbp)
    movq  16(%rbp), %rbx
    movq  24(%rbp), %r12
    movq  %rbp, %r14
    addq  $32,  %r14
    addq  %rbx, %r14
    movq  %rbp, %r13
    addq  $32,  %r13
L_c2n_copy:
    cmpq  %r13, %r14
    jle   L_c2n_copy_end
    subq  $8,   %r14
    movq  0(%r14), %r15
    pushq %r15
    jmp   L_c2n_copy
L_c2n_copy_end:
    movq  -48(%rbp),  %rdi
    movq  -56(%rbp),  %rsi
    movq  -64(%rbp),  %rdx
    movq  -72(%rbp),  %rcx
    movq  -80(%rbp),  %r8
    movq  -88(%rbp),  %r9
    movq  -96(%rbp),  %rax
    movapd -112(%rbp), %xmm0
    movapd -128(%rbp), %xmm1
    movapd -144(%rbp), %xmm2
    movapd -160(%rbp), %xmm3
    movapd -176(%rbp), %xmm4
    movapd -192(%rbp), %xmm5
    movapd -208(%rbp), %xmm6
    movapd -224(%rbp), %xmm7
    callq *%r12
    movq  %rdx,  -48(%rbp)
    movq  %rax,  -56(%rbp)
    movapd %xmm0, -80(%rbp)
    movapd %xmm1, -96(%rbp)
    addq  %rbx, %rsp
    movq  -232(%rbp), %rdi
    xorl  %esi, %esi
    callq _MRT_C2N_Leave
    movq  %rax, -8(%rbp)
    movq  -48(%rbp),  %rdx
    movq  -56(%rbp),  %rax
    movapd -80(%rbp),  %xmm0
    movapd -96(%rbp),  %xmm1
L_unwindPCForC2NStubEnd:
    .cfi_remember_state
L_c2n_stack_check:
    movq  0(%rbp), %r12
    movq  %r12, 16(%rbp)
    movq  8(%rbp), %r12
    movq  %r12, 24(%rbp)
    addq  $256, %rsp
    movq  -8(%rbp),  %r15
    movq  -16(%rbp), %r14
    movq  -24(%rbp), %r13
    movq  -32(%rbp), %r12
    movq  -40(%rbp), %rbx
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_restore_state
L_unwindPCForC2NFailureStart:
L_c2n_stack_check_fail:
    movq  %rsp, %rdi
    movq  16(%rbp), %rsi
    callq _MRT_C2N_TryGrowStack
    testq %rax, %rax
    jnz   L_c2n_stack_ok
    xorl  %edi, %edi
    callq _MCC_ThrowStackOverflowError
    testq %rax, %rax
    jnz   L_c2n_throw_sof
    callq _MRT_GetThreadLocalData
    movq  %rax, -8(%rbp)
    jmp   L_c2n_stack_check
L_c2n_throw_sof:
    movq  %rax, %rdi
    movq  0(%rbp), %r12
    movq  %r12, 16(%rbp)
    movq  8(%rbp), %r12
    movq  %r12, 24(%rbp)
    addq  $256, %rsp
    movq  -8(%rbp),  %r15
    movq  -16(%rbp), %r14
    movq  -24(%rbp), %r13
    movq  -32(%rbp), %r12
    movq  -40(%rbp), %rbx
    popq  %rbp
    jmp   _CJ_MCC_ThrowException
L_unwindPCForC2NFailureEnd:
    .cfi_endproc

    .globl _unwindPCForC2NStub
_unwindPCForC2NStub = L_unwindPCForC2NStub
    .globl _unwindPCForC2NStubStart
_unwindPCForC2NStubStart = L_unwindPCForC2NStubStart
    .globl _unwindPCForC2NStubEnd
_unwindPCForC2NStubEnd = L_unwindPCForC2NStubEnd
    .globl _unwindPCForC2NFailureStart
_unwindPCForC2NFailureStart = L_unwindPCForC2NFailureStart
    .globl _unwindPCForC2NFailureEnd
_unwindPCForC2NFailureEnd = L_unwindPCForC2NFailureEnd

// 9b. _CJ_MCC_I2NStub (x86_64 interpreter-to-native bridge: rdi..rcx=args, r8=callee, r9=tld)
    .p2align 4
    .globl _CJ_MCC_I2NStub
_CJ_MCC_I2NStub:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq  $208, %rsp
    movq  %r15, -8(%rbp)
    .cfi_rel_offset %r15, -8
    movq  %r8,  -16(%rbp)
    movq  %rdi, -24(%rbp)
    movq  %rsi, -32(%rbp)
    movq  %rdx, -40(%rbp)
    movq  %rcx, -48(%rbp)
    movapd %xmm0, -64(%rbp)
    movapd %xmm1, -80(%rbp)
    movapd %xmm2, -96(%rbp)
    movapd %xmm3, -112(%rbp)
    movapd %xmm4, -128(%rbp)
    movapd %xmm5, -144(%rbp)
    movapd %xmm6, -160(%rbp)
    movapd %xmm7, -176(%rbp)
    movq  %r9, %r15
    leaq  L_i2n_unwind_pc(%rip), %rdi
L_i2n_unwind_pc:
    movq  %rbp, %rsi
    movq  %r15, %rdx
    callq _MRT_SaveC2NContext
    xorl  %edi, %edi
    callq _MRT_EnterSaferegion
    movzbq %al, %rax
    movq  %rax, -184(%rbp)
    movq  -24(%rbp), %rdi
    movq  -32(%rbp), %rsi
    movq  -40(%rbp), %rdx
    movq  -48(%rbp), %rcx
    movapd -64(%rbp),  %xmm0
    movapd -80(%rbp),  %xmm1
    movapd -96(%rbp),  %xmm2
    movapd -112(%rbp), %xmm3
    movapd -128(%rbp), %xmm4
    movapd -144(%rbp), %xmm5
    movapd -160(%rbp), %xmm6
    movapd -176(%rbp), %xmm7
    movq  -16(%rbp), %r11
    callq *%r11
    movq  %rax, -24(%rbp)
    movq  %rdx, -32(%rbp)
    movapd %xmm0, -64(%rbp)
    movapd %xmm1, -80(%rbp)
    cmpq  $0, -184(%rbp)
    je    L_i2n_no_leave
    callq _MRT_LeaveNative
L_i2n_no_leave:
    callq _MRT_GetThreadLocalData
    movq  %rax, %rdi
    callq _MRT_DeleteC2NContext
    xorl  %edi, %edi
    callq _MRT_ThrowPendingException
    movq  -24(%rbp), %rax
    movq  -32(%rbp), %rdx
    movapd -64(%rbp), %xmm0
    movapd -80(%rbp), %xmm1
    movq  -8(%rbp), %r15
    .cfi_restore %r15
    movq  %rbp, %rsp
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl _CJ_MCC_I2NStubEnd
_CJ_MCC_I2NStubEnd:
    nop

// 9c. _CJ_MCC_N2CStub, _ExecuteCangjieStub, _ApplyCangjieMethodStub*, personality stubs
    .p2align 4
    .globl _CJ_MCC_N2CStub
_CJ_MCC_N2CStub:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq  $288, %rsp
    movq  %r15, -72(%rbp)
    movq  %r14, -80(%rbp)
    movq  %r13, -88(%rbp)
    movq  %r12, -96(%rbp)
    movq  %rbx, -104(%rbp)
    .cfi_rel_offset %rbx, -104
    .cfi_rel_offset %r12, -96
    .cfi_rel_offset %r13, -88
    .cfi_rel_offset %r14, -80
    .cfi_rel_offset %r15, -72
    movq  %rdi,  -112(%rbp)
    movq  %rsi,  -120(%rbp)
    movq  %rdx,  -128(%rbp)
    movq  %rcx,  -136(%rbp)
    movq  %r8,   -144(%rbp)
    movq  %r9,   -152(%rbp)
    movq  %rax,  -160(%rbp)
    movapd %xmm0, -176(%rbp)
    movapd %xmm1, -192(%rbp)
    movapd %xmm2, -208(%rbp)
    movapd %xmm3, -224(%rbp)
    movapd %xmm4, -240(%rbp)
    movapd %xmm5, -256(%rbp)
    movapd %xmm6, -272(%rbp)
    movapd %xmm7, -288(%rbp)
    callq _MRT_NewForeignCJThread
    movb  %al, -60(%rbp)
    callq _MRT_LeaveSaferegion
    movb  %al, -64(%rbp)
    movq  %rbp, %rdi
    callq _MRT_SaveTopManagedContextToN2CStub
    movq  16(%rbp), %rbx
    movq  24(%rbp), %r12
    movq  %rbp, %r14
    addq  $32,  %r14
    addq  %rbx, %r14
    movq  %rbp, %r13
    addq  $32,  %r13
L_n2c_copy:
    cmpq  %r13, %r14
    jle   L_n2c_copy_end
    subq  $8,   %r14
    movq  0(%r14), %r15
    pushq %r15
    jmp   L_n2c_copy
L_n2c_copy_end:
    callq _MRT_GetThreadLocalData
    movq  %rax, %r15
    xorl  %edi, %edi
    callq _MRT_SetNativeStackPin
    movq  -112(%rbp), %rdi
    movq  -120(%rbp), %rsi
    movq  -128(%rbp), %rdx
    movq  -136(%rbp), %rcx
    movq  -144(%rbp), %r8
    movq  -152(%rbp), %r9
    movq  -160(%rbp), %rax
    movapd -176(%rbp), %xmm0
    movapd -192(%rbp), %xmm1
    movapd -208(%rbp), %xmm2
    movapd -224(%rbp), %xmm3
    movapd -240(%rbp), %xmm4
    movapd -256(%rbp), %xmm5
    movapd -272(%rbp), %xmm6
    movapd -288(%rbp), %xmm7
    callq *%r12
L_unwindPCForN2CStub:
    leaq  _CJ_MCC_N2CStub(%rip), %r11
    cmpq  %r11, %rax
    jb    L_n2c_ret_ok
    leaq  _ExecuteCangjieStub(%rip), %r11
    cmpq  %r11, %rax
    jae   L_n2c_ret_ok
    xorq  %rax, %rax
    xorq  %rdx, %rdx
L_n2c_ret_ok:
    movq  %rdx,  -112(%rbp)
    movq  %rax,  -120(%rbp)
    movapd %xmm0, -144(%rbp)
    movapd %xmm1, -160(%rbp)
    leaq  -288(%rbp), %rsp
    movq  $1, %rdi
    callq _MRT_SetNativeStackPin
    movq  %rbp, %rdi
    callq _MRT_RestoreTopManagedContextFromN2CStub
    cmpb  $0, -60(%rbp)
    je    L_n2c_no_need_end
    callq _MRT_EndForeignCJThread
    cmpq  $1, %rax
    je    L_n2c_none_enter
L_n2c_no_need_end:
    cmpb  $0, -64(%rbp)
    je    L_n2c_none_enter
    xorl  %edi, %edi
    callq _MRT_EnterSaferegion
L_n2c_none_enter:
    movq  -112(%rbp), %rdx
    movq  -120(%rbp), %rax
    movapd -144(%rbp), %xmm0
    movapd -160(%rbp), %xmm1
    addq  $288, %rsp
    movq  0(%rbp), %r12
    movq  %r12, 16(%rbp)
    movq  8(%rbp), %r12
    movq  %r12, 24(%rbp)
    addq  $16, %rsp
    movq  -72(%rbp),  %r15
    movq  -80(%rbp),  %r14
    movq  -88(%rbp),  %r13
    movq  -96(%rbp),  %r12
    movq  -104(%rbp), %rbx
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl _unwindPCForN2CStub
_unwindPCForN2CStub = L_unwindPCForN2CStub

    .p2align 4
    .globl _ExecuteCangjieStub
_ExecuteCangjieStub:
    .cfi_startproc
    pushq %r15
    .cfi_adjust_cfa_offset 8
    movq  %r8, %r15
    callq *%rcx
    popq  %r15
    .cfi_adjust_cfa_offset -8
    retq
    .cfi_endproc

    .p2align 4
    .globl _ApplyCangjieMethodStub
    .globl _ApplyCangjieMethodStubFloat32
    .globl _ApplyCangjieMethodStubFloat64
_ApplyCangjieMethodStub:
_ApplyCangjieMethodStubFloat32:
_ApplyCangjieMethodStubFloat64:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq  $288, %rsp
    movq  %r15, -72(%rbp)
    movq  %r14, -80(%rbp)
    movq  %r13, -88(%rbp)
    movq  %r12, -96(%rbp)
    movq  %rbx, -104(%rbp)
    movq  %rdi, %r10
    movq  %rsi, %r12
    movq  %rdx, %r13
    movq  %rcx, %r14
    leaq  112(%r10), %rdi
    leaq  (%rdi, %r12), %rsi
L_apply_copy_args:
    cmpq  %rdi, %rsi
    jle   L_apply_copy_args_end
    subq  $8, %rsi
    movq  (%rsi), %rdx
    pushq %rdx
    jmp   L_apply_copy_args
L_apply_copy_args_end:
    movq  0(%r10),  %rdi
    movq  8(%r10),  %rsi
    movq  16(%r10), %rdx
    movq  24(%r10), %rcx
    movq  32(%r10), %r8
    movq  40(%r10), %r9
    addq  $48, %r10
    movsd 0(%r10),  %xmm0
    movsd 8(%r10),  %xmm1
    movsd 16(%r10), %xmm2
    movsd 24(%r10), %xmm3
    movsd 32(%r10), %xmm4
    movsd 40(%r10), %xmm5
    movsd 48(%r10), %xmm6
    movsd 56(%r10), %xmm7
    movq  %r14, %r15
    callq *%r13
    movq  %rdx,  -112(%rbp)
    movq  %rax,  -120(%rbp)
    movsd %xmm0, -144(%rbp)
    movsd %xmm1, -160(%rbp)
    movq  -112(%rbp), %rdx
    movq  -120(%rbp), %rax
    movsd -144(%rbp), %xmm0
    movsd -160(%rbp), %xmm1
    addq  %r12, %rsp
    addq  $288, %rsp
    movq  -72(%rbp),  %r15
    movq  -80(%rbp),  %r14
    movq  -88(%rbp),  %r13
    movq  -96(%rbp),  %r12
    movq  -104(%rbp), %rbx
    popq  %rbp
    .cfi_adjust_cfa_offset -8
    retq
    .cfi_endproc

    .p2align 4, 0x90
    .globl ___cj_personality_v0$
___cj_personality_v0$:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    xorl  %eax, %eax
    popq  %rbp
    retq
    .cfi_endproc

    .p2align 4, 0x90
    .globl l___cj_personality_v0$
l___cj_personality_v0$:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    xorl  %eax, %eax
    popq  %rbp
    retq
    .cfi_endproc

// 9d. _CJ_MCC_HandleSafepoint & _CJ_MCC_HandleReturnSafepoint (120B GPRs + 264B XMMs)
// Note: LLVM MC expands $[0-9] as positional args inside parameterless Darwin .macro blocks
// (AsmParser.cpp:expandMacro), so use a symbolic .equ constant instead of a numeric $264.
.equ L_SAVE_ALL_XMM_BYTES, 264
.macro SaveAllRegsX64
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    pushq %rax
    .cfi_rel_offset %rax, -8
    pushq %rbx
    .cfi_rel_offset %rbx, -16
    pushq %rcx
    .cfi_rel_offset %rcx, -24
    pushq %rdx
    .cfi_rel_offset %rdx, -32
    pushq %rdi
    .cfi_rel_offset %rdi, -40
    pushq %rsi
    .cfi_rel_offset %rsi, -48
    pushq %rsp
    .cfi_rel_offset %rsp, -56
    pushq %r8
    .cfi_rel_offset %r8,  -64
    pushq %r9
    .cfi_rel_offset %r9,  -72
    pushq %r10
    .cfi_rel_offset %r10, -80
    pushq %r11
    .cfi_rel_offset %r11, -88
    pushq %r12
    .cfi_rel_offset %r12, -96
    pushq %r13
    .cfi_rel_offset %r13, -104
    pushq %r14
    .cfi_rel_offset %r14, -112
    pushq %r15
    .cfi_rel_offset %r15, -120
    subq  $L_SAVE_ALL_XMM_BYTES, %rsp
    movapd %xmm0,   0(%rsp)
    movapd %xmm1,  16(%rsp)
    movapd %xmm2,  32(%rsp)
    movapd %xmm3,  48(%rsp)
    movapd %xmm4,  64(%rsp)
    movapd %xmm5,  80(%rsp)
    movapd %xmm6,  96(%rsp)
    movapd %xmm7, 112(%rsp)
    movapd %xmm8, 128(%rsp)
    movapd %xmm9, 144(%rsp)
    movapd %xmm10,160(%rsp)
    movapd %xmm11,176(%rsp)
    movapd %xmm12,192(%rsp)
    movapd %xmm13,208(%rsp)
    movapd %xmm14,224(%rsp)
    movapd %xmm15,240(%rsp)
.endm

.macro RestoreAllRegsX64
    movapd   0(%rsp), %xmm0
    movapd  16(%rsp), %xmm1
    movapd  32(%rsp), %xmm2
    movapd  48(%rsp), %xmm3
    movapd  64(%rsp), %xmm4
    movapd  80(%rsp), %xmm5
    movapd  96(%rsp), %xmm6
    movapd 112(%rsp), %xmm7
    movapd 128(%rsp), %xmm8
    movapd 144(%rsp), %xmm9
    movapd 160(%rsp), %xmm10
    movapd 176(%rsp), %xmm11
    movapd 192(%rsp), %xmm12
    movapd 208(%rsp), %xmm13
    movapd 224(%rsp), %xmm14
    movapd 240(%rsp), %xmm15
    addq  $L_SAVE_ALL_XMM_BYTES, %rsp
    popq  %rax
    popq  %r14
    popq  %r13
    popq  %r12
    popq  %r11
    popq  %r10
    popq  %r9
    popq  %r8
    popq  %rsi
    popq  %rsi
    popq  %rdi
    popq  %rdx
    popq  %rcx
    popq  %rbx
    popq  %rax
    popq  %rbp
    .cfi_def_cfa %rsp, 8
.endm

    .p2align 4
    .globl _CJ_MCC_HandleSafepoint
_CJ_MCC_HandleSafepoint:
    .cfi_startproc
    SaveAllRegsX64
L_unwindPCForSafepointHandlerStubStart:
    movq  %rbp, %rsi
    movq  %r15, %rcx
    movq  $3,   %rdx
    leaq  L_unwindPCForSafepointHandlerStub(%rip), %rdi
    callq _MRT_UpdateUwContext
    movq  %r15, %rdi
    callq _HandleSafepoint
L_unwindPCForSafepointHandlerStub:
    callq _MRT_GetThreadLocalData
    movq  %rax, %r15
    movq  %rax, %rdi
    callq _MRT_DeleteC2NContext
L_unwindPCForSafepointHandlerStubEnd:
    RestoreAllRegsX64
    retq
    .cfi_endproc

    .globl _unwindPCForSafepointHandlerStub
_unwindPCForSafepointHandlerStub = L_unwindPCForSafepointHandlerStub
    .globl _unwindPCForSafepointHandlerStubStart
_unwindPCForSafepointHandlerStubStart = L_unwindPCForSafepointHandlerStubStart
    .globl _unwindPCForSafepointHandlerStubEnd
_unwindPCForSafepointHandlerStubEnd = L_unwindPCForSafepointHandlerStubEnd

    .p2align 4
    .globl _CJ_MCC_HandleReturnSafepoint
_CJ_MCC_HandleReturnSafepoint:
    .cfi_startproc
    SaveAllRegsX64
L_unwindPCForReturnSafepointHandlerStubStart:
    movq  %rbp, %rsi
    movq  %r15, %rcx
    movq  $3,   %rdx
    leaq  L_unwindPCForReturnSafepointHandlerStub(%rip), %rdi
    callq _MRT_UpdateUwContext
    movq  %r15, %rdi
    callq _HandleReturnSafepoint
L_unwindPCForReturnSafepointHandlerStub:
    callq _MRT_GetThreadLocalData
    movq  %rax, %r15
    movq  %rax, %rdi
    callq _MRT_DeleteC2NContext
L_unwindPCForReturnSafepointHandlerStubEnd:
    RestoreAllRegsX64
    retq
    .cfi_endproc

    .globl _unwindPCForReturnSafepointHandlerStub
_unwindPCForReturnSafepointHandlerStub = L_unwindPCForReturnSafepointHandlerStub
    .globl _unwindPCForReturnSafepointHandlerStubStart
_unwindPCForReturnSafepointHandlerStubStart = L_unwindPCForReturnSafepointHandlerStubStart
    .globl _unwindPCForReturnSafepointHandlerStubEnd
_unwindPCForReturnSafepointHandlerStubEnd = L_unwindPCForReturnSafepointHandlerStubEnd

// 9e. _CJ_MCC_StackGrowStub (note: Mach-O leading `_` fixed!)
    .p2align 4
    .globl _CJ_MCC_StackGrowStub
_CJ_MCC_StackGrowStub:
    .cfi_startproc
    SaveAllRegsX64
L_unwindPCForStackGrowStubStart:
    movq  %rbp, %rsi
    movq  $1,   %rdx
    movq  %r15, %rcx
    leaq  L_unwindPCForStackGrowStub(%rip), %rdi
    callq _MRT_UpdateUwContext
    movq  %rbp,     %rdi
    movq  -8(%rbp), %rsi
    movq  8(%rbp),  %rdx
    callq _MRT_StackGrow
L_unwindPCForStackGrowStub:
    cmpq  $-1, %rax
    je    L_stack_grow_overflow
    addq  %rax, %rsp
    addq  %rax, %rbp
    movq  %rax, %rdi
    callq _MRT_FreeOldStack
    callq _MRT_GetThreadLocalData
    movq  %rax, %r15
    movq  %rax, %rdi
    callq _MRT_DeleteC2NContext
L_unwindPCForStackGrowStubEnd:
    RestoreAllRegsX64
    retq
L_stack_grow_overflow:
    callq _rtCarrierTls
    movq  %rax, %r15
    movq  %rax, %rdi
    callq _rtDeleteC2N
    callq __CN5rt_eh25ehTakeStackOverflowObjectHv
    movq  %rax, -40(%rbp)
    RestoreAllRegsX64
    jmp   _CJ_MCC_ThrowException
    .cfi_endproc

    .globl _unwindPCForStackGrowStub
_unwindPCForStackGrowStub = L_unwindPCForStackGrowStub
    .globl _unwindPCForStackGrowStubStart
_unwindPCForStackGrowStubStart = L_unwindPCForStackGrowStubStart
    .globl _unwindPCForStackGrowStubEnd
_unwindPCForStackGrowStubEnd = L_unwindPCForStackGrowStubEnd

// 9f. _CJ_MCC_ExclusiveScope & _ExecuteExclusiveCangjieStub (x86_64 macOS full parity)
    .p2align 4
    .globl _CJ_MCC_ExclusiveScope
_CJ_MCC_ExclusiveScope:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq  $176, %rsp

    movq  %r15, -8(%rbp)
    movq  %r14, -16(%rbp)
    movq  %r13, -24(%rbp)
    movq  %r12, -32(%rbp)
    movq  %rbx, -40(%rbp)
    .cfi_rel_offset %rbx, -40
    .cfi_rel_offset %r12, -32
    .cfi_rel_offset %r13, -24
    .cfi_rel_offset %r14, -16
    .cfi_rel_offset %r15, -8

L_unwindPCForExclusiveStubStart:
    movq  %rdi, -48(%rbp)          // executeClosure
    movq  %rsi, -56(%rbp)          // closurePtr

    callq _CJ_CJThreadGetHandle
    testq %rax, %rax
    jz    L_exc_no_cjthread
    movq  %rax, -80(%rbp)          // oldCJThread

    movq  LCJT_OFF_THREAD(%rax), %r12
    testq %r12, %r12
    jz    L_exc_no_thread
    movq  %r12, -88(%rbp)          // thread

    movq  LTHR_OFF_PROCESSOR(%r12), %r11
    movq  %r11, -168(%rbp)         // oldProcessor

    movq  -48(%rbp), %rdi
    movq  -56(%rbp), %rsi
    xorl  %edx, %edx               // futureTi = 0
    callq _MCC_NewExclusiveCJThread
    testq %rax, %rax
    jz    L_exc_no_thread
    movq  %rax, -160(%rbp)         // newCJThread

    movq  %rbp, %rsi
    call  L_exc_get_pc
L_exc_get_pc:
L_unwindPCForExclusiveStub:
    popq  %rdi
    movq  %r15, %rdx
    callq _MRT_SaveC2NContext

    xorl  %edi, %edi
    callq _MRT_EnterSaferegion
    movq  %rax, -96(%rbp)          // enterSafe

    movq  %rsp, -104(%rbp)

    // Save oldCJThread context
    movq  -80(%rbp), %rax
    leaq  LCJT_OFF_CONTEXT(%rax), %r14
    leaq  8(%rsp), %r11
    movq  %r11, LX64_CTX_RSP(%r14)
    movq  %rbp, LX64_CTX_RBP(%r14)
    movq  %rbx, LX64_CTX_RBX(%r14)
    movq  (%rsp), %r11
    movq  %r11, LX64_CTX_RIP(%r14)
    movq  %r12, LX64_CTX_R12(%r14)
    movq  %r13, LX64_CTX_R13(%r14)
    movq  -16(%rbp), %r11
    movq  %r11, LX64_CTX_R14(%r14)
    movq  -8(%rbp), %r11
    movq  %r11, LX64_CTX_R15(%r14)
    stmxcsr LX64_CTX_MXCSR(%r14)
    fnstcw  LX64_CTX_FPU_CW(%r14)

    // Nested exclusive scope is already on OS thread stack
    movq  -80(%rbp), %rdi
    callq _IsExclusiveCJThread
    testl %eax, %eax
    jnz   L_exc_skip_stack_switch

    // Switch to OS thread stack
    movq  -88(%rbp), %rdi
    callq _ExclusiveGetThreadContext
    testq %rax, %rax
    jz    L_exc_skip_stack_switch
    movq  %rax, %r15

    movq  LX64_CTX_RSP(%r15), %r11
    testq %r11, %r11
    jz    L_exc_skip_stack_switch
    js    L_exc_skip_stack_switch
    cmpq  $0x1000, %r11
    jb    L_exc_skip_stack_switch
    movq  %r11, %rsp
    ldmxcsr LX64_CTX_MXCSR(%r15)
    fldcw   LX64_CTX_FPU_CW(%r15)

    subq  $128, %rsp
    andq  $-16, %rsp

    movq  -88(%rbp), %rdi
    movq  -160(%rbp), %rsi
    callq _ExclusiveExecutor
    jmp   L_exc_after_executor

L_exc_skip_stack_switch:
    movq  -88(%rbp), %rdi
    movq  -160(%rbp), %rsi
    callq _ExclusiveExecutor

L_exc_after_executor:
    movq  %rax, %r13
    movapd %xmm0, -128(%rbp)
    movapd %xmm1, -144(%rbp)

    // Switch back to cjthread stack
    movq  -104(%rbp), %rsp

    movq  -80(%rbp),  %rdi
    movq  -88(%rbp),  %rsi
    movq  -160(%rbp), %rdx
    movq  -168(%rbp), %rcx
    callq _ExclusiveRestore

    movq  %r13, -112(%rbp)

    movq  -96(%rbp), %rax
    cmpq  $0, %rax
    je    L_exc_skip_leave
    callq _MRT_LeaveNative
    callq _MRT_GetThreadLocalData
    movq  %rax, %r13
    jmp   L_exc_do_delete
L_exc_skip_leave:
    movq  -8(%rbp), %r13
L_exc_do_delete:
    movq  %r13, %rdi
    callq _MRT_DeleteC2NContext

    movq  -112(%rbp), %rax
    movapd -128(%rbp), %xmm0
    movapd -144(%rbp), %xmm1
    jmp   L_exc_cleanup

L_exc_no_cjthread:
L_exc_no_thread:
    callq _MRT_GetThreadLocalData
    testq %rax, %rax
    jz    L_exc_cleanup
    movq  %rax, %r8
    leaq  -128(%rbp), %rax         // 16-byte Unit scratch
    movq  %rax, -112(%rbp)
    leaq  -112(%rbp), %rdi
    xorl  %esi, %esi
    movq  -56(%rbp), %rdx          // closureObj
    movq  -48(%rbp), %rcx          // executeClosure
    callq _ExecuteExclusiveCangjieStub
    xorl  %eax, %eax

L_unwindPCForExclusiveStubEnd:
L_exc_cleanup:
    movq  -8(%rbp),  %r15
    movq  -16(%rbp), %r14
    movq  -24(%rbp), %r13
    movq  -32(%rbp), %r12
    movq  -40(%rbp), %rbx

    addq  $176, %rsp
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl _unwindPCForExclusiveStubStart
_unwindPCForExclusiveStubStart = L_unwindPCForExclusiveStubStart
    .globl _unwindPCForExclusiveStubEnd
_unwindPCForExclusiveStubEnd = L_unwindPCForExclusiveStubEnd
    .globl _unwindPCForExclusiveStub
_unwindPCForExclusiveStub = L_unwindPCForExclusiveStub

    .p2align 4
    .globl _ExecuteExclusiveCangjieStub
_ExecuteExclusiveCangjieStub:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq  $128, %rsp

    // Reserve -24(%rbp)..-1(%rbp) for N2CSlotData written by _MRT_SaveTopManagedContextToN2CStub.
    movq  %r15, -32(%rbp)
    movq  %r14, -40(%rbp)
    movq  %r13, -48(%rbp)
    movq  %r12, -56(%rbp)
    movq  %rbx, -64(%rbp)
    .cfi_rel_offset %rbx, -64
    .cfi_rel_offset %r12, -56
    .cfi_rel_offset %r13, -48
    .cfi_rel_offset %r14, -40
    .cfi_rel_offset %r15, -32

    movq  %rdi, -72(%rbp)          // sret
    movq  %rdx, -80(%rbp)          // closureObj
    movq  %rcx, -88(%rbp)          // executeClosure
    movq  %r8,  -96(%rbp)          // threadData

    movq  %r8, %r15

    movq  %rbp, %rdi
    callq _MRT_SaveTopManagedContextToN2CStub

    movq  -72(%rbp), %rdi
    movq  -80(%rbp), %rdx
    movq  -88(%rbp), %r11
    movq  8(%r11),   %r11

    callq *%r11
L_unwindPCForExclusiveStubFull:

    movq  %rbp, %rdi
    callq _MRT_RestoreTopManagedContextFromN2CStub

    movq  -32(%rbp), %r15
    movq  -40(%rbp), %r14
    movq  -48(%rbp), %r13
    movq  -56(%rbp), %r12
    movq  -64(%rbp), %rbx

    addq  $128, %rsp
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc

    .globl _unwindPCForExclusiveStubFull
_unwindPCForExclusiveStubFull = L_unwindPCForExclusiveStubFull

// 9g. _RestoreContextForEH
    .p2align 4
    .globl _RestoreContextForEH
_RestoreContextForEH:
    .cfi_startproc
    pushq %rsp
    pushq %rbp
    .cfi_def_cfa_register %rsp
    .cfi_def_cfa_offset 16
    callq _MRT_GetTopManagedPC
    movq  0x08(%rsp), %rdi
    movq  %rax, 0x08(%rsp)
    subq  $64, %rsp
    .cfi_def_cfa_offset 80
    movq  %rbx, 0x00(%rsp)
    movq  %r12, 0x08(%rsp)
    movq  %r13, 0x10(%rsp)
    movq  %r14, 0x18(%rsp)
    movq  %r15, 0x20(%rsp)
    movq  %rbp, 0x28(%rsp)
    movq  %rdi, 0x30(%rsp)
    movq  %rsp, %rdi
    callq _MRT_RestoreContext
    movq  %rax, %r11
    xorq  %rax, %rax
    xorq  %rdx, %rdx
    xorps %xmm0, %xmm0
    xorps %xmm1, %xmm1
    movq  0x00(%rsp), %rbx
    movq  0x08(%rsp), %r12
    movq  0x10(%rsp), %r13
    movq  0x18(%rsp), %r14
    movq  0x20(%rsp), %r15
    movq  0x28(%rsp), %rbp
    movq  0x30(%rsp), %rsp
    jmpq  *%r11
    .cfi_endproc

// 9h. CalleeSavedStub family (`_unwindPCForC2RStubStart` .. `_unwindPCForC2RStubEnd`)
.macro CalleeSavedStubX64 pubSym, targetSym, allocation=0, throwRet=0
    .p2align 4
    .globl _\pubSym
_\pubSym:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq  $64, %rsp
    movq  %r15, -8(%rbp)
    movq  %r14, -16(%rbp)
    movq  %r13, -24(%rbp)
    movq  %r12, -32(%rbp)
    movq  %rbx, -40(%rbp)
    callq _\targetSym
    movq  %rax, -8(%rbp)
    callq _MRT_GetThreadLocalData
    movq  %rax, %r15
    addq  $64, %rsp
    movq  -8(%rbp),  %rax
    movq  -16(%rbp), %r14
    movq  -24(%rbp), %r13
    movq  -32(%rbp), %r12
    movq  -40(%rbp), %rbx
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    .if \allocation
    testq %rax, %rax
    jne   9f
    pushq %rbp
    .cfi_adjust_cfa_offset 8
    callq __CN5rt_eh19ehAllocationFailureHv
    popq  %rbp
    .cfi_adjust_cfa_offset -8
    movq  %rax, %rdi
    jmp   _CJ_MCC_ThrowException
9:
    .endif
    .if \throwRet
    testq %rax, %rax
    jz    9f
    movq  %rax, %rdi
    jmp   _CJ_MCC_ThrowException
9:
    .endif
    retq
    .cfi_endproc
.endm

.macro LocalRegionStubX64 pubSym, targetSym
    .p2align 4
    .globl _\pubSym
_\pubSym:
    .cfi_startproc
    pushq %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq  %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq  $64, %rsp
    movq  %r15, -8(%rbp)
    movq  %r14, -16(%rbp)
    movq  %r13, -24(%rbp)
    movq  %r12, -32(%rbp)
    movq  %rbx, -40(%rbp)
    movq  0(%rbp), %rdi
    callq _\targetSym
    callq _MRT_GetThreadLocalData
    movq  %rax, %r15
    addq  $64, %rsp
    movq  -16(%rbp), %r14
    movq  -24(%rbp), %r13
    movq  -32(%rbp), %r12
    movq  -40(%rbp), %rbx
    popq  %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
.endm

    .globl _unwindPCForC2RStubStart
_unwindPCForC2RStubStart:
    CalleeSavedStubX64 CJ_MCC_PackageInitBegin,              MCC_PackageInitBegin
    CalleeSavedStubX64 CJ_MCC_PackageInitComplete,           MCC_PackageInitComplete
    CalleeSavedStubX64 CJ_MCC_PackageInitFail,               MCC_PackageInitFail
    CalleeSavedStubX64 CJ_MCC_PackageInitAbort,              MCC_PackageInitAbort
    CalleeSavedStubX64 CJ_MCC_NewObject,                     MCC_NewObject, 1
    CalleeSavedStubX64 CJ_MCC_NewWeakRefObject,              MCC_NewWeakRefObject, 1
    CalleeSavedStubX64 CJ_MCC_NewObjArray,                   MCC_NewObjArray, 1
    CalleeSavedStubX64 CJ_MCC_NewArray,                      MCC_NewArray, 1
    CalleeSavedStubX64 CJ_MCC_NewArray8,                     MCC_NewArray8, 1
    CalleeSavedStubX64 CJ_MCC_NewArray16,                    MCC_NewArray16, 1
    CalleeSavedStubX64 CJ_MCC_NewArray32,                    MCC_NewArray32, 1
    CalleeSavedStubX64 CJ_MCC_NewArray64,                    MCC_NewArray64, 1
    CalleeSavedStubX64 CJ_MCC_InvokeGC,                      MCC_InvokeGCImpl
    CalleeSavedStubX64 CJ_MCC_ReferenceInvokeFinalize,       MCC_ReferenceInvokeFinalize
    CalleeSavedStubX64 CJ_MCC_ReferenceWaitPending,          MCC_ReferenceWaitPending
    CalleeSavedStubX64 CJ_MCC_OnFinalizerCreated,            MCC_OnFinalizerCreated
    CalleeSavedStubX64 CJ_MCC_FillInStackTrace,              MCC_FillInStackTraceImpl
    .globl _CJ_MCC_FillInStackTraceImpl
    .set _CJ_MCC_FillInStackTraceImpl, _CJ_MCC_FillInStackTrace
    CalleeSavedStubX64 CJ_MCC_StringDedupCanonical,          MCC_StringDedupCanonicalImpl
    .globl _CJ_MCC_StringDedupCanonicalImpl
    .set _CJ_MCC_StringDedupCanonicalImpl, _CJ_MCC_StringDedupCanonical
    CalleeSavedStubX64 CJ_MCC_DecodeStackTrace,              MCC_DecodeStackTraceImpl
    CalleeSavedStubX64 CJ_MCC_GetAllThreadSnapshot,          MCC_GetAllThreadSnapshotImpl
    CalleeSavedStubX64 CJ_MCC_GetCurrentThreadSnapshot,      MCC_GetCurrentThreadSnapshotImpl
    CalleeSavedStubX64 CJ_SchedulePreemptCheckStub,          CJ_SchedulePreemptCheck
    CalleeSavedStubX64 CJ_MCC_AcquireRawData,                MCC_AcquireRawData
    CalleeSavedStubX64 CJ_MCC_FutureWait,                    MRT_FutureWait
    CalleeSavedStubX64 CJ_MCC_MutexLock,                     MCC_MutexLock
    CalleeSavedStubX64 CJ_MCC_MutexLockSlowPath,             MCC_MutexLockSlowPath
    CalleeSavedStubX64 CJ_MCC_MonitorWait,                   MCC_MonitorWait
    CalleeSavedStubX64 CJ_MCC_MultiConditionMonitorWait,     MCC_MultiConditionMonitorWait
    CalleeSavedStubX64 CJ_MRT_Sleep,                         MRT_Sleep
    CalleeSavedStubX64 CJ_MRT_ThreadWait,                    MRT_ThreadWait
    CalleeSavedStubX64 CJ_MRT_ThreadResumeAndWait,           MRT_ThreadResumeAndWait
    CalleeSavedStubX64 CJ_MRT_ThreadReady,                   MRT_ThreadReady
    CalleeSavedStubX64 CJ_MCC_NewPinnedObject,               MCC_NewPinnedObject, 1
    CalleeSavedStubX64 CJ_MCC_NewCJThread,                   MCC_NewCJThread
    CalleeSavedStubX64 CJ_MCC_NewCJThreadNoReturn,           MCC_NewCJThreadNoReturn
    CalleeSavedStubX64 CJ_MCC_ApplyCJInstanceMethod,         MCC_ApplyCJInstanceMethod
    CalleeSavedStubX64 CJ_MCC_ApplyCJStaticMethod,           MCC_ApplyCJStaticMethod
    CalleeSavedStubX64 CJ_MCC_ApplyCJGenericInstanceMethod,  MCC_ApplyCJGenericInstanceMethod
    CalleeSavedStubX64 CJ_MCC_ApplyCJGenericStaticMethod,    MCC_ApplyCJGenericStaticMethod
    CalleeSavedStubX64 CJ_MCC_GetMethodAnnotations,          MCC_GetMethodAnnotations
    CalleeSavedStubX64 CJ_MCC_GetInstanceFieldAnnotations,   MCC_GetInstanceFieldAnnotations
    CalleeSavedStubX64 CJ_MCC_GetStaticFieldAnnotations,     MCC_GetStaticFieldAnnotations
    CalleeSavedStubX64 CJ_MCC_GetParameterAnnotations,       MCC_GetParameterAnnotations
    CalleeSavedStubX64 CJ_MCC_GetTypeInfoAnnotations,        MCC_GetTypeInfoAnnotations
    CalleeSavedStubX64 CJ_MCC_GetInstanceFieldValue,         MCC_GetInstanceFieldValue
    CalleeSavedStubX64 CJ_MCC_GetStaticFieldValue,           MCC_GetStaticFieldValue
    CalleeSavedStubX64 CJ_MCC_NewArrayGeneric,               MCC_NewArrayGeneric, 1
    CalleeSavedStubX64 CJ_MCC_DumpCJHeapData,                MCC_DumpCJHeapData
    CalleeSavedStubX64 CJ_MCC_NewAndInitEnumTupleObject,     MCC_NewAndInitEnumTupleObject, 1
    CalleeSavedStubX64 CJ_MCC_GetAssociatedValues,           MCC_GetAssociatedValues
    LocalRegionStubX64 CJ_MCC_StartLocalRegion,              MCC_StartLocalRegion
    LocalRegionStubX64 CJ_MCC_EndLocalRegion,                MCC_EndLocalRegion
    CalleeSavedStubX64 CJ_MCC_NewLocalObject,                MCC_NewLocalObject
    CalleeSavedStubX64 CJ_MCC_NewLocalFinalizer,             MCC_NewLocalFinalizer
    CalleeSavedStubX64 CJ_MCC_NewLocalArray,                 MCC_NewLocalArray
    CalleeSavedStubX64 CJ_MCC_NewLocalObjArray,              MCC_NewLocalObjArray
    CalleeSavedStubX64 CJ_MCC_NewLocalArray8,                MCC_NewLocalArray8
    CalleeSavedStubX64 CJ_MCC_NewLocalArray16,               MCC_NewLocalArray16
    CalleeSavedStubX64 CJ_MCC_NewLocalArray32,               MCC_NewLocalArray32
    CalleeSavedStubX64 CJ_MCC_NewLocalArray64,               MCC_NewLocalArray64
    CalleeSavedStubX64 CJ_MCC_NewLocalGenericObject,         MCC_NewLocalGenericObject
    CalleeSavedStubX64 CJ_MCC_NewLocalGenericArray,          MCC_NewLocalGenericArray
    CalleeSavedStubX64 CJ_MCC_NewLocalWeakRefObject,         MCC_NewLocalWeakRefObject
    CalleeSavedStubX64 CJ_MCC_AddLocalFinalizer,             MCC_AddLocalFinalizer
    CalleeSavedStubX64 CJ_MCC_RemoveLocalFinalizer,          MCC_RemoveLocalFinalizer
    .p2align 4
    .globl _CJ_MCC_ThrowException
_CJ_MCC_ThrowException:
    .cfi_startproc
    subq  $72, %rsp
    .cfi_adjust_cfa_offset 72
    movq  72(%rsp), %rax
    movq  %rax, (%rsp)
    leaq  80(%rsp), %rax
    movq  %rax, 8(%rsp)
    movq  %rbp, 16(%rsp)
    movq  %rbx, 24(%rsp)
    movq  %r12, 32(%rsp)
    movq  %r13, 40(%rsp)
    movq  %r14, 48(%rsp)
    movq  %r15, 56(%rsp)
    movq  %rsp, %rsi
    callq __CN5rt_eh17ehPrepareTransferHmm
    testq %rax, %rax
    je    L_darwin_x64_throw_abort
    movq  16(%rsp), %rbp
    movq  24(%rsp), %rbx
    movq  32(%rsp), %r12
    movq  40(%rsp), %r13
    movq  48(%rsp), %r14
    movq  56(%rsp), %r15
    movq  8(%rsp), %rsp
    jmpq  *%rax
L_darwin_x64_throw_abort:
    ud2
    .cfi_endproc
    CalleeSavedStubX64 CJ_MCC_ThrowStackOverflowError,       MCC_ThrowStackOverflowError, 0, 1
    CalleeSavedStubX64 CJ_MCC_LoadPackage,                   MCC_LoadPackage
    CalleeSavedStubX64 CJ_MCC_GetSubPackages,                MCC_GetSubPackages
    CalleeSavedStubX64 CJ_MCC_StartCpuProfiling,             MCC_StartCpuProfiling
    CalleeSavedStubX64 CJ_MCC_StopCpuProfiling,              MCC_StopCpuProfiling
    CalleeSavedStubX64 CJ_MCC_SetReferenceMethods,           MCC_SetReferenceMethods
    CalleeSavedStubX64 CJ_MRT_PreInitializePackage,          MRT_PreInitializePackage
    .globl _unwindPCForC2RStubEnd
_unwindPCForC2RStubEnd:

    .subsections_via_symbols
"#, options(att_syntax))
