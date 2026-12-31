// Layer 0a Complete Win64 Assembly Substrate (`x86_64-w64-mingw32` COFF/PE64).
//
// Strict Win64 ABI compliance:
//   - Integer args: RCX, RDX, R8, R9, then stack [RSP+0x28..]
//   - Floating args: XMM0..XMM3
//   - 32-byte caller-allocated shadow (home) space on every call site
//   - 16-byte stack alignment prior to `callq`
//   - Callee-saved registers: RBX, RBP, RDI, RSI, R12-R15, XMM6-XMM15
//   - Managed ThreadLocalData* register: R15
//   - Full Win64 `.seh_proc`/`.seh_pushreg`/`.seh_stackalloc`/`.seh_setframe`/
//     `.seh_savereg`/`.seh_savexmm`/`.seh_endprologue`/`.seh_endproc` unwind metadata
//
// Ports all irreducible stubs matching:
//   - `packages/rt_asm/src/asm/x86_64.cj` (L0a substrate, CJThread switch, atomics, hooks)
//   - `packages/rt_asm/src/asm/cpu_gate_x86_64.cj` (Win64 `_CGP_cjcj_cpu_gate`)
//   - `src/cjcj_abi_bridge.S` (freestanding `_CGP*` stubs, `__atomic_*`, `*.ti`)
//   - `runtime/src/arch/x86_64_windows/*.S` (C2N, N2C, I2N, CalleeSavedStub,
//     HandleSafepoint, HandleReturnSafepoint, StackGrowStub, ThrowStackOverflowStub,
//     ExclusiveScope, GetContextWin64, RestoreContextForEH, ApplyCangjieMethodStub)

// =============================================================================
// 0. BSS Runtime State & Constants
// =============================================================================

package rt_asm

@When[asm_arch == "x86_64" && asm_os == "windows"]
globalAsm(#"
    // Function headers. A trailing U omits the 16-byte alignment.
.macro FnU name
    .def \name
    .scl 2
    .type 32
    .endef
    .globl \name
\name:
.endm
.macro Fn name
    .def \name
    .scl 2
    .type 32
    .endef
    .globl \name
    .p2align 4, 0x90
\name:
.endm
.macro Proc name
    Fn      \name
    .seh_proc \name
.endm
.macro ProcU name
    FnU     \name
    .seh_proc \name
.endm
.macro EndProc
    .seh_endproc
.endm
.macro FnOp name, insn:vararg
    Fn      \name
    \insn
    retq
.endm
.macro FnOpU name, insn:vararg
    FnU     \name
    \insn
    retq
.endm
    // Prologue steps, each paired with its SEH unwind directive.
.macro Push regs:vararg
    .irp r, \regs
    pushq   %\r
    .seh_pushreg %\r
    .endr
.endm
.macro Alloc size
    subq    $(\size), %rsp
    .seh_stackalloc \size
.endm
.macro SetFrame size
    leaq    \size(%rsp), %rbp
    .seh_setframe %rbp, \size
.endm
    // `frame` converts a base-relative offset to the SEH frame offset.
.macro SpillSeh frame, off, step, base, regs:vararg
    .Lseh_off = \off
    .irp r, \regs
    movq    %\r, .Lseh_off(%\base)
    .seh_savereg %\r, \frame + .Lseh_off
    .Lseh_off = .Lseh_off + \step
    .endr
.endm
.macro SpillXmmSeh first, last, frame, off, step, base, op
    .Lseh_off = \off
    .irp n, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    .if (\n >= \first) && (\n <= \last)
    \op  %xmm\n, .Lseh_off(%\base)
    .seh_savexmm %xmm\n, \frame + .Lseh_off
    .Lseh_off = .Lseh_off + \step
    .endif
    .endr
.endm
.macro DropFrame
    leaq    0(%rbp), %rsp
    popq    %rbp
.endm
.macro Return
    DropFrame
    retq
.endm
    // Reload the TLS pointer, which may change across a managed transition.
.macro RefreshTls
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    %rax, %rcx
    callq   MRT_DeleteC2NContext
.endm
.macro CompleteReturn
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
.endm
.macro GateText name, text
\name:
    .ascii "\text"
\name\()_end:
.endm
// CJThreadContext byte offsets come from 00_context.cj and sched_live.cj.

    .equ .LC2NStubFrameSize, (8 * 46)
    .equ .LN2CStubFrameSize, (8 * 52)
    .equ .LI2NStubFrameSize, (8 * 34)
    .equ .LCalleeSavedRegistersStubFrameSize, (12 * 8)
    .equ .LCalleeSavedRegistersStubFrameSize1, (14 * 8)
    .equ .LSafepointStubFrameSize, (8 * 46 + 32)
    .equ .LReturnSafepointStubFrameSize, (8 * 46 + 32)
    .equ .LStackGrowStubFrame, (8 * 46 + 32)
    .equ .LExclusiveScopeFrameSize, (8 * 26)
    .equ .LEHContextFrameSize, (240 + 32)

    .bss
    .p2align 3
g_cj_safepoint_handler: .quad 0
g_cj_sync_hooks:        .quad 0
g_cj_sched_hooks:       .quad 0
g_cj_api_hooks:         .quad 0
g_cj_win_syscall_hook:  .quad 0
    .p2align 6
cj_rt_root_slots_bss:   .zero 64

    .text
    .p2align 4, 0x90

// =============================================================================
// 1. Syscall Shim (Win64 has no Linux syscall ABI, dispatch optional hook or -ENOSYS)
// =============================================================================

    FnOpU   cj_win_set_syscall_hook, movq %rcx, g_cj_win_syscall_hook(%rip)

    FnU     cj_sys_syscall6
    movq    g_cj_win_syscall_hook(%rip), %rax
    testq   %rax, %rax
    jz      .Lwin_nosys
    jmpq    *%rax
.Lwin_nosys:
    movq    $-38, %rax
    retq

// =============================================================================
// 2. Cooperative Context Init & Swap (`cj_ctx_init`, `cj_ctx_swap`)
// =============================================================================

.Lcj_ctx_trampoline:
    .seh_proc .Lcj_ctx_trampoline
    .seh_endprologue
    xorl    %ebp, %ebp
    movq    %r13, %rcx
    // Entry RSP is 0 mod 16. Reserve 32 bytes of Win64 shadow space, so the
    // call site remains RSP = 0 mod 16, callq then pushes the return address.
    subq    $32, %rsp
    callq   *%r12
    ud2
    EndProc

    FnU     cj_ctx_init
    andq    $-16, %rdx
    // (stackTop & -16) is 0 mod 16, subtracting 32 keeps the fresh entry RSP
    // at 0 mod 16. The trampoline's separate subq $32 reserves shadow space.
    subq    $32, %rdx
    movq    $0, (%rdx)
    movq    %rdx, 0x00(%rcx)
    movq    $0, 0x08(%rcx)
    movq    $0, 0x10(%rcx)
    movq    $0, 0x18(%rcx)
    movq    $0, 0x20(%rcx)
    movq    %r8, 0x28(%rcx)
    movq    %r9, 0x30(%rcx)
    movq    $0, 0x38(%rcx)
    movq    %r15, 0x40(%rcx)
    leaq    .Lcj_ctx_trampoline(%rip), %rax
    movq    %rax, 0x48(%rcx)
    stmxcsr 0x50(%rcx)
    fnstcw  0x54(%rcx)
    movq    $0, 0xf8(%rcx)
    retq

    FnU     cj_ctx_swap
    leaq    8(%rsp), %rax
    SpillAt 0, 8, rcx, rax, rbp, rbx, rsi, rdi, r12, r13, r14, r15
    movq    (%rsp), %rax
    movq    %rax, 0x48(%rcx)
    stmxcsr 0x50(%rcx)
    fnstcw  0x54(%rcx)
    SpillXMM 6, 15, 88, 16, rcx, movdqu
    ReloadAt 0, 8, rdx, rsp, rbp, rbx, rsi, rdi, r12, r13, r14, r15
    ldmxcsr 0x50(%rdx)
    fldcw   0x54(%rdx)
    ReloadXMM 6, 15, 88, 16, rdx, movdqu
    movq    0x48(%rdx), %rax
    jmpq    *%rax

// =============================================================================
// 2b. M:N CJThread Scheduler Context-Switch Stubs (Win64 ABI + TEB Stack Bounds)
// =============================================================================

.macro WinCjCtxSave c
    leaq    8(%rsp), %r11
    movq    %r11, LX64_CTX_RSP(\c)
    movq    %rbp, LX64_CTX_RBP(\c)
    movq    %rbx, LX64_CTX_RBX(\c)
    movq    (%rsp), %r11
    movq    %r11, LX64_CTX_RIP(\c)
    movq    %r12, LX64_CTX_R12(\c)
    movq    %r13, LX64_CTX_R13(\c)
    movq    %r14, LX64_CTX_R14(\c)
    movq    %r15, LX64_CTX_R15(\c)
    stmxcsr LX64_CTX_MXCSR(\c)
    fnstcw  LX64_CTX_FPU_CW(\c)
    movq    %rdi, LX64_CTX_RDI(\c)
    movq    %rsi, LX64_CTX_RSI(\c)
    movdqu  %xmm6,  LX64_CTX_XMM6(\c)
    movdqu  %xmm7,  LX64_CTX_XMM7(\c)
    movdqu  %xmm8,  LX64_CTX_XMM8(\c)
    movdqu  %xmm9,  LX64_CTX_XMM9(\c)
    movdqu  %xmm10, LX64_CTX_XMM10(\c)
    movdqu  %xmm11, LX64_CTX_XMM11(\c)
    movdqu  %xmm12, LX64_CTX_XMM12(\c)
    movdqu  %xmm13, LX64_CTX_XMM13(\c)
    movdqu  %xmm14, LX64_CTX_XMM14(\c)
    movdqu  %xmm15, LX64_CTX_XMM15(\c)
    movq    %gs:0x10, %r11
    movq    %r11, LX64_CTX_GS_STACK_LOW(\c)
    movq    %gs:0x08, %r11
    movq    %r11, LX64_CTX_GS_STACK_HIGH(\c)
    movq    %gs:0x1478, %r11
    movq    %r11, LX64_CTX_GS_STACK_DEALLOC(\c)
.endm

.macro WinCjCtxResume c
    movq    LX64_CTX_RSP(\c), %rsp
    movq    LX64_CTX_RBP(\c), %rbp
    movq    LX64_CTX_RBX(\c), %rbx
    movq    LX64_CTX_RIP(\c), %r11
    movq    LX64_CTX_R12(\c), %r12
    movq    LX64_CTX_R13(\c), %r13
    movq    LX64_CTX_R14(\c), %r14
    movq    LX64_CTX_R15(\c), %r15
    ldmxcsr LX64_CTX_MXCSR(\c)
    fldcw   LX64_CTX_FPU_CW(\c)
    movq    LX64_CTX_RDI(\c), %rdi
    movq    LX64_CTX_RSI(\c), %rsi
    movdqu  LX64_CTX_XMM6(\c),  %xmm6
    movdqu  LX64_CTX_XMM7(\c),  %xmm7
    movdqu  LX64_CTX_XMM8(\c),  %xmm8
    movdqu  LX64_CTX_XMM9(\c),  %xmm9
    movdqu  LX64_CTX_XMM10(\c), %xmm10
    movdqu  LX64_CTX_XMM11(\c), %xmm11
    movdqu  LX64_CTX_XMM12(\c), %xmm12
    movdqu  LX64_CTX_XMM13(\c), %xmm13
    movdqu  LX64_CTX_XMM14(\c), %xmm14
    movdqu  LX64_CTX_XMM15(\c), %xmm15
    movq    LX64_CTX_GS_STACK_LOW(\c), %r10
    movq    %r10, %gs:0x10
    movq    LX64_CTX_GS_STACK_HIGH(\c), %r10
    movq    %r10, %gs:0x08
    movq    LX64_CTX_GS_STACK_DEALLOC(\c), %r10
    movq    %r10, %gs:0x1478
    jmpq    *%r11
.endm

.macro WinCjRebind cur, dst, thr, gslot
    movq    $0, LCJT_OFF_THREAD(\cur)
    movq    \thr, LCJT_OFF_THREAD(\dst)
    movq    \dst, LTHR_OFF_CJTHREAD(\thr)
    movq    \dst, (\gslot)
.endm

    FnU     CJThreadMcall
    movq    %rcx, %r9
    movq    (%rdx), %rcx
    leaq    LCJT_OFF_CONTEXT(%rcx), %r8
    WinCjCtxSave %r8
    movq    LCJT_OFF_THREAD(%rcx), %r8
    movq    LTHR_OFF_CJTHREAD0(%r8), %r10
    WinCjRebind %rcx, %r10, %r8, %rdx
    leaq    LCJT_OFF_CONTEXT(%r10), %r8
    movq    LX64_CTX_RSP(%r8), %rsp
    ldmxcsr LX64_CTX_MXCSR(%r8)
    fldcw   LX64_CTX_FPU_CW(%r8)
    jmpq    *%r9

    FnU     CJThreadMcallNosave
    movq    %rcx, %r9
    movq    (%rdx), %rcx
    movq    LCJT_OFF_THREAD(%rcx), %r8
    movq    LTHR_OFF_CJTHREAD0(%r8), %r10
    WinCjRebind %rcx, %r10, %r8, %rdx
    leaq    LCJT_OFF_CONTEXT(%r10), %r8
    movq    LX64_CTX_RSP(%r8), %rsp
    ldmxcsr LX64_CTX_MXCSR(%r8)
    fldcw   LX64_CTX_FPU_CW(%r8)
    jmpq    *%r9

    FnU     CJThreadExecute
    movq    (%rdx), %r8
    movq    LCJT_OFF_THREAD(%r8), %r9
    WinCjRebind %r8, %rcx, %r9, %rdx
    leaq    LCJT_OFF_CONTEXT(%rcx), %r9
    WinCjCtxResume %r9

    FnU     CJThreadContextInit
    movq    %rdx, LX64_CTX_RIP(%rcx)
    movq    $0, LX64_CTX_RBP(%rcx)
    subq    $0x28, %r8
    movq    $0, (%r8)
    movq    %r8, LX64_CTX_RSP(%rcx)
    stmxcsr LX64_CTX_MXCSR(%rcx)
    fnstcw  LX64_CTX_FPU_CW(%rcx)
    retq

    FnOpU   CJThreadContextGet, WinCjCtxSave %rcx

    FnU     CJThreadContextSet
    WinCjCtxResume %rcx

// =============================================================================
// 3. Stack-Pivot Trampoline (`cj_stack_pivot_call`, `cj_call_on_system_stack`)
// =============================================================================

    .def cj_stack_pivot_call
    .scl 2
    .type 32
    .endef
    .globl cj_stack_pivot_call
    .globl cj_call_on_system_stack
cj_stack_pivot_call:
    .seh_proc cj_stack_pivot_call
    Push    rbp
    movq    %rsp, %rbp
    .seh_setframe %rbp, 0
    .seh_endprologue
    andq    $-16, %rcx
    movq    %rcx, %rsp
    subq    $32, %rsp
    movq    %rdx, %rax
    movq    %r8, %rcx
    movq    %r9, %rdx
    callq   *%rax
    movq    %rbp, %rsp
    popq    %rbp
    retq
    EndProc

cj_call_on_system_stack:
    jmp     cj_stack_pivot_call

// =============================================================================
// 4. Safepoint Poll Trampoline (`cj_set_safepoint_handler`, `cj_safepoint_poll_trampoline`)
// =============================================================================

    FnOpU   cj_set_safepoint_handler, movq %rcx, g_cj_safepoint_handler(%rip)

    .def cj_safepoint_poll_trampoline
    .scl 2
    .type 32
    .endef
    .globl cj_safepoint_poll_trampoline
    .globl cj_safepoint_stub_entry
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    .seh_proc cj_safepoint_poll_trampoline
    Push    rbp
    movq    %rsp, %rbp
    leaq    -416(%rsp), %rsp
    .seh_stackalloc 416
    // Layout: [0..31](%rsp) = 32B Win64 shadow space, [32..415](%rsp) = 384B CjSafepointFrameX64.
    SpillSeh 0, 40, 24, rsp, rbx, rdi
    SpillSeh 0, 72, 48, rsp, rsi, r12
    SpillSeh 0, 128, 8, rsp, r13, r14, r15
    SpillXmmSeh 6, 15, 0, 256, 16, rsp, movdqu
    .seh_endprologue
    movq    %rax,   32(%rsp)
    movq %rcx,  48(%rsp)
    movq %rdx,  56(%rsp)
    SpillAt 80, 8, rsp, rbp, r8, r9, r10, r11
    pushfq
    popq %rax
    movq %rax, 152(%rsp)
    SpillXMM 0, 5, 160, 16, rsp, movdqu
    movq    g_cj_safepoint_handler(%rip), %rax
    testq   %rax, %rax
    jz      1f
    leaq    32(%rsp), %rcx
    movq    %r15, %rdx
    callq   *%rax
1:
    ReloadXMM 0, 15, 160, 16, rsp, movdqu
    movq    152(%rsp), %rax
    pushq %rax
    popfq
    ReloadAt 32, 8, rsp, rax, rbx, rcx, rdx, rdi, rsi
    ReloadAt 88, 8, rsp, r8, r9, r10, r11, r12, r13, r14, r15
    leaq    416(%rsp), %rsp
    popq    %rbp
    retq
    EndProc

// =============================================================================
// 5. Hardware TLS (TEB `%gs:0x30`), SP/FP Probes, Pause, Cycle Counter & BSS Root Slots
// =============================================================================

    FnOpU   cj_read_sp, leaq 8(%rsp), %rax

    FnOpU   cj_read_fp, movq %rbp, %rax

    FnOpU   cj_tls_base, movq %gs:0x30, %rax

    FnOpU   cj_get_managed_tls, movq %r15, %rax

    FnOpU   cj_cpu_pause, pause

    FnU     cj_cpu_ticks
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    retq

    FnU     cj_rt_root_slot
    andq $7, %rcx
    leaq cj_rt_root_slots_bss(%rip), %rax
    leaq (%rax,%rcx,8), %rax
    retq

// =============================================================================
// 6. Hardware Lock-Free Atomics (Win64 ABI: ptr=%rcx, val/exp=%rdx, order/des=%r8)
// =============================================================================

.macro AtomicLoop op, bits, s, a, d, t
    FnU     cj_atomic_fetch_\op\()_u\bits
    mov\s   (%rcx), %\a
1:  mov\s   %\a, %\t
    \op\s   %\d, %\t
    lock cmpxchg\s %\t, (%rcx)
    jnz     1b
    retq
.endm
.macro Atomics bits, s, a, d, n, t
    FnOpU   cj_atomic_load_u\bits, mov\s (%rcx), %\a
    FnU     cj_atomic_store_u\bits
    cmpl    $5, %r8d
    je      1f
    mov\s   %\d, (%rcx)
    retq
1:  xchg\s  %\d, (%rcx)
    retq
    FnU     cj_atomic_cas_u\bits
    mov\s   %\d, %\a
    lock cmpxchg\s %\n, (%rcx)
    retq
    FnU     cj_atomic_xchg_u\bits
    mov\s   %\d, %\a
    xchg\s  %\a, (%rcx)
    retq
    FnU     cj_atomic_fetch_add_u\bits
    mov\s   %\d, %\a
    lock xadd\s %\a, (%rcx)
    retq
    AtomicLoop or, \bits, \s, \a, \d, \t
    AtomicLoop and, \bits, \s, \a, \d, \t
.endm
    Atomics 32, l, eax, edx, r8d, r9d
    Atomics 64, q, rax, rdx, r8, r9

    .def cj_atomic_fence_acq
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fence_acq
    .globl cj_atomic_fence_rel
cj_atomic_fence_acq:
cj_atomic_fence_rel:
    retq

    FnOpU   cj_atomic_fence_seqcst, mfence

// Internal C11-style acquire/release atomic helpers (`rt_obj/object_header.cj`, Win64 ABI)
    FnOpU   __atomic_load_2, movzwl (%rcx), %eax

    FnOpU   __atomic_load_4, movl (%rcx), %eax

    FnOpU   __atomic_load_8, movq (%rcx), %rax

    FnOpU   __atomic_store_2, xchgw %dx, (%rcx)

    FnU     __atomic_store_4
    cmpl $5, %r8d
    je 1f
    movl %edx, (%rcx)
    retq
1:
    xchgl %edx, (%rcx)
    retq

    FnU     __atomic_store_8
    cmpl $5, %r8d
    je 1f
    movq %rdx, (%rcx)
    retq
1:
    xchgq %rdx, (%rcx)
    retq

    FnU     __atomic_fetch_or_2
    movzwl (%rcx), %eax
1:
    movl %eax, %r9d
    orl %edx, %r9d
    lock cmpxchgw %r9w, (%rcx)
    jne 1b
                         movzwl %ax, %eax
    retq

    FnU     __atomic_fetch_and_2
    movzwl (%rcx), %eax
1:
    movl %eax, %r9d
    andl %edx, %r9d
    lock cmpxchgw %r9w, (%rcx)
    jne 1b
                         movzwl %ax, %eax
    retq

// =============================================================================
// 7. Frame-Preserving Hook Tables & Indirect C Callback Trampoline (Win64 ABI)
// =============================================================================

    FnOpU   cj_sync_set_hooks, movq %rcx, g_cj_sync_hooks(%rip)

    FnOpU   cj_sched_set_hooks, movq %rcx, g_cj_sched_hooks(%rip)

    FnOpU   cj_api_set_hooks, movq %rcx, g_cj_api_hooks(%rip)

    // Call table[index] with the remaining arguments shifted down by one.
.macro HookCall name, table, fourth
    ProcU   \name
    Push    rbp
    Alloc   32
    SetFrame 32
    .seh_endprologue
    movq    \table(%rip), %rax
    testq   %rax, %rax
    je      1f
    movq    (%rax,%rcx,8), %rax
    testq   %rax, %rax
    je      1f
    movq    %rdx, %rcx
    movq    %r8, %rdx
    movq    %r9, %r8
    .if \fourth
    movq    48(%rbp), %r9
    .endif
    callq   *%rax
1:  Return
    EndProc
.endm
    HookCall cj_sync_hook_call, g_cj_sync_hooks, 0

    HookCall cj_sched_hook_call, g_cj_sched_hooks, 1

    .def cj_call_fn3_with_tls
    .scl 2
    .type 32
    .endef
    .globl cj_call_fn3_with_tls
    .seh_proc cj_call_fn3_with_tls
cj_call_fn3_with_tls:
    Push    rbp
    movq    %rsp, %rbp
    .seh_setframe %rbp, 0
    Push    r15
    Alloc   40
    .seh_endprologue
    movq    48(%rbp), %r15  // fifth argument, entry rsp + 40
    movq    %rcx, %rax
    testq   %rax, %rax
    je      1f
    movq    %rdx, %rcx
    movq    %r8, %rdx
    movq    %r9, %r8
    callq   *%rax
.Lwin_tls_call_return:
1:
    addq    $40, %rsp
    popq    %r15
    popq    %rbp
    retq
    EndProc

    FnOpU   cj_tls_call_return_pc, leaq .Lwin_tls_call_return(%rip), %rax

    ProcU   cj_call_fn3
    Push    rbp
    Alloc   32
    SetFrame 32
    .seh_endprologue
    movq    %rcx, %rax
    testq   %rax, %rax
    je      1f
    movq    %rdx, %rcx
    movq    %r8, %rdx
    movq    %r9, %r8
    callq   *%rax
1:
    Return
    EndProc

    HookCall cj_api_hook_call, g_cj_api_hooks, 1

// =============================================================================
// 8. Irreducible Win64 Runtime Stubs (`C2N`, `N2C`, `I2N`, `ApplyCangjieMethod`)
// =============================================================================

    Proc    CJ_MCC_C2NStub
    Push    rbp
    movq    %rsp, %rbp
    Push    r15, r14, r13, r12, rdi, rsi, rbx
    Alloc   .LC2NStubFrameSize-56
    movq    %rsp, %rsi
    .seh_setframe %rsi, 0

    Spill   -64, rcx, rdx, r8, r9, rax
    SpillXMM 0, 3, -112

    SpillXmmSeh 6, 15, .LC2NStubFrameSize, -176, -16, rbp, movapd
    .seh_endprologue
    Mark    windowsC2NBodyStart

    callq   CJ_CJThreadStackGuardGet
    movq    16(%rbp), %rbx
    addq    %rbx, %rax
    cmpq    %rax, %rsp
    jbe     .L_c2n_stack_check_fail
.L_c2n_stack_ok:

    movq    %rbp, %rdx
    call    .L_c2n_current_pc
.L_c2n_current_pc:
    Mark    unwindPCForC2NStub
    popq    %rcx
    movq    %r15, %r8
    callq   MRT_C2N_Enter
    movq    %rax, -328(%rbp)

    movq    16(%rbp), %rbx
    movq    24(%rbp), %r12
    movq    %rbp, %r14
    addq    $32, %r14
    addq    %rbx, %r14
    movq    %rbp, %r13
    addq    $64, %r13
.L_c2n_copy:
    cmpq    %r13, %r14
    jle     .L_c2n_copy_end
    subq    $8, %r14
    movq    0(%r14), %r15
    pushq   %r15
    jmp     .L_c2n_copy
.L_c2n_copy_end:
    pushq   %r15
    pushq   %r15
    pushq   %r15
    pushq   %r15

    Reload  -64, rcx, rdx, r8, r9, rax
    ReloadXMM 0, 3, -112
    callq   *%r12

    movq    %rax,  -64(%rbp)
    movapd  %xmm0, -80(%rbp)
    movq    -328(%rbp), %rcx
    callq   MRT_C2N_Leave
    Mark    windowsC2NLeaveReturn
    movq    %rax, -8(%rbp)
    Mark    unwindPCForTPE
    movq    %rbp, %rcx
    movl    $16, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    Mark    windowsC2NBodyEnd
    movq    -64(%rbp), %rax
    movapd  -80(%rbp), %xmm0

.L_c2n_stack_check:
    ReloadXMM 6, 15, -176
    leaq    (.LC2NStubFrameSize - 56)(%rsi), %rsp
    popq    %rbx
    popq    %rsi
    popq    %rdi
    popq    %r12
    popq    %r13
    popq    %r14
    popq    %r15
    popq    %rbp
    retq    $16

.L_c2n_stack_check_fail:
    Mark    windowsC2NFailureStart
    movq    %rsp, %rcx
    movq    16(%rbp), %rdx
    callq   MRT_C2N_TryGrowStack
    testq   %rax, %rax
    jnz     .L_c2n_stack_ok
    xorl    %ecx, %ecx
    callq   MCC_ThrowStackOverflowError
    Mark    windowsC2NOverflowReturn
    testq   %rax, %rax
    jnz     .L_c2n_throw_sof
    callq   MRT_GetThreadLocalData
    movq    %rax, -8(%rbp)
    movq    %rax, -64(%rbp)
    movapd  %xmm0, -80(%rbp)
    movq    %rbp, %rcx
    movl    $16, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    Mark    windowsC2NFailureEnd
    movq    -64(%rbp), %rax
    movapd  -80(%rbp), %xmm0
    jmp     .L_c2n_stack_check
.L_c2n_throw_sof:
    movq    %rax, %rcx
    movq    0(%rbp), %rax
    movq    %rax, 16(%rbp)
    movq    8(%rbp), %rax
    movq    %rax, 24(%rbp)
    ReloadXMM 6, 15, -176
    leaq    (.LC2NStubFrameSize - 56)(%rsi), %rsp
    popq    %rbx
    popq    %rsi
    popq    %rdi
    popq    %r12
    popq    %r13
    popq    %r14
    popq    %r15
    addq    $16, %rsp
    popq    %rbp
    jmp     CJ_MCC_ThrowException
    EndProc

    Proc    CJ_MCC_N2CStub
    Push    rbp, rbp, rbp, rbp, rsi
    leaq    32(%rsp), %rbp
    Alloc   .LN2CStubFrameSize-32
    movq    %rsp, %rsi
    .seh_setframe %rsi, 0

    movq    -32(%rbp), %r11
    movq    %r11, -112(%rbp)
    SpillSeh .LN2CStubFrameSize, -72, -8, rbp, r15, r14, r13, r12, rdi
    SpillSeh .LN2CStubFrameSize, -120, -8, rbp, rbx

    Spill   -128, rcx, rdx, r8, r9, rax
    SpillXMM 0, 3, -176

    SpillXmmSeh 6, 15, .LN2CStubFrameSize, -240, -16, rbp, movapd
    .seh_endprologue

    callq   MRT_NewForeignCJThread
    movb    %al, -60(%rbp)
    callq   MRT_LeaveSaferegion
    movb    %al, -64(%rbp)
    movq    %rbp, %rcx
    callq   MRT_SaveTopManagedContextToN2CStub

    movq    16(%rbp), %rbx
    movq    24(%rbp), %r12
    movq    %rbp, %r14
    addq    $32, %r14
    addq    %rbx, %r14
    movq    %rbp, %r13
    addq    $64, %r13
.L_n2c_copy:
    cmpq    %r13, %r14
    jle     .L_n2c_copy_end
    subq    $8, %r14
    movq    0(%r14), %r15
    pushq   %r15
    jmp     .L_n2c_copy
.L_n2c_copy_end:
    pushq   %r15
    pushq   %r15
    pushq   %r15
    pushq   %r15

    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    $0, %rcx
    callq   MRT_SetNativeStackPin

    Reload  -128, rcx, rdx, r8, r9, rax
    ReloadXMM 0, 3, -176
    callq   *%r12
    Mark    unwindPCForN2CStub
    leaq    CJ_MCC_N2CStub(%rip), %r11
    cmpq    %r11, %rax
    jb      .L_n2c_ret_ok
    leaq    .L_n2c_range_end(%rip), %r11
    cmpq    %r11, %rax
    jae     .L_n2c_ret_ok
    xorq    %rax, %rax
    xorq    %rdx, %rdx
.L_n2c_ret_ok:

    movq    %rax,  -128(%rbp)
    movapd  %xmm0, -144(%rbp)
    movq    $1, %rcx
    callq   MRT_SetNativeStackPin
    movq    %rbp, %rcx
    callq   MRT_RestoreTopManagedContextFromN2CStub
    movb    -60(%rbp), %al
    cmpb    $0, %al
    je      .L_n2c_no_need_end
    callq   MRT_EndForeignCJThread
    cmpq    $1, %rax
    je      .L_n2c_none_enter
.L_n2c_no_need_end:
    movb    -64(%rbp), %al
    cmpb    $0, %al
    je      .L_n2c_none_enter
    movq    $0, %rcx
    callq   MRT_EnterSaferegion
.L_n2c_none_enter:

    movq    -128(%rbp), %rax
    movapd  -144(%rbp), %xmm0
    Reload  -72, r15, r14, r13, r12, rdi
    movq    -120(%rbp), %rbx
    ReloadXMM 6, 15, -240
    leaq    (.LN2CStubFrameSize - 32)(%rsi), %rsp
    popq    %rsi
    popq    %rcx
    popq    %rcx
    popq    %rcx
    popq    %rbp
    retq    $16
.L_n2c_range_end:
    EndProc

// Win64 I2NStub: args in rcx/rdx/r8/r9 + xmm0..xmm3, stack[48(%rbp)]=calleeAddr, stack[56(%rbp)]=threadLocalData
    Proc    CJ_MCC_I2NStub
    Push    rbp
    movq    %rsp, %rbp
    Alloc   .LI2NStubFrameSize
    .seh_endprologue

    Spill   -8, rcx, rdx, r8, r9
    movq    48(%rbp), %r10
    movq    %r10, -40(%rbp)
    movq    56(%rbp), %r11
    movq    %r11, -48(%rbp)
    movq    %rax, -56(%rbp)
    SpillXMM 0, 3, -80

    call    .L_i2n_current_pc
.L_i2n_current_pc:
    popq    %rcx
    movq    %rbp, %rdx
    movq    -48(%rbp), %r8
    callq   MRT_SaveC2NContext

    xorl    %ecx, %ecx
    callq   MRT_EnterSaferegion

    Reload  -8, rcx, rdx, r8, r9
    movq    -56(%rbp), %rax
    ReloadXMM 0, 3, -80
    movq    -40(%rbp), %r10
    callq   *%r10

    movq    %rax,  -144(%rbp)
    movapd  %xmm0, -160(%rbp)
    callq   MRT_LeaveNative
    movq    -48(%rbp), %rcx
    callq   MRT_DeleteC2NContext
    xorl    %ecx, %ecx
    callq   MRT_ThrowPendingException

    movq    -144(%rbp), %rax
    movapd  -160(%rbp), %xmm0
    addq    $.LI2NStubFrameSize, %rsp
    popq    %rbp
    retq
    EndProc

    FnOpU   CJ_MCC_I2NStubEnd, nop

    Proc    ExecuteCangjieStub
    Push    rbp, r15
    Alloc   72
    SetFrame 80
    .seh_endprologue

    SpillAt 32, 8, rsp, rcx, rdx, r8, r9
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    ReloadAt 32, 8, rsp, rcx, rdx, r8, r9
    callq   *%r9

    leaq    -8(%rbp), %rsp
    popq    %r15
    popq    %rbp
    retq
    EndProc

    .def ApplyCangjieMethodStub
    .scl 2
    .type 32
    .endef
    .globl ApplyCangjieMethodStub
    .globl ApplyCangjieMethodStubFloat32
    .globl ApplyCangjieMethodStubFloat64
    .p2align 4, 0x90
ApplyCangjieMethodStub:
ApplyCangjieMethodStubFloat32:
ApplyCangjieMethodStubFloat64:
    .seh_proc ApplyCangjieMethodStub
    Push    rbp, rbp, rbp, rbp, rsi
    leaq    32(%rsp), %rbp
    Alloc   .LN2CStubFrameSize-32
    movq    %rsp, %rsi
    .seh_setframe %rsi, 0

    movq    -32(%rbp), %r11
    movq    %r11, -112(%rbp)
    SpillSeh .LN2CStubFrameSize, -72, -8, rbp, r15, r14, r13, r12, rdi
    SpillSeh .LN2CStubFrameSize, -120, -8, rbp, rbx

    Spill   -128, rcx, rdx, r8, r9, rax
    SpillXMM 0, 3, -176, -16, rbp, movq

    SpillXmmSeh 6, 15, .LN2CStubFrameSize, -240, -16, rbp, movapd
    .seh_endprologue

    Reload  -128, rcx, rdx, r14, r15

    movq    %rcx, %r8
    addq    $64, %r8
    movq    %rcx, %r9
    addq    $64, %r9
    addq    %rdx, %r9
.L_apply_copy_args:
    cmpq    %r8, %r9
    jle     .L_apply_copy_end
    subq    $8, %r9
    movq    (%r9), %r12
    pushq   %r12
    jmp     .L_apply_copy_args
.L_apply_copy_end:
    movq    %rcx, %r13
    ReloadAt 0, 8, r13, rcx, rdx, r8, r9
    addq    $32, %r13
    ReloadXMM 0, 3, 0, 8, r13, movsd
    pushq   %r12
    pushq   %r12
    pushq   %r12
    pushq   %r12
    callq   *%r14
    popq    %r12
    popq    %r12
    popq    %r12
    popq    %r12

    movq    %rax,  -128(%rbp)
    movapd  %xmm0, -176(%rbp)
    movq    -128(%rbp), %rax
    movapd  -176(%rbp), %xmm0
    Reload  -72, r15, r14, r13, r12, rdi
    movq    -120(%rbp), %rbx
    ReloadXMM 6, 15, -240
    leaq    (.LN2CStubFrameSize - 32)(%rsi), %rsp
    popq    %rsi
    popq    %rcx
    popq    %rcx
    popq    %rcx
    popq    %rbp
    retq
    EndProc

// =============================================================================
// 9. CalleeSavedRegistersStub / LocalRegionStub (C2R Boundary Stubs)
// =============================================================================

    .macro CalleeSavedStub, funcName, funcNameStub, allocation, frame, more
    Proc    \funcNameStub
    Push    rbp
    Alloc   \frame
    SetFrame \frame
    SpillSeh \frame, -8, -8, rbp, r15, r14, r13, r12, rdi, rsi, rbx
    .seh_endprologue
    .if \more
    movq    0x30(%rbp), %rax
    movq    %rax, -80(%rbp)
    .endif
    callq   \funcName
    movq    %rax, -64(%rbp)
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    CompleteReturn
    movq    -64(%rbp), %rax
    .if \allocation
    testq   %rax, %rax
    jz      9f
    .endif
    Reload  -16, r14, r13, r12, rdi, rsi, rbx
    Return
    .if \allocation
9:
    callq   _CN5rt_eh19ehAllocationFailureHv
    movq    %rax, %rcx
    Reload  -16, r14, r13, r12, rdi, rsi, rbx
    DropFrame
    jmp     CJ_MCC_ThrowException
    .endif
    EndProc
    .endm
    .macro CalleeSavedRegistersStub, funcName, funcNameStub, allocation=0
    CalleeSavedStub \funcName, \funcNameStub, \allocation, .LCalleeSavedRegistersStubFrameSize, 0
    .endm
    .macro CalleeSavedRegistersStubWithMoreArgs, funcName, funcNameStub, allocation=0
    CalleeSavedStub \funcName, \funcNameStub, \allocation, .LCalleeSavedRegistersStubFrameSize1, 1
    .endm

    .macro LocalRegionStub, funcName, funcNameStub
    Proc    \funcNameStub
    Push    rbp
    Alloc   .LCalleeSavedRegistersStubFrameSize
    SetFrame .LCalleeSavedRegistersStubFrameSize
    SpillSeh .LCalleeSavedRegistersStubFrameSize, -8, -8, rbp, r15, r14, r13, r12, rdi, rsi, rbx
    .seh_endprologue
    movq    %rbp, %rcx
    callq   MRT_GetStubCallerFrameAddress
    movq    %rax, %rcx
    callq   \funcName
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    Reload  -16, r14, r13, r12, rdi, rsi, rbx
    Return
    EndProc
    .endm

    Mark    unwindPCForC2RStubStart
    Proc    CJ_MCC_ThrowException
    Alloc   280
    .seh_endprologue
    movq    280(%rsp), %rax
    movq    %rax, 32(%rsp)
    leaq    288(%rsp), %rax
    SpillAt 40, 8, rsp, rax, rbp, rbx, rsi, rdi, r12, r13, r14, r15
    SpillXMM 6, 15, 112, 16, rsp, movdqu
    leaq    32(%rsp), %rdx
    callq   _CN5rt_eh17ehPrepareTransferHmm
    testq   %rax, %rax
    je      .Lwin_throw_abort
    ReloadAt 48, 8, rsp, rbp, rbx, rsi, rdi, r12, r13, r14, r15
    ReloadXMM 6, 15, 112, 16, rsp, movdqu
    movq    40(%rsp), %rsp
    jmpq    *%rax
.Lwin_throw_abort:
    ud2
    EndProc
    CalleeSavedRegistersStub MCC_OnFinalizerCreated CJ_MCC_OnFinalizerCreated
    CalleeSavedRegistersStub MCC_ReferenceInvokeFinalize CJ_MCC_ReferenceInvokeFinalize
    CalleeSavedRegistersStub MCC_ReferenceWaitPending CJ_MCC_ReferenceWaitPending
    CalleeSavedRegistersStub MCC_PackageInitBegin CJ_MCC_PackageInitBegin
    CalleeSavedRegistersStub MCC_PackageInitComplete CJ_MCC_PackageInitComplete
    CalleeSavedRegistersStub MCC_PackageInitFail CJ_MCC_PackageInitFail
    CalleeSavedRegistersStub MCC_PackageInitAbort CJ_MCC_PackageInitAbort
    CalleeSavedRegistersStub MCC_NewObject CJ_MCC_NewObject 1
    CalleeSavedRegistersStub MCC_NewWeakRefObject CJ_MCC_NewWeakRefObject 1
    CalleeSavedRegistersStub MCC_NewObjArray CJ_MCC_NewObjArray 1
    CalleeSavedRegistersStub MCC_NewArray CJ_MCC_NewArray 1
    CalleeSavedRegistersStub MCC_NewArray8 CJ_MCC_NewArray8 1
    CalleeSavedRegistersStub MCC_NewArray16 CJ_MCC_NewArray16 1
    CalleeSavedRegistersStub MCC_NewArray32 CJ_MCC_NewArray32 1
    CalleeSavedRegistersStub MCC_NewArray64 CJ_MCC_NewArray64 1
    CalleeSavedRegistersStub MCC_InvokeGCImpl CJ_MCC_InvokeGC
    CalleeSavedRegistersStub MCC_FillInStackTraceImpl CJ_MCC_FillInStackTrace
    .globl CJ_MCC_FillInStackTraceImpl
    .set CJ_MCC_FillInStackTraceImpl, CJ_MCC_FillInStackTrace
    CalleeSavedRegistersStub MCC_StringDedupCanonicalImpl CJ_MCC_StringDedupCanonical
    .globl CJ_MCC_StringDedupCanonicalImpl
    .set CJ_MCC_StringDedupCanonicalImpl, CJ_MCC_StringDedupCanonical
    CalleeSavedRegistersStubWithMoreArgs MCC_DecodeStackTraceImpl CJ_MCC_DecodeStackTrace
    CalleeSavedRegistersStub MCC_GetAllThreadSnapshotImpl CJ_MCC_GetAllThreadSnapshot
    CalleeSavedRegistersStub MCC_GetCurrentThreadSnapshotImpl CJ_MCC_GetCurrentThreadSnapshot
    CalleeSavedRegistersStub MCC_AcquireRawData CJ_MCC_AcquireRawData
    CalleeSavedRegistersStub MRT_FutureWait CJ_MCC_FutureWait
    CalleeSavedRegistersStub MCC_MutexLock CJ_MCC_MutexLock
    CalleeSavedRegistersStub MCC_MutexLockSlowPath CJ_MCC_MutexLockSlowPath
    CalleeSavedRegistersStub MCC_MonitorWait CJ_MCC_MonitorWait
    CalleeSavedRegistersStub MCC_MultiConditionMonitorWait CJ_MCC_MultiConditionMonitorWait
    CalleeSavedRegistersStub MRT_Sleep CJ_MRT_Sleep
    CalleeSavedRegistersStub MRT_ThreadWait CJ_MRT_ThreadWait
    CalleeSavedRegistersStub MRT_ThreadResumeAndWait CJ_MRT_ThreadResumeAndWait
    CalleeSavedRegistersStub MRT_ThreadReady CJ_MRT_ThreadReady
    CalleeSavedRegistersStub MCC_NewPinnedObject CJ_MCC_NewPinnedObject 1
    CalleeSavedRegistersStub MCC_NewCJThread CJ_MCC_NewCJThread
    CalleeSavedRegistersStub MCC_NewCJThreadNoReturn CJ_MCC_NewCJThreadNoReturn
    CalleeSavedRegistersStub MCC_ApplyCJInstanceMethod CJ_MCC_ApplyCJInstanceMethod
    CalleeSavedRegistersStub MCC_ApplyCJStaticMethod CJ_MCC_ApplyCJStaticMethod
    CalleeSavedRegistersStub MCC_ApplyCJGenericInstanceMethod CJ_MCC_ApplyCJGenericInstanceMethod
    CalleeSavedRegistersStub MCC_ApplyCJGenericStaticMethod CJ_MCC_ApplyCJGenericStaticMethod
    CalleeSavedRegistersStub MCC_GetMethodAnnotations CJ_MCC_GetMethodAnnotations
    CalleeSavedRegistersStub MCC_GetInstanceFieldAnnotations CJ_MCC_GetInstanceFieldAnnotations
    CalleeSavedRegistersStub MCC_GetStaticFieldAnnotations CJ_MCC_GetStaticFieldAnnotations
    CalleeSavedRegistersStub MCC_GetParameterAnnotations CJ_MCC_GetParameterAnnotations
    CalleeSavedRegistersStub MCC_GetTypeInfoAnnotations CJ_MCC_GetTypeInfoAnnotations
    CalleeSavedRegistersStub MCC_GetInstanceFieldValue CJ_MCC_GetInstanceFieldValue
    CalleeSavedRegistersStub MCC_GetStaticFieldValue CJ_MCC_GetStaticFieldValue
    CalleeSavedRegistersStub MCC_NewArrayGeneric CJ_MCC_NewArrayGeneric 1
    CalleeSavedRegistersStub MCC_NewAndInitEnumTupleObject CJ_MCC_NewAndInitEnumTupleObject 1
    CalleeSavedRegistersStub MCC_GetAssociatedValues CJ_MCC_GetAssociatedValues
    CalleeSavedRegistersStub MCC_DumpCJHeapData CJ_MCC_DumpCJHeapData
    LocalRegionStub MCC_StartLocalRegion CJ_MCC_StartLocalRegion
    LocalRegionStub MCC_EndLocalRegion CJ_MCC_EndLocalRegion
    CalleeSavedRegistersStub MCC_NewLocalObject CJ_MCC_NewLocalObject
    CalleeSavedRegistersStub MCC_NewLocalFinalizer CJ_MCC_NewLocalFinalizer
    CalleeSavedRegistersStub MCC_NewLocalArray CJ_MCC_NewLocalArray
    CalleeSavedRegistersStub MCC_NewLocalObjArray CJ_MCC_NewLocalObjArray
    CalleeSavedRegistersStub MCC_NewLocalArray8 CJ_MCC_NewLocalArray8
    CalleeSavedRegistersStub MCC_NewLocalArray16 CJ_MCC_NewLocalArray16
    CalleeSavedRegistersStub MCC_NewLocalArray32 CJ_MCC_NewLocalArray32
    CalleeSavedRegistersStub MCC_NewLocalArray64 CJ_MCC_NewLocalArray64
    CalleeSavedRegistersStub MCC_NewLocalGenericObject CJ_MCC_NewLocalGenericObject
    CalleeSavedRegistersStub MCC_NewLocalGenericArray CJ_MCC_NewLocalGenericArray
    CalleeSavedRegistersStub MCC_NewLocalWeakRefObject CJ_MCC_NewLocalWeakRefObject
    CalleeSavedRegistersStub MCC_AddLocalFinalizer CJ_MCC_AddLocalFinalizer
    CalleeSavedRegistersStub MCC_RemoveLocalFinalizer CJ_MCC_RemoveLocalFinalizer
    CalleeSavedRegistersStub MCC_LoadPackage CJ_MCC_LoadPackage
    CalleeSavedRegistersStub MCC_GetSubPackages CJ_MCC_GetSubPackages
    CalleeSavedRegistersStub MCC_StartCpuProfiling CJ_MCC_StartCpuProfiling
    CalleeSavedRegistersStub MCC_StopCpuProfiling CJ_MCC_StopCpuProfiling
    CalleeSavedRegistersStub MCC_SetReferenceMethods CJ_MCC_SetReferenceMethods
    CalleeSavedRegistersStub MRT_PreInitializePackage CJ_MRT_PreInitializePackage
    Mark    unwindPCForC2RStubEnd

// =============================================================================
// 10. HandleSafepoint, HandleReturnSafepoint, StackGrowStub, ThrowStackOverflowError
// =============================================================================

.macro SafepointStub name, handler, pc, body, frame
    Proc    \name
    Push    rbp
    movq    %rsp, %rbp
    Alloc   \frame
    movq    %rax,   -8(%rbp)
    SpillSeh \frame, -16, -8, rbp, rbx
    movq    %rcx,  -24(%rbp)
    movq    %rdx,  -32(%rbp)
    SpillSeh \frame, -40, -8, rbp, rdi, rsi
    Spill   -56, r8, r9, r10, r11
    SpillSeh \frame, -88, -8, rbp, r12, r13, r14, r15
    SpillXMM 0, 5, -128
    SpillXmmSeh 6, 15, \frame, -224, -16, rbp, movapd
    .seh_endprologue
    Mark    \body\()Start
    movq    $3, %r8
    movq    %rbp, %rdx
    leaq    \pc(%rip), %rcx
    movq    %r15, %r9
    callq   MRT_UpdateUwContext
    movq    %r15, %rcx
    callq   \handler
    Mark    \pc
    RefreshTls
    CompleteReturn
    Mark    \body\()End
    Reload  -8, rax, rbx, rcx, rdx, rdi, rsi, r8, r9, r10, r11, r12, r13, r14
    ReloadXMM 0, 15, -128
    addq    $\frame, %rsp
    popq    %rbp
    retq
    EndProc
.endm
    SafepointStub CJ_MCC_HandleSafepoint, HandleSafepoint, unwindPCForSafepointHandlerStub, windowsSafepointBody, .LSafepointStubFrameSize

    SafepointStub CJ_MCC_HandleReturnSafepoint, HandleReturnSafepoint, unwindPCForReturnSafepointHandlerStub, windowsReturnSafepointBody, .LReturnSafepointStubFrameSize

    Proc    CJ_MCC_StackGrowStub
    Push    rbp
    movq    %rsp, %rbp
    Alloc   .LStackGrowStubFrame
    movq    %rax,   -8(%rbp)
    SpillSeh .LStackGrowStubFrame, -16, -8, rbp, rbx
    movq    %rcx,  -24(%rbp)
    movq    %rdx,  -32(%rbp)
    SpillSeh .LStackGrowStubFrame, -40, -8, rbp, rdi, rsi
    Spill   -56, r8, r9, r10, r11
    SpillSeh .LStackGrowStubFrame, -88, -8, rbp, r12, r13, r14, r15
    SpillXMM 0, 5, -128
    SpillXmmSeh 6, 15, .LStackGrowStubFrame, -224, -16, rbp, movapd
    .seh_endprologue
    Mark    windowsStackGrowBodyStart
    movq    $1, %r8
    movq    %rbp, %rdx
    leaq    unwindPCForStackGrowStub(%rip), %rcx
    movq    %r15, %r9
    callq   MRT_UpdateUwContext
    movq    %rsp, %rcx
    addq    $.LStackGrowStubFrame, %rcx
    movq    -8(%rbp), %rdx
    movq    8(%rbp), %r8
    callq   MRT_StackGrow
    Mark    unwindPCForStackGrowStub
    cmpq    $-1, %rax
    je      .Lwin_stack_grow_overflow
    addq    %rax, %rsp
    addq    %rax, %rbp
    addq    %rax, %gs:0x08
    movq    %rax, %rcx
    callq   MRT_FreeOldStack
    RefreshTls
    CompleteReturn
    Mark    windowsStackGrowBodyEnd
    Reload  -8, rax, rbx, rcx, rdx, rdi, rsi, r8, r9, r10, r11, r12, r13, r14
    ReloadXMM 0, 15, -128
    addq    $.LStackGrowStubFrame, %rsp
    popq    %rbp
    retq
.Lwin_stack_grow_overflow:
    callq   rtCarrierTls
    movq    %rax, %r15
    movq    %rax, %rcx
    callq   rtDeleteC2N
    callq   _CN5rt_eh25ehTakeStackOverflowObjectHv
    movq    %rax, -24(%rbp)
    Reload  -8, rax, rbx, rcx, rdx, rdi, rsi, r8, r9, r10, r11, r12, r13, r14
    ReloadXMM 0, 15, -128
    addq    $.LStackGrowStubFrame, %rsp
    popq    %rbp
    jmp     CJ_MCC_ThrowException
    EndProc

    Proc    CJ_MCC_ThrowStackOverflowError
    Push    rbp
    Alloc   96
    SetFrame 96
    SpillSeh 96, -8, -8, rbp, r15, r14, r13, r12, rdi, rsi, rbx
    .seh_endprologue
    Mark    windowsStackOverflowBodyStart
    callq   MCC_ThrowStackOverflowError
    testq   %rax, %rax
    jnz     .L_win_sof_throw
    CompleteReturn
    Mark    windowsStackOverflowBodyEnd
    Reload  -8, r15, r14, r13, r12, rdi, rsi, rbx
    Return
.L_win_sof_throw:
    movq    %rax, %rcx
    Reload  -8, r15, r14, r13, r12, rdi, rsi, rbx
    DropFrame
    jmp     CJ_MCC_ThrowException
    EndProc

// =============================================================================
// 11. ExclusiveScope, ExecuteExclusiveCangjieStub, GetContextWin64, RestoreContextForEH
// =============================================================================

    Proc    ExclusiveScopeDebugInfo
    Push    rbp
    Alloc   64
    SetFrame 64
    SpillSeh 64, -8, -8, rbp, rbx, r12, r13, r14
    .seh_endprologue
    callq   CJ_CJThreadGetHandle
    testq   %rax, %rax
    jz      .L_debug_done
    movq    %rax, %rbx
    movq    LCJT_OFF_THREAD(%rax), %r12
    testq   %r12, %r12
    jz      .L_debug_done
    movq    %r12, %rcx
    callq   ExclusiveGetThreadContext
    testq   %rax, %rax
    jz      .L_debug_done
    movq    %rax, %r13
    movq    LX64_CTX_RSP(%r13), %r14
.L_debug_done:
    Reload  -8, rbx, r12, r13, r14
    Return
    EndProc

    Proc    CJ_MCC_ExclusiveScope
    Push    rbp
    Alloc   .LExclusiveScopeFrameSize
    SetFrame .LExclusiveScopeFrameSize
    SpillSeh .LExclusiveScopeFrameSize, -8, -8, rbp, r15, r14, r13, r12, rdi, rsi, rbx
    .seh_endprologue
    Mark    windowsExclusiveBodyStart
    movq    %rcx,  -72(%rbp)
    movq    %rdx, -152(%rbp)
    movq    %r15,  -64(%rbp)
    callq   CJ_CJThreadGetHandle
    testq   %rax, %rax
    jz      .L_exc_direct
    movq    %rax, -80(%rbp)
    movq    LCJT_OFF_THREAD(%rax), %r12
    testq   %r12, %r12
    jz      .L_exc_direct
    movq    %r12, -88(%rbp)
    movq    LTHR_OFF_PROCESSOR(%r12), %r11
    movq    %r11, -168(%rbp)

    movq    -72(%rbp), %rcx
    movq    -152(%rbp), %rdx
    movq    $0, %r8
    callq   MCC_NewExclusiveCJThread
    testq   %rax, %rax
    jz      .L_exc_cleanup
    movq    %rax, -160(%rbp)

    movq    %rbp, %rdx
    call    .L_exc_get_pc_win
.L_exc_get_pc_win:
    Mark    unwindPCForExclusiveStub
    popq    %rcx
    movq    %r15, %r8
    callq   MRT_SaveC2NContext
    movq    $0, %rcx
    callq   MRT_EnterSaferegion
    movq    %rax, -96(%rbp)
    movq    %rsp, -104(%rbp)

    movq    -80(%rbp), %rax
    leaq    LCJT_OFF_CONTEXT(%rax), %r14
    leaq    8(%rsp), %r11
    movq    %r11, LX64_CTX_RSP(%r14)
    movq    %rbp, LX64_CTX_RBP(%r14)
    movq    %rbx, LX64_CTX_RBX(%r14)
    movq    (%rsp), %r11
    movq    %r11, LX64_CTX_RIP(%r14)
    movq    %r12, LX64_CTX_R12(%r14)
    movq    %r13, LX64_CTX_R13(%r14)
    movq    -16(%rbp), %r11
    movq    %r11, LX64_CTX_R14(%r14)
    movq    -8(%rbp), %r11
    movq    %r11, LX64_CTX_R15(%r14)
    stmxcsr LX64_CTX_MXCSR(%r14)
    fnstcw  LX64_CTX_FPU_CW(%r14)

    movq    -80(%rbp), %rcx
    callq   IsExclusiveCJThread
    testl   %eax, %eax
    jnz     .L_exc_no_os_stack

    movq    -88(%rbp), %rcx
    callq   ExclusiveGetThreadContext
    testq   %rax, %rax
    jz      .L_exc_no_os_stack
    movq    %rax, %r15
    movq    LX64_CTX_RSP(%r15), %rax
    testq   %rax, %rax
    jz      .L_exc_no_os_stack

    movq    %rax, %rsp
    ldmxcsr LX64_CTX_MXCSR(%r15)
    fldcw   LX64_CTX_FPU_CW(%r15)
    subq    $128, %rsp
    andq    $-16, %rsp
    subq    $32, %rsp
    movq    -88(%rbp), %rcx
    movq    -160(%rbp), %rdx
    callq   ExclusiveExecutor
    movq    %rax, %r13
    movapd  %xmm0, -128(%rbp)
    movapd  %xmm1, -144(%rbp)
    movq    -104(%rbp), %rsp
    movq    -80(%rbp), %rcx
    movq    -88(%rbp), %rdx
    movq    -160(%rbp), %r8
    movq    -168(%rbp), %r9
    callq   ExclusiveRestore
    movq    %r13, -112(%rbp)
    jmp     .L_exc_continue

.L_exc_no_os_stack:
    movq    -88(%rbp), %rcx
    movq    -160(%rbp), %rdx
    subq    $32, %rsp
    callq   ExclusiveExecutor
    addq    $32, %rsp
    movq    %rax, -112(%rbp)
    movapd  %xmm0, -128(%rbp)
    movapd  %xmm1, -144(%rbp)
    movq    -80(%rbp), %rcx
    movq    -88(%rbp), %rdx
    movq    -160(%rbp), %r8
    movq    -168(%rbp), %r9
    subq    $32, %rsp
    callq   ExclusiveRestore
    addq    $32, %rsp

.L_exc_continue:
    movq    -96(%rbp), %rax
    cmpq    $0, %rax
    je      .L_exc_skip_leave
    callq   MRT_LeaveNative
    callq   MRT_GetThreadLocalData
    movq    %rax, %r13
    jmp     .L_exc_do_delete
.L_exc_skip_leave:
    movq    -64(%rbp), %r13
.L_exc_do_delete:
    movq    %r13, %rcx
    callq   MRT_DeleteC2NContext
    movq    -112(%rbp), %rax
    movapd  -128(%rbp), %xmm0
    movapd  -144(%rbp), %xmm1
    jmp     .L_exc_cleanup

.L_exc_direct:
    // Standalone carrier: pass TLS after the 32-byte Win64 home area.
    callq   MRT_GetThreadLocalData
    testq   %rax, %rax
    jz      .L_exc_cleanup
    movq    %rax, 32(%rsp)
    leaq    -128(%rbp), %rax       // 16-byte Unit scratch
    movq    %rax, -112(%rbp)
    leaq    -112(%rbp), %rcx       // sret slot
    xorl    %edx, %edx
    movq    -152(%rbp), %r8        // closureObj
    movq    -72(%rbp), %r9         // executeClosure
    callq   ExecuteExclusiveCangjieStub
    xorl    %eax, %eax

.L_exc_cleanup:
    movq    %rax, -112(%rbp)
    movapd  %xmm0, -128(%rbp)
    movapd  %xmm1, -144(%rbp)
    CompleteReturn
    Mark    windowsExclusiveBodyEnd
    movq    -112(%rbp), %rax
    movapd  -128(%rbp), %xmm0
    movapd  -144(%rbp), %xmm1
    Reload  -8, r15, r14, r13, r12, rdi, rsi, rbx
    Return
    EndProc

    Proc    ExecuteExclusiveCangjieStub
    Push    rbp
    Alloc   176
    SetFrame 176
    SpillSeh 176, -32, -8, rbp, r15, r14, r13, r12, rbx
    .seh_endprologue
    Spill   -72, rcx, r8, r9
    movq    48(%rbp), %rax
    movq    %rax, -96(%rbp)
    movq    %rax, %r15
    movq    %rbp, %rcx
    callq   MRT_SaveTopManagedContextToN2CStub
    movq    -88(%rbp), %r11
    movq    8(%r11), %r11
    movq    -72(%rbp), %rcx
    movq    -80(%rbp), %rdx
    callq   *%r11
    movq    %rax, -104(%rbp)
    movapd  %xmm0, -128(%rbp)
    movapd  %xmm1, -144(%rbp)
    Mark    unwindPCForExclusiveStubFull
    movq    %rbp, %rcx
    callq   MRT_RestoreTopManagedContextFromN2CStub
    movq    -104(%rbp), %rax
    movapd  -128(%rbp), %xmm0
    movapd  -144(%rbp), %xmm1
    Reload  -32, r15, r14, r13, r12, rbx
    Return
    EndProc

    Proc    GetContextWin64
    Push    rbp
    movq    %rsp, %rbp
    .seh_setframe %rbp, 0
    .seh_endprologue
    movq    8(%rbp), %rax
    movq    %rax, (%rcx)
    leaq    16(%rsp), %rax
    movq    %rax, (%rdx)
    popq    %rbp
    retq
    EndProc

// Win64 RestoreContextForEH: populates exact 240B `CalleeSavedRegisterContext`
// (`CalleeSavedRegisterContext.h:77-97`) at 32(%rsp) above 32B shadow space,
// calls `MRT_RestoreContext(&ctx)`, zeroes return regs, restores all Win64
// callee-saved GPRs + XMM6-XMM15 + RBP + RSP, and transfers to landing pad.
    Proc    RestoreContextForEH
    pushq   %rsp
    .seh_stackalloc 8
    Push    rbp
    Alloc   .LEHContextFrameSize
    .seh_endprologue

    callq   MRT_GetTopManagedPC
    movq    (.LEHContextFrameSize + 8)(%rsp), %r10
    movq    %rax, (.LEHContextFrameSize + 8)(%rsp)

    SpillAt 32, 8, rsp, rbx, rsi, rdi, r12, r13, r14, r15
    movq    $0,    (32 + 0x38)(%rsp)
    SpillXMM 6, 15, 96, 16, rsp, movdqu
    movq    %rbp,   (32 + 0xE0)(%rsp)
    movq    %r10,   (32 + 0xE8)(%rsp)

    leaq    32(%rsp), %rcx
    callq   MRT_RestoreContext

    movq    %rax, %r11
    xorq    %rax, %rax
    xorq    %rdx, %rdx
    xorps   %xmm0, %xmm0
    xorps   %xmm1, %xmm1

    ReloadAt 32, 8, rsp, rbx, rsi, rdi, r12, r13, r14, r15
    ReloadXMM 6, 15, 96, 16, rsp, movdqu
    movq    (32 + 0xE0)(%rsp), %rbp
    movq    (32 + 0xE8)(%rsp), %rsp
    jmpq    *%r11
    EndProc

// =============================================================================
// 12. Freestanding Package Lifecycle Return Stubs (`_CGP*`) & Struct `.ti` Placeholders
// =============================================================================

    .macro WinFreestandingPkgStub, symName
    Fn      \symName
    retq
    .endm

    .macro WinFreestandingPkgStubs, pkgLen, pkgName
    WinFreestandingPkgStub _CGP\pkgLen\pkgName\()iiHv
    WinFreestandingPkgStub _CGP\pkgLen\pkgName\()ilHv
    WinFreestandingPkgStub _CGP\pkgLen\pkgName\()ifHv
    .endm

    WinFreestandingPkgStubs 6, rt_obj
    WinFreestandingPkgStubs 6, rt_asm
    WinFreestandingPkgStubs 6, rt_sys
    WinFreestandingPkgStubs 6, rt_mem
    WinFreestandingPkgStubs 9, rt_loader
    WinFreestandingPkgStubs 6, rt_zgc
    WinFreestandingPkgStubs 8, rt_sched
    WinFreestandingPkgStubs 12, rt_zgc_cycle
    WinFreestandingPkgStubs 7, rt_sync
    WinFreestandingPkgStubs 5, rt_eh
    WinFreestandingPkgStubs 6, rt_api
    WinFreestandingPkgStubs 7, rt_diag
    WinFreestandingPkgStubs 6, rt_net

    .section .rdata,"dr"
    .macro WinFreestandingStructTiStub, symName
    .p2align 3
    .globl "\symName"
"\symName":
    .zero 96
    .endm

    WinFreestandingStructTiStub rt_obj:FramePrologueView.ti
    WinFreestandingStructTiStub rt_obj:GCTibSlotStream.ti
    WinFreestandingStructTiStub rt_obj:StackMapTableView.ti
    WinFreestandingStructTiStub rt_sched:ProcessorRunQueue.ti
    WinFreestandingStructTiStub rt_zgc:ZAllocBuffer.ti
    WinFreestandingStructTiStub rt_zgc:ZColorState.ti
    WinFreestandingStructTiStub rt_zgc:ZForwarding.ti
    WinFreestandingStructTiStub rt_zgc:ZGranuleMap.ti
    WinFreestandingStructTiStub rt_zgc:ZMarkStackEntry.ti
    WinFreestandingStructTiStub rt_zgc:ZPage.ti
    WinFreestandingStructTiStub rt_sched:WorkStealDeque.ti
    WinFreestandingStructTiStub rt_zgc_cycle:ZSlotIter.ti

// =============================================================================
// 13. Baseline-ISA Startup CPU Feature Gate (`_CGP_cjcj_cpu_gate`, Win64 ABI)
// =============================================================================
// Caller passes required feature bitmask in `%rcx`. Uses only baseline
// CPUID/XGETBV instructions and Win32 `GetStdHandle`/`WriteFile`/`ExitProcess`.

    .section .rdata,"dr"
    GateText .Lwin_gate_head, "cjcj: CPU feature check failed; missing:"
    GateText .Lwin_gate_sep, " "
    GateText .Lwin_gate_nl, "\n"
    GateText .Lwin_gate_sse3, "SSE3"
    GateText .Lwin_gate_ssse3, "SSSE3"
    GateText .Lwin_gate_sse41, "SSE4.1"
    GateText .Lwin_gate_sse42, "SSE4.2"
    GateText .Lwin_gate_popcnt, "POPCNT"
    GateText .Lwin_gate_cx16, "CX16"
    GateText .Lwin_gate_avx, "AVX"
    GateText .Lwin_gate_f16c, "F16C"
    GateText .Lwin_gate_fma, "FMA"
    GateText .Lwin_gate_osxsave, "OSXSAVE"
    GateText .Lwin_gate_bmi, "BMI"
    GateText .Lwin_gate_avx2, "AVX2"
    GateText .Lwin_gate_bmi2, "BMI2"
    GateText .Lwin_gate_avx512f, "AVX512F"
    GateText .Lwin_gate_avx512bw, "AVX512BW"
    GateText .Lwin_gate_avx512cd, "AVX512CD"
    GateText .Lwin_gate_avx512dq, "AVX512DQ"
    GateText .Lwin_gate_avx512vl, "AVX512VL"
    GateText .Lwin_gate_movbe, "MOVBE"

    .text
    .p2align 4, 0x90

// Helper: write (rcx=buf, edx=len) to stderr handle in %rsi.
// Caller stack frame already has 48B allocated (32B shadow + arg5 + written DWORD).
.Lwin_gate_write:
    .seh_proc .Lwin_gate_write
    Alloc   56
    .seh_endprologue
    movq    $0, 32(%rsp)              // lpOverlapped = NULL (5th arg)
    leaq    40(%rsp), %r9             // lpNumberOfBytesWritten
    movl    %edx, %r8d                // nNumberOfBytesToWrite
    movq    %rcx, %rdx                // lpBuffer
    movq    %rsi, %rcx                // hFile = STD_ERROR_HANDLE
    callq   WriteFile
    addq    $56, %rsp
    retq
    EndProc

.macro WIN_GATE_CHECK reqbit, reg, mask, name, name_end
    testq   $(1 << \reqbit), %r15
    jz      .Lwin_gate_skip\@
    testl   $\mask, \reg
    jnz     .Lwin_gate_skip\@
    testl   %r14d, %r14d
    jnz     .Lwin_gate_have_head\@
    movl    $-12, %ecx                // STD_ERROR_HANDLE = (DWORD)-12
    callq   GetStdHandle
    movq    %rax, %rsi
    leaq    .Lwin_gate_head(%rip), %rcx
    movl    $(.Lwin_gate_head_end - .Lwin_gate_head), %edx
    callq   .Lwin_gate_write
.Lwin_gate_have_head\@:
    leaq    .Lwin_gate_sep(%rip), %rcx
    movl    $(.Lwin_gate_sep_end - .Lwin_gate_sep), %edx
    callq   .Lwin_gate_write
    leaq    \name(%rip), %rcx
    movl    $(\name_end - \name), %edx
    callq   .Lwin_gate_write
    movl    $1, %r14d
.Lwin_gate_skip\@:
.endm

    Proc    _CGP_cjcj_cpu_gate
    Push    rbx, rsi, r12, r13, r14, r15
    Alloc   40
    .seh_endprologue

    testq   %rcx, %rcx
    jz      .Lwin_gate_ok
    movq    %rcx, %r15
    xorl    %r14d, %r14d
    xorq    %rsi, %rsi

    xorl    %eax, %eax
    xorl    %ecx, %ecx
    cpuid
    movl    %eax, %r11d
    xorl    %r12d, %r12d
    cmpl    $1, %r11d
    jb      .Lwin_gate_no_leaf1
    movl    $1, %eax
    xorl    %ecx, %ecx
    cpuid
    movl    %ecx, %r12d
.Lwin_gate_no_leaf1:
    xorl    %r13d, %r13d
    cmpl    $7, %r11d
    jb      .Lwin_gate_no_leaf7
    movl    $7, %eax
    xorl    %ecx, %ecx
    cpuid
    movl    %ebx, %r13d
.Lwin_gate_no_leaf7:
    movl    $0x80000000, %eax
    xorl    %ecx, %ecx
    cpuid
    cmpl    $0x80000001, %eax
    jb      .Lwin_gate_no_ext
    movl    $0x80000001, %eax
    xorl    %ecx, %ecx
    cpuid
.Lwin_gate_no_ext:
    btq     $63, %r15
    jnc     .Lwin_gate_no_forced
    andl    $~(1 << 16), %r13d
.Lwin_gate_no_forced:
    xorl    %r11d, %r11d
    testl   $((1 << 6) | (1 << 7) | (1 << 8) | (1 << 11) | (0x1f << 13)), %r15d
    jz      .Lwin_gate_no_xgetbv
    testl   $(1 << 27), %r12d
    jz      .Lwin_gate_no_xgetbv
    xorl    %ecx, %ecx
    xgetbv
    movl    %eax, %r11d
.Lwin_gate_no_xgetbv:
    testl   $6, %r11d
    jnz     .Lwin_gate_avx_ok
    andl    $~((1 << 28) | (1 << 29) | (1 << 12)), %r12d
    andl    $~(1 << 5), %r13d
.Lwin_gate_avx_ok:
    testl   $0xe6, %r11d
    jnz     .Lwin_gate_avx512_ok
    andl    $~((1 << 16) | (1 << 17) | (1 << 28) | (1 << 30) | (1 << 31)), %r13d
.Lwin_gate_avx512_ok:
    WIN_GATE_CHECK  0, %r12d, (1 << 0),  .Lwin_gate_sse3,     .Lwin_gate_sse3_end
    WIN_GATE_CHECK  1, %r12d, (1 << 9),  .Lwin_gate_ssse3,    .Lwin_gate_ssse3_end
    WIN_GATE_CHECK  2, %r12d, (1 << 19), .Lwin_gate_sse41,    .Lwin_gate_sse41_end
    WIN_GATE_CHECK  3, %r12d, (1 << 20), .Lwin_gate_sse42,    .Lwin_gate_sse42_end
    WIN_GATE_CHECK  4, %r12d, (1 << 23), .Lwin_gate_popcnt,   .Lwin_gate_popcnt_end
    WIN_GATE_CHECK  5, %r12d, (1 << 13), .Lwin_gate_cx16,     .Lwin_gate_cx16_end
    WIN_GATE_CHECK  6, %r12d, (1 << 28), .Lwin_gate_avx,      .Lwin_gate_avx_end
    WIN_GATE_CHECK  7, %r12d, (1 << 29), .Lwin_gate_f16c,     .Lwin_gate_f16c_end
    WIN_GATE_CHECK  8, %r12d, (1 << 12), .Lwin_gate_fma,      .Lwin_gate_fma_end
    WIN_GATE_CHECK  9, %r12d, (1 << 27), .Lwin_gate_osxsave,  .Lwin_gate_osxsave_end
    WIN_GATE_CHECK 10, %r13d, (1 << 3),  .Lwin_gate_bmi,      .Lwin_gate_bmi_end
    WIN_GATE_CHECK 11, %r13d, (1 << 5),  .Lwin_gate_avx2,     .Lwin_gate_avx2_end
    WIN_GATE_CHECK 12, %r13d, (1 << 8),  .Lwin_gate_bmi2,     .Lwin_gate_bmi2_end
    WIN_GATE_CHECK 13, %r13d, (1 << 16), .Lwin_gate_avx512f,  .Lwin_gate_avx512f_end
    WIN_GATE_CHECK 14, %r13d, (1 << 30), .Lwin_gate_avx512bw, .Lwin_gate_avx512bw_end
    WIN_GATE_CHECK 15, %r13d, (1 << 28), .Lwin_gate_avx512cd, .Lwin_gate_avx512cd_end
    WIN_GATE_CHECK 16, %r13d, (1 << 17), .Lwin_gate_avx512dq, .Lwin_gate_avx512dq_end
    WIN_GATE_CHECK 17, %r13d, (1 << 31), .Lwin_gate_avx512vl, .Lwin_gate_avx512vl_end
    WIN_GATE_CHECK 18, %r12d, (1 << 22), .Lwin_gate_movbe,    .Lwin_gate_movbe_end
    testl   %r14d, %r14d
    jz      .Lwin_gate_ok
    leaq    .Lwin_gate_nl(%rip), %rcx
    movl    $(.Lwin_gate_nl_end - .Lwin_gate_nl), %edx
    callq   .Lwin_gate_write
    movl    $1, %ecx
    callq   ExitProcess
.Lwin_gate_ok:
    addq    $40, %rsp
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %rsi
    popq    %rbx
    retq
    EndProc

// No CRT initialization or loader-lock work. InitCJRuntime owns startup.
    .text
    .globl cjcj_dll_entry
cjcj_dll_entry:
    movl $1, %eax
    retq
"#, options(att_syntax))
