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

    .def cj_win_set_syscall_hook
    .scl 2
    .type 32
    .endef
    .globl cj_win_set_syscall_hook
cj_win_set_syscall_hook:
    movq    %rcx, g_cj_win_syscall_hook(%rip)
    retq

    .def cj_sys_syscall6
    .scl 2
    .type 32
    .endef
    .globl cj_sys_syscall6
cj_sys_syscall6:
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
    .seh_endproc

    .def cj_ctx_init
    .scl 2
    .type 32
    .endef
    .globl cj_ctx_init
cj_ctx_init:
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

    .def cj_ctx_swap
    .scl 2
    .type 32
    .endef
    .globl cj_ctx_swap
cj_ctx_swap:
    leaq    8(%rsp), %rax
    movq    %rax, 0x00(%rcx)
    movq    %rbp, 0x08(%rcx)
    movq    %rbx, 0x10(%rcx)
    movq    %rsi, 0x18(%rcx)
    movq    %rdi, 0x20(%rcx)
    movq    %r12, 0x28(%rcx)
    movq    %r13, 0x30(%rcx)
    movq    %r14, 0x38(%rcx)
    movq    %r15, 0x40(%rcx)
    movq    (%rsp), %rax
    movq    %rax, 0x48(%rcx)
    stmxcsr 0x50(%rcx)
    fnstcw  0x54(%rcx)
    movdqu  %xmm6,  0x58(%rcx)
    movdqu %xmm7,  0x68(%rcx)
    movdqu  %xmm8,  0x78(%rcx)
    movdqu %xmm9,  0x88(%rcx)
    movdqu  %xmm10, 0x98(%rcx)
    movdqu %xmm11, 0xa8(%rcx)
    movdqu  %xmm12, 0xb8(%rcx)
    movdqu %xmm13, 0xc8(%rcx)
    movdqu  %xmm14, 0xd8(%rcx)
    movdqu %xmm15, 0xe8(%rcx)
    movq    0x00(%rdx), %rsp
    movq    0x08(%rdx), %rbp
    movq    0x10(%rdx), %rbx
    movq    0x18(%rdx), %rsi
    movq    0x20(%rdx), %rdi
    movq    0x28(%rdx), %r12
    movq    0x30(%rdx), %r13
    movq    0x38(%rdx), %r14
    movq    0x40(%rdx), %r15
    ldmxcsr 0x50(%rdx)
    fldcw   0x54(%rdx)
    movdqu  0x58(%rdx), %xmm6
    movdqu 0x68(%rdx), %xmm7
    movdqu  0x78(%rdx), %xmm8
    movdqu 0x88(%rdx), %xmm9
    movdqu  0x98(%rdx), %xmm10
    movdqu 0xa8(%rdx), %xmm11
    movdqu  0xb8(%rdx), %xmm12
    movdqu 0xc8(%rdx), %xmm13
    movdqu  0xd8(%rdx), %xmm14
    movdqu 0xe8(%rdx), %xmm15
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

    .def CJThreadMcall
    .scl 2
    .type 32
    .endef
    .globl CJThreadMcall
CJThreadMcall:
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

    .def CJThreadMcallNosave
    .scl 2
    .type 32
    .endef
    .globl CJThreadMcallNosave
CJThreadMcallNosave:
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

    .def CJThreadExecute
    .scl 2
    .type 32
    .endef
    .globl CJThreadExecute
CJThreadExecute:
    movq    (%rdx), %r8
    movq    LCJT_OFF_THREAD(%r8), %r9
    WinCjRebind %r8, %rcx, %r9, %rdx
    leaq    LCJT_OFF_CONTEXT(%rcx), %r9
    WinCjCtxResume %r9

    .def CJThreadContextInit
    .scl 2
    .type 32
    .endef
    .globl CJThreadContextInit
CJThreadContextInit:
    movq    %rdx, LX64_CTX_RIP(%rcx)
    movq    $0, LX64_CTX_RBP(%rcx)
    subq    $0x28, %r8
    movq    $0, (%r8)
    movq    %r8, LX64_CTX_RSP(%rcx)
    stmxcsr LX64_CTX_MXCSR(%rcx)
    fnstcw  LX64_CTX_FPU_CW(%rcx)
    retq

    .def CJThreadContextGet
    .scl 2
    .type 32
    .endef
    .globl CJThreadContextGet
CJThreadContextGet:
    WinCjCtxSave %rcx
    retq

    .def CJThreadContextSet
    .scl 2
    .type 32
    .endef
    .globl CJThreadContextSet
CJThreadContextSet:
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
    pushq   %rbp
    .seh_pushreg %rbp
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
    .seh_endproc

cj_call_on_system_stack:
    jmp     cj_stack_pivot_call

// =============================================================================
// 4. Safepoint Poll Trampoline (`cj_set_safepoint_handler`, `cj_safepoint_poll_trampoline`)
// =============================================================================

    .def cj_set_safepoint_handler
    .scl 2
    .type 32
    .endef
    .globl cj_set_safepoint_handler
cj_set_safepoint_handler:
    movq    %rcx, g_cj_safepoint_handler(%rip)
    retq

    .def cj_safepoint_poll_trampoline
    .scl 2
    .type 32
    .endef
    .globl cj_safepoint_poll_trampoline
    .globl cj_safepoint_stub_entry
cj_safepoint_poll_trampoline:
cj_safepoint_stub_entry:
    .seh_proc cj_safepoint_poll_trampoline
    pushq   %rbp
    .seh_pushreg %rbp
    movq    %rsp, %rbp
    leaq    -416(%rsp), %rsp
    .seh_stackalloc 416
    // Layout: [0..31](%rsp) = 32B Win64 shadow space, [32..415](%rsp) = 384B CjSafepointFrameX64.
    movq    %rbx,   40(%rsp)
    .seh_savereg %rbx,   40
    movq    %rdi,   64(%rsp)
    .seh_savereg %rdi,   64
    movq    %rsi,   72(%rsp)
    .seh_savereg %rsi,   72
    movq    %r12,  120(%rsp)
    .seh_savereg %r12,  120
    movq    %r13,  128(%rsp)
    .seh_savereg %r13,  128
    movq    %r14,  136(%rsp)
    .seh_savereg %r14,  136
    movq    %r15,  144(%rsp)
    .seh_savereg %r15,  144
    movdqu  %xmm6,  256(%rsp)
    .seh_savexmm %xmm6,  256
    movdqu  %xmm7,  272(%rsp)
    .seh_savexmm %xmm7,  272
    movdqu  %xmm8,  288(%rsp)
    .seh_savexmm %xmm8,  288
    movdqu  %xmm9,  304(%rsp)
    .seh_savexmm %xmm9,  304
    movdqu  %xmm10, 320(%rsp)
    .seh_savexmm %xmm10, 320
    movdqu  %xmm11, 336(%rsp)
    .seh_savexmm %xmm11, 336
    movdqu  %xmm12, 352(%rsp)
    .seh_savexmm %xmm12, 352
    movdqu  %xmm13, 368(%rsp)
    .seh_savexmm %xmm13, 368
    movdqu  %xmm14, 384(%rsp)
    .seh_savexmm %xmm14, 384
    movdqu  %xmm15, 400(%rsp)
    .seh_savexmm %xmm15, 400
    .seh_endprologue
    movq    %rax,   32(%rsp)
    movq %rcx,  48(%rsp)
    movq %rdx,  56(%rsp)
    movq    %rbp,   80(%rsp)
    movq %r8,   88(%rsp)
    movq %r9,   96(%rsp)
    movq    %r10,  104(%rsp)
    movq %r11, 112(%rsp)
    pushfq
    popq %rax
    movq %rax, 152(%rsp)
    movdqu  %xmm0, 160(%rsp)
    movdqu %xmm1, 176(%rsp)
    movdqu %xmm2, 192(%rsp)
    movdqu  %xmm3, 208(%rsp)
    movdqu %xmm4, 224(%rsp)
    movdqu %xmm5, 240(%rsp)
    movq    g_cj_safepoint_handler(%rip), %rax
    testq   %rax, %rax
    jz      1f
    leaq    32(%rsp), %rcx
    movq    %r15, %rdx
    callq   *%rax
1:
    movdqu  160(%rsp), %xmm0
    movdqu 176(%rsp), %xmm1
    movdqu 192(%rsp), %xmm2
    movdqu 208(%rsp), %xmm3
    movdqu  224(%rsp), %xmm4
    movdqu 240(%rsp), %xmm5
    movdqu 256(%rsp), %xmm6
    movdqu 272(%rsp), %xmm7
    movdqu  288(%rsp), %xmm8
    movdqu 304(%rsp), %xmm9
    movdqu 320(%rsp), %xmm10
    movdqu 336(%rsp), %xmm11
    movdqu  352(%rsp), %xmm12
    movdqu 368(%rsp), %xmm13
    movdqu 384(%rsp), %xmm14
    movdqu 400(%rsp), %xmm15
    movq    152(%rsp), %rax
    pushq %rax
    popfq
    movq     32(%rsp), %rax
    movq  40(%rsp), %rbx
    movq  48(%rsp), %rcx
    movq  56(%rsp), %rdx
    movq     64(%rsp), %rdi
    movq  72(%rsp), %rsi
    movq  88(%rsp), %r8
    movq  96(%rsp), %r9
    movq    104(%rsp), %r10
    movq 112(%rsp), %r11
    movq 120(%rsp), %r12
    movq 128(%rsp), %r13
    movq    136(%rsp), %r14
    movq 144(%rsp), %r15
    leaq    416(%rsp), %rsp
    popq    %rbp
    retq
    .seh_endproc

// =============================================================================
// 5. Hardware TLS (TEB `%gs:0x30`), SP/FP Probes, Pause, Cycle Counter & BSS Root Slots
// =============================================================================

    .def cj_read_sp
    .scl 2
    .type 32
    .endef
    .globl cj_read_sp
cj_read_sp:         leaq 8(%rsp), %rax
    retq

    .def cj_read_fp
    .scl 2
    .type 32
    .endef
    .globl cj_read_fp
cj_read_fp:         movq %rbp, %rax
    retq

    .def cj_tls_base
    .scl 2
    .type 32
    .endef
    .globl cj_tls_base
cj_tls_base:        movq %gs:0x30, %rax
    retq

    .def cj_get_managed_tls
    .scl 2
    .type 32
    .endef
    .globl cj_get_managed_tls
cj_get_managed_tls: movq %r15, %rax
    retq

    .def cj_cpu_pause
    .scl 2
    .type 32
    .endef
    .globl cj_cpu_pause
cj_cpu_pause:       pause
    retq

    .def cj_cpu_ticks
    .scl 2
    .type 32
    .endef
    .globl cj_cpu_ticks
cj_cpu_ticks:       rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    retq

    .def cj_rt_root_slot
    .scl 2
    .type 32
    .endef
    .globl cj_rt_root_slot
cj_rt_root_slot:    andq $7, %rcx
    leaq cj_rt_root_slots_bss(%rip), %rax
    leaq (%rax,%rcx,8), %rax
    retq

// =============================================================================
// 6. Hardware Lock-Free Atomics (Win64 ABI: ptr=%rcx, val/exp=%rdx, order/des=%r8)
// =============================================================================

    .def cj_atomic_load_u32
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_load_u32
cj_atomic_load_u32:      movl (%rcx), %eax
    retq

    .def cj_atomic_store_u32
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_store_u32
cj_atomic_store_u32:     cmpl $5, %r8d
    je 1f
    movl %edx, (%rcx)
    retq
1:                       xchgl %edx, (%rcx)
    retq

    .def cj_atomic_cas_u32
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_cas_u32
cj_atomic_cas_u32:       movl %edx, %eax
    lock cmpxchgl %r8d, (%rcx)
    retq

    .def cj_atomic_xchg_u32
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_xchg_u32
cj_atomic_xchg_u32:      movl %edx, %eax
    xchgl %eax, (%rcx)
    retq

    .def cj_atomic_fetch_add_u32
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fetch_add_u32
cj_atomic_fetch_add_u32: movl %edx, %eax
    lock xaddl %eax, (%rcx)
    retq

    .def cj_atomic_fetch_or_u32
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fetch_or_u32
cj_atomic_fetch_or_u32:  movl (%rcx), %eax
1:                       movl %eax, %r9d
    orl %edx, %r9d
    lock cmpxchgl %r9d, (%rcx)
    jnz 1b
    retq

    .def cj_atomic_fetch_and_u32
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fetch_and_u32
cj_atomic_fetch_and_u32: movl (%rcx), %eax
1:                       movl %eax, %r9d
    andl %edx, %r9d
    lock cmpxchgl %r9d, (%rcx)
    jnz 1b
    retq

    .def cj_atomic_load_u64
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_load_u64
cj_atomic_load_u64:      movq (%rcx), %rax
    retq

    .def cj_atomic_store_u64
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_store_u64
cj_atomic_store_u64:     cmpl $5, %r8d
    je 1f
    movq %rdx, (%rcx)
    retq
1:                       xchgq %rdx, (%rcx)
    retq

    .def cj_atomic_cas_u64
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_cas_u64
cj_atomic_cas_u64:       movq %rdx, %rax
    lock cmpxchgq %r8, (%rcx)
    retq

    .def cj_atomic_xchg_u64
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_xchg_u64
cj_atomic_xchg_u64:      movq %rdx, %rax
    xchgq %rax, (%rcx)
    retq

    .def cj_atomic_fetch_add_u64
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fetch_add_u64
cj_atomic_fetch_add_u64: movq %rdx, %rax
    lock xaddq %rax, (%rcx)
    retq

    .def cj_atomic_fetch_or_u64
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fetch_or_u64
cj_atomic_fetch_or_u64:  movq (%rcx), %rax
1:                       movq %rax, %r9
    orq %rdx, %r9
    lock cmpxchgq %r9, (%rcx)
    jnz 1b
    retq

    .def cj_atomic_fetch_and_u64
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fetch_and_u64
cj_atomic_fetch_and_u64: movq (%rcx), %rax
1:                       movq %rax, %r9
    andq %rdx, %r9
    lock cmpxchgq %r9, (%rcx)
    jnz 1b
    retq

    .def cj_atomic_fence_acq
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fence_acq
    .globl cj_atomic_fence_rel
cj_atomic_fence_acq:
cj_atomic_fence_rel:     retq

    .def cj_atomic_fence_seqcst
    .scl 2
    .type 32
    .endef
    .globl cj_atomic_fence_seqcst
cj_atomic_fence_seqcst:  mfence
    retq

// Internal C11-style acquire/release atomic helpers (`rt_obj/object_header.cj`, Win64 ABI)
    .def __atomic_load_2
    .scl 2
    .type 32
    .endef
    .globl __atomic_load_2
__atomic_load_2:         movzwl (%rcx), %eax
    retq

    .def __atomic_load_4
    .scl 2
    .type 32
    .endef
    .globl __atomic_load_4
__atomic_load_4:         movl (%rcx), %eax
    retq

    .def __atomic_load_8
    .scl 2
    .type 32
    .endef
    .globl __atomic_load_8
__atomic_load_8:         movq (%rcx), %rax
    retq

    .def __atomic_store_2
    .scl 2
    .type 32
    .endef
    .globl __atomic_store_2
__atomic_store_2:        xchgw %dx, (%rcx)
    retq

    .def __atomic_store_4
    .scl 2
    .type 32
    .endef
    .globl __atomic_store_4
__atomic_store_4:        cmpl $5, %r8d
    je 1f
    movl %edx, (%rcx)
    retq
1:                       xchgl %edx, (%rcx)
    retq

    .def __atomic_store_8
    .scl 2
    .type 32
    .endef
    .globl __atomic_store_8
__atomic_store_8:        cmpl $5, %r8d
    je 1f
    movq %rdx, (%rcx)
    retq
1:                       xchgq %rdx, (%rcx)
    retq

    .def __atomic_fetch_or_2
    .scl 2
    .type 32
    .endef
    .globl __atomic_fetch_or_2
__atomic_fetch_or_2:     movzwl (%rcx), %eax
1:                       movl %eax, %r9d
    orl %edx, %r9d
    lock cmpxchgw %r9w, (%rcx)
    jne 1b
                         movzwl %ax, %eax
    retq

    .def __atomic_fetch_and_2
    .scl 2
    .type 32
    .endef
    .globl __atomic_fetch_and_2
__atomic_fetch_and_2:    movzwl (%rcx), %eax
1:                       movl %eax, %r9d
    andl %edx, %r9d
    lock cmpxchgw %r9w, (%rcx)
    jne 1b
                         movzwl %ax, %eax
    retq

// =============================================================================
// 7. Frame-Preserving Hook Tables & Indirect C Callback Trampoline (Win64 ABI)
// =============================================================================

    .def cj_sync_set_hooks
    .scl 2
    .type 32
    .endef
    .globl cj_sync_set_hooks
cj_sync_set_hooks:       movq %rcx, g_cj_sync_hooks(%rip)
    retq

    .def cj_sched_set_hooks
    .scl 2
    .type 32
    .endef
    .globl cj_sched_set_hooks
cj_sched_set_hooks:      movq %rcx, g_cj_sched_hooks(%rip)
    retq

    .def cj_api_set_hooks
    .scl 2
    .type 32
    .endef
    .globl cj_api_set_hooks
cj_api_set_hooks:        movq %rcx, g_cj_api_hooks(%rip)
    retq

    .def cj_sync_hook_call
    .scl 2
    .type 32
    .endef
    .globl cj_sync_hook_call
cj_sync_hook_call:
    .seh_proc cj_sync_hook_call
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $32, %rsp
    .seh_stackalloc 32
    leaq    32(%rsp), %rbp
    .seh_setframe %rbp, 32
    .seh_endprologue
    movq    g_cj_sync_hooks(%rip), %rax
    testq   %rax, %rax
    je      1f
    movq    (%rax,%rcx,8), %rax
    testq   %rax, %rax
    je      1f
    movq    %rdx, %rcx
    movq    %r8, %rdx
    movq    %r9, %r8
    callq   *%rax
1:  leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .seh_endproc

    .def cj_sched_hook_call
    .scl 2
    .type 32
    .endef
    .globl cj_sched_hook_call
cj_sched_hook_call:
    .seh_proc cj_sched_hook_call
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $32, %rsp
    .seh_stackalloc 32
    leaq    32(%rsp), %rbp
    .seh_setframe %rbp, 32
    .seh_endprologue
    movq    g_cj_sched_hooks(%rip), %rax
    testq   %rax, %rax
    je      1f
    movq    (%rax,%rcx,8), %rax
    testq   %rax, %rax
    je      1f
    movq    %rdx, %rcx
    movq    %r8, %rdx
    movq    %r9, %r8
    movq    48(%rbp), %r9
    callq   *%rax
1:  leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .seh_endproc

    .def cj_call_fn3_with_tls
    .scl 2
    .type 32
    .endef
    .globl cj_call_fn3_with_tls
    .seh_proc cj_call_fn3_with_tls
cj_call_fn3_with_tls:
    pushq   %rbp
    .seh_pushreg %rbp
    movq    %rsp, %rbp
    .seh_setframe %rbp, 0
    pushq   %r15
    .seh_pushreg %r15
    subq    $40, %rsp
    .seh_stackalloc 40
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
1:  addq    $40, %rsp
    popq    %r15
    popq    %rbp
    retq
    .seh_endproc

    .def cj_tls_call_return_pc
    .scl 2
    .type 32
    .endef
    .globl cj_tls_call_return_pc
cj_tls_call_return_pc:
    leaq    .Lwin_tls_call_return(%rip), %rax
    retq

    .def cj_call_fn3
    .scl 2
    .type 32
    .endef
    .globl cj_call_fn3
cj_call_fn3:
    .seh_proc cj_call_fn3
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $32, %rsp
    .seh_stackalloc 32
    leaq    32(%rsp), %rbp
    .seh_setframe %rbp, 32
    .seh_endprologue
    movq    %rcx, %rax
    testq   %rax, %rax
    je      1f
    movq    %rdx, %rcx
    movq    %r8, %rdx
    movq    %r9, %r8
    callq   *%rax
1:  leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .seh_endproc

    .def cj_api_hook_call
    .scl 2
    .type 32
    .endef
    .globl cj_api_hook_call
cj_api_hook_call:
    .seh_proc cj_api_hook_call
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $32, %rsp
    .seh_stackalloc 32
    leaq    32(%rsp), %rbp
    .seh_setframe %rbp, 32
    .seh_endprologue
    movq    g_cj_api_hooks(%rip), %rax
    testq   %rax, %rax
    je      1f
    movq    (%rax,%rcx,8), %rax
    testq   %rax, %rax
    je      1f
    movq    %rdx, %rcx
    movq    %r8, %rdx
    movq    %r9, %r8
    movq    48(%rbp), %r9
    callq   *%rax
1:  leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .seh_endproc

// =============================================================================
// 8. Irreducible Win64 Runtime Stubs (`C2N`, `N2C`, `I2N`, `ApplyCangjieMethod`)
// =============================================================================

    .def CJ_MCC_C2NStub
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_C2NStub
    .p2align 4, 0x90
CJ_MCC_C2NStub:
    .seh_proc CJ_MCC_C2NStub
    pushq   %rbp
    .seh_pushreg %rbp
    movq    %rsp, %rbp
    pushq   %r15
    .seh_pushreg %r15
    pushq   %r14
    .seh_pushreg %r14
    pushq   %r13
    .seh_pushreg %r13
    pushq   %r12
    .seh_pushreg %r12
    pushq   %rdi
    .seh_pushreg %rdi
    pushq   %rsi
    .seh_pushreg %rsi
    pushq   %rbx
    .seh_pushreg %rbx
    subq    $(.LC2NStubFrameSize - 56), %rsp
    .seh_stackalloc .LC2NStubFrameSize - 56
    movq    %rsp, %rsi
    .seh_setframe %rsi, 0

    movq    %rcx,  -64(%rbp)
    movq    %rdx,  -72(%rbp)
    movq    %r8,   -80(%rbp)
    movq    %r9,   -88(%rbp)
    movq    %rax,  -96(%rbp)
    movapd  %xmm0, -112(%rbp)
    movapd  %xmm1, -128(%rbp)
    movapd  %xmm2, -144(%rbp)
    movapd  %xmm3, -160(%rbp)

    movapd  %xmm6,  -176(%rbp)
    .seh_savexmm %xmm6,  .LC2NStubFrameSize - 176
    movapd  %xmm7,  -192(%rbp)
    .seh_savexmm %xmm7,  .LC2NStubFrameSize - 192
    movapd  %xmm8,  -208(%rbp)
    .seh_savexmm %xmm8,  .LC2NStubFrameSize - 208
    movapd  %xmm9,  -224(%rbp)
    .seh_savexmm %xmm9,  .LC2NStubFrameSize - 224
    movapd  %xmm10, -240(%rbp)
    .seh_savexmm %xmm10, .LC2NStubFrameSize - 240
    movapd  %xmm11, -256(%rbp)
    .seh_savexmm %xmm11, .LC2NStubFrameSize - 256
    movapd  %xmm12, -272(%rbp)
    .seh_savexmm %xmm12, .LC2NStubFrameSize - 272
    movapd  %xmm13, -288(%rbp)
    .seh_savexmm %xmm13, .LC2NStubFrameSize - 288
    movapd  %xmm14, -304(%rbp)
    .seh_savexmm %xmm14, .LC2NStubFrameSize - 304
    movapd  %xmm15, -320(%rbp)
    .seh_savexmm %xmm15, .LC2NStubFrameSize - 320
    .seh_endprologue
    .globl windowsC2NBodyStart
windowsC2NBodyStart:

    callq   CJ_CJThreadStackGuardGet
    movq    16(%rbp), %rbx
    addq    %rbx, %rax
    cmpq    %rax, %rsp
    jbe     .L_c2n_stack_check_fail
.L_c2n_stack_ok:

    movq    %rbp, %rdx
    call    .L_c2n_current_pc
.L_c2n_current_pc:
    .globl unwindPCForC2NStub
unwindPCForC2NStub:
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

    movq    -64(%rbp),  %rcx
    movq    -72(%rbp),  %rdx
    movq    -80(%rbp),  %r8
    movq    -88(%rbp),  %r9
    movq    -96(%rbp),  %rax
    movapd  -112(%rbp), %xmm0
    movapd  -128(%rbp), %xmm1
    movapd  -144(%rbp), %xmm2
    movapd  -160(%rbp), %xmm3
    callq   *%r12

    movq    %rax,  -64(%rbp)
    movapd  %xmm0, -80(%rbp)
    movq    -328(%rbp), %rcx
    callq   MRT_C2N_Leave
    .globl windowsC2NLeaveReturn
windowsC2NLeaveReturn:
    movq    %rax, -8(%rbp)
    .globl unwindPCForTPE
unwindPCForTPE:
    movq    %rbp, %rcx
    movl    $16, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    .globl windowsC2NBodyEnd
windowsC2NBodyEnd:
    movq    -64(%rbp), %rax
    movapd  -80(%rbp), %xmm0

.L_c2n_stack_check:
    movapd  -176(%rbp), %xmm6
    movapd  -192(%rbp), %xmm7
    movapd  -208(%rbp), %xmm8
    movapd  -224(%rbp), %xmm9
    movapd  -240(%rbp), %xmm10
    movapd  -256(%rbp), %xmm11
    movapd  -272(%rbp), %xmm12
    movapd  -288(%rbp), %xmm13
    movapd  -304(%rbp), %xmm14
    movapd  -320(%rbp), %xmm15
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
    .globl windowsC2NFailureStart
windowsC2NFailureStart:
    movq    %rsp, %rcx
    movq    16(%rbp), %rdx
    callq   MRT_C2N_TryGrowStack
    testq   %rax, %rax
    jnz     .L_c2n_stack_ok
    xorl    %ecx, %ecx
    callq   MCC_ThrowStackOverflowError
    .globl windowsC2NOverflowReturn
windowsC2NOverflowReturn:
    testq   %rax, %rax
    jnz     .L_c2n_throw_sof
    callq   MRT_GetThreadLocalData
    movq    %rax, -8(%rbp)
    movq    %rax, -64(%rbp)
    movapd  %xmm0, -80(%rbp)
    movq    %rbp, %rcx
    movl    $16, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    .globl windowsC2NFailureEnd
windowsC2NFailureEnd:
    movq    -64(%rbp), %rax
    movapd  -80(%rbp), %xmm0
    jmp     .L_c2n_stack_check
.L_c2n_throw_sof:
    movq    %rax, %rcx
    movq    0(%rbp), %rax
    movq    %rax, 16(%rbp)
    movq    8(%rbp), %rax
    movq    %rax, 24(%rbp)
    movapd  -176(%rbp), %xmm6
    movapd  -192(%rbp), %xmm7
    movapd  -208(%rbp), %xmm8
    movapd  -224(%rbp), %xmm9
    movapd  -240(%rbp), %xmm10
    movapd  -256(%rbp), %xmm11
    movapd  -272(%rbp), %xmm12
    movapd  -288(%rbp), %xmm13
    movapd  -304(%rbp), %xmm14
    movapd  -320(%rbp), %xmm15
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
    .seh_endproc

    .def CJ_MCC_N2CStub
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_N2CStub
    .p2align 4, 0x90
CJ_MCC_N2CStub:
    .seh_proc CJ_MCC_N2CStub
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %rsi
    .seh_pushreg %rsi
    leaq    32(%rsp), %rbp
    subq    $(.LN2CStubFrameSize - 32), %rsp
    .seh_stackalloc .LN2CStubFrameSize - 32
    movq    %rsp, %rsi
    .seh_setframe %rsi, 0

    movq    -32(%rbp), %r11
    movq    %r11, -112(%rbp)
    movq    %r15,  -72(%rbp)
    .seh_savereg %r15, .LN2CStubFrameSize - 72
    movq    %r14,  -80(%rbp)
    .seh_savereg %r14, .LN2CStubFrameSize - 80
    movq    %r13,  -88(%rbp)
    .seh_savereg %r13, .LN2CStubFrameSize - 88
    movq    %r12,  -96(%rbp)
    .seh_savereg %r12, .LN2CStubFrameSize - 96
    movq    %rdi, -104(%rbp)
    .seh_savereg %rdi, .LN2CStubFrameSize - 104
    movq    %rbx, -120(%rbp)
    .seh_savereg %rbx, .LN2CStubFrameSize - 120

    movq    %rcx, -128(%rbp)
    movq    %rdx, -136(%rbp)
    movq    %r8,  -144(%rbp)
    movq    %r9,  -152(%rbp)
    movq    %rax, -160(%rbp)
    movapd  %xmm0, -176(%rbp)
    movapd  %xmm1, -192(%rbp)
    movapd  %xmm2, -208(%rbp)
    movapd  %xmm3, -224(%rbp)

    movapd  %xmm6,  -240(%rbp)
    .seh_savexmm %xmm6,  .LN2CStubFrameSize - 240
    movapd  %xmm7,  -256(%rbp)
    .seh_savexmm %xmm7,  .LN2CStubFrameSize - 256
    movapd  %xmm8,  -272(%rbp)
    .seh_savexmm %xmm8,  .LN2CStubFrameSize - 272
    movapd  %xmm9,  -288(%rbp)
    .seh_savexmm %xmm9,  .LN2CStubFrameSize - 288
    movapd  %xmm10, -304(%rbp)
    .seh_savexmm %xmm10, .LN2CStubFrameSize - 304
    movapd  %xmm11, -320(%rbp)
    .seh_savexmm %xmm11, .LN2CStubFrameSize - 320
    movapd  %xmm12, -336(%rbp)
    .seh_savexmm %xmm12, .LN2CStubFrameSize - 336
    movapd  %xmm13, -352(%rbp)
    .seh_savexmm %xmm13, .LN2CStubFrameSize - 352
    movapd  %xmm14, -368(%rbp)
    .seh_savexmm %xmm14, .LN2CStubFrameSize - 368
    movapd  %xmm15, -384(%rbp)
    .seh_savexmm %xmm15, .LN2CStubFrameSize - 384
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

    movq    -128(%rbp), %rcx
    movq    -136(%rbp), %rdx
    movq    -144(%rbp), %r8
    movq    -152(%rbp), %r9
    movq    -160(%rbp), %rax
    movapd  -176(%rbp), %xmm0
    movapd  -192(%rbp), %xmm1
    movapd  -208(%rbp), %xmm2
    movapd  -224(%rbp), %xmm3
    callq   *%r12
    .globl unwindPCForN2CStub
unwindPCForN2CStub:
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
    movq    -72(%rbp),  %r15
    movq    -80(%rbp),  %r14
    movq    -88(%rbp),  %r13
    movq    -96(%rbp),  %r12
    movq    -104(%rbp), %rdi
    movq    -120(%rbp), %rbx
    movapd  -240(%rbp), %xmm6
    movapd  -256(%rbp), %xmm7
    movapd  -272(%rbp), %xmm8
    movapd  -288(%rbp), %xmm9
    movapd  -304(%rbp), %xmm10
    movapd  -320(%rbp), %xmm11
    movapd  -336(%rbp), %xmm12
    movapd  -352(%rbp), %xmm13
    movapd  -368(%rbp), %xmm14
    movapd  -384(%rbp), %xmm15
    leaq    (.LN2CStubFrameSize - 32)(%rsi), %rsp
    popq    %rsi
    popq    %rcx
    popq    %rcx
    popq    %rcx
    popq    %rbp
    retq    $16
.L_n2c_range_end:
    .seh_endproc

// Win64 I2NStub: args in rcx/rdx/r8/r9 + xmm0..xmm3, stack[48(%rbp)]=calleeAddr, stack[56(%rbp)]=threadLocalData
    .def CJ_MCC_I2NStub
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_I2NStub
    .p2align 4, 0x90
CJ_MCC_I2NStub:
    .seh_proc CJ_MCC_I2NStub
    pushq   %rbp
    .seh_pushreg %rbp
    movq    %rsp, %rbp
    subq    $.LI2NStubFrameSize, %rsp
    .seh_stackalloc .LI2NStubFrameSize
    .seh_endprologue

    movq    %rcx, -8(%rbp)
    movq    %rdx, -16(%rbp)
    movq    %r8,  -24(%rbp)
    movq    %r9,  -32(%rbp)
    movq    48(%rbp), %r10
    movq    %r10, -40(%rbp)
    movq    56(%rbp), %r11
    movq    %r11, -48(%rbp)
    movq    %rax, -56(%rbp)
    movapd  %xmm0, -80(%rbp)
    movapd  %xmm1, -96(%rbp)
    movapd  %xmm2, -112(%rbp)
    movapd  %xmm3, -128(%rbp)

    call    .L_i2n_current_pc
.L_i2n_current_pc:
    popq    %rcx
    movq    %rbp, %rdx
    movq    -48(%rbp), %r8
    callq   MRT_SaveC2NContext

    xorl    %ecx, %ecx
    callq   MRT_EnterSaferegion

    movq    -8(%rbp),  %rcx
    movq    -16(%rbp), %rdx
    movq    -24(%rbp), %r8
    movq    -32(%rbp), %r9
    movq    -56(%rbp), %rax
    movapd  -80(%rbp),  %xmm0
    movapd  -96(%rbp),  %xmm1
    movapd  -112(%rbp), %xmm2
    movapd  -128(%rbp), %xmm3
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
    .seh_endproc

    .def CJ_MCC_I2NStubEnd
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_I2NStubEnd
CJ_MCC_I2NStubEnd:
    nop
    retq

    .def ExecuteCangjieStub
    .scl 2
    .type 32
    .endef
    .globl ExecuteCangjieStub
    .p2align 4, 0x90
ExecuteCangjieStub:
    .seh_proc ExecuteCangjieStub
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %r15
    .seh_pushreg %r15
    subq    $72, %rsp
    .seh_stackalloc 72
    leaq    80(%rsp), %rbp
    .seh_setframe %rbp, 80
    .seh_endprologue

    movq    %rcx, 32(%rsp)
    movq    %rdx, 40(%rsp)
    movq    %r8,  48(%rsp)
    movq    %r9,  56(%rsp)
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    32(%rsp), %rcx
    movq    40(%rsp), %rdx
    movq    48(%rsp), %r8
    movq    56(%rsp), %r9
    callq   *%r9

    leaq    -8(%rbp), %rsp
    popq    %r15
    popq    %rbp
    retq
    .seh_endproc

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
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %rbp
    .seh_pushreg %rbp
    pushq   %rsi
    .seh_pushreg %rsi
    leaq    32(%rsp), %rbp
    subq    $(.LN2CStubFrameSize - 32), %rsp
    .seh_stackalloc .LN2CStubFrameSize - 32
    movq    %rsp, %rsi
    .seh_setframe %rsi, 0

    movq    -32(%rbp), %r11
    movq    %r11, -112(%rbp)
    movq    %r15,  -72(%rbp)
    .seh_savereg %r15, .LN2CStubFrameSize - 72
    movq    %r14,  -80(%rbp)
    .seh_savereg %r14, .LN2CStubFrameSize - 80
    movq    %r13,  -88(%rbp)
    .seh_savereg %r13, .LN2CStubFrameSize - 88
    movq    %r12,  -96(%rbp)
    .seh_savereg %r12, .LN2CStubFrameSize - 96
    movq    %rdi, -104(%rbp)
    .seh_savereg %rdi, .LN2CStubFrameSize - 104
    movq    %rbx, -120(%rbp)
    .seh_savereg %rbx, .LN2CStubFrameSize - 120

    movq    %rcx, -128(%rbp)
    movq    %rdx, -136(%rbp)
    movq    %r8,  -144(%rbp)
    movq    %r9,  -152(%rbp)
    movq    %rax, -160(%rbp)
    movq    %xmm0, -176(%rbp)
    movq    %xmm1, -192(%rbp)
    movq    %xmm2, -208(%rbp)
    movq    %xmm3, -224(%rbp)

    movapd  %xmm6,  -240(%rbp)
    .seh_savexmm %xmm6,  .LN2CStubFrameSize - 240
    movapd  %xmm7,  -256(%rbp)
    .seh_savexmm %xmm7,  .LN2CStubFrameSize - 256
    movapd  %xmm8,  -272(%rbp)
    .seh_savexmm %xmm8,  .LN2CStubFrameSize - 272
    movapd  %xmm9,  -288(%rbp)
    .seh_savexmm %xmm9,  .LN2CStubFrameSize - 288
    movapd  %xmm10, -304(%rbp)
    .seh_savexmm %xmm10, .LN2CStubFrameSize - 304
    movapd  %xmm11, -320(%rbp)
    .seh_savexmm %xmm11, .LN2CStubFrameSize - 320
    movapd  %xmm12, -336(%rbp)
    .seh_savexmm %xmm12, .LN2CStubFrameSize - 336
    movapd  %xmm13, -352(%rbp)
    .seh_savexmm %xmm13, .LN2CStubFrameSize - 352
    movapd  %xmm14, -368(%rbp)
    .seh_savexmm %xmm14, .LN2CStubFrameSize - 368
    movapd  %xmm15, -384(%rbp)
    .seh_savexmm %xmm15, .LN2CStubFrameSize - 384
    .seh_endprologue

    movq    -128(%rbp), %rcx
    movq    -136(%rbp), %rdx
    movq    -144(%rbp), %r14
    movq    -152(%rbp), %r15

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
    movq     0(%r13), %rcx
    movq     8(%r13), %rdx
    movq    16(%r13), %r8
    movq    24(%r13), %r9
    addq    $32, %r13
    movsd    0(%r13), %xmm0
    movsd    8(%r13), %xmm1
    movsd   16(%r13), %xmm2
    movsd   24(%r13), %xmm3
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
    movq    -72(%rbp),  %r15
    movq    -80(%rbp),  %r14
    movq    -88(%rbp),  %r13
    movq    -96(%rbp),  %r12
    movq    -104(%rbp), %rdi
    movq    -120(%rbp), %rbx
    movapd  -240(%rbp), %xmm6
    movapd  -256(%rbp), %xmm7
    movapd  -272(%rbp), %xmm8
    movapd  -288(%rbp), %xmm9
    movapd  -304(%rbp), %xmm10
    movapd  -320(%rbp), %xmm11
    movapd  -336(%rbp), %xmm12
    movapd  -352(%rbp), %xmm13
    movapd  -368(%rbp), %xmm14
    movapd  -384(%rbp), %xmm15
    leaq    (.LN2CStubFrameSize - 32)(%rsi), %rsp
    popq    %rsi
    popq    %rcx
    popq    %rcx
    popq    %rcx
    popq    %rbp
    retq
    .seh_endproc

// =============================================================================
// 9. CalleeSavedRegistersStub / LocalRegionStub (C2R Boundary Stubs)
// =============================================================================

    .macro CalleeSavedRegistersStub, funcName, funcNameStub, allocation=0
    .def \funcNameStub
    .scl 2
    .type 32
    .endef
    .globl \funcNameStub
    .p2align 4, 0x90
\funcNameStub:
    .seh_proc \funcNameStub
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $.LCalleeSavedRegistersStubFrameSize, %rsp
    .seh_stackalloc .LCalleeSavedRegistersStubFrameSize
    leaq    .LCalleeSavedRegistersStubFrameSize(%rsp), %rbp
    .seh_setframe %rbp, .LCalleeSavedRegistersStubFrameSize
    movq    %r15,  -8(%rbp)
    .seh_savereg %r15, .LCalleeSavedRegistersStubFrameSize - 8
    movq    %r14, -16(%rbp)
    .seh_savereg %r14, .LCalleeSavedRegistersStubFrameSize - 16
    movq    %r13, -24(%rbp)
    .seh_savereg %r13, .LCalleeSavedRegistersStubFrameSize - 24
    movq    %r12, -32(%rbp)
    .seh_savereg %r12, .LCalleeSavedRegistersStubFrameSize - 32
    movq    %rdi, -40(%rbp)
    .seh_savereg %rdi, .LCalleeSavedRegistersStubFrameSize - 40
    movq    %rsi, -48(%rbp)
    .seh_savereg %rsi, .LCalleeSavedRegistersStubFrameSize - 48
    movq    %rbx, -56(%rbp)
    .seh_savereg %rbx, .LCalleeSavedRegistersStubFrameSize - 56
    .seh_endprologue
    callq   \funcName
    movq    %rax, -64(%rbp)
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    movq    -64(%rbp), %rax
    .if \allocation
    testq   %rax, %rax
    jz      9f
    .endif
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rdi
    movq    -48(%rbp), %rsi
    movq    -56(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .if \allocation
9:
    callq   _CN5rt_eh19ehAllocationFailureHv
    movq    %rax, %rcx
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rdi
    movq    -48(%rbp), %rsi
    movq    -56(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    jmp     CJ_MCC_ThrowException
    .endif
    .seh_endproc
    .endm

    .macro CalleeSavedRegistersStubWithMoreArgs, funcName, funcNameStub, allocation=0
    .def \funcNameStub
    .scl 2
    .type 32
    .endef
    .globl \funcNameStub
    .p2align 4, 0x90
\funcNameStub:
    .seh_proc \funcNameStub
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $.LCalleeSavedRegistersStubFrameSize1, %rsp
    .seh_stackalloc .LCalleeSavedRegistersStubFrameSize1
    leaq    .LCalleeSavedRegistersStubFrameSize1(%rsp), %rbp
    .seh_setframe %rbp, .LCalleeSavedRegistersStubFrameSize1
    movq    %r15,  -8(%rbp)
    .seh_savereg %r15, .LCalleeSavedRegistersStubFrameSize1 - 8
    movq    %r14, -16(%rbp)
    .seh_savereg %r14, .LCalleeSavedRegistersStubFrameSize1 - 16
    movq    %r13, -24(%rbp)
    .seh_savereg %r13, .LCalleeSavedRegistersStubFrameSize1 - 24
    movq    %r12, -32(%rbp)
    .seh_savereg %r12, .LCalleeSavedRegistersStubFrameSize1 - 32
    movq    %rdi, -40(%rbp)
    .seh_savereg %rdi, .LCalleeSavedRegistersStubFrameSize1 - 40
    movq    %rsi, -48(%rbp)
    .seh_savereg %rsi, .LCalleeSavedRegistersStubFrameSize1 - 48
    movq    %rbx, -56(%rbp)
    .seh_savereg %rbx, .LCalleeSavedRegistersStubFrameSize1 - 56
    .seh_endprologue
    movq    0x30(%rbp), %rax
    movq    %rax, -80(%rbp)
    callq   \funcName
    movq    %rax, -64(%rbp)
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    movq    -64(%rbp), %rax
    .if \allocation
    testq   %rax, %rax
    jz      9f
    .endif
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rdi
    movq    -48(%rbp), %rsi
    movq    -56(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .if \allocation
9:
    callq   _CN5rt_eh19ehAllocationFailureHv
    movq    %rax, %rcx
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rdi
    movq    -48(%rbp), %rsi
    movq    -56(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    jmp     CJ_MCC_ThrowException
    .endif
    .seh_endproc
    .endm

    .macro LocalRegionStub, funcName, funcNameStub
    .def \funcNameStub
    .scl 2
    .type 32
    .endef
    .globl \funcNameStub
    .p2align 4, 0x90
\funcNameStub:
    .seh_proc \funcNameStub
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $.LCalleeSavedRegistersStubFrameSize, %rsp
    .seh_stackalloc .LCalleeSavedRegistersStubFrameSize
    leaq    .LCalleeSavedRegistersStubFrameSize(%rsp), %rbp
    .seh_setframe %rbp, .LCalleeSavedRegistersStubFrameSize
    movq    %r15,  -8(%rbp)
    .seh_savereg %r15, .LCalleeSavedRegistersStubFrameSize - 8
    movq    %r14, -16(%rbp)
    .seh_savereg %r14, .LCalleeSavedRegistersStubFrameSize - 16
    movq    %r13, -24(%rbp)
    .seh_savereg %r13, .LCalleeSavedRegistersStubFrameSize - 24
    movq    %r12, -32(%rbp)
    .seh_savereg %r12, .LCalleeSavedRegistersStubFrameSize - 32
    movq    %rdi, -40(%rbp)
    .seh_savereg %rdi, .LCalleeSavedRegistersStubFrameSize - 40
    movq    %rsi, -48(%rbp)
    .seh_savereg %rsi, .LCalleeSavedRegistersStubFrameSize - 48
    movq    %rbx, -56(%rbp)
    .seh_savereg %rbx, .LCalleeSavedRegistersStubFrameSize - 56
    .seh_endprologue
    movq    %rbp, %rcx
    callq   MRT_GetStubCallerFrameAddress
    movq    %rax, %rcx
    callq   \funcName
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rdi
    movq    -48(%rbp), %rsi
    movq    -56(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .seh_endproc
    .endm

    .globl unwindPCForC2RStubStart
unwindPCForC2RStubStart:
    .def CJ_MCC_ThrowException
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_ThrowException
    .p2align 4, 0x90
CJ_MCC_ThrowException:
    .seh_proc CJ_MCC_ThrowException
    subq    $280, %rsp
    .seh_stackalloc 280
    .seh_endprologue
    movq    280(%rsp), %rax
    movq    %rax, 32(%rsp)
    leaq    288(%rsp), %rax
    movq    %rax, 40(%rsp)
    movq    %rbp, 48(%rsp)
    movq    %rbx, 56(%rsp)
    movq    %rsi, 64(%rsp)
    movq    %rdi, 72(%rsp)
    movq    %r12, 80(%rsp)
    movq    %r13, 88(%rsp)
    movq    %r14, 96(%rsp)
    movq    %r15, 104(%rsp)
    movdqu  %xmm6,  112(%rsp)
    movdqu  %xmm7,  128(%rsp)
    movdqu  %xmm8,  144(%rsp)
    movdqu  %xmm9,  160(%rsp)
    movdqu  %xmm10, 176(%rsp)
    movdqu  %xmm11, 192(%rsp)
    movdqu  %xmm12, 208(%rsp)
    movdqu  %xmm13, 224(%rsp)
    movdqu  %xmm14, 240(%rsp)
    movdqu  %xmm15, 256(%rsp)
    leaq    32(%rsp), %rdx
    callq   _CN5rt_eh17ehPrepareTransferHmm
    testq   %rax, %rax
    je      .Lwin_throw_abort
    movq    48(%rsp), %rbp
    movq    56(%rsp), %rbx
    movq    64(%rsp), %rsi
    movq    72(%rsp), %rdi
    movq    80(%rsp), %r12
    movq    88(%rsp), %r13
    movq    96(%rsp), %r14
    movq    104(%rsp), %r15
    movdqu  112(%rsp), %xmm6
    movdqu  128(%rsp), %xmm7
    movdqu  144(%rsp), %xmm8
    movdqu  160(%rsp), %xmm9
    movdqu  176(%rsp), %xmm10
    movdqu  192(%rsp), %xmm11
    movdqu  208(%rsp), %xmm12
    movdqu  224(%rsp), %xmm13
    movdqu  240(%rsp), %xmm14
    movdqu  256(%rsp), %xmm15
    movq    40(%rsp), %rsp
    jmpq    *%rax
.Lwin_throw_abort:
    ud2
    .seh_endproc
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
    .globl unwindPCForC2RStubEnd
unwindPCForC2RStubEnd:

// =============================================================================
// 10. HandleSafepoint, HandleReturnSafepoint, StackGrowStub, ThrowStackOverflowError
// =============================================================================

    .def CJ_MCC_HandleSafepoint
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_HandleSafepoint
    .p2align 4, 0x90
CJ_MCC_HandleSafepoint:
    .seh_proc CJ_MCC_HandleSafepoint
    pushq   %rbp
    .seh_pushreg %rbp
    movq    %rsp, %rbp
    subq    $.LSafepointStubFrameSize, %rsp
    .seh_stackalloc .LSafepointStubFrameSize
    movq    %rax,   -8(%rbp)
    movq    %rbx,  -16(%rbp)
    .seh_savereg %rbx, .LSafepointStubFrameSize - 16
    movq    %rcx,  -24(%rbp)
    movq    %rdx,  -32(%rbp)
    movq    %rdi,  -40(%rbp)
    .seh_savereg %rdi, .LSafepointStubFrameSize - 40
    movq    %rsi,  -48(%rbp)
    .seh_savereg %rsi, .LSafepointStubFrameSize - 48
    movq    %r8,   -56(%rbp)
    movq    %r9,   -64(%rbp)
    movq    %r10,  -72(%rbp)
    movq    %r11,  -80(%rbp)
    movq    %r12,  -88(%rbp)
    .seh_savereg %r12, .LSafepointStubFrameSize - 88
    movq    %r13,  -96(%rbp)
    .seh_savereg %r13, .LSafepointStubFrameSize - 96
    movq    %r14, -104(%rbp)
    .seh_savereg %r14, .LSafepointStubFrameSize - 104
    movq    %r15, -112(%rbp)
    .seh_savereg %r15, .LSafepointStubFrameSize - 112
    movapd  %xmm0, -128(%rbp)
    movapd  %xmm1, -144(%rbp)
    movapd  %xmm2, -160(%rbp)
    movapd  %xmm3, -176(%rbp)
    movapd  %xmm4, -192(%rbp)
    movapd  %xmm5, -208(%rbp)
    movapd  %xmm6,  -224(%rbp)
    .seh_savexmm %xmm6,  .LSafepointStubFrameSize - 224
    movapd  %xmm7,  -240(%rbp)
    .seh_savexmm %xmm7,  .LSafepointStubFrameSize - 240
    movapd  %xmm8,  -256(%rbp)
    .seh_savexmm %xmm8,  .LSafepointStubFrameSize - 256
    movapd  %xmm9,  -272(%rbp)
    .seh_savexmm %xmm9,  .LSafepointStubFrameSize - 272
    movapd  %xmm10, -288(%rbp)
    .seh_savexmm %xmm10, .LSafepointStubFrameSize - 288
    movapd  %xmm11, -304(%rbp)
    .seh_savexmm %xmm11, .LSafepointStubFrameSize - 304
    movapd  %xmm12, -320(%rbp)
    .seh_savexmm %xmm12, .LSafepointStubFrameSize - 320
    movapd  %xmm13, -336(%rbp)
    .seh_savexmm %xmm13, .LSafepointStubFrameSize - 336
    movapd  %xmm14, -352(%rbp)
    .seh_savexmm %xmm14, .LSafepointStubFrameSize - 352
    movapd  %xmm15, -368(%rbp)
    .seh_savexmm %xmm15, .LSafepointStubFrameSize - 368
    .seh_endprologue
    .globl windowsSafepointBodyStart
windowsSafepointBodyStart:
    movq    $3, %r8
    movq    %rbp, %rdx
    leaq    unwindPCForSafepointHandlerStub(%rip), %rcx
    movq    %r15, %r9
    callq   MRT_UpdateUwContext
    movq    %r15, %rcx
    callq   HandleSafepoint
    .globl unwindPCForSafepointHandlerStub
unwindPCForSafepointHandlerStub:
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    %rax, %rcx
    callq   MRT_DeleteC2NContext
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    .globl windowsSafepointBodyEnd
windowsSafepointBodyEnd:
    movq     -8(%rbp), %rax
    movq  -16(%rbp), %rbx
    movq  -24(%rbp), %rcx
    movq  -32(%rbp), %rdx
    movq    -40(%rbp), %rdi
    movq  -48(%rbp), %rsi
    movq  -56(%rbp), %r8
    movq  -64(%rbp), %r9
    movq    -72(%rbp), %r10
    movq  -80(%rbp), %r11
    movq  -88(%rbp), %r12
    movq  -96(%rbp), %r13
    movq   -104(%rbp), %r14
    movapd -128(%rbp), %xmm0
    movapd -144(%rbp), %xmm1
    movapd -160(%rbp), %xmm2
    movapd -176(%rbp), %xmm3
    movapd -192(%rbp), %xmm4
    movapd -208(%rbp), %xmm5
    movapd -224(%rbp), %xmm6
    movapd -240(%rbp), %xmm7
    movapd -256(%rbp), %xmm8
    movapd -272(%rbp), %xmm9
    movapd -288(%rbp), %xmm10
    movapd -304(%rbp), %xmm11
    movapd -320(%rbp), %xmm12
    movapd -336(%rbp), %xmm13
    movapd -352(%rbp), %xmm14
    movapd -368(%rbp), %xmm15
    addq    $.LSafepointStubFrameSize, %rsp
    popq    %rbp
    retq
    .seh_endproc

    .def CJ_MCC_HandleReturnSafepoint
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_HandleReturnSafepoint
    .p2align 4, 0x90
CJ_MCC_HandleReturnSafepoint:
    .seh_proc CJ_MCC_HandleReturnSafepoint
    pushq   %rbp
    .seh_pushreg %rbp
    movq    %rsp, %rbp
    subq    $.LReturnSafepointStubFrameSize, %rsp
    .seh_stackalloc .LReturnSafepointStubFrameSize
    movq    %rax,   -8(%rbp)
    movq    %rbx,  -16(%rbp)
    .seh_savereg %rbx, 384
    movq    %rcx,  -24(%rbp)
    movq    %rdx,  -32(%rbp)
    movq    %rdi,  -40(%rbp)
    .seh_savereg %rdi, 360
    movq    %rsi,  -48(%rbp)
    .seh_savereg %rsi, 352
    movq    %r8,   -56(%rbp)
    movq    %r9,   -64(%rbp)
    movq    %r10,  -72(%rbp)
    movq    %r11,  -80(%rbp)
    movq    %r12,  -88(%rbp)
    .seh_savereg %r12, 312
    movq    %r13,  -96(%rbp)
    .seh_savereg %r13, 304
    movq    %r14, -104(%rbp)
    .seh_savereg %r14, 296
    movq    %r15, -112(%rbp)
    .seh_savereg %r15, 288
    movapd  %xmm0, -128(%rbp)
    movapd  %xmm1, -144(%rbp)
    movapd  %xmm2, -160(%rbp)
    movapd  %xmm3, -176(%rbp)
    movapd  %xmm4, -192(%rbp)
    movapd  %xmm5, -208(%rbp)
    movapd  %xmm6,  -224(%rbp)
    .seh_savexmm %xmm6,  176
    movapd  %xmm7,  -240(%rbp)
    .seh_savexmm %xmm7,  160
    movapd  %xmm8,  -256(%rbp)
    .seh_savexmm %xmm8,  144
    movapd  %xmm9,  -272(%rbp)
    .seh_savexmm %xmm9,  128
    movapd  %xmm10, -288(%rbp)
    .seh_savexmm %xmm10, 112
    movapd  %xmm11, -304(%rbp)
    .seh_savexmm %xmm11,  96
    movapd  %xmm12, -320(%rbp)
    .seh_savexmm %xmm12,  80
    movapd  %xmm13, -336(%rbp)
    .seh_savexmm %xmm13,  64
    movapd  %xmm14, -352(%rbp)
    .seh_savexmm %xmm14,  48
    movapd  %xmm15, -368(%rbp)
    .seh_savexmm %xmm15,  32
    .seh_endprologue
    .globl windowsReturnSafepointBodyStart
windowsReturnSafepointBodyStart:
    movq    $3, %r8
    movq    %rbp, %rdx
    leaq    unwindPCForReturnSafepointHandlerStub(%rip), %rcx
    movq    %r15, %r9
    callq   MRT_UpdateUwContext
    movq    %r15, %rcx
    callq   HandleReturnSafepoint
    .globl unwindPCForReturnSafepointHandlerStub
unwindPCForReturnSafepointHandlerStub:
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    %rax, %rcx
    callq   MRT_DeleteC2NContext
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    .globl windowsReturnSafepointBodyEnd
windowsReturnSafepointBodyEnd:
    movq     -8(%rbp), %rax
    movq  -16(%rbp), %rbx
    movq  -24(%rbp), %rcx
    movq  -32(%rbp), %rdx
    movq    -40(%rbp), %rdi
    movq  -48(%rbp), %rsi
    movq  -56(%rbp), %r8
    movq  -64(%rbp), %r9
    movq    -72(%rbp), %r10
    movq  -80(%rbp), %r11
    movq  -88(%rbp), %r12
    movq  -96(%rbp), %r13
    movq   -104(%rbp), %r14
    movapd -128(%rbp), %xmm0
    movapd -144(%rbp), %xmm1
    movapd -160(%rbp), %xmm2
    movapd -176(%rbp), %xmm3
    movapd -192(%rbp), %xmm4
    movapd -208(%rbp), %xmm5
    movapd -224(%rbp), %xmm6
    movapd -240(%rbp), %xmm7
    movapd -256(%rbp), %xmm8
    movapd -272(%rbp), %xmm9
    movapd -288(%rbp), %xmm10
    movapd -304(%rbp), %xmm11
    movapd -320(%rbp), %xmm12
    movapd -336(%rbp), %xmm13
    movapd -352(%rbp), %xmm14
    movapd -368(%rbp), %xmm15
    addq    $.LReturnSafepointStubFrameSize, %rsp
    popq    %rbp
    retq
    .seh_endproc

    .def CJ_MCC_StackGrowStub
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_StackGrowStub
    .p2align 4, 0x90
CJ_MCC_StackGrowStub:
    .seh_proc CJ_MCC_StackGrowStub
    pushq   %rbp
    .seh_pushreg %rbp
    movq    %rsp, %rbp
    subq    $.LStackGrowStubFrame, %rsp
    .seh_stackalloc .LStackGrowStubFrame
    movq    %rax,   -8(%rbp)
    movq    %rbx,  -16(%rbp)
    .seh_savereg %rbx, .LStackGrowStubFrame - 16
    movq    %rcx,  -24(%rbp)
    movq    %rdx,  -32(%rbp)
    movq    %rdi,  -40(%rbp)
    .seh_savereg %rdi, .LStackGrowStubFrame - 40
    movq    %rsi,  -48(%rbp)
    .seh_savereg %rsi, .LStackGrowStubFrame - 48
    movq    %r8,   -56(%rbp)
    movq    %r9,   -64(%rbp)
    movq    %r10,  -72(%rbp)
    movq    %r11,  -80(%rbp)
    movq    %r12,  -88(%rbp)
    .seh_savereg %r12, .LStackGrowStubFrame - 88
    movq    %r13,  -96(%rbp)
    .seh_savereg %r13, .LStackGrowStubFrame - 96
    movq    %r14, -104(%rbp)
    .seh_savereg %r14, .LStackGrowStubFrame - 104
    movq    %r15, -112(%rbp)
    .seh_savereg %r15, .LStackGrowStubFrame - 112
    movapd  %xmm0, -128(%rbp)
    movapd  %xmm1, -144(%rbp)
    movapd  %xmm2, -160(%rbp)
    movapd  %xmm3, -176(%rbp)
    movapd  %xmm4, -192(%rbp)
    movapd  %xmm5, -208(%rbp)
    movapd  %xmm6,  -224(%rbp)
    .seh_savexmm %xmm6,  .LStackGrowStubFrame - 224
    movapd  %xmm7,  -240(%rbp)
    .seh_savexmm %xmm7,  .LStackGrowStubFrame - 240
    movapd  %xmm8,  -256(%rbp)
    .seh_savexmm %xmm8,  .LStackGrowStubFrame - 256
    movapd  %xmm9,  -272(%rbp)
    .seh_savexmm %xmm9,  .LStackGrowStubFrame - 272
    movapd  %xmm10, -288(%rbp)
    .seh_savexmm %xmm10, .LStackGrowStubFrame - 288
    movapd  %xmm11, -304(%rbp)
    .seh_savexmm %xmm11, .LStackGrowStubFrame - 304
    movapd  %xmm12, -320(%rbp)
    .seh_savexmm %xmm12, .LStackGrowStubFrame - 320
    movapd  %xmm13, -336(%rbp)
    .seh_savexmm %xmm13, .LStackGrowStubFrame - 336
    movapd  %xmm14, -352(%rbp)
    .seh_savexmm %xmm14, .LStackGrowStubFrame - 352
    movapd  %xmm15, -368(%rbp)
    .seh_savexmm %xmm15, .LStackGrowStubFrame - 368
    .seh_endprologue
    .globl windowsStackGrowBodyStart
windowsStackGrowBodyStart:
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
    .globl unwindPCForStackGrowStub
unwindPCForStackGrowStub:
    cmpq    $-1, %rax
    je      .Lwin_stack_grow_overflow
    addq    %rax, %rsp
    addq    %rax, %rbp
    addq    %rax, %gs:0x08
    movq    %rax, %rcx
    callq   MRT_FreeOldStack
    callq   MRT_GetThreadLocalData
    movq    %rax, %r15
    movq    %rax, %rcx
    callq   MRT_DeleteC2NContext
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    .globl windowsStackGrowBodyEnd
windowsStackGrowBodyEnd:
    movq     -8(%rbp), %rax
    movq  -16(%rbp), %rbx
    movq  -24(%rbp), %rcx
    movq  -32(%rbp), %rdx
    movq    -40(%rbp), %rdi
    movq  -48(%rbp), %rsi
    movq  -56(%rbp), %r8
    movq  -64(%rbp), %r9
    movq    -72(%rbp), %r10
    movq  -80(%rbp), %r11
    movq  -88(%rbp), %r12
    movq  -96(%rbp), %r13
    movq   -104(%rbp), %r14
    movapd -128(%rbp), %xmm0
    movapd -144(%rbp), %xmm1
    movapd -160(%rbp), %xmm2
    movapd -176(%rbp), %xmm3
    movapd -192(%rbp), %xmm4
    movapd -208(%rbp), %xmm5
    movapd -224(%rbp), %xmm6
    movapd -240(%rbp), %xmm7
    movapd -256(%rbp), %xmm8
    movapd -272(%rbp), %xmm9
    movapd -288(%rbp), %xmm10
    movapd -304(%rbp), %xmm11
    movapd -320(%rbp), %xmm12
    movapd -336(%rbp), %xmm13
    movapd -352(%rbp), %xmm14
    movapd -368(%rbp), %xmm15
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
    movq     -8(%rbp), %rax
    movq  -16(%rbp), %rbx
    movq  -24(%rbp), %rcx
    movq  -32(%rbp), %rdx
    movq    -40(%rbp), %rdi
    movq  -48(%rbp), %rsi
    movq  -56(%rbp), %r8
    movq  -64(%rbp), %r9
    movq    -72(%rbp), %r10
    movq  -80(%rbp), %r11
    movq  -88(%rbp), %r12
    movq  -96(%rbp), %r13
    movq   -104(%rbp), %r14
    movapd -128(%rbp), %xmm0
    movapd -144(%rbp), %xmm1
    movapd -160(%rbp), %xmm2
    movapd -176(%rbp), %xmm3
    movapd -192(%rbp), %xmm4
    movapd -208(%rbp), %xmm5
    movapd -224(%rbp), %xmm6
    movapd -240(%rbp), %xmm7
    movapd -256(%rbp), %xmm8
    movapd -272(%rbp), %xmm9
    movapd -288(%rbp), %xmm10
    movapd -304(%rbp), %xmm11
    movapd -320(%rbp), %xmm12
    movapd -336(%rbp), %xmm13
    movapd -352(%rbp), %xmm14
    movapd -368(%rbp), %xmm15
    addq    $.LStackGrowStubFrame, %rsp
    popq    %rbp
    jmp     CJ_MCC_ThrowException
    .seh_endproc

    .def CJ_MCC_ThrowStackOverflowError
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_ThrowStackOverflowError
    .p2align 4, 0x90
CJ_MCC_ThrowStackOverflowError:
    .seh_proc CJ_MCC_ThrowStackOverflowError
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $96, %rsp
    .seh_stackalloc 96
    leaq    96(%rsp), %rbp
    .seh_setframe %rbp, 96
    movq    %r15,  -8(%rbp)
    .seh_savereg %r15, 88
    movq    %r14, -16(%rbp)
    .seh_savereg %r14, 80
    movq    %r13, -24(%rbp)
    .seh_savereg %r13, 72
    movq    %r12, -32(%rbp)
    .seh_savereg %r12, 64
    movq    %rdi, -40(%rbp)
    .seh_savereg %rdi, 56
    movq    %rsi, -48(%rbp)
    .seh_savereg %rsi, 48
    movq    %rbx, -56(%rbp)
    .seh_savereg %rbx, 40
    .seh_endprologue
    .globl windowsStackOverflowBodyStart
windowsStackOverflowBodyStart:
    callq   MCC_ThrowStackOverflowError
    testq   %rax, %rax
    jnz     .L_win_sof_throw
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    .globl windowsStackOverflowBodyEnd
windowsStackOverflowBodyEnd:
    movq     -8(%rbp), %r15
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rdi
    movq    -48(%rbp), %rsi
    movq    -56(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    retq
.L_win_sof_throw:
    movq    %rax, %rcx
    movq     -8(%rbp), %r15
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rdi
    movq    -48(%rbp), %rsi
    movq    -56(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    jmp     CJ_MCC_ThrowException
    .seh_endproc

// =============================================================================
// 11. ExclusiveScope, ExecuteExclusiveCangjieStub, GetContextWin64, RestoreContextForEH
// =============================================================================

    .def ExclusiveScopeDebugInfo
    .scl 2
    .type 32
    .endef
    .globl ExclusiveScopeDebugInfo
    .p2align 4, 0x90
ExclusiveScopeDebugInfo:
    .seh_proc ExclusiveScopeDebugInfo
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $64, %rsp
    .seh_stackalloc 64
    leaq    64(%rsp), %rbp
    .seh_setframe %rbp, 64
    movq    %rbx,  -8(%rbp)
    .seh_savereg %rbx, 56
    movq    %r12, -16(%rbp)
    .seh_savereg %r12, 48
    movq    %r13, -24(%rbp)
    .seh_savereg %r13, 40
    movq    %r14, -32(%rbp)
    .seh_savereg %r14, 32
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
    movq     -8(%rbp), %rbx
    movq    -16(%rbp), %r12
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r14
    leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .seh_endproc

    .def CJ_MCC_ExclusiveScope
    .scl 2
    .type 32
    .endef
    .globl CJ_MCC_ExclusiveScope
    .p2align 4, 0x90
CJ_MCC_ExclusiveScope:
    .seh_proc CJ_MCC_ExclusiveScope
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $.LExclusiveScopeFrameSize, %rsp
    .seh_stackalloc .LExclusiveScopeFrameSize
    leaq    .LExclusiveScopeFrameSize(%rsp), %rbp
    .seh_setframe %rbp, .LExclusiveScopeFrameSize
    movq    %r15,  -8(%rbp)
    .seh_savereg %r15, .LExclusiveScopeFrameSize - 8
    movq    %r14, -16(%rbp)
    .seh_savereg %r14, .LExclusiveScopeFrameSize - 16
    movq    %r13, -24(%rbp)
    .seh_savereg %r13, .LExclusiveScopeFrameSize - 24
    movq    %r12, -32(%rbp)
    .seh_savereg %r12, .LExclusiveScopeFrameSize - 32
    movq    %rdi, -40(%rbp)
    .seh_savereg %rdi, .LExclusiveScopeFrameSize - 40
    movq    %rsi, -48(%rbp)
    .seh_savereg %rsi, .LExclusiveScopeFrameSize - 48
    movq    %rbx, -56(%rbp)
    .seh_savereg %rbx, .LExclusiveScopeFrameSize - 56
    .seh_endprologue
    .globl windowsExclusiveBodyStart
windowsExclusiveBodyStart:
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
    .globl unwindPCForExclusiveStub
unwindPCForExclusiveStub:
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
    movq    %rbp, %rcx
    xorl    %edx, %edx
    callq   MRT_CompleteWindowsExceptionReturn
    .globl windowsExclusiveBodyEnd
windowsExclusiveBodyEnd:
    movq    -112(%rbp), %rax
    movapd  -128(%rbp), %xmm0
    movapd  -144(%rbp), %xmm1
    movq     -8(%rbp), %r15
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rdi
    movq    -48(%rbp), %rsi
    movq    -56(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .seh_endproc

    .def ExecuteExclusiveCangjieStub
    .scl 2
    .type 32
    .endef
    .globl ExecuteExclusiveCangjieStub
    .p2align 4, 0x90
ExecuteExclusiveCangjieStub:
    .seh_proc ExecuteExclusiveCangjieStub
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $176, %rsp
    .seh_stackalloc 176
    leaq    176(%rsp), %rbp
    .seh_setframe %rbp, 176
    movq    %r15, -32(%rbp)
    .seh_savereg %r15, 176 - 32
    movq    %r14, -40(%rbp)
    .seh_savereg %r14, 176 - 40
    movq    %r13, -48(%rbp)
    .seh_savereg %r13, 176 - 48
    movq    %r12, -56(%rbp)
    .seh_savereg %r12, 176 - 56
    movq    %rbx, -64(%rbp)
    .seh_savereg %rbx, 176 - 64
    .seh_endprologue
    movq    %rcx, -72(%rbp)
    movq    %r8,  -80(%rbp)
    movq    %r9,  -88(%rbp)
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
    .globl unwindPCForExclusiveStubFull
unwindPCForExclusiveStubFull:
    movq    %rbp, %rcx
    callq   MRT_RestoreTopManagedContextFromN2CStub
    movq    -104(%rbp), %rax
    movapd  -128(%rbp), %xmm0
    movapd  -144(%rbp), %xmm1
    movq    -32(%rbp), %r15
    movq    -40(%rbp), %r14
    movq    -48(%rbp), %r13
    movq    -56(%rbp), %r12
    movq    -64(%rbp), %rbx
    leaq    0(%rbp), %rsp
    popq    %rbp
    retq
    .seh_endproc

    .def GetContextWin64
    .scl 2
    .type 32
    .endef
    .globl GetContextWin64
    .p2align 4, 0x90
GetContextWin64:
    .seh_proc GetContextWin64
    pushq   %rbp
    .seh_pushreg %rbp
    movq    %rsp, %rbp
    .seh_setframe %rbp, 0
    .seh_endprologue
    movq    8(%rbp), %rax
    movq    %rax, (%rcx)
    leaq    16(%rsp), %rax
    movq    %rax, (%rdx)
    popq    %rbp
    retq
    .seh_endproc

// Win64 RestoreContextForEH: populates exact 240B `CalleeSavedRegisterContext`
// (`CalleeSavedRegisterContext.h:77-97`) at 32(%rsp) above 32B shadow space,
// calls `MRT_RestoreContext(&ctx)`, zeroes return regs, restores all Win64
// callee-saved GPRs + XMM6-XMM15 + RBP + RSP, and transfers to landing pad.
    .def RestoreContextForEH
    .scl 2
    .type 32
    .endef
    .globl RestoreContextForEH
    .p2align 4, 0x90
RestoreContextForEH:
    .seh_proc RestoreContextForEH
    pushq   %rsp
    .seh_stackalloc 8
    pushq   %rbp
    .seh_pushreg %rbp
    subq    $.LEHContextFrameSize, %rsp
    .seh_stackalloc .LEHContextFrameSize
    .seh_endprologue

    callq   MRT_GetTopManagedPC
    movq    (.LEHContextFrameSize + 8)(%rsp), %r10
    movq    %rax, (.LEHContextFrameSize + 8)(%rsp)

    movq    %rbx,  (32 + 0x00)(%rsp)
    movq    %rsi,  (32 + 0x08)(%rsp)
    movq    %rdi,  (32 + 0x10)(%rsp)
    movq    %r12,  (32 + 0x18)(%rsp)
    movq    %r13,  (32 + 0x20)(%rsp)
    movq    %r14,  (32 + 0x28)(%rsp)
    movq    %r15,  (32 + 0x30)(%rsp)
    movq    $0,    (32 + 0x38)(%rsp)
    movdqu  %xmm6,  (32 + 0x40)(%rsp)
    movdqu  %xmm7,  (32 + 0x50)(%rsp)
    movdqu  %xmm8,  (32 + 0x60)(%rsp)
    movdqu  %xmm9,  (32 + 0x70)(%rsp)
    movdqu  %xmm10, (32 + 0x80)(%rsp)
    movdqu  %xmm11, (32 + 0x90)(%rsp)
    movdqu  %xmm12, (32 + 0xA0)(%rsp)
    movdqu  %xmm13, (32 + 0xB0)(%rsp)
    movdqu  %xmm14, (32 + 0xC0)(%rsp)
    movdqu  %xmm15, (32 + 0xD0)(%rsp)
    movq    %rbp,   (32 + 0xE0)(%rsp)
    movq    %r10,   (32 + 0xE8)(%rsp)

    leaq    32(%rsp), %rcx
    callq   MRT_RestoreContext

    movq    %rax, %r11
    xorq    %rax, %rax
    xorq    %rdx, %rdx
    xorps   %xmm0, %xmm0
    xorps   %xmm1, %xmm1

    movq    (32 + 0x00)(%rsp), %rbx
    movq    (32 + 0x08)(%rsp), %rsi
    movq    (32 + 0x10)(%rsp), %rdi
    movq    (32 + 0x18)(%rsp), %r12
    movq    (32 + 0x20)(%rsp), %r13
    movq    (32 + 0x28)(%rsp), %r14
    movq    (32 + 0x30)(%rsp), %r15
    movdqu  (32 + 0x40)(%rsp), %xmm6
    movdqu  (32 + 0x50)(%rsp), %xmm7
    movdqu  (32 + 0x60)(%rsp), %xmm8
    movdqu  (32 + 0x70)(%rsp), %xmm9
    movdqu  (32 + 0x80)(%rsp), %xmm10
    movdqu  (32 + 0x90)(%rsp), %xmm11
    movdqu  (32 + 0xA0)(%rsp), %xmm12
    movdqu  (32 + 0xB0)(%rsp), %xmm13
    movdqu  (32 + 0xC0)(%rsp), %xmm14
    movdqu  (32 + 0xD0)(%rsp), %xmm15
    movq    (32 + 0xE0)(%rsp), %rbp
    movq    (32 + 0xE8)(%rsp), %rsp
    jmpq    *%r11
    .seh_endproc

// =============================================================================
// 12. Freestanding Package Lifecycle Return Stubs (`_CGP*`) & Struct `.ti` Placeholders
// =============================================================================

    .macro WinFreestandingPkgStub, symName
    .def \symName
    .scl 2
    .type 32
    .endef
    .globl \symName
    .p2align 4, 0x90
\symName:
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
.Lwin_gate_head:     .ascii "cjcj: CPU feature check failed; missing:"
.Lwin_gate_head_end:
.Lwin_gate_sep:      .ascii " "
.Lwin_gate_sep_end:
.Lwin_gate_nl:       .ascii "\n"
.Lwin_gate_nl_end:
.Lwin_gate_sse3:     .ascii "SSE3"
.Lwin_gate_sse3_end:
.Lwin_gate_ssse3:    .ascii "SSSE3"
.Lwin_gate_ssse3_end:
.Lwin_gate_sse41:    .ascii "SSE4.1"
.Lwin_gate_sse41_end:
.Lwin_gate_sse42:    .ascii "SSE4.2"
.Lwin_gate_sse42_end:
.Lwin_gate_popcnt:   .ascii "POPCNT"
.Lwin_gate_popcnt_end:
.Lwin_gate_cx16:     .ascii "CX16"
.Lwin_gate_cx16_end:
.Lwin_gate_avx:      .ascii "AVX"
.Lwin_gate_avx_end:
.Lwin_gate_f16c:     .ascii "F16C"
.Lwin_gate_f16c_end:
.Lwin_gate_fma:      .ascii "FMA"
.Lwin_gate_fma_end:
.Lwin_gate_osxsave:  .ascii "OSXSAVE"
.Lwin_gate_osxsave_end:
.Lwin_gate_bmi:      .ascii "BMI"
.Lwin_gate_bmi_end:
.Lwin_gate_avx2:     .ascii "AVX2"
.Lwin_gate_avx2_end:
.Lwin_gate_bmi2:     .ascii "BMI2"
.Lwin_gate_bmi2_end:
.Lwin_gate_avx512f:  .ascii "AVX512F"
.Lwin_gate_avx512f_end:
.Lwin_gate_avx512bw: .ascii "AVX512BW"
.Lwin_gate_avx512bw_end:
.Lwin_gate_avx512cd: .ascii "AVX512CD"
.Lwin_gate_avx512cd_end:
.Lwin_gate_avx512dq: .ascii "AVX512DQ"
.Lwin_gate_avx512dq_end:
.Lwin_gate_avx512vl: .ascii "AVX512VL"
.Lwin_gate_avx512vl_end:
.Lwin_gate_movbe:    .ascii "MOVBE"
.Lwin_gate_movbe_end:

    .text
    .p2align 4, 0x90

// Helper: write (rcx=buf, edx=len) to stderr handle in %rsi.
// Caller stack frame already has 48B allocated (32B shadow + arg5 + written DWORD).
.Lwin_gate_write:
    .seh_proc .Lwin_gate_write
    subq    $56, %rsp
    .seh_stackalloc 56
    .seh_endprologue
    movq    $0, 32(%rsp)              // lpOverlapped = NULL (5th arg)
    leaq    40(%rsp), %r9             // lpNumberOfBytesWritten
    movl    %edx, %r8d                // nNumberOfBytesToWrite
    movq    %rcx, %rdx                // lpBuffer
    movq    %rsi, %rcx                // hFile = STD_ERROR_HANDLE
    callq   WriteFile
    addq    $56, %rsp
    retq
    .seh_endproc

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

    .def _CGP_cjcj_cpu_gate
    .scl 2
    .type 32
    .endef
    .globl _CGP_cjcj_cpu_gate
    .p2align 4, 0x90
_CGP_cjcj_cpu_gate:
    .seh_proc _CGP_cjcj_cpu_gate
    pushq   %rbx
    .seh_pushreg %rbx
    pushq   %rsi
    .seh_pushreg %rsi
    pushq   %r12
    .seh_pushreg %r12
    pushq   %r13
    .seh_pushreg %r13
    pushq   %r14
    .seh_pushreg %r14
    pushq   %r15
    .seh_pushreg %r15
    subq    $40, %rsp
    .seh_stackalloc 40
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
    .seh_endproc

// No CRT initialization or loader-lock work. InitCJRuntime owns startup.
    .text
    .globl cjcj_dll_entry
cjcj_dll_entry:
    movl $1, %eax
    retq
"#, options(att_syntax))
