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
//   - `packages/rt_asm/src/asm/x86_64.cj` (L0a substrate, CJThread switch)
//   - `packages/rt_asm/src/asm/cpu_gate_x86_64.cj` (Win64 `_CGP_cjcj_cpu_gate`)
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
.macro Export name
    .def \name
    .scl 2
    .type 32
    .endef
    .globl \name
.endm
.macro FnU name
    Export \name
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
.macro Pop regs:vararg
    .irp r, \regs
    popq    %\r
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
// Frame addressed by %rbp from its top, with the given registers saved downwards from off.
.macro CalleeFrame frame, off, regs:vararg
    Push rbp
    Alloc \frame
    SetFrame \frame
    SpillSeh \frame, \off, -8, rbp, \regs
    .seh_endprologue
.endm
.macro DropFrame
    leaq    0(%rbp), %rsp
    popq    %rbp
.endm
.macro LoadTls
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
.endm
.macro Return
    DropFrame
    retq
.endm
    // Reload the TLS pointer, which may change across a managed transition.
.macro RefreshTls
    LoadTls
    movq    %rax, %rcx
    callq   MRT_DeleteC2NContext
.endm
.macro CompleteReturn
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
.endm

// CJThreadContext byte offsets come from 00_context.cj and sched_layout.cj.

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
g_cj_win_syscall_hook:  .quad 0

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
    SpillAt LX64_CTX_RSP, 8, \c, r11, rbp, rbx
    movq    (%rsp), %r11
    SpillAt LX64_CTX_RIP, 8, \c, r11, r12, r13, r14, r15
    stmxcsr LX64_CTX_MXCSR(%\c)
    fnstcw  LX64_CTX_FPU_CW(%\c)
    SpillAt LX64_CTX_RDI, 8, \c, rdi, rsi
    SpillXMM 6, 15, LX64_CTX_XMM6, 16, \c, movdqu
    movq    %gs:0x10, %r11
    movq    %r11, LX64_CTX_GS_STACK_LOW(%\c)
    movq    %gs:0x08, %r11
    movq    %r11, LX64_CTX_GS_STACK_HIGH(%\c)
    movq    %gs:0x1478, %r11
    movq    %r11, LX64_CTX_GS_STACK_DEALLOC(%\c)
.endm

.macro WinCjCtxResume c
    ReloadAt LX64_CTX_RSP, 8, \c, rsp, rbp, rbx, r11, r12, r13, r14, r15
    ldmxcsr LX64_CTX_MXCSR(%\c)
    fldcw   LX64_CTX_FPU_CW(%\c)
    movq    LX64_CTX_RDI(%\c), %rdi
    movq    LX64_CTX_RSI(%\c), %rsi
    ReloadXMM 6, 15, LX64_CTX_XMM6, 16, \c, movdqu
    movq    LX64_CTX_GS_STACK_LOW(%\c), %r10
    movq    %r10, %gs:0x10
    movq    LX64_CTX_GS_STACK_HIGH(%\c), %r10
    movq    %r10, %gs:0x08
    movq    LX64_CTX_GS_STACK_DEALLOC(%\c), %r10
    movq    %r10, %gs:0x1478
    jmpq    *%r11
.endm

.macro WinCjRebind cur, dst, thr, gslot
    movq    $0, LCJT_OFF_THREAD(\cur)
    movq    \thr, LCJT_OFF_THREAD(\dst)
    movq    \dst, LTHR_OFF_CJTHREAD(\thr)
    movq    \dst, (\gslot)
.endm

.macro WinCjToThread0 cur
    movq    LCJT_OFF_THREAD(%\cur), %r8
    movq    LTHR_OFF_CJTHREAD0(%r8), %r10
    WinCjRebind %\cur, %r10, %r8, %rdx
    leaq    LCJT_OFF_CONTEXT(%r10), %r8
    movq    LX64_CTX_RSP(%r8), %rsp
    ldmxcsr LX64_CTX_MXCSR(%r8)
    fldcw   LX64_CTX_FPU_CW(%r8)
    jmpq    *%r9
.endm

    FnU CJThreadMcall
    movq    %rcx, %r9
    movq    (%rdx), %rcx
    leaq    LCJT_OFF_CONTEXT(%rcx), %r8
    WinCjCtxSave r8
    WinCjToThread0 rcx

    FnU     CJThreadMcallNosave
    movq    %rcx, %r9
    movq    (%rdx), %rcx
    WinCjToThread0 rcx

    FnU     CJThreadExecute
    movq    (%rdx), %r8
    movq    LCJT_OFF_THREAD(%r8), %r9
    WinCjRebind %r8, %rcx, %r9, %rdx
    leaq    LCJT_OFF_CONTEXT(%rcx), %r9
    WinCjCtxResume r9

    FnU     CJThreadContextInit
    movq    %rdx, LX64_CTX_RIP(%rcx)
    movq    $0, LX64_CTX_RBP(%rcx)
    subq    $0x28, %r8
    movq    $0, (%r8)
    movq    %r8, LX64_CTX_RSP(%rcx)
    stmxcsr LX64_CTX_MXCSR(%rcx)
    fnstcw  LX64_CTX_FPU_CW(%rcx)
    retq

    FnOpU   CJThreadContextGet, WinCjCtxSave rcx

    FnU     CJThreadContextSet
    WinCjCtxResume rcx

// =============================================================================
// 3. Stack-Pivot Trampoline (`cj_stack_pivot_call`, `cj_call_on_system_stack`)
// =============================================================================

    Export cj_stack_pivot_call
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

    Export cj_safepoint_poll_trampoline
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
// 5. Hardware TLS (TEB `%gs:0x30`), SP/FP Probes, Pause, Cycle Counter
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

// The TLS variant switches the pinned register and exposes an exact return PC.
    Export cj_call_fn3_with_tls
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

// =============================================================================
// 8. Irreducible Win64 Runtime Stubs (`C2N`, `N2C`, `I2N`, `ApplyCangjieMethod`)
// =============================================================================

// Copy the caller's stack arguments, then reserve the 32-byte home area.
.macro CopyStackArgs tag
    movq    16(%rbp), %rbx
    movq    24(%rbp), %r12
    movq    %rbp, %r14
    addq    $32, %r14
    addq    %rbx, %r14
    movq    %rbp, %r13
    addq    $64, %r13
    CopyArgs \tag
    .irp r, r15, r15, r15, r15
    pushq   %\r
    .endr
.endm
.macro LeaveC2N size=.LC2NStubFrameSize
    ReloadXMM 6, 15, -176
    leaq    (\size - 56)(%rsi), %rsp
    Pop rbx, rsi, rdi, r12, r13, r14, r15
.endm
// The three extra %rbp slots stand in for the pushed stub arguments and home area.
.macro EnterN2C xmmop
    Push rbp, rbp, rbp, rbp, rsi
    leaq    32(%rsp), %rbp
    Alloc .LN2CStubFrameSize-32
    movq    %rsp, %rsi
    .seh_setframe %rsi, 0
    movq    -32(%rbp), %r11
    movq    %r11, -112(%rbp)
    SpillSeh .LN2CStubFrameSize, -72, -8, rbp, r15, r14, r13, r12, rdi
    SpillSeh .LN2CStubFrameSize, -120, -8, rbp, rbx
    Spill -128, rcx, rdx, r8, r9, rax
    SpillXMM 0, 3, -176, -16, rbp, \xmmop
    SpillXmmSeh 6, 15, .LN2CStubFrameSize, -240, -16, rbp, movapd
    .seh_endprologue
.endm
.macro LeaveN2C size=.LN2CStubFrameSize
    Reload -72, r15, r14, r13, r12, rdi
    movq    -120(%rbp), %rbx
    ReloadXMM 6, 15, -240
    leaq    (\size - 32)(%rsi), %rsp
    Pop rsi, rcx, rcx, rcx, rbp
.endm

    Proc CJ_MCC_C2NStub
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

    CopyStackArgs c2n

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
    LeaveC2N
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
    LeaveC2N
    addq    $16, %rsp
    popq    %rbp
    jmp     CJ_MCC_ThrowException
    EndProc

    Proc    CJ_MCC_N2CStub
    EnterN2C movapd

    callq   MRT_NewForeignCJThread
    movb    %al, -60(%rbp)
    callq   MRT_LeaveSaferegion
    movb    %al, -64(%rbp)
    movq    %rbp, %rcx
    callq   MRT_SaveTopManagedContextToN2CStub

    CopyStackArgs n2c

    LoadTls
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
    LeaveN2C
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
    LoadTls
    ReloadAt 32, 8, rsp, rcx, rdx, r8, r9
    callq   *%r9

    leaq    -8(%rbp), %rsp
    popq    %r15
    popq    %rbp
    retq
    EndProc

    Export ApplyCangjieMethodStub
    .globl ApplyCangjieMethodStubFloat32
    .globl ApplyCangjieMethodStubFloat64
    .p2align 4, 0x90
ApplyCangjieMethodStub:
ApplyCangjieMethodStubFloat32:
ApplyCangjieMethodStubFloat64:
    .seh_proc ApplyCangjieMethodStub
    EnterN2C movq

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
    Pop r12, r12, r12, r12

    movq    %rax,  -128(%rbp)
    movapd  %xmm0, -176(%rbp)
    movq    -128(%rbp), %rax
    movapd  -176(%rbp), %xmm0
    LeaveN2C
    retq
    EndProc

// =============================================================================
// 9. CalleeSavedRegistersStub / LocalRegionStub (C2R Boundary Stubs)
// =============================================================================

    .macro CalleeSavedStub, funcName, funcNameStub, allocation, frame, more
    Proc    \funcNameStub
    CalleeFrame \frame, -8, r15, r14, r13, r12, rdi, rsi, rbx
    .if \more
    movq    0x30(%rbp), %rax
    movq    %rax, -80(%rbp)
    .endif
    callq   \funcName
    movq    %rax, -64(%rbp)
    LoadTls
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

.macro C2RStubs allocation, names:vararg
    .irp name, \names
    CalleeSavedRegistersStub MCC_\name, CJ_MCC_\name, \allocation
    .endr
.endm
.macro LocalRegionStub, funcName, funcNameStub
    Proc    \funcNameStub
    CalleeFrame .LCalleeSavedRegistersStubFrameSize, -8, r15, r14, r13, r12, rdi, rsi, rbx
    movq    %rbp, %rcx
    callq   MRT_GetStubCallerFrameAddress
    movq    %rax, %rcx
    callq   \funcName
    LoadTls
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
    C2RStubs 0, OnFinalizerCreated, ReferenceInvokeFinalize, ReferenceWaitPending, PackageInitBegin
    C2RStubs 0, PackageInitComplete, PackageInitFail, PackageInitAbort
    C2RStubs 1, NewObject, NewWeakRefObject, NewObjArray, NewArray, NewArray8, NewArray16, NewArray32
    C2RStubs 1, NewArray64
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
    C2RStubs 0, MutexLock, MutexLockSlowPath, MonitorWait, MultiConditionMonitorWait
    CalleeSavedRegistersStub MRT_Sleep CJ_MRT_Sleep
    CalleeSavedRegistersStub MRT_ThreadWait CJ_MRT_ThreadWait
    CalleeSavedRegistersStub MRT_ThreadResumeAndWait CJ_MRT_ThreadResumeAndWait
    CalleeSavedRegistersStub MRT_ThreadReady CJ_MRT_ThreadReady
    CalleeSavedRegistersStub MCC_NewPinnedObject CJ_MCC_NewPinnedObject 1
    C2RStubs 0, NewCJThread, NewCJThreadNoReturn, ApplyCJInstanceMethod, ApplyCJStaticMethod
    C2RStubs 0, ApplyCJGenericInstanceMethod, ApplyCJGenericStaticMethod, GetMethodAnnotations
    C2RStubs 0, GetInstanceFieldAnnotations, GetStaticFieldAnnotations, GetParameterAnnotations
    C2RStubs 0, GetTypeInfoAnnotations, GetInstanceFieldValue, GetStaticFieldValue
    CalleeSavedRegistersStub MCC_NewArrayGeneric CJ_MCC_NewArrayGeneric 1
    CalleeSavedRegistersStub MCC_NewAndInitEnumTupleObject CJ_MCC_NewAndInitEnumTupleObject 1
    C2RStubs 0, GetAssociatedValues, DumpCJHeapData
    LocalRegionStub MCC_StartLocalRegion CJ_MCC_StartLocalRegion
    LocalRegionStub MCC_EndLocalRegion CJ_MCC_EndLocalRegion
    C2RStubs 0, NewLocalObject, NewLocalFinalizer, NewLocalArray, NewLocalObjArray, NewLocalArray8
    C2RStubs 0, NewLocalArray16, NewLocalArray32, NewLocalArray64, NewLocalGenericObject
    C2RStubs 0, NewLocalGenericArray, NewLocalWeakRefObject, AddLocalFinalizer, RemoveLocalFinalizer
    C2RStubs 0, LoadPackage, GetSubPackages, StartCpuProfiling, StopCpuProfiling, SetReferenceMethods
    CalleeSavedRegistersStub MRT_PreInitializePackage CJ_MRT_PreInitializePackage
    Mark    unwindPCForC2RStubEnd

// =============================================================================
// 10. HandleSafepoint, HandleReturnSafepoint, StackGrowStub, ThrowStackOverflowError
// =============================================================================

// Save every register below %rbp. The unwinder reads the nonvolatile ones from SEH.
.macro EnterAllRegs frame
    Push rbp
    movq    %rsp, %rbp
    Alloc \frame
    movq    %rax, -8(%rbp)
    SpillSeh \frame, -16, -8, rbp, rbx
    movq    %rcx, -24(%rbp)
    movq    %rdx, -32(%rbp)
    SpillSeh \frame, -40, -8, rbp, rdi, rsi
    Spill -56, r8, r9, r10, r11
    SpillSeh \frame, -88, -8, rbp, r12, r13, r14, r15
    SpillXMM 0, 5, -128
    SpillXmmSeh 6, 15, \frame, -224, -16, rbp, movapd
    .seh_endprologue
.endm
.macro LeaveAllRegs frame
    Reload -8, rax, rbx, rcx, rdx, rdi, rsi, r8, r9, r10, r11, r12, r13, r14
    ReloadXMM 0, 15, -128
    addq    $\frame, %rsp
    popq    %rbp
.endm
.macro SafepointStub name, handler, pc, body, frame
    Proc    \name
    EnterAllRegs \frame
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
    LeaveAllRegs \frame
    retq
    EndProc
.endm
    SafepointStub CJ_MCC_HandleSafepoint, HandleSafepoint, unwindPCForSafepointHandlerStub, windowsSafepointBody, .LSafepointStubFrameSize

    SafepointStub CJ_MCC_HandleReturnSafepoint, HandleReturnSafepoint, unwindPCForReturnSafepointHandlerStub, windowsReturnSafepointBody, .LReturnSafepointStubFrameSize

    Proc    CJ_MCC_StackGrowStub
    EnterAllRegs .LStackGrowStubFrame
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
    LeaveAllRegs .LStackGrowStubFrame
    retq
.Lwin_stack_grow_overflow:
    callq   rtCarrierTls
    movq    %rax, %r15
    movq    %rax, %rcx
    callq   rtDeleteC2N
    callq   _CN5rt_eh25ehTakeStackOverflowObjectHv
    movq    %rax, -24(%rbp)
    LeaveAllRegs .LStackGrowStubFrame
    jmp     CJ_MCC_ThrowException
    EndProc

    Proc    CJ_MCC_ThrowStackOverflowError
    CalleeFrame 96, -8, r15, r14, r13, r12, rdi, rsi, rbx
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
    CalleeFrame 64, -8, rbx, r12, r13, r14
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
    CalleeFrame .LExclusiveScopeFrameSize, -8, r15, r14, r13, r12, rdi, rsi, rbx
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
    SpillAt LX64_CTX_RSP, 8, r14, r11, rbp, rbx
    movq    (%rsp), %r11
    movq    %r11, LX64_CTX_RIP(%r14)
    SpillAt LX64_CTX_R12, 8, r14, r12, r13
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
    CalleeFrame 176, -32, r15, r14, r13, r12, rbx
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
// 13. Baseline-ISA Startup CPU Feature Gate (`_CGP_cjcj_cpu_gate`, Win64 ABI)
// =============================================================================
// Caller passes required feature bitmask in `%rcx`. Uses only baseline
// CPUID/XGETBV instructions and Win32 `GetStdHandle`/`WriteFile`/`ExitProcess`.

    GateStrings "cjcj: CPU feature check failed; missing:"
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

// Write the string from label to label_end to standard error.
.macro GateWrite label
    leaq    \label(%rip), %rcx
    movl    $(\label\()_end - \label), %edx
    callq   .Lwin_gate_write
.endm
.macro GateOpen handle
    movl    $\handle, %ecx
    callq   GetStdHandle
    movq    %rax, %rsi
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

    GateProbe r15
    testl   %r14d, %r14d
    jz      .Lwin_gate_ok
    GateWrite .Lgate_nl
    movl    $1, %ecx
    callq   ExitProcess
.Lwin_gate_ok:
    addq    $40, %rsp
    Pop r15, r14, r13, r12, rsi, rbx
    retq
    EndProc

// No CRT initialization or loader-lock work. InitCJRuntime owns startup.
    .text
    .globl cjcj_dll_entry
cjcj_dll_entry:
    movl $1, %eax
    retq
"#, options(att_syntax))
