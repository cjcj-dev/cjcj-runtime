// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Layer 0a (`rt_asm`) — Irreducible Linux x86_64 Runtime Assembly Stubs.
// Zero C++ / zero C-header dependencies; standalone ELF System V AMD64 LP64 ABI
// (%r15 = ThreadLocalData*).
//
// Ported from runtime/src/arch/x86_64_linux/:
//   - C2NStub.S (CJ_MCC_C2NStub, CJ_MCC_C2NStubNoFP)
//   - N2CStub.S (CJ_MCC_N2CStub, ExecuteCangjieStub, InitCJLibraryStub,
//                ResolveCycleRefStub, ApplyCangjieMethodStub{,Float32,Float64})
//   - I2NStub.S (CJ_MCC_I2NStub, CJ_MCC_I2NStubEnd)
//   - CalleeSavedStub.S (all C2R stubs, ApplyCJ*Method entry-stack-grow stubs,
//                        LocalRegion stubs, unwindPCForC2RStub{Start,End})
//   - HandleSafepointStub.S (CJ_MCC_HandleSafepoint)
//   - HandleReturnSafepointStub.S (CJ_MCC_HandleReturnSafepoint)
//   - StackGrowStub.S (CJ_MCC_StackGrowStub)
//   - ExclusiveScope.S (CJ_MCC_ExclusiveScope, ExecuteExclusiveCangjieStub)
//   - RestoreContextForEH.S (RestoreContextForEH)
//   - CJThread/src/syscall/src/linux/x86/x86_64/syscall_wrap.S (Syscall3, Syscall6)

#if !defined(__x86_64__)
#error "rt_stubs_x86_64.S supports only x86_64 ELF targets"
#endif

// Only the GNU LP64 ABI has a qualified producer for the NoFP entry.
#if defined(__linux__) && !defined(__OHOS__) && !defined(__ANDROID__) && !defined(__ILP32__)
#define C2N_HAS_NOFP 1
#endif

// =============================================================================
// Callee Target Symbol Binding
// =============================================================================
// Default: call canonical internal C-ABI bridge symbols (resolved via `ld -r
// --defsym` to pure-Cangjie `_CN*` implementations with zero wrapper overhead).
// When assembled with `-DCJCJ_USE_PURE_CN_TARGETS`, the 20 already-frozen
// pure-Cangjie symbols in rt_sync/rt_sched/rt_eh/rt_api are targeted directly.

#ifdef CJCJ_USE_PURE_CN_TARGETS
#define RT_SYM_MRT_FutureWait                _CN7rt_sync18syncLiveFutureWaitHml
#define RT_SYM_MCC_MutexLock                 _CN7rt_sync17syncLiveMutexLockHm
#define RT_SYM_MCC_MutexLockSlowPath         _CN7rt_sync25syncLiveMutexLockSlowPathHm
#define RT_SYM_MCC_MonitorWait               _CN7rt_sync19syncLiveMonitorWaitHml
#define RT_SYM_MCC_MultiConditionMonitorWait _CN7rt_sync24syncLiveMultiMonitorWaitHmml
#define RT_SYM_MRT_Sleep                     _CN7rt_sync13syncLiveSleepHl
#define RT_SYM_MRT_ThreadWait                _CN7rt_sync18syncLiveThreadWaitHv
#define RT_SYM_MRT_ThreadResumeAndWait       _CN7rt_sync27syncLiveThreadResumeAndWaitHm
#define RT_SYM_MRT_ThreadReady               _CN7rt_sync19syncLiveThreadReadyHm
#define RT_SYM_CJ_CJThreadStackGuardGet      _CN8rt_sched22schedLiveStackGuardGetHv
#define RT_SYM_CJ_CJThreadGetHandle          _CN8rt_sched26schedLiveCJThreadGetHandleHv
#define RT_SYM_IsExclusiveCJThread           _CN8rt_sched28schedLiveIsExclusiveCJThreadHm
#define RT_SYM_CJ_SyscallEnter               _CN8rt_sched21schedLiveSyscallEnterHv
#define RT_SYM_CJ_SyscallExit                _CN8rt_sched20schedLiveSyscallExitHv
#define RT_SYM_MCC_ThrowException            _CN5rt_eh13ehThrowObjectHm
#define RT_SYM_MCC_ThrowStackOverflowError   _CN5rt_eh20ehThrowStackOverflowHj
#define RT_SYM_MRT_ThrowPendingException     _CN5rt_eh14ehThrowPendingHm
#define RT_SYM_MRT_GetTopManagedPC           _CN5rt_eh14ehTopManagedPcHv
#define RT_SYM_MCC_StartCpuProfiling         _CN6rt_api26rtApiLiveStartCpuProfilingHv
#define RT_SYM_MCC_StopCpuProfiling          _CN6rt_api25rtApiLiveStopCpuProfilingHi
#else
#define RT_SYM_MRT_FutureWait                MRT_FutureWait
#define RT_SYM_MCC_MutexLock                 MCC_MutexLock
#define RT_SYM_MCC_MutexLockSlowPath         MCC_MutexLockSlowPath
#define RT_SYM_MCC_MonitorWait               MCC_MonitorWait
#define RT_SYM_MCC_MultiConditionMonitorWait MCC_MultiConditionMonitorWait
#define RT_SYM_MRT_Sleep                     MRT_Sleep
#define RT_SYM_MRT_ThreadWait                MRT_ThreadWait
#define RT_SYM_MRT_ThreadResumeAndWait       MRT_ThreadResumeAndWait
#define RT_SYM_MRT_ThreadReady               MRT_ThreadReady
#define RT_SYM_CJ_CJThreadStackGuardGet      CJ_CJThreadStackGuardGet
#define RT_SYM_CJ_CJThreadGetHandle          CJ_CJThreadGetHandle
#define RT_SYM_IsExclusiveCJThread           IsExclusiveCJThread
#define RT_SYM_CJ_SyscallEnter               CJ_SyscallEnter
#define RT_SYM_CJ_SyscallExit                CJ_SyscallExit
#define RT_SYM_MCC_ThrowException            MCC_ThrowException
#define RT_SYM_MCC_ThrowStackOverflowError   MCC_ThrowStackOverflowError
#define RT_SYM_MRT_ThrowPendingException     MRT_ThrowPendingException
#define RT_SYM_MRT_GetTopManagedPC           MRT_GetTopManagedPC
#define RT_SYM_MCC_StartCpuProfiling         MCC_StartCpuProfiling
#define RT_SYM_MCC_StopCpuProfiling          MCC_StopCpuProfiling
#endif

// =============================================================================
// Shared x86_64 All-Register Save Layout (inlined from Common/X86StubLayout.h)
// =============================================================================
// Shared by HandleSafepoint, HandleReturnSafepoint, and StackGrow stubs.
#define MRT_X86_STUB_GPR_BYTES    120
#define MRT_X86_STUB_VECTOR_BYTES 264

#define MRT_X86_STUB_GPRS(V) \
    V(rax, RAX, -8) V(rbx, RBX, -16) V(rcx, RCX, -24) V(rdx, RDX, -32) \
    V(rdi, RDI, -40) V(rsi, RSI, -48) V(rsp, RSP, -56) V(r8, R8, -64) \
    V(r9, R9, -72) V(r10, R10, -80) V(r11, R11, -88) V(r12, R12, -96) \
    V(r13, R13, -104) V(r14, R14, -112) V(r15, R15, -120)

#define MRT_X86_STUB_XMMS(V) \
    V(xmm0, XMM0, 0) V(xmm1, XMM1, 16) V(xmm2, XMM2, 32) V(xmm3, XMM3, 48) \
    V(xmm4, XMM4, 64) V(xmm5, XMM5, 80) V(xmm6, XMM6, 96) V(xmm7, XMM7, 112) \
    V(xmm8, XMM8, 128) V(xmm9, XMM9, 144) V(xmm10, XMM10, 160) V(xmm11, XMM11, 176) \
    V(xmm12, XMM12, 192) V(xmm13, XMM13, 208) V(xmm14, XMM14, 224) V(xmm15, XMM15, 240)

// Assembly-time offset verification: each push must land at its exact slot.
#define MRT_X86_STUB_PUSH(reg, id, off) \
    pushq %reg; .set mrt_stub_depth, mrt_stub_depth + 8; \
    .if -mrt_stub_depth != off; .error "stub GPR offset mismatch"; .endif; \
    .cfi_rel_offset %reg, off;
#define MRT_X86_STUB_SAVE_XMM(reg, id, off)    movapd %reg, off(%rsp);
#define MRT_X86_STUB_RESTORE_XMM(reg, id, off) movapd off(%rsp), %reg;

// =============================================================================
// 1. C2NStub (CJ_MCC_C2NStub, CJ_MCC_C2NStubNoFP)
// =============================================================================
#define C2N_STUB_FRAME_SIZE (8 * 30)

    .text
    .p2align 4
#ifdef C2N_HAS_NOFP
    // Separate initial-state FDE; merges into CJ_MCC_C2NStub framed body and
    // shares canonical unwindPCForC2NStub.
    .global CJ_MCC_C2NStubNoFP
    .type   CJ_MCC_C2NStubNoFP, @function
CJ_MCC_C2NStubNoFP:
    .cfi_startproc
    movl    $1, %r10d
    jmp     .L_c2n_common
    .cfi_endproc
    .size   CJ_MCC_C2NStubNoFP, .-CJ_MCC_C2NStubNoFP
#endif

    .p2align 4
    .global CJ_MCC_C2NStub
    .type   CJ_MCC_C2NStub, @function
CJ_MCC_C2NStub:
    .cfi_startproc
#ifdef C2N_HAS_NOFP
    xorl    %r10d, %r10d
.L_c2n_common:
#endif
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $C2N_STUB_FRAME_SIZE, %rsp
#ifdef C2N_HAS_NOFP
    movl    %r10d, -228(%rbp)
#endif

    movq    %r15, -8(%rbp)
    movq    %r14, -16(%rbp)
    movq    %r13, -24(%rbp)
    movq    %r12, -32(%rbp)
    movq    %rbx, -40(%rbp)
    .cfi_rel_offset %rbx, -40
    .cfi_rel_offset %r12, -32
    .cfi_rel_offset %r13, -24
    .cfi_rel_offset %r14, -16
    .cfi_rel_offset %r15, -8

    // Save arg0..arg5 + %rax (varargs vector count)
    movq    %rdi, -48(%rbp)
    movq    %rsi, -56(%rbp)
    movq    %rdx, -64(%rbp)
    movq    %rcx, -72(%rbp)
    movq    %r8,  -80(%rbp)
    movq    %r9,  -88(%rbp)
    movq    %rax, -96(%rbp)
#ifdef C2N_HAS_NOFP
    cmpl    $0, -228(%rbp)
    jne     .L_c2n_args_saved
#endif
    movapd  %xmm0, -112(%rbp)
    movapd  %xmm1, -128(%rbp)
    movapd  %xmm2, -144(%rbp)
    movapd  %xmm3, -160(%rbp)
    movapd  %xmm4, -176(%rbp)
    movapd  %xmm5, -192(%rbp)
    movapd  %xmm6, -208(%rbp)
    movapd  %xmm7, -224(%rbp)
#ifdef C2N_HAS_NOFP
.L_c2n_args_saved:
#endif

    .global unwindPCForC2NStubStart
unwindPCForC2NStubStart:
    callq   RT_SYM_CJ_CJThreadStackGuardGet@PLT
    // rbx = cpStackSize
    movq    16(%rbp), %rbx
    addq    %rbx, %rax
    cmpq    %rax, %rsp
    jbe     .L_c2n_stack_check_fail

    movq    %rbp, %rsi             // fa = rbp
    call    .L_c2n_current_pc
.L_c2n_current_pc:
    .global unwindPCForC2NStub
unwindPCForC2NStub:
    popq    %rdi                   // pc = unwindPCForC2NStub
    movq    %r15, %rdx             // threadLocalData
    callq   MRT_C2N_Enter@PLT      // merged: SaveC2NContext + EnterSaferegion
    movb    %al, -232(%rbp)
#ifdef __OHOS__
    movl    $0, -228(%rbp)
    movq    %rsp, %rdi
    callq   MRT_UpdateStackTop@PLT
#endif

    // Save rsp before copying stack arguments arg6, arg7, ...
    movq    %rsp, -240(%rbp)

    // rbx = cpStackSize, r12 = calleeAddr
    movq    16(%rbp), %rbx
    movq    24(%rbp), %r12

    movq    %rbp, %r14
    addq    $32,  %r14
    addq    %rbx, %r14
    movq    %rbp, %r13
    addq    $32,  %r13

#ifdef __OHOS__
    testq   %rax, %rax
    jz      .L_c2n_copy
    movq    %rax, %rsp
    movl    $1, -228(%rbp)
#endif
.L_c2n_copy:
    cmpq    %r13, %r14
    jle     .L_c2n_copy_end
    subq    $8, %r14
    movq    0(%r14), %r15
    pushq   %r15
    jmp     .L_c2n_copy
.L_c2n_copy_end:

    // Restore arg0..arg5 + %rax + xmm0..xmm7
    movq    -48(%rbp), %rdi
    movq    -56(%rbp), %rsi
    movq    -64(%rbp), %rdx
    movq    -72(%rbp), %rcx
    movq    -80(%rbp), %r8
    movq    -88(%rbp), %r9
    movq    -96(%rbp), %rax
#ifdef C2N_HAS_NOFP
    cmpl    $0, -228(%rbp)
    jne     .L_c2n_args_restored
#endif
    movapd  -112(%rbp), %xmm0
    movapd  -128(%rbp), %xmm1
    movapd  -144(%rbp), %xmm2
    movapd  -160(%rbp), %xmm3
    movapd  -176(%rbp), %xmm4
    movapd  -192(%rbp), %xmm5
    movapd  -208(%rbp), %xmm6
    movapd  -224(%rbp), %xmm7
#ifdef C2N_HAS_NOFP
.L_c2n_args_restored:
#endif

    callq   *%r12

    // Save return registers (%rax, %rdx, %xmm0, %xmm1)
    movq    %rdx, -48(%rbp)
    movq    %rax, -56(%rbp)
#ifdef C2N_HAS_NOFP
    cmpl    $0, -228(%rbp)
    jne     .L_c2n_result_saved
#endif
    movapd  %xmm0, -80(%rbp)
    movapd  %xmm1, -96(%rbp)
#ifdef C2N_HAS_NOFP
.L_c2n_result_saved:
#endif

    // Restore rsp prior to arg copy and leave saferegion / C2N context
    movq    -240(%rbp), %rsp
    movzbl  -232(%rbp), %edi
#ifdef __OHOS__
    movl    -228(%rbp), %esi
#endif
    callq   MRT_C2N_Leave@PLT      // returns refreshed ThreadLocalData*
    movq    %rax, -8(%rbp)

    // Restore return registers
    movq    -48(%rbp), %rdx
    movq    -56(%rbp), %rax
#ifdef C2N_HAS_NOFP
    cmpl    $0, -228(%rbp)
    jne     .L_c2n_result_restored
#endif
    movapd  -80(%rbp), %xmm0
    movapd  -96(%rbp), %xmm1
#ifdef C2N_HAS_NOFP
.L_c2n_result_restored:
#endif

    .global unwindPCForC2NStubEnd
unwindPCForC2NStubEnd:
    .cfi_remember_state
.L_c2n_stack_check:
    // Drop caller-pushed calleeAddr & cpStackSize (16 bytes) while preserving caller rbp & ra
    movq    0(%rbp), %r12
    movq    %r12, 16(%rbp)
    movq    8(%rbp), %r12
    movq    %r12, 24(%rbp)
    addq    $16, %rsp
    addq    $C2N_STUB_FRAME_SIZE, %rsp

    movq    -8(%rbp),  %r15
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rbx

    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_restore_state
    .global unwindPCForC2NFailureStart
unwindPCForC2NFailureStart:
.L_c2n_stack_check_fail:
    callq   RT_SYM_MCC_ThrowStackOverflowError@PLT
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, -8(%rbp)
    jmp     .L_c2n_stack_check
    .global unwindPCForC2NFailureEnd
unwindPCForC2NFailureEnd:
    .cfi_endproc
    .size   CJ_MCC_C2NStub, .-CJ_MCC_C2NStub

// =============================================================================
// 2. N2CStub & Native-to-Managed Entry Stubs
// =============================================================================
#define N2C_STUB_FRAME_SIZE (8 * 38)

    .p2align 4
    .global CJ_MCC_N2CStub
    .type   CJ_MCC_N2CStub, @function
CJ_MCC_N2CStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $N2C_STUB_FRAME_SIZE, %rsp

    movq    %r15, -72(%rbp)
    movq    %r14, -80(%rbp)
    movq    %r13, -88(%rbp)
    movq    %r12, -96(%rbp)
    movq    %rbx, -104(%rbp)
    .cfi_rel_offset %rbx, -104
    .cfi_rel_offset %r12, -96
    .cfi_rel_offset %r13, -88
    .cfi_rel_offset %r14, -80
    .cfi_rel_offset %r15, -72

    // Save arg0..arg5 + %rax + xmm0..xmm7
    movq    %rdi,  -112(%rbp)
    movq    %rsi,  -120(%rbp)
    movq    %rdx,  -128(%rbp)
    movq    %rcx,  -136(%rbp)
    movq    %r8,   -144(%rbp)
    movq    %r9,   -152(%rbp)
    movq    %rax,  -160(%rbp)
    movapd  %xmm0, -176(%rbp)
    movapd  %xmm1, -192(%rbp)
    movapd  %xmm2, -208(%rbp)
    movapd  %xmm3, -224(%rbp)
    movapd  %xmm4, -240(%rbp)
    movapd  %xmm5, -256(%rbp)
    movapd  %xmm6, -272(%rbp)
    movapd  %xmm7, -288(%rbp)

    callq   MRT_NewForeignCJThread@PLT
    movb    %al, -60(%rbp)

    callq   MRT_LeaveSaferegion@PLT
    movb    %al, -64(%rbp)

    movq    %rbp, %rdi
    callq   MRT_SaveTopManagedContextToN2CStub@PLT
#ifdef __OHOS__
    callq   CJ_GetUIThreadStackTop@PLT
    testq   %rax, %rax
    jz      .L_n2c_setstack_end
    movq    %rax, -296(%rbp)
    movq    %rsp, %rdi
    callq   CJ_PushUIThreadStackTop@PLT
    movq    -296(%rbp), %rax
.L_n2c_setstack_end:
#endif

    movq    %rsp, -296(%rbp)

    // rbx = cpStackSize, r12 = calleeAddr
    movq    16(%rbp), %rbx
    movq    24(%rbp), %r12

    movq    %rbp, %r14
    addq    $32,  %r14
    addq    %rbx, %r14
    movq    %rbp, %r13
    addq    $32,  %r13

#ifdef __OHOS__
    testq   %rax, %rax
    jz      .L_n2c_copy
    movq    %rax, %rsp
#endif
.L_n2c_copy:
    cmpq    %r13, %r14
    jle     .L_n2c_copy_end
    subq    $8, %r14
    movq    0(%r14), %r15
    pushq   %r15
    jmp     .L_n2c_copy
.L_n2c_copy_end:
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15

    movq    $0, %rdi
    callq   MRT_SetNativeStackPin@PLT

    movq    -112(%rbp), %rdi
    movq    -120(%rbp), %rsi
    movq    -128(%rbp), %rdx
    movq    -136(%rbp), %rcx
    movq    -144(%rbp), %r8
    movq    -152(%rbp), %r9
    movq    -160(%rbp), %rax
    movapd  -176(%rbp), %xmm0
    movapd  -192(%rbp), %xmm1
    movapd  -208(%rbp), %xmm2
    movapd  -224(%rbp), %xmm3
    movapd  -240(%rbp), %xmm4
    movapd  -256(%rbp), %xmm5
    movapd  -272(%rbp), %xmm6
    movapd  -288(%rbp), %xmm7

    callq   *%r12
    .global unwindPCForN2CStub
unwindPCForN2CStub:

    movq    %rdx,  -112(%rbp)
    movq    %rax,  -120(%rbp)
    movapd  %xmm0, -144(%rbp)
    movapd  %xmm1, -160(%rbp)

    movq    $1, %rdi
    callq   MRT_SetNativeStackPin@PLT

    movq    %rbp, %rdi
    callq   MRT_RestoreTopManagedContextFromN2CStub@PLT
    movb    -60(%rbp), %al
    cmpb    $0, %al
    je      .L_n2c_no_need_end
    callq   MRT_EndForeignCJThread@PLT
    cmpq    $1, %rax
    je      .L_n2c_none_enter
.L_n2c_no_need_end:
    movb    -64(%rbp), %al
    cmpb    $0, %al
    je      .L_n2c_none_enter
    movq    $0, %rdi
    callq   MRT_EnterSaferegion@PLT
.L_n2c_none_enter:

#ifdef __OHOS__
    callq   CJ_GetUIThreadStackTop@PLT
    testq   %rax, %rax
    jz      .L_n2c_restore_sp
    movq    %rax, %rsp
    callq   CJ_PopUIThreadStackTop@PLT
    jmp     .L_n2c_restore_sp_end
#endif
.L_n2c_restore_sp:
    movq    -296(%rbp), %rsp
.L_n2c_restore_sp_end:

    movq    -112(%rbp), %rdx
    movq    -120(%rbp), %rax
    movapd  -144(%rbp), %xmm0
    movapd  -160(%rbp), %xmm1

    addq    $N2C_STUB_FRAME_SIZE, %rsp

    movq    0(%rbp), %r12
    movq    %r12, 16(%rbp)
    movq    8(%rbp), %r12
    movq    %r12, 24(%rbp)
    addq    $16, %rsp

    movq    -72(%rbp),  %r15
    movq    -80(%rbp),  %r14
    movq    -88(%rbp),  %r13
    movq    -96(%rbp),  %r12
    movq    -104(%rbp), %rbx

    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   CJ_MCC_N2CStub, .-CJ_MCC_N2CStub

    .p2align 4
    .global ExecuteCangjieStub
    .type   ExecuteCangjieStub, @function
ExecuteCangjieStub:
    .cfi_startproc
    pushq   %r15
    .cfi_adjust_cfa_offset 8
    movq    %r8, %r15
    callq   *%rcx
    popq    %r15
    .cfi_adjust_cfa_offset -8
    retq
    .cfi_endproc
    .size   ExecuteCangjieStub, .-ExecuteCangjieStub

    .p2align 4
    .global InitCJLibraryStub
    .type   InitCJLibraryStub, @function
InitCJLibraryStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    movq    %rdi, %r11
    pushq   %r11
    pushq   $0
    callq   CJ_MCC_N2CStub@PLT
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   InitCJLibraryStub, .-InitCJLibraryStub

    .p2align 4
    .global ResolveCycleRefStub
    .type   ResolveCycleRefStub, @function
ResolveCycleRefStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    movq    %rdi, %r11
    pushq   %r11
    pushq   $0
    movq    %rsi, %rdi
    movq    %rdx, %rsi
    callq   CJ_MCC_N2CStub@PLT
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   ResolveCycleRefStub, .-ResolveCycleRefStub

#ifdef __OHOS__
    .p2align 4
    .global CJ_MRT_ARKTS_CreateEngineStub
    .type   CJ_MRT_ARKTS_CreateEngineStub, @function
CJ_MRT_ARKTS_CreateEngineStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    movq    %rsp, %r12
    callq   CJ_MRT_ARKTS_CreateEngine@PLT
    movq    %r12, %rsp
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   CJ_MRT_ARKTS_CreateEngineStub, .-CJ_MRT_ARKTS_CreateEngineStub
#endif

    .p2align 4
    .global ApplyCangjieMethodStub
    .type   ApplyCangjieMethodStub, @function
    .global ApplyCangjieMethodStubFloat32
    .type   ApplyCangjieMethodStubFloat32, @function
    .global ApplyCangjieMethodStubFloat64
    .type   ApplyCangjieMethodStubFloat64, @function
ApplyCangjieMethodStub:
ApplyCangjieMethodStubFloat32:
ApplyCangjieMethodStubFloat64:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $N2C_STUB_FRAME_SIZE, %rsp

    movq    %r15, -72(%rbp)
    movq    %r14, -80(%rbp)
    movq    %r13, -88(%rbp)
    movq    %r12, -96(%rbp)
    movq    %rbx, -104(%rbp)
    .cfi_rel_offset %rbx, -104
    .cfi_rel_offset %r12, -96
    .cfi_rel_offset %r13, -88
    .cfi_rel_offset %r14, -80
    .cfi_rel_offset %r15, -72

    movq    %rdi, %r10             // args buffer
    movq    %rsi, %r12             // stackSize
    movq    %rdx, %r13             // target func
    movq    %rcx, %r14             // threadData

    // kRegArgsSize * 8 = 112 (6 GPR + 8 FPR)
    movq    %r10, %rdi
    addq    $112, %rdi
    movq    %r10, %rsi
    addq    $112, %rsi
    addq    %r12, %rsi

.L_apply_copy_args:
    cmpq    %rdi, %rsi
    jle     .L_apply_copy_args_end
    subq    $8, %rsi
    movq    (%rsi), %rdx
    pushq   %rdx
    jmp     .L_apply_copy_args
.L_apply_copy_args_end:

    movq    0(%r10),  %rdi
    movq    8(%r10),  %rsi
    movq    16(%r10), %rdx
    movq    24(%r10), %rcx
    movq    32(%r10), %r8
    movq    40(%r10), %r9

    addq    $48, %r10
    movsd   0(%r10),  %xmm0
    movsd   8(%r10),  %xmm1
    movsd   16(%r10), %xmm2
    movsd   24(%r10), %xmm3
    movsd   32(%r10), %xmm4
    movsd   40(%r10), %xmm5
    movsd   48(%r10), %xmm6
    movsd   56(%r10), %xmm7

    movq    %r14, %r15
    callq   *%r13

    movq    %rdx,  -112(%rbp)
    movq    %rax,  -120(%rbp)
    movsd   %xmm0, -144(%rbp)
    movsd   %xmm1, -160(%rbp)

    movq    -112(%rbp), %rdx
    movq    -120(%rbp), %rax
    movsd   -144(%rbp), %xmm0
    movsd   -160(%rbp), %xmm1

    addq    %r12, %rsp
    addq    $N2C_STUB_FRAME_SIZE, %rsp

    movq    -72(%rbp),  %r15
    movq    -80(%rbp),  %r14
    movq    -88(%rbp),  %r13
    movq    -96(%rbp),  %r12
    movq    -104(%rbp), %rbx

    popq    %rbp
    .cfi_adjust_cfa_offset -8
    retq
    .cfi_endproc
    .size   ApplyCangjieMethodStub, .-ApplyCangjieMethodStub

// =============================================================================
// 3. I2NStub (CJ_MCC_I2NStub, CJ_MCC_I2NStubEnd)
// =============================================================================
#define I2N_STUB_FRAME_SIZE (8 * 30)

    .p2align 4
    .global CJ_MCC_I2NStub
    .type   CJ_MCC_I2NStub, @function
CJ_MCC_I2NStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $I2N_STUB_FRAME_SIZE, %rsp

    movq    %rdi, -8(%rbp)
    movq    %rsi, -16(%rbp)
    movq    %rdx, -24(%rbp)
    movq    %rcx, -32(%rbp)
    movq    %r8,  -40(%rbp)        // calleeAddr
    movq    %r9,  -48(%rbp)        // threadLocalData
    movq    %rax, -56(%rbp)

    movapd  %xmm0, -80(%rbp)
    movapd  %xmm1, -96(%rbp)
    movapd  %xmm2, -112(%rbp)
    movapd  %xmm3, -128(%rbp)
    movapd  %xmm4, -144(%rbp)
    movapd  %xmm5, -160(%rbp)
    movapd  %xmm6, -176(%rbp)
    movapd  %xmm7, -192(%rbp)

    call    .L_i2n_current_pc
.L_i2n_current_pc:
    popq    %rdi
    movq    %rbp, %rsi
    movq    -48(%rbp), %rdx
    callq   MRT_SaveC2NContext@PLT

    movq    $0, %rdi
    callq   MRT_EnterSaferegion@PLT

    movq    -8(%rbp),  %rdi
    movq    -16(%rbp), %rsi
    movq    -24(%rbp), %rdx
    movq    -32(%rbp), %rcx
    movq    -56(%rbp), %rax

    movapd  -80(%rbp),  %xmm0
    movapd  -96(%rbp),  %xmm1
    movapd  -112(%rbp), %xmm2
    movapd  -128(%rbp), %xmm3
    movapd  -144(%rbp), %xmm4
    movapd  -160(%rbp), %xmm5
    movapd  -176(%rbp), %xmm6
    movapd  -192(%rbp), %xmm7

    movq    -40(%rbp), %r10
    callq   *%r10

    movq    %rax,  -200(%rbp)
    movq    %rdx,  -208(%rbp)
    movapd  %xmm0, -224(%rbp)
    movapd  %xmm1, -240(%rbp)

    callq   MRT_LeaveNative@PLT

    movq    -48(%rbp), %rdi
    callq   MRT_DeleteC2NContext@PLT

    movq    $0, %rdi
    callq   RT_SYM_MRT_ThrowPendingException@PLT

    movq    -200(%rbp), %rax
    movq    -208(%rbp), %rdx
    movapd  -224(%rbp), %xmm0
    movapd  -240(%rbp), %xmm1

    movq    %rbp, %rsp
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   CJ_MCC_I2NStub, .-CJ_MCC_I2NStub

    .global CJ_MCC_I2NStubEnd
    .type   CJ_MCC_I2NStubEnd, @function
CJ_MCC_I2NStubEnd:
    nop
    .size   CJ_MCC_I2NStubEnd, .-CJ_MCC_I2NStubEnd

// =============================================================================
// 4. CalleeSavedStub, ApplyCJRegistersStub & LocalRegionStub (C2R range)
// =============================================================================
// All C2R stubs MUST stay contiguous between unwindPCForC2RStubStart and
// unwindPCForC2RStubEnd so rt_eh::ehFrameIsC2R classifies them accurately.
#define C2R_STUB_FRAME_SIZE     (8 * 8)
#define APPLYCJ_STUB_FRAME_SIZE (8 * 12)

    .macro CalleeSavedRegistersStub, funcName, funcNameStub
    .p2align 4
    .global \funcNameStub
    .type   \funcNameStub, @function
\funcNameStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $C2R_STUB_FRAME_SIZE, %rsp

    movq    %r15, -8(%rbp)
    movq    %r14, -16(%rbp)
    movq    %r13, -24(%rbp)
    movq    %r12, -32(%rbp)
    movq    %rbx, -40(%rbp)
    .cfi_rel_offset %rbx, -40
    .cfi_rel_offset %r12, -32
    .cfi_rel_offset %r13, -24
    .cfi_rel_offset %r14, -16
    .cfi_rel_offset %r15, -8

    callq   \funcName@PLT
#if defined(__linux__) && !defined(__ANDROID__) && !defined(__OHOS__)
    movq    cj_carrier_tls_slot@GOTTPOFF(%rip), %r15
    movq    %fs:(%r15), %r15
#else
    movq    %rax, -8(%rbp)
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15
    movq    -8(%rbp), %rax
#endif
    addq    $C2R_STUB_FRAME_SIZE, %rsp

    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rbx

    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   \funcNameStub, .-\funcNameStub
    .endm

    .macro ApplyCJRegistersStub, funcName, funcNameStub, hasReceiver
    .p2align 4
    .global \funcNameStub
    .type   \funcNameStub, @function
\funcNameStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $APPLYCJ_STUB_FRAME_SIZE, %rsp

    movq    %r15, -8(%rbp)
    movq    %r14, -16(%rbp)
    movq    %r13, -24(%rbp)
    movq    %r12, -32(%rbp)
    movq    %rbx, -40(%rbp)
    .cfi_rel_offset %rbx, -40
    .cfi_rel_offset %r12, -32
    .cfi_rel_offset %r13, -24
    .cfi_rel_offset %r14, -16
    .cfi_rel_offset %r15, -8

    movq    %rdi, -72(%rbp)
    movq    %rsi, -64(%rbp)
    movq    %rdx, -56(%rbp)
    movq    %rcx, -48(%rbp)
    callq   MRT_ArmEntryStackGrow@PLT
1:
    movq    -72(%rbp), %rdi
    movq    -64(%rbp), %rsi
    movq    -56(%rbp), %rdx
    movq    -48(%rbp), %rcx
    callq   \funcName@PLT
    movq    %rax, -80(%rbp)

    callq   MRT_TakeEntryStackGrowRequest@PLT
    testq   %rax, %rax
    jz      2f
    movq    %rax, -88(%rbp)

    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %rcx
    movq    %rbp, %rsi
    movq    $1, %rdx
    leaq    3f(%rip), %rdi
    callq   MRT_UpdateUwContext@PLT

    movq    %rbp, %rdi
    movq    -88(%rbp), %rsi
    leaq    -72(%rbp), %rdx
    movq    $\hasReceiver, %rcx
    callq   MRT_EntryStackGrow@PLT
3:
    addq    %rax, %rsp
    addq    %rax, %rbp

    movq    %rax, %rdi
    callq   MRT_FreeOldStack@PLT

    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %rdi
    callq   MRT_DeleteC2NContext@PLT
    jmp     1b
2:
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15

    addq    $APPLYCJ_STUB_FRAME_SIZE, %rsp

    movq    -80(%rbp), %rax
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rbx

    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   \funcNameStub, .-\funcNameStub
    .endm

    .macro LocalRegionStub, funcName, funcNameStub
    .p2align 4
    .global \funcNameStub
    .type   \funcNameStub, @function
\funcNameStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $C2R_STUB_FRAME_SIZE, %rsp

    movq    %r15, -8(%rbp)
    movq    %r14, -16(%rbp)
    movq    %r13, -24(%rbp)
    movq    %r12, -32(%rbp)
    movq    %rbx, -40(%rbp)
    .cfi_rel_offset %rbx, -40
    .cfi_rel_offset %r12, -32
    .cfi_rel_offset %r13, -24
    .cfi_rel_offset %r14, -16
    .cfi_rel_offset %r15, -8

    movq    0(%rbp), %rdi
    callq   \funcName@PLT

    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15

    addq    $C2R_STUB_FRAME_SIZE, %rsp

    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rbx

    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   \funcNameStub, .-\funcNameStub
    .endm

    .global unwindPCForC2RStubStart
unwindPCForC2RStubStart:
    CalleeSavedRegistersStub MCC_PackageInitBegin CJ_MCC_PackageInitBegin
    CalleeSavedRegistersStub MCC_PackageInitComplete CJ_MCC_PackageInitComplete
    CalleeSavedRegistersStub MCC_PackageInitFail CJ_MCC_PackageInitFail
    CalleeSavedRegistersStub MCC_PackageInitAbort CJ_MCC_PackageInitAbort
    CalleeSavedRegistersStub MCC_NewObject CJ_MCC_NewObject
    CalleeSavedRegistersStub MCC_NewWeakRefObject CJ_MCC_NewWeakRefObject
    CalleeSavedRegistersStub MCC_NewObjArray CJ_MCC_NewObjArray
    CalleeSavedRegistersStub MCC_NewArray CJ_MCC_NewArray
    CalleeSavedRegistersStub MCC_NewArray8 CJ_MCC_NewArray8
    CalleeSavedRegistersStub MCC_NewArray16 CJ_MCC_NewArray16
    CalleeSavedRegistersStub MCC_NewArray32 CJ_MCC_NewArray32
    CalleeSavedRegistersStub MCC_NewArray64 CJ_MCC_NewArray64
    CalleeSavedRegistersStub MCC_InvokeGCImpl CJ_MCC_InvokeGC
    CalleeSavedRegistersStub MCC_ReferenceInvokeFinalize CJ_MCC_ReferenceInvokeFinalize
    CalleeSavedRegistersStub MCC_ReferenceWaitPending CJ_MCC_ReferenceWaitPending
    CalleeSavedRegistersStub MCC_OnFinalizerCreated CJ_MCC_OnFinalizerCreated
    CalleeSavedRegistersStub MCC_FillInStackTraceImpl CJ_MCC_FillInStackTrace
    .global CJ_MCC_FillInStackTraceImpl
    .set    CJ_MCC_FillInStackTraceImpl, CJ_MCC_FillInStackTrace
    CalleeSavedRegistersStub MCC_StringDedupCanonicalImpl CJ_MCC_StringDedupCanonical
    .global CJ_MCC_StringDedupCanonicalImpl
    .set    CJ_MCC_StringDedupCanonicalImpl, CJ_MCC_StringDedupCanonical
    CalleeSavedRegistersStub MCC_DecodeStackTraceImpl CJ_MCC_DecodeStackTrace
    CalleeSavedRegistersStub MCC_GetAllThreadSnapshotImpl CJ_MCC_GetAllThreadSnapshot
    CalleeSavedRegistersStub MCC_GetCurrentThreadSnapshotImpl CJ_MCC_GetCurrentThreadSnapshot
    CalleeSavedRegistersStub MCC_AcquireRawData CJ_MCC_AcquireRawData
    CalleeSavedRegistersStub RT_SYM_MRT_FutureWait CJ_MCC_FutureWait
    CalleeSavedRegistersStub RT_SYM_MCC_MutexLock CJ_MCC_MutexLock
    CalleeSavedRegistersStub RT_SYM_MCC_MutexLockSlowPath CJ_MCC_MutexLockSlowPath
    CalleeSavedRegistersStub RT_SYM_MCC_MonitorWait CJ_MCC_MonitorWait
    CalleeSavedRegistersStub RT_SYM_MCC_MultiConditionMonitorWait CJ_MCC_MultiConditionMonitorWait
    CalleeSavedRegistersStub RT_SYM_MRT_Sleep CJ_MRT_Sleep
    CalleeSavedRegistersStub RT_SYM_MRT_ThreadWait CJ_MRT_ThreadWait
    CalleeSavedRegistersStub RT_SYM_MRT_ThreadResumeAndWait CJ_MRT_ThreadResumeAndWait
    CalleeSavedRegistersStub RT_SYM_MRT_ThreadReady CJ_MRT_ThreadReady
    CalleeSavedRegistersStub MCC_NewPinnedObject CJ_MCC_NewPinnedObject
    CalleeSavedRegistersStub MCC_NewCJThread CJ_MCC_NewCJThread
    CalleeSavedRegistersStub MCC_NewCJThreadNoReturn CJ_MCC_NewCJThreadNoReturn
    ApplyCJRegistersStub MCC_ApplyCJInstanceMethod CJ_MCC_ApplyCJInstanceMethod 1
    ApplyCJRegistersStub MCC_ApplyCJStaticMethod CJ_MCC_ApplyCJStaticMethod 0
    ApplyCJRegistersStub MCC_ApplyCJGenericInstanceMethod CJ_MCC_ApplyCJGenericInstanceMethod 1
    ApplyCJRegistersStub MCC_ApplyCJGenericStaticMethod CJ_MCC_ApplyCJGenericStaticMethod 0
    CalleeSavedRegistersStub MCC_GetMethodAnnotations CJ_MCC_GetMethodAnnotations
    CalleeSavedRegistersStub MCC_GetInstanceFieldAnnotations CJ_MCC_GetInstanceFieldAnnotations
    CalleeSavedRegistersStub MCC_GetStaticFieldAnnotations CJ_MCC_GetStaticFieldAnnotations
    CalleeSavedRegistersStub MCC_GetParameterAnnotations CJ_MCC_GetParameterAnnotations
    CalleeSavedRegistersStub MCC_GetTypeInfoAnnotations CJ_MCC_GetTypeInfoAnnotations
    CalleeSavedRegistersStub MCC_GetInstanceFieldValue CJ_MCC_GetInstanceFieldValue
    CalleeSavedRegistersStub MCC_GetStaticFieldValue CJ_MCC_GetStaticFieldValue
    CalleeSavedRegistersStub MCC_NewArrayGeneric CJ_MCC_NewArrayGeneric
    CalleeSavedRegistersStub MCC_DumpCJHeapData CJ_MCC_DumpCJHeapData
    CalleeSavedRegistersStub MCC_NewAndInitEnumTupleObject CJ_MCC_NewAndInitEnumTupleObject
    CalleeSavedRegistersStub MCC_GetAssociatedValues CJ_MCC_GetAssociatedValues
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
#ifndef CJCJ_DIRECT_THROW
    CalleeSavedRegistersStub RT_SYM_MCC_ThrowException CJ_MCC_ThrowException
#endif
    CalleeSavedRegistersStub RT_SYM_MCC_ThrowStackOverflowError CJ_MCC_ThrowStackOverflowError
    CalleeSavedRegistersStub MCC_LoadPackage CJ_MCC_LoadPackage
    CalleeSavedRegistersStub MCC_GetSubPackages CJ_MCC_GetSubPackages
    CalleeSavedRegistersStub RT_SYM_MCC_StartCpuProfiling CJ_MCC_StartCpuProfiling
    CalleeSavedRegistersStub RT_SYM_MCC_StopCpuProfiling CJ_MCC_StopCpuProfiling
    CalleeSavedRegistersStub MCC_SetReferenceMethods CJ_MCC_SetReferenceMethods
    CalleeSavedRegistersStub MRT_PreInitializePackage CJ_MRT_PreInitializePackage
    .global unwindPCForC2RStubEnd
unwindPCForC2RStubEnd:

// =============================================================================
// 5. HandleSafepointStub (CJ_MCC_HandleSafepoint)
// =============================================================================
    .p2align 4
    .global CJ_MCC_HandleSafepoint
    .type   CJ_MCC_HandleSafepoint, @function
CJ_MCC_HandleSafepoint:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp

    .set mrt_stub_depth, 0
    MRT_X86_STUB_GPRS(MRT_X86_STUB_PUSH)
    .if mrt_stub_depth != MRT_X86_STUB_GPR_BYTES
    .error "stub GPR area size mismatch"
    .endif

    subq    $MRT_X86_STUB_VECTOR_BYTES, %rsp
    MRT_X86_STUB_XMMS(MRT_X86_STUB_SAVE_XMM)

    .global unwindPCForSafepointHandlerStubStart
unwindPCForSafepointHandlerStubStart:
    movq    %rbp, %rsi
    movq    %r15, %rcx
    movq    $3,   %rdx
    leaq    unwindPCForSafepointHandlerStub(%rip), %rdi
    callq   MRT_UpdateUwContext@PLT

    movq    %r15, %rdi
    callq   HandleSafepoint@PLT
    .global unwindPCForSafepointHandlerStub
unwindPCForSafepointHandlerStub:
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15
    movq    %rax, %rdi
    callq   MRT_DeleteC2NContext@PLT

    .global unwindPCForSafepointHandlerStubEnd
unwindPCForSafepointHandlerStubEnd:
    MRT_X86_STUB_XMMS(MRT_X86_STUB_RESTORE_XMM)
    addq    $MRT_X86_STUB_VECTOR_BYTES, %rsp

    // Discard saved %r15 slot (%r15 already refreshed from MRT_GetThreadLocalData)
    popq    %rax
    .cfi_restore %rax
    popq    %r14
    .cfi_restore %r14
    popq    %r13
    .cfi_restore %r13
    popq    %r12
    .cfi_restore %r12
    popq    %r11
    .cfi_restore %r11
    popq    %r10
    .cfi_restore %r10
    popq    %r9
    .cfi_restore %r9
    popq    %r8
    .cfi_restore %r8
    popq    %rsp
    .cfi_restore %rsp
    popq    %rsi
    .cfi_restore %rsi
    popq    %rdi
    .cfi_restore %rdi
    popq    %rdx
    .cfi_restore %rdx
    popq    %rcx
    .cfi_restore %rcx
    popq    %rbx
    .cfi_restore %rbx
    popq    %rax
    .cfi_restore %rax
    popq    %rbp
    .cfi_restore %rbp
    .cfi_def_cfa %rsp, 8

    retq
    .cfi_endproc
    .size   CJ_MCC_HandleSafepoint, .-CJ_MCC_HandleSafepoint

// =============================================================================
// 6. HandleReturnSafepointStub (CJ_MCC_HandleReturnSafepoint)
// =============================================================================
    .p2align 4
    .global CJ_MCC_HandleReturnSafepoint
    .type   CJ_MCC_HandleReturnSafepoint, @function
CJ_MCC_HandleReturnSafepoint:
    .cfi_startproc
    // Tail-jumped after frame teardown: %r10 = startPC, %r11 = return-site-PC.
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp

    .set mrt_stub_depth, 0
    MRT_X86_STUB_GPRS(MRT_X86_STUB_PUSH)
    .if mrt_stub_depth != MRT_X86_STUB_GPR_BYTES
    .error "stub GPR area size mismatch"
    .endif

    subq    $MRT_X86_STUB_VECTOR_BYTES, %rsp
    MRT_X86_STUB_XMMS(MRT_X86_STUB_SAVE_XMM)

    .global unwindPCForReturnSafepointHandlerStubStart
unwindPCForReturnSafepointHandlerStubStart:
    movq    %rbp, %rsi
    movq    %r15, %rcx
    movq    $3,   %rdx
    leaq    unwindPCForReturnSafepointHandlerStub(%rip), %rdi
    callq   MRT_UpdateUwContext@PLT

    movq    %r15, %rdi
    callq   HandleReturnSafepoint@PLT
    .global unwindPCForReturnSafepointHandlerStub
unwindPCForReturnSafepointHandlerStub:
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15
    movq    %rax, %rdi
    callq   MRT_DeleteC2NContext@PLT

    .global unwindPCForReturnSafepointHandlerStubEnd
unwindPCForReturnSafepointHandlerStubEnd:
    MRT_X86_STUB_XMMS(MRT_X86_STUB_RESTORE_XMM)
    addq    $MRT_X86_STUB_VECTOR_BYTES, %rsp

    popq    %rax
    .cfi_restore %rax
    popq    %r14
    .cfi_restore %r14
    popq    %r13
    .cfi_restore %r13
    popq    %r12
    .cfi_restore %r12
    popq    %r11
    .cfi_restore %r11
    popq    %r10
    .cfi_restore %r10
    popq    %r9
    .cfi_restore %r9
    popq    %r8
    .cfi_restore %r8
    popq    %rsp
    .cfi_restore %rsp
    popq    %rsi
    .cfi_restore %rsi
    popq    %rdi
    .cfi_restore %rdi
    popq    %rdx
    .cfi_restore %rdx
    popq    %rcx
    .cfi_restore %rcx
    popq    %rbx
    .cfi_restore %rbx
    popq    %rax
    .cfi_restore %rax
    popq    %rbp
    .cfi_restore %rbp
    .cfi_def_cfa %rsp, 8

    retq
    .cfi_endproc
    .size   CJ_MCC_HandleReturnSafepoint, .-CJ_MCC_HandleReturnSafepoint

// =============================================================================
// 7. StackGrowStub (CJ_MCC_StackGrowStub)
// =============================================================================
    .p2align 4
    .global CJ_MCC_StackGrowStub
    .type   CJ_MCC_StackGrowStub, @function
CJ_MCC_StackGrowStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp

    .set mrt_stub_depth, 0
    MRT_X86_STUB_GPRS(MRT_X86_STUB_PUSH)
    .if mrt_stub_depth != MRT_X86_STUB_GPR_BYTES
    .error "stub GPR area size mismatch"
    .endif

    subq    $MRT_X86_STUB_VECTOR_BYTES, %rsp
    MRT_X86_STUB_XMMS(MRT_X86_STUB_SAVE_XMM)

    .global unwindPCForStackGrowStubStart
unwindPCForStackGrowStubStart:
    movq    %rbp, %rsi
    movq    $1,   %rdx
    movq    %r15, %rcx
    leaq    unwindPCForStackGrowStub(%rip), %rdi
    callq   MRT_UpdateUwContext@PLT

    movq    %rbp,    %rdi
    movq    -8(%rbp), %rsi         // saved %rax (adjustedSize)
    movq    8(%rbp),  %rdx         // return address
    callq   MRT_StackGrow@PLT
    .global unwindPCForStackGrowStub
unwindPCForStackGrowStub:
    cmpq    $-1, %rax
    je      .Lstack_grow_overflow

    addq    %rax, %rsp
    addq    %rax, %rbp

    movq    %rax, %rdi
    callq   MRT_FreeOldStack@PLT

    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15
    movq    %rax, %rdi
    callq   MRT_DeleteC2NContext@PLT

    .global unwindPCForStackGrowStubEnd
unwindPCForStackGrowStubEnd:
    MRT_X86_STUB_XMMS(MRT_X86_STUB_RESTORE_XMM)
    addq    $MRT_X86_STUB_VECTOR_BYTES, %rsp

    // Discard saved %r15 (into %rax) and old %rsp (into %rsi before popping %rsi)
    popq    %rax
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %r11
    popq    %r10
    popq    %r9
    popq    %r8
    popq    %rsi
    popq    %rsi
    popq    %rdi
    popq    %rdx
    popq    %rcx
    popq    %rbx
    popq    %rax
    popq    %rbp
    .cfi_restore %rax
    .cfi_restore %r14
    .cfi_restore %r13
    .cfi_restore %r12
    .cfi_restore %r11
    .cfi_restore %r10
    .cfi_restore %r9
    .cfi_restore %r8
    .cfi_restore %rsi
    .cfi_restore %rdi
    .cfi_restore %rdx
    .cfi_restore %rcx
    .cfi_restore %rbx
    .cfi_restore %rbp
    .cfi_def_cfa %rsp, 8

    retq

.Lstack_grow_overflow:
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15
    movq    %rax, %rdi
    callq   MRT_DeleteC2NContext@PLT
    callq   _CN5rt_eh25ehTakeStackOverflowObjectHv@PLT
    movq    %rax, -40(%rbp)
    MRT_X86_STUB_XMMS(MRT_X86_STUB_RESTORE_XMM)
    addq    $MRT_X86_STUB_VECTOR_BYTES, %rsp
    popq    %rax
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %r11
    popq    %r10
    popq    %r9
    popq    %r8
    popq    %rsi
    popq    %rsi
    popq    %rdi
    popq    %rdx
    popq    %rcx
    popq    %rbx
    popq    %rax
    popq    %rbp
    jmp     CJ_MCC_ThrowException@PLT
    .cfi_endproc
    .size   CJ_MCC_StackGrowStub, .-CJ_MCC_StackGrowStub

// =============================================================================
// 8. ExclusiveScope (CJ_MCC_ExclusiveScope, ExecuteExclusiveCangjieStub)
// =============================================================================
#define EXC_CJTHREAD_THREAD_OFFSET  0x10
#define EXC_CJTHREAD_CONTEXT_OFFSET 0x18
#define EXC_THREAD_PROCESSOR_OFFSET 0x38

#define EXC_CTX_RSP                 0x00
#define EXC_CTX_RBP                 0x08
#define EXC_CTX_RBX                 0x10
#define EXC_CTX_RIP                 0x18
#define EXC_CTX_R12                 0x20
#define EXC_CTX_R13                 0x28
#define EXC_CTX_R14                 0x30
#define EXC_CTX_R15                 0x38
#define EXC_CTX_MXCSR               0x40
#define EXC_CTX_FPU_CW              0x44

#define EXC_STUB_FRAME_SIZE         (8 * 22)

    .p2align 4
    .global CJ_MCC_ExclusiveScope
    .type   CJ_MCC_ExclusiveScope, @function
CJ_MCC_ExclusiveScope:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $EXC_STUB_FRAME_SIZE, %rsp

    movq    %r15, -8(%rbp)
    movq    %r14, -16(%rbp)
    movq    %r13, -24(%rbp)
    movq    %r12, -32(%rbp)
    movq    %rbx, -40(%rbp)
    .cfi_rel_offset %rbx, -40
    .cfi_rel_offset %r12, -32
    .cfi_rel_offset %r13, -24
    .cfi_rel_offset %r14, -16
    .cfi_rel_offset %r15, -8

    .global unwindPCForExclusiveStubStart
unwindPCForExclusiveStubStart:
    movq    %rdi, -48(%rbp)        // executeClosure
    movq    %rsi, -56(%rbp)        // closurePtr

    callq   RT_SYM_CJ_CJThreadGetHandle@PLT
    testq   %rax, %rax
    jz      .L_exc_no_cjthread
    movq    %rax, -80(%rbp)        // oldCJThread

    movq    EXC_CJTHREAD_THREAD_OFFSET(%rax), %r12
    testq   %r12, %r12
    jz      .L_exc_no_thread
    movq    %r12, -88(%rbp)        // thread

    movq    EXC_THREAD_PROCESSOR_OFFSET(%r12), %r11
    movq    %r11, -168(%rbp)       // oldProcessor

    movq    -48(%rbp), %rdi
    movq    -56(%rbp), %rsi
    movq    $0, %rdx               // futureTi = 0
    callq   MCC_NewExclusiveCJThread@PLT
    testq   %rax, %rax
    jz      .L_exc_cleanup
    movq    %rax, -160(%rbp)       // newCJThread

    movq    %rbp, %rsi
    call    .L_exc_get_pc
.L_exc_get_pc:
    .global unwindPCForExclusiveStub
unwindPCForExclusiveStub:
    popq    %rdi
    movq    %r15, %rdx
    callq   MRT_SaveC2NContext@PLT

    movq    $0, %rdi
    callq   MRT_EnterSaferegion@PLT
    movq    %rax, -96(%rbp)        // enterSafe

    movq    %rsp, -104(%rbp)

    // Save oldCJThread context
    movq    -80(%rbp), %rax
    leaq    EXC_CJTHREAD_CONTEXT_OFFSET(%rax), %r14
    leaq    8(%rsp), %r11
    movq    %r11, EXC_CTX_RSP(%r14)
    movq    %rbp, EXC_CTX_RBP(%r14)
    movq    %rbx, EXC_CTX_RBX(%r14)
    movq    (%rsp), %r11
    movq    %r11, EXC_CTX_RIP(%r14)
    movq    %r12, EXC_CTX_R12(%r14)
    movq    %r13, EXC_CTX_R13(%r14)
    movq    -16(%rbp), %r11
    movq    %r11, EXC_CTX_R14(%r14)
    movq    -8(%rbp), %r11
    movq    %r11, EXC_CTX_R15(%r14)
    stmxcsr EXC_CTX_MXCSR(%r14)
    fnstcw  EXC_CTX_FPU_CW(%r14)

    // Nested exclusive scope is already on OS thread stack
    movq    -80(%rbp), %rdi
    callq   RT_SYM_IsExclusiveCJThread@PLT
    testl   %eax, %eax
    jnz     .L_exc_skip_stack_switch

    // Switch to OS thread stack
    movq    -88(%rbp), %rdi
    callq   ExclusiveGetThreadContext@PLT
    testq   %rax, %rax
    jz      .L_exc_skip_stack_switch
    movq    %rax, %r15

    movq    EXC_CTX_RSP(%r15), %r11
    testq   %r11, %r11
    jz      .L_exc_skip_stack_switch
    js      .L_exc_skip_stack_switch
    cmpq    $0x1000, %r11
    jb      .L_exc_skip_stack_switch
    movq    %r11, %rsp
    ldmxcsr EXC_CTX_MXCSR(%r15)
    fldcw   EXC_CTX_FPU_CW(%r15)

    subq    $128, %rsp
    andq    $-16, %rsp

    movq    -88(%rbp), %rdi
    movq    -160(%rbp), %rsi
    callq   ExclusiveExecutor@PLT
    jmp     .L_exc_after_executor

.L_exc_skip_stack_switch:
    movq    -88(%rbp), %rdi
    movq    -160(%rbp), %rsi
    callq   ExclusiveExecutor@PLT

.L_exc_after_executor:
    movq    %rax, %r13
    movapd  %xmm0, -128(%rbp)
    movapd  %xmm1, -144(%rbp)

    // Switch back to cjthread stack
    movq    -104(%rbp), %rsp

    movq    -80(%rbp),  %rdi
    movq    -88(%rbp),  %rsi
    movq    -160(%rbp), %rdx
    movq    -168(%rbp), %rcx
    callq   ExclusiveRestore@PLT

    movq    %r13, -112(%rbp)

    movq    -96(%rbp), %rax
    cmpq    $0, %rax
    je      .L_exc_skip_leave
    callq   MRT_LeaveNative@PLT
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r13
    jmp     .L_exc_do_delete
.L_exc_skip_leave:
    movq    -8(%rbp), %r13
.L_exc_do_delete:
    movq    %r13, %rdi
    callq   MRT_DeleteC2NContext@PLT

    movq    -112(%rbp), %rax
    movapd  -128(%rbp), %xmm0
    movapd  -144(%rbp), %xmm1
    jmp     .L_exc_cleanup

.L_exc_no_cjthread:
.L_exc_no_thread:
    // A standalone carrier already owns its OS thread, even before CJThread attachment.
    callq   MRT_GetThreadLocalData@PLT
    testq   %rax, %rax
    jz      .L_exc_cleanup
    movq    %rax, %r8
    // executeClosure dereferences the sret slot for AssignGeneric's Unit destination.
    leaq    -128(%rbp), %rax       // 16-byte scratch
    movq    %rax, -112(%rbp)
    leaq    -112(%rbp), %rdi
    xorl    %esi, %esi
    movq    -56(%rbp), %rdx        // closureObj
    movq    -48(%rbp), %rcx        // executeClosure
    callq   ExecuteExclusiveCangjieStub@PLT
    xorl    %eax, %eax

    .global unwindPCForExclusiveStubEnd
unwindPCForExclusiveStubEnd:
.L_exc_cleanup:
    movq    -8(%rbp),  %r15
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rbx

    addq    $EXC_STUB_FRAME_SIZE, %rsp
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   CJ_MCC_ExclusiveScope, .-CJ_MCC_ExclusiveScope

    .p2align 4
    .global ExecuteExclusiveCangjieStub
    .type   ExecuteExclusiveCangjieStub, @function
ExecuteExclusiveCangjieStub:
    .cfi_startproc
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    subq    $96, %rsp

    movq    %r15, -8(%rbp)
    movq    %r14, -16(%rbp)
    movq    %r13, -24(%rbp)
    movq    %r12, -32(%rbp)
    movq    %rbx, -40(%rbp)
    .cfi_rel_offset %rbx, -40
    .cfi_rel_offset %r12, -32
    .cfi_rel_offset %r13, -24
    .cfi_rel_offset %r14, -16
    .cfi_rel_offset %r15, -8

    movq    %rdi, -48(%rbp)        // sret
    movq    %rdx, -56(%rbp)        // closureObj
    movq    %rcx, -64(%rbp)        // executeClosure
    movq    %r8,  -80(%rbp)        // threadData

    movq    %r8, %r15

    movq    %rbp, %rdi
    callq   MRT_SaveTopManagedContextToN2CStub@PLT

    movq    -48(%rbp), %rdi
    movq    -56(%rbp), %rdx
    movq    -64(%rbp), %r11
    movq    8(%r11),   %r11

    callq   *%r11
    .global unwindPCForExclusiveStubFull
unwindPCForExclusiveStubFull:

    movq    %rbp, %rdi
    callq   MRT_RestoreTopManagedContextFromN2CStub@PLT

    movq    -8(%rbp),  %r15
    movq    -16(%rbp), %r14
    movq    -24(%rbp), %r13
    movq    -32(%rbp), %r12
    movq    -40(%rbp), %rbx

    addq    $96, %rsp
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
    .cfi_endproc
    .size   ExecuteExclusiveCangjieStub, .-ExecuteExclusiveCangjieStub

// =============================================================================
// 9. RestoreContextForEH (EH Unwind Transfer)
// =============================================================================
#define EH_CONTEXT_SIZE (8 * 8)

    .p2align 4
    .global RestoreContextForEH
    .type   RestoreContextForEH, @function
RestoreContextForEH:
    .cfi_startproc
    pushq   %rsp
    pushq   %rbp
    .cfi_def_cfa_register %rsp
    .cfi_def_cfa_offset 16
    callq   RT_SYM_MRT_GetTopManagedPC@PLT
    movq    0x08(%rsp), %rdi
    movq    %rax, 0x08(%rsp)

    subq    $EH_CONTEXT_SIZE, %rsp
    .cfi_def_cfa_offset 80
    movq    %rbx, 0x00(%rsp)
    movq    %r12, 0x08(%rsp)
    movq    %r13, 0x10(%rsp)
    movq    %r14, 0x18(%rsp)
    movq    %r15, 0x20(%rsp)
    movq    %rbp, 0x28(%rsp)
    movq    %rdi, 0x30(%rsp)

    movq    %rsp, %rdi
    callq   MRT_RestoreContext@PLT

    // Zero C return regs so N2CStub/ExecuteCangjieStub never return landing-pad PC
    movq    %rax, %r11
    xorq    %rax, %rax
    xorq    %rdx, %rdx
    xorps   %xmm0, %xmm0
    xorps   %xmm1, %xmm1

    movq    0x00(%rsp), %rbx
    movq    0x08(%rsp), %r12
    movq    0x10(%rsp), %r13
    movq    0x18(%rsp), %r14
    movq    0x20(%rsp), %r15
    movq    0x28(%rsp), %rbp
    movq    0x30(%rsp), %rsp

    jmpq    *%r11
    .cfi_endproc
    .size   RestoreContextForEH, .-RestoreContextForEH

// =============================================================================
// 10. CJThread Syscall Wrappers (Syscall3, Syscall6)
// =============================================================================
    .p2align 4
    .global Syscall3
    .type   Syscall3, @function
Syscall3:
    .cfi_startproc
    pushq   %rdi
    .cfi_adjust_cfa_offset 8
    pushq   %rsi
    .cfi_adjust_cfa_offset 8
    pushq   %rdx
    .cfi_adjust_cfa_offset 8
    pushq   %rcx
    .cfi_adjust_cfa_offset 8
    subq    $0x08, %rsp
    .cfi_adjust_cfa_offset 8

    callq   RT_SYM_CJ_SyscallEnter@PLT

    addq    $0x08, %rsp
    .cfi_adjust_cfa_offset -8
    popq    %rdx
    .cfi_adjust_cfa_offset -8
    popq    %rsi
    .cfi_adjust_cfa_offset -8
    popq    %rdi
    .cfi_adjust_cfa_offset -8
    popq    %rax
    .cfi_adjust_cfa_offset -8

    syscall

    pushq   %rax
    .cfi_adjust_cfa_offset 8
    callq   RT_SYM_CJ_SyscallExit@PLT
    popq    %rax
    .cfi_adjust_cfa_offset -8
    cmpq    $-4095, %rax
    jae     .L_sys3_error
    retq
.L_sys3_error:
    negq    %rax
    pushq   %rax
    .cfi_adjust_cfa_offset 8
    callq   __errno_location@PLT
    popq    %rdi
    .cfi_adjust_cfa_offset -8
    movl    %edi, (%rax)
    movq    $-1, %rax
    retq
    .cfi_endproc
    .size   Syscall3, .-Syscall3

    .p2align 4
    .global Syscall6
    .type   Syscall6, @function
Syscall6:
    .cfi_startproc
    movq    8(%rsp), %rax          // arg6

    pushq   %rdi
    .cfi_adjust_cfa_offset 8
    pushq   %rsi
    .cfi_adjust_cfa_offset 8
    pushq   %rdx
    .cfi_adjust_cfa_offset 8
    pushq   %rcx
    .cfi_adjust_cfa_offset 8
    pushq   %r8
    .cfi_adjust_cfa_offset 8
    pushq   %r9
    .cfi_adjust_cfa_offset 8
    pushq   %rax
    .cfi_adjust_cfa_offset 8

    callq   RT_SYM_CJ_SyscallEnter@PLT

    popq    %r9
    .cfi_adjust_cfa_offset -8
    popq    %r8
    .cfi_adjust_cfa_offset -8
    popq    %r10
    .cfi_adjust_cfa_offset -8
    popq    %rdx
    .cfi_adjust_cfa_offset -8
    popq    %rsi
    .cfi_adjust_cfa_offset -8
    popq    %rdi
    .cfi_adjust_cfa_offset -8
    popq    %rax
    .cfi_adjust_cfa_offset -8

    syscall

    pushq   %rax
    .cfi_adjust_cfa_offset 8
    callq   RT_SYM_CJ_SyscallExit@PLT
    popq    %rax
    .cfi_adjust_cfa_offset -8
    cmpq    $-4095, %rax
    jae     .L_sys6_error
    retq
.L_sys6_error:
    negq    %rax
    pushq   %rax
    .cfi_adjust_cfa_offset 8
    callq   __errno_location@PLT
    popq    %rdi
    .cfi_adjust_cfa_offset -8
    movl    %edi, (%rax)
    movq    $-1, %rax
    retq
    .cfi_endproc
    .size   Syscall6, .-Syscall6

    .section .note.GNU-stack,"",@progbits
