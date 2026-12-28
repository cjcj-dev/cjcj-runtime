// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Layer 0a (`rt_asm`) — Irreducible Linux AArch64 Runtime Assembly Stubs.
// Zero C++ / zero C-header dependencies; standalone ELF AAPCS64 LP64 ABI
// (x28 = ThreadLocalData*).
//
// Ported from runtime/src/arch/aarch64_linux/:
//   - C2NStub.S (CJ_MCC_C2NStub)
//   - N2CStub.S (CJ_MCC_N2CStub, ExecuteCangjieStub, InitCJLibraryStub,
//                ResolveCycleRefStub, ApplyCangjieMethodStub{,Float32,Float64})
//   - I2NStub.S (CJ_MCC_I2NStub, CJ_MCC_I2NStubEnd)
//   - CalleeSavedStub.S (all C2R stubs, ApplyCJ*Method, LocalRegion stubs,
//                        CJ_SchedulePreemptCheckStub, unwindPCForC2RStub{Start,End})
//   - HandleSafepointStub.S (CJ_MCC_HandleSafepoint)
//   - HandleReturnSafepointStub.S (CJ_MCC_HandleReturnSafepoint)
//   - StackGrowStub.S (CJ_MCC_StackGrowStub)
//   - ExclusiveScope.S (CJ_MCC_ExclusiveScope, ExecuteExclusiveCangjieStub)
//   - RestoreContextForEH.S (RestoreContextForEH)
//   - CJThread/src/syscall/src/linux/arm/arm64/syscall_wrap.S (Syscall3, Syscall6)

#if !defined(__aarch64__)
#error "rt_stubs_aarch64.S supports only aarch64 ELF targets"
#endif

// =============================================================================
// Callee Target Symbol Binding
// =============================================================================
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
// Shared AArch64 Register-Save Layout (inlined from Common/Aarch64StubLayout.h)
// =============================================================================
#define MRT_AARCH64_STUB_FRAME_BYTES 0x310
#define MRT_AARCH64_STUB_CALLEE_BASE 0x20

#define MRT_AARCH64_STUB_GPRS(V) \
    V(x0,  0,  0x10) V(x1,  1,  0x18) V(x2,  2,  0x20) V(x3,  3,  0x28) \
    V(x4,  4,  0x30) V(x5,  5,  0x38) V(x6,  6,  0x40) V(x7,  7,  0x48) \
    V(x8,  8,  0x50) V(x9,  9,  0x58) V(x10, 10, 0x60) V(x11, 11, 0x68) \
    V(x12, 12, 0x70) V(x13, 13, 0x78) V(x14, 14, 0x80) V(x15, 15, 0x88) \
    V(x16, 16, 0x90) V(x17, 17, 0x98) V(x18, 18, 0xa0) V(x19, 19, 0xa8) \
    V(x20, 20, 0xb0) V(x21, 21, 0xb8) V(x22, 22, 0xc0) V(x23, 23, 0xc8) \
    V(x24, 24, 0xd0) V(x25, 25, 0xd8) V(x26, 26, 0xe0) V(x27, 27, 0xe8) \
    V(x28, 28, 0xf0) V(x29, 29, 0xf8)

#define MRT_AARCH64_STUB_CALLEE_GPRS(V) \
    V(x19, 19, 0x20) V(x20, 20, 0x28) V(x21, 21, 0x30) V(x22, 22, 0x38) \
    V(x23, 23, 0x40) V(x24, 24, 0x48) V(x25, 25, 0x50) V(x26, 26, 0x58) \
    V(x27, 27, 0x60) V(x28, 28, 0x68)

#define MRT_AARCH64_ALL_SLOT(reg, index, off) \
    .equ .Lmrt_a64_all_##reg, off; \
    .if off != 16 + 8 * index; .error "aarch64 all-register slot mismatch"; .endif;
#define MRT_AARCH64_CALLEE_SLOT(reg, index, off) \
    .equ .Lmrt_a64_callee_##reg, off; \
    .if off != MRT_AARCH64_STUB_CALLEE_BASE + 8 * (index - 19); .error "aarch64 callee-register slot mismatch"; .endif;

MRT_AARCH64_STUB_GPRS(MRT_AARCH64_ALL_SLOT)
MRT_AARCH64_STUB_CALLEE_GPRS(MRT_AARCH64_CALLEE_SLOT)

#define cfi_adjust_cfa_offset(off) .cfi_adjust_cfa_offset off
#define cfi_rel_offset(reg, off)   .cfi_rel_offset reg, off
#define cfi_restore(reg)           .cfi_restore reg
#define cfi_def_cfa_register(reg)  .cfi_def_cfa_register reg

// =============================================================================
// 1. C2NStub (CJ_MCC_C2NStub)
// =============================================================================
#define C2N_STUB_FRAME_SIZE   (8 * 32)
#define C2N_CALLEE_SAVE_BASE  MRT_AARCH64_STUB_CALLEE_BASE
#define C2N_ARGS_PAIR_OFFSET  (8 * 2)
#define C2N_SAFE_STATE_OFFSET (8 * 2)

#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    .global C2NStubFrameSize
C2NStubFrameSize:
    .quad C2N_STUB_FRAME_SIZE
#endif

    .text
    .p2align 2
    .global CJ_MCC_C2NStub
    .type   CJ_MCC_C2NStub, %function
CJ_MCC_C2NStub:
    // x10 = cpStackSize, x9 = calleeAddr
    ldp     x9, x10, [sp]
    add     sp, sp, #C2N_ARGS_PAIR_OFFSET

    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x29, x30, [sp, #-C2N_STUB_FRAME_SIZE]!
    cfi_adjust_cfa_offset(C2N_STUB_FRAME_SIZE)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    cfi_def_cfa_register(x29)

    stp     x19, x20, [sp, #.Lmrt_a64_callee_x19]
    cfi_rel_offset(x19, .Lmrt_a64_callee_x19)
    cfi_rel_offset(x20, .Lmrt_a64_callee_x20)
    stp     x21, x22, [sp, #.Lmrt_a64_callee_x21]
    cfi_rel_offset(x21, .Lmrt_a64_callee_x21)
    cfi_rel_offset(x22, .Lmrt_a64_callee_x22)
    stp     x23, x24, [sp, #.Lmrt_a64_callee_x23]
    cfi_rel_offset(x23, .Lmrt_a64_callee_x23)
    cfi_rel_offset(x24, .Lmrt_a64_callee_x24)
    stp     x25, x26, [sp, #.Lmrt_a64_callee_x25]
    cfi_rel_offset(x25, .Lmrt_a64_callee_x25)
    cfi_rel_offset(x26, .Lmrt_a64_callee_x26)
    stp     x27, x28, [sp, #.Lmrt_a64_callee_x27]
    cfi_rel_offset(x27, .Lmrt_a64_callee_x27)
    cfi_rel_offset(x28, .Lmrt_a64_callee_x28)

#if defined(ENABLE_FORWARD_PTRAUTH_CFI)
    mov     x16, sp
    mov     x17, x9
    pacia1716
    mov     x9, x17
#endif
    stp     x8, x9, [sp, #C2N_CALLEE_SAVE_BASE+0x50]
    cfi_rel_offset(x8, C2N_CALLEE_SAVE_BASE+0x50)
    cfi_rel_offset(x9, C2N_CALLEE_SAVE_BASE+0x58)

    stp     q0, q1, [sp, #C2N_CALLEE_SAVE_BASE+0x60]
    cfi_rel_offset(q0, C2N_CALLEE_SAVE_BASE+0x60)
    cfi_rel_offset(q1, C2N_CALLEE_SAVE_BASE+0x70)
    stp     q2, q3, [sp, #C2N_CALLEE_SAVE_BASE+0x80]
    cfi_rel_offset(q2, C2N_CALLEE_SAVE_BASE+0x80)
    cfi_rel_offset(q3, C2N_CALLEE_SAVE_BASE+0x90)
    stp     q4, q5, [sp, #C2N_CALLEE_SAVE_BASE+0xa0]
    cfi_rel_offset(q4, C2N_CALLEE_SAVE_BASE+0xa0)
    cfi_rel_offset(q5, C2N_CALLEE_SAVE_BASE+0xb0)
    stp     q6, q7, [sp, #C2N_CALLEE_SAVE_BASE+0xc0]
    cfi_rel_offset(q6, C2N_CALLEE_SAVE_BASE+0xc0)
    cfi_rel_offset(q7, C2N_CALLEE_SAVE_BASE+0xd0)

    .global unwindPCForC2NStubStart
unwindPCForC2NStubStart:
    mov     x20, x0
    mov     x21, x1
    mov     x22, x2
    mov     x23, x3
    mov     x24, x4
    mov     x25, x5
    mov     x26, x6
    mov     x27, x7
    mov     x19, x10

    bl      RT_SYM_CJ_CJThreadStackGuardGet
    add     x0, x19, x0
    mov     x1, sp
    cmp     x1, x0
    ble     .L_c2n_stack_check_fail

    mov     x2, x28
    add     x28, sp, #C2N_STUB_FRAME_SIZE
    add     x19, x28, x19

    mov     x1, x29
    adr     x0, unwindPCForC2NStub
    .global unwindPCForC2NStub
unwindPCForC2NStub:
    bl      MRT_C2N_Enter
    str     x0, [sp, #C2N_SAFE_STATE_OFFSET]
#ifdef __OHOS__
    mov     x0, sp
    bl      MRT_UpdateStackTop
    str     x0, [sp, #C2N_SAFE_STATE_OFFSET+0x8]
#endif

    ldp     x8, x9, [sp, #C2N_CALLEE_SAVE_BASE+0x50]
#if defined(ENABLE_FORWARD_PTRAUTH_CFI)
    mov     x16, sp
    mov     x17, x9
    autia1716
    mov     x9, x17
#endif
    cfi_restore(x8)
    cfi_restore(x9)

    ldp     q0, q1, [sp, #C2N_CALLEE_SAVE_BASE+0x60]
    cfi_restore(q0)
    cfi_restore(q1)
    ldp     q2, q3, [sp, #C2N_CALLEE_SAVE_BASE+0x80]
    cfi_restore(q2)
    cfi_restore(q3)
    ldp     q4, q5, [sp, #C2N_CALLEE_SAVE_BASE+0xa0]
    cfi_restore(q4)
    cfi_restore(q5)
    ldp     q6, q7, [sp, #C2N_CALLEE_SAVE_BASE+0xc0]
    cfi_restore(q6)
    cfi_restore(q7)

#ifdef __OHOS__
    cbz     x0, .L_c2n_copy
    mov     sp, x0
#endif

.L_c2n_copy:
    cmp     x19, x28
    ble     .L_c2n_copy_end
    ldp     x1, x2, [x19, #-16]!
    stp     x1, x2, [sp, #-16]!
    b       .L_c2n_copy
.L_c2n_copy_end:

    mov     x0, x20
    mov     x1, x21
    mov     x2, x22
    mov     x3, x23
    mov     x4, x24
    mov     x5, x25
    mov     x6, x26
    mov     x7, x27
    blr     x9

    mov     x21, x0
    mov     x22, x1
    mov     x23, x2
    mov     x24, x3
    mov     x25, x8

    stp     d0, d1, [x29, #C2N_CALLEE_SAVE_BASE+0x60]
    cfi_rel_offset(d0, C2N_CALLEE_SAVE_BASE+0x60)
    cfi_rel_offset(d1, C2N_CALLEE_SAVE_BASE+0x68)
    stp     d2, d3, [x29, #C2N_CALLEE_SAVE_BASE+0x70]
    cfi_rel_offset(d2, C2N_CALLEE_SAVE_BASE+0x70)
    cfi_rel_offset(d3, C2N_CALLEE_SAVE_BASE+0x78)

    mov     sp, x29
    cfi_def_cfa_register(sp)
    ldp     x0, x1, [x29, #C2N_SAFE_STATE_OFFSET]
    bl      MRT_C2N_Leave
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    .global unwindPCForC2NStubExceptionReturn
unwindPCForC2NStubExceptionReturn:
#endif
    str     x0, [sp, #.Lmrt_a64_callee_x28]

    mov     x0, x21
    mov     x1, x22
    mov     x2, x23
    mov     x3, x24
    mov     x8, x25

    .global unwindPCForC2NStubEnd
unwindPCForC2NStubEnd:
    .cfi_remember_state
    ldp     d0, d1, [sp, #C2N_CALLEE_SAVE_BASE+0x60]
    cfi_restore(d0)
    cfi_restore(d1)
    ldp     d2, d3, [sp, #C2N_CALLEE_SAVE_BASE+0x70]
    cfi_restore(d2)
    cfi_restore(d3)

.L_c2n_stack_restore:
    ldp     x19, x20, [sp, #.Lmrt_a64_callee_x19]
    cfi_restore(x19)
    cfi_restore(x20)
    ldp     x21, x22, [sp, #.Lmrt_a64_callee_x21]
    cfi_restore(x21)
    cfi_restore(x22)
    ldp     x23, x24, [sp, #.Lmrt_a64_callee_x23]
    cfi_restore(x23)
    cfi_restore(x24)
    ldp     x25, x26, [sp, #.Lmrt_a64_callee_x25]
    cfi_restore(x25)
    cfi_restore(x26)
    ldp     x27, x28, [sp, #.Lmrt_a64_callee_x27]
    cfi_restore(x27)
    cfi_restore(x28)

    ldp     x29, x30, [sp], #C2N_STUB_FRAME_SIZE
    cfi_adjust_cfa_offset(-C2N_STUB_FRAME_SIZE)
    cfi_restore(x29)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .cfi_restore_state
    .global unwindPCForC2NFailureStart
unwindPCForC2NFailureStart:
.L_c2n_stack_check_fail:
    bl      RT_SYM_MCC_ThrowStackOverflowError
    bl      MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_callee_x28]
    b       .L_c2n_stack_restore
    .global unwindPCForC2NFailureEnd
unwindPCForC2NFailureEnd:
    .cfi_endproc
    .size   CJ_MCC_C2NStub, .-CJ_MCC_C2NStub

// =============================================================================
// 2. N2CStub & Native-to-Managed Entry Stubs
// =============================================================================
#define N2C_STUB_FRAME_SIZE   (8 * 40)
#define N2C_CALLEE_SAVE_BASE  (8 * 12)
#define N2C_ARGS_PAIR_OFFSET  (8 * 2)
#define N2C_SAFE_STATE_OFFSET (8 * 8)
#define N2C_TLD_OFFSET        (8 * 10)

    .p2align 2
    .global CJ_MCC_N2CStub
    .type   CJ_MCC_N2CStub, %function
.L_n2c_range_start:
CJ_MCC_N2CStub:
    ldp     x9, x10, [sp]
    add     sp, sp, #N2C_ARGS_PAIR_OFFSET

    .cfi_startproc
    add     x30, x30, #2
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x29, x30, [sp, #-N2C_STUB_FRAME_SIZE]!
    cfi_adjust_cfa_offset(N2C_STUB_FRAME_SIZE)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)

    stp     x19, x20, [sp, #N2C_CALLEE_SAVE_BASE]
    cfi_rel_offset(x19, N2C_CALLEE_SAVE_BASE)
    cfi_rel_offset(x20, N2C_CALLEE_SAVE_BASE+8)
    stp     x21, x22, [sp, #N2C_CALLEE_SAVE_BASE+0x10]
    cfi_rel_offset(x21, N2C_CALLEE_SAVE_BASE+0x10)
    cfi_rel_offset(x22, N2C_CALLEE_SAVE_BASE+0x18)
    stp     x23, x24, [sp, #N2C_CALLEE_SAVE_BASE+0x20]
    cfi_rel_offset(x23, N2C_CALLEE_SAVE_BASE+0x20)
    cfi_rel_offset(x24, N2C_CALLEE_SAVE_BASE+0x28)
    stp     x25, x26, [sp, #N2C_CALLEE_SAVE_BASE+0x30]
    cfi_rel_offset(x25, N2C_CALLEE_SAVE_BASE+0x30)
    cfi_rel_offset(x26, N2C_CALLEE_SAVE_BASE+0x38)
    stp     x27, x28, [sp, #N2C_CALLEE_SAVE_BASE+0x40]
    cfi_rel_offset(x27, N2C_CALLEE_SAVE_BASE+0x40)
    cfi_rel_offset(x28, N2C_CALLEE_SAVE_BASE+0x48)

#if defined(ENABLE_FORWARD_PTRAUTH_CFI)
    mov     x16, sp
    mov     x17, x9
    pacia1716
    mov     x9, x17
#endif
    stp     x8, x9, [sp, #N2C_CALLEE_SAVE_BASE+0x50]
    cfi_rel_offset(x8, N2C_CALLEE_SAVE_BASE+0x50)
    cfi_rel_offset(x9, N2C_CALLEE_SAVE_BASE+0x58)

    stp     q0, q1, [sp, #N2C_CALLEE_SAVE_BASE+0x60]
    cfi_rel_offset(q0, N2C_CALLEE_SAVE_BASE+0x60)
    cfi_rel_offset(q1, N2C_CALLEE_SAVE_BASE+0x70)
    stp     q2, q3, [sp, #N2C_CALLEE_SAVE_BASE+0x80]
    cfi_rel_offset(q2, N2C_CALLEE_SAVE_BASE+0x80)
    cfi_rel_offset(q3, N2C_CALLEE_SAVE_BASE+0x90)
    stp     q4, q5, [sp, #N2C_CALLEE_SAVE_BASE+0xa0]
    cfi_rel_offset(q4, N2C_CALLEE_SAVE_BASE+0xa0)
    cfi_rel_offset(q5, N2C_CALLEE_SAVE_BASE+0xb0)
    stp     q6, q7, [sp, #N2C_CALLEE_SAVE_BASE+0xc0]
    cfi_rel_offset(q6, N2C_CALLEE_SAVE_BASE+0xc0)
    cfi_rel_offset(q7, N2C_CALLEE_SAVE_BASE+0xd0)

    mov     x20, x0
    mov     x21, x1
    mov     x22, x2
    mov     x23, x3
    mov     x24, x4
    mov     x25, x5
    mov     x26, x6
    mov     x27, x7

    add     x28, sp, #N2C_STUB_FRAME_SIZE
    add     x19, x28, x10

    mov     x29, sp
    cfi_def_cfa_register(x29)

    bl      MRT_NewForeignCJThread
    str     x0, [sp, #N2C_SAFE_STATE_OFFSET+0x8]

    bl      MRT_LeaveSaferegion
    str     x0, [sp, #N2C_SAFE_STATE_OFFSET]

    mov     x0, x29
    bl      MRT_SaveTopManagedContextToN2CStub
    mov     x0, #0x0
    bl      MRT_SetStackGrow
    bl      MRT_GetThreadLocalData
    str     x0, [sp, #N2C_TLD_OFFSET]
#ifdef __OHOS__
    bl      CJ_GetUIThreadStackTop
    cbz     x0, .L_n2c_setstack_end
    str     x0, [sp, #N2C_TLD_OFFSET+0x8]
    mov     x0, sp
    bl      CJ_PushUIThreadStackTop
    ldr     x0, [sp, #N2C_TLD_OFFSET+0x8]
.L_n2c_setstack_end:
#endif

    ldp     x8, x9, [sp, #N2C_CALLEE_SAVE_BASE+0x50]
#if defined(ENABLE_FORWARD_PTRAUTH_CFI)
    mov     x16, sp
    mov     x17, x9
    autia1716
    mov     x9, x17
#endif
    cfi_restore(x8)
    cfi_restore(x9)

    ldp     q0, q1, [sp, #N2C_CALLEE_SAVE_BASE+0x60]
    cfi_restore(q0)
    cfi_restore(q1)
    ldp     q2, q3, [sp, #N2C_CALLEE_SAVE_BASE+0x80]
    cfi_restore(q2)
    cfi_restore(q3)
    ldp     q4, q5, [sp, #N2C_CALLEE_SAVE_BASE+0xa0]
    cfi_restore(q4)
    cfi_restore(q5)
    ldp     q6, q7, [sp, #N2C_CALLEE_SAVE_BASE+0xc0]
    cfi_restore(q6)
    cfi_restore(q7)

#ifdef __OHOS__
    mov     x1, x0
    ldr     x0, [sp, #N2C_TLD_OFFSET]
    cbz     x1, .L_n2c_copy
    mov     sp, x1
#endif

.L_n2c_copy:
    cmp     x19, x28
    ble     .L_n2c_copy_end
    ldp     x1, x2, [x19, #-16]!
    stp     x1, x2, [sp, #-16]!
    b       .L_n2c_copy
.L_n2c_copy_end:
    mov     x19, x10
    mov     x28, x0

    mov     x0, x20
    mov     x1, x21
    mov     x2, x22
    mov     x3, x23
    mov     x4, x24
    mov     x5, x25
    mov     x6, x26
    mov     x7, x27
    blr     x9
    .global unwindPCForN2CStub
unwindPCForN2CStub:

    // EH resume may leave landing-pad PC in x0 (inside this stub). Null it so
    // C callers do not observe a code address as a return value.
    adrp    x16, .L_n2c_range_start
    add     x16, x16, :lo12:.L_n2c_range_start
    cmp     x0, x16
    b.lo    .L_n2c_ret_ok
    adrp    x16, .L_n2c_range_end
    add     x16, x16, :lo12:.L_n2c_range_end
    cmp     x0, x16
    b.hs    .L_n2c_ret_ok
    mov     x0, xzr
    mov     x1, xzr
.L_n2c_ret_ok:

    mov     x21, x0
    mov     x22, x1
    mov     x23, x2
    mov     x24, x3
    mov     x25, x8
    stp     d0, d1, [x29, #N2C_CALLEE_SAVE_BASE+0x60]
    cfi_rel_offset(d0, N2C_CALLEE_SAVE_BASE+0x60)
    cfi_rel_offset(d1, N2C_CALLEE_SAVE_BASE+0x68)
    stp     d2, d3, [x29, #N2C_CALLEE_SAVE_BASE+0x70]
    cfi_rel_offset(d2, N2C_CALLEE_SAVE_BASE+0x70)
    cfi_rel_offset(d3, N2C_CALLEE_SAVE_BASE+0x78)

#ifdef __OHOS__
    bl      CJ_GetUIThreadStackTop
    cbz     x0, .L_n2c_restore_sp
    mov     sp, x0
    bl      CJ_PopUIThreadStackTop
    cfi_def_cfa_register(sp)
    b       .L_n2c_restore_sp_end
#endif
.L_n2c_restore_sp:
    mov     sp, x29
    cfi_def_cfa_register(sp)
.L_n2c_restore_sp_end:

    mov     x0, #0x1
    bl      MRT_SetStackGrow

    mov     x0, x29
    bl      MRT_RestoreTopManagedContextFromN2CStub
    ldr     x0, [x29, #N2C_SAFE_STATE_OFFSET+0x8]
    cmp     x0, #0
    beq     .L_n2c_no_need_end
    bl      MRT_EndForeignCJThread
    cmp     x0, #1
    beq     .L_n2c_none_enter
.L_n2c_no_need_end:
    ldr     x0, [x29, #N2C_SAFE_STATE_OFFSET]
    cmp     x0, #0
    beq     .L_n2c_none_enter
    mov     x0, #0
    bl      MRT_EnterSaferegion
.L_n2c_none_enter:

    mov     x0, x21
    mov     x1, x22
    mov     x2, x23
    mov     x3, x24
    mov     x8, x25

    ldp     d0, d1, [sp, #N2C_CALLEE_SAVE_BASE+0x60]
    cfi_restore(d0)
    cfi_restore(d1)
    ldp     d2, d3, [sp, #N2C_CALLEE_SAVE_BASE+0x70]
    cfi_restore(d2)
    cfi_restore(d3)

    mov     sp, x29
    cfi_def_cfa_register(sp)

    ldp     x19, x20, [sp, #N2C_CALLEE_SAVE_BASE]
    cfi_restore(x19)
    cfi_restore(x20)
    ldp     x21, x22, [sp, #N2C_CALLEE_SAVE_BASE+0x10]
    cfi_restore(x21)
    cfi_restore(x22)
    ldp     x23, x24, [sp, #N2C_CALLEE_SAVE_BASE+0x20]
    cfi_restore(x23)
    cfi_restore(x24)
    ldp     x25, x26, [sp, #N2C_CALLEE_SAVE_BASE+0x30]
    cfi_restore(x25)
    cfi_restore(x26)
    ldp     x27, x28, [sp, #N2C_CALLEE_SAVE_BASE+0x40]
    cfi_restore(x27)
    cfi_restore(x28)

    ldp     x29, x30, [sp], #N2C_STUB_FRAME_SIZE
    cfi_adjust_cfa_offset(-N2C_STUB_FRAME_SIZE)
    cfi_restore(x29)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    sub     x30, x30, #2
    ret
    .cfi_endproc
    .size   CJ_MCC_N2CStub, .-CJ_MCC_N2CStub

    .p2align 2
    .global ExecuteCangjieStub
    .type   ExecuteCangjieStub, %function
.L_n2c_range_end:
ExecuteCangjieStub:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x28, x30, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    cfi_rel_offset(x28, 0)
    cfi_rel_offset(x30, 8)
    mov     x28, x4
    mov     x8, x5
    blr     x3
    ldp     x28, x30, [sp], #16
    cfi_adjust_cfa_offset(-16)
    cfi_restore(x28)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .cfi_endproc
    .size   ExecuteCangjieStub, .-ExecuteCangjieStub

    .p2align 2
    .global InitCJLibraryStub
    .type   InitCJLibraryStub, %function
InitCJLibraryStub:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    mov     x9, x0
    mov     x10, #0
    stp     x9, x10, [sp, #-16]!
    bl      CJ_MCC_N2CStub
    ldp     x29, x30, [sp], #16
    cfi_adjust_cfa_offset(-16)
    cfi_restore(x29)
    cfi_restore(x30)
    ret
    .cfi_endproc
    .size   InitCJLibraryStub, .-InitCJLibraryStub

    .p2align 2
    .global ResolveCycleRefStub
    .type   ResolveCycleRefStub, %function
ResolveCycleRefStub:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    mov     x9, x0
    mov     x10, #0
    mov     x8, x3
    stp     x9, x10, [sp, #-16]!
    bl      CJ_MCC_N2CStub
    ldp     x29, x30, [sp], #16
    cfi_adjust_cfa_offset(-16)
    cfi_restore(x29)
    cfi_restore(x30)
    ret
    .cfi_endproc
    .size   ResolveCycleRefStub, .-ResolveCycleRefStub

#ifdef __OHOS__
    .p2align 2
    .global CJ_MRT_ARKTS_CreateEngineStub
    .type   CJ_MRT_ARKTS_CreateEngineStub, %function
CJ_MRT_ARKTS_CreateEngineStub:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    mov     x19, sp
    bl      CJ_MRT_ARKTS_CreateEngine
    mov     sp, x19
    ldp     x29, x30, [sp], #16
    cfi_adjust_cfa_offset(-16)
    cfi_restore(x29)
    cfi_restore(x30)
    ret
    .cfi_endproc
    .size   CJ_MRT_ARKTS_CreateEngineStub, .-CJ_MRT_ARKTS_CreateEngineStub
#endif

    .p2align 2
    .global ApplyCangjieMethodStub
    .type   ApplyCangjieMethodStub, %function
    .global ApplyCangjieMethodStubFloat32
    .type   ApplyCangjieMethodStubFloat32, %function
    .global ApplyCangjieMethodStubFloat64
    .type   ApplyCangjieMethodStubFloat64, %function
ApplyCangjieMethodStub:
ApplyCangjieMethodStubFloat32:
ApplyCangjieMethodStubFloat64:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x29, x30, [sp, #-N2C_STUB_FRAME_SIZE]!
    cfi_adjust_cfa_offset(N2C_STUB_FRAME_SIZE)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)

    stp     x19, x20, [sp, #N2C_CALLEE_SAVE_BASE]
    cfi_rel_offset(x19, N2C_CALLEE_SAVE_BASE)
    cfi_rel_offset(x20, N2C_CALLEE_SAVE_BASE+8)
    stp     x21, x22, [sp, #N2C_CALLEE_SAVE_BASE+0x10]
    cfi_rel_offset(x21, N2C_CALLEE_SAVE_BASE+0x10)
    cfi_rel_offset(x22, N2C_CALLEE_SAVE_BASE+0x18)
    stp     x23, x24, [sp, #N2C_CALLEE_SAVE_BASE+0x20]
    cfi_rel_offset(x23, N2C_CALLEE_SAVE_BASE+0x20)
    cfi_rel_offset(x24, N2C_CALLEE_SAVE_BASE+0x28)
    stp     x25, x26, [sp, #N2C_CALLEE_SAVE_BASE+0x30]
    cfi_rel_offset(x25, N2C_CALLEE_SAVE_BASE+0x30)
    cfi_rel_offset(x26, N2C_CALLEE_SAVE_BASE+0x38)
    stp     x27, x28, [sp, #N2C_CALLEE_SAVE_BASE+0x40]
    cfi_rel_offset(x27, N2C_CALLEE_SAVE_BASE+0x40)
    cfi_rel_offset(x28, N2C_CALLEE_SAVE_BASE+0x48)

    stp     x8, x9, [sp, #N2C_CALLEE_SAVE_BASE+0x50]
    cfi_rel_offset(x8, N2C_CALLEE_SAVE_BASE+0x50)
    cfi_rel_offset(x9, N2C_CALLEE_SAVE_BASE+0x58)

    stp     q0, q1, [sp, #N2C_CALLEE_SAVE_BASE+0x60]
    cfi_rel_offset(q0, N2C_CALLEE_SAVE_BASE+0x60)
    cfi_rel_offset(q1, N2C_CALLEE_SAVE_BASE+0x70)
    stp     q2, q3, [sp, #N2C_CALLEE_SAVE_BASE+0x80]
    cfi_rel_offset(q2, N2C_CALLEE_SAVE_BASE+0x80)
    cfi_rel_offset(q3, N2C_CALLEE_SAVE_BASE+0x90)
    stp     q4, q5, [sp, #N2C_CALLEE_SAVE_BASE+0xa0]
    cfi_rel_offset(q4, N2C_CALLEE_SAVE_BASE+0xa0)
    cfi_rel_offset(q5, N2C_CALLEE_SAVE_BASE+0xb0)
    stp     q6, q7, [sp, #N2C_CALLEE_SAVE_BASE+0xc0]
    cfi_rel_offset(q6, N2C_CALLEE_SAVE_BASE+0xc0)
    cfi_rel_offset(q7, N2C_CALLEE_SAVE_BASE+0xd0)

    mov     x29, sp
    cfi_def_cfa_register(x29)

    mov     x20, x0                // args
    mov     x21, x1                // stackSize
    mov     x22, x2                // func
    mov     x23, x3                // threadData
    mov     x8,  x4                // sret

    add     x21, x21, #15
    and     x21, x21, #0xFFFFFFFFFFFFFFF0

    mov     x0, x20
    add     x0, x0, #128           // (8 + 8) * 8
    mov     x1, x20
    add     x1, x1, #128
    add     x1, x1, x21

.L_apply_copy_args:
    cmp     x1, x0
    ble     .L_apply_copy_args_end
    sub     x1, x1, #16
    ldp     x2, x3, [x1]
    stp     x2, x3, [sp, #-16]!
    b       .L_apply_copy_args
.L_apply_copy_args_end:

    ldp     x0, x1, [x20]
    ldp     x2, x3, [x20, #16]
    ldp     x4, x5, [x20, #32]
    ldp     x6, x7, [x20, #48]

    add     x20, x20, #64
    ldp     d0, d1, [x20]
    ldp     d2, d3, [x20, #16]
    ldp     d4, d5, [x20, #32]
    ldp     d6, d7, [x20, #48]

    mov     x28, x23
    blr     x22

    mov     x21, x0
    mov     x22, x1
    mov     x23, x2
    mov     x24, x3
    mov     x25, x8
    stp     d0, d1, [x29, #N2C_CALLEE_SAVE_BASE+0x60]
    cfi_rel_offset(d0, N2C_CALLEE_SAVE_BASE+0x60)
    cfi_rel_offset(d1, N2C_CALLEE_SAVE_BASE+0x68)
    stp     d2, d3, [x29, #N2C_CALLEE_SAVE_BASE+0x70]
    cfi_rel_offset(d2, N2C_CALLEE_SAVE_BASE+0x70)
    cfi_rel_offset(d3, N2C_CALLEE_SAVE_BASE+0x78)

    mov     x0, x21
    mov     x1, x22
    mov     x2, x23
    mov     x3, x24
    mov     x8, x25

    ldp     d0, d1, [x29, #N2C_CALLEE_SAVE_BASE+0x60]
    cfi_restore(d0)
    cfi_restore(d1)
    ldp     d2, d3, [x29, #N2C_CALLEE_SAVE_BASE+0x70]
    cfi_restore(d2)
    cfi_restore(d3)

    mov     sp, x29
    cfi_def_cfa_register(sp)

    ldp     x19, x20, [sp, #N2C_CALLEE_SAVE_BASE]
    cfi_restore(x19)
    cfi_restore(x20)
    ldp     x21, x22, [sp, #N2C_CALLEE_SAVE_BASE+0x10]
    cfi_restore(x21)
    cfi_restore(x22)
    ldp     x23, x24, [sp, #N2C_CALLEE_SAVE_BASE+0x20]
    cfi_restore(x23)
    cfi_restore(x24)
    ldp     x25, x26, [sp, #N2C_CALLEE_SAVE_BASE+0x30]
    cfi_restore(x25)
    cfi_restore(x26)
    ldp     x27, x28, [sp, #N2C_CALLEE_SAVE_BASE+0x40]
    cfi_restore(x27)
    cfi_restore(x28)

    ldp     x29, x30, [sp], #N2C_STUB_FRAME_SIZE
    cfi_adjust_cfa_offset(-N2C_STUB_FRAME_SIZE)
    cfi_restore(x29)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .cfi_endproc
    .size   ApplyCangjieMethodStub, .-ApplyCangjieMethodStub

// =============================================================================
// 3. I2NStub (CJ_MCC_I2NStub, CJ_MCC_I2NStubEnd)
// =============================================================================
#define I2N_STUB_FRAME_SIZE   (8 * 26)
#define I2N_SAFE_STATE_OFFSET 0xC0

    .p2align 2
    .global CJ_MCC_I2NStub
    .type   CJ_MCC_I2NStub, %function
CJ_MCC_I2NStub:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x29, x30, [sp, #-I2N_STUB_FRAME_SIZE]!
    cfi_adjust_cfa_offset(I2N_STUB_FRAME_SIZE)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    cfi_def_cfa_register(x29)

    str     x28, [sp, #0x10]
    cfi_rel_offset(x28, 0x10)

    str     x4, [sp, #0x18]
    stp     x0, x1, [sp, #0x20]
    stp     x2, x3, [sp, #0x30]

    stp     q0, q1, [sp, #0x40]
    stp     q2, q3, [sp, #0x60]
    stp     q4, q5, [sp, #0x80]
    stp     q6, q7, [sp, #0xA0]

    mov     x28, x5

    mov     x1, x29
    adr     x0, .L_i2n_unwind_pc
.L_i2n_unwind_pc:
    mov     x2, x28
    bl      MRT_SaveC2NContext

    mov     x0, #0
    bl      MRT_EnterSaferegion
    and     x0, x0, #0xff
    str     x0, [sp, #I2N_SAFE_STATE_OFFSET]

    ldp     x0, x1, [sp, #0x20]
    ldp     x2, x3, [sp, #0x30]
    ldp     q0, q1, [sp, #0x40]
    ldp     q2, q3, [sp, #0x60]
    ldp     q4, q5, [sp, #0x80]
    ldp     q6, q7, [sp, #0xA0]

    ldr     x9, [sp, #0x18]
    blr     x9

    stp     x0, x1, [sp, #0x20]
    stp     x2, x3, [sp, #0x30]
    str     x8, [sp, #0x18]
    stp     d0, d1, [sp, #0x40]
    stp     d2, d3, [sp, #0x50]

    ldr     x9, [sp, #I2N_SAFE_STATE_OFFSET]
    cbz     x9, .L_i2n_no_leave
    bl      MRT_LeaveNative
.L_i2n_no_leave:

    bl      MRT_GetThreadLocalData
    bl      MRT_DeleteC2NContext

    mov     x0, #0
    bl      RT_SYM_MRT_ThrowPendingException

    ldp     x0, x1, [sp, #0x20]
    ldp     x2, x3, [sp, #0x30]
    ldr     x8, [sp, #0x18]
    ldp     d0, d1, [sp, #0x40]
    ldp     d2, d3, [sp, #0x50]

    ldr     x28, [sp, #0x10]
    cfi_restore(x28)
    ldp     x29, x30, [sp], #I2N_STUB_FRAME_SIZE
    cfi_adjust_cfa_offset(-I2N_STUB_FRAME_SIZE)
    cfi_restore(x29)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .cfi_endproc
    .size   CJ_MCC_I2NStub, .-CJ_MCC_I2NStub

    .global CJ_MCC_I2NStubEnd
    .type   CJ_MCC_I2NStubEnd, %function
CJ_MCC_I2NStubEnd:
    nop
    .size   CJ_MCC_I2NStubEnd, .-CJ_MCC_I2NStubEnd

// =============================================================================
// 4. CalleeSavedStub & LocalRegionStub (C2R range)
// =============================================================================
#define C2R_STUB_FRAME_SIZE  (8 * 14)
#define C2R_CALLEE_SAVE_BASE MRT_AARCH64_STUB_CALLEE_BASE

#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    .global CalleeSavedStubFrameSize
CalleeSavedStubFrameSize:
    .quad C2R_STUB_FRAME_SIZE
#endif

    .macro CalleeSavedRegistersStub, funcName, funcNameStub
    .p2align 2
    .global \funcNameStub
    .type   \funcNameStub, %function
\funcNameStub:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x29, x30, [sp, #-C2R_STUB_FRAME_SIZE]!
    cfi_adjust_cfa_offset(C2R_STUB_FRAME_SIZE)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)

    mov     x29, sp
    cfi_def_cfa_register(sp)

    stp     x19, x20, [sp, #.Lmrt_a64_callee_x19]
    cfi_rel_offset(x19, .Lmrt_a64_callee_x19)
    cfi_rel_offset(x20, .Lmrt_a64_callee_x20)
    stp     x21, x22, [sp, #.Lmrt_a64_callee_x21]
    cfi_rel_offset(x21, .Lmrt_a64_callee_x21)
    cfi_rel_offset(x22, .Lmrt_a64_callee_x22)
    stp     x23, x24, [sp, #.Lmrt_a64_callee_x23]
    cfi_rel_offset(x23, .Lmrt_a64_callee_x23)
    cfi_rel_offset(x24, .Lmrt_a64_callee_x24)
    stp     x25, x26, [sp, #.Lmrt_a64_callee_x25]
    cfi_rel_offset(x25, .Lmrt_a64_callee_x25)
    cfi_rel_offset(x26, .Lmrt_a64_callee_x26)
    stp     x27, x28, [sp, #.Lmrt_a64_callee_x27]
    cfi_rel_offset(x27, .Lmrt_a64_callee_x27)
    cfi_rel_offset(x28, .Lmrt_a64_callee_x28)

    bl      \funcName
#if defined(__linux__) && !defined(__ANDROID__) && !defined(__OHOS__)
    adrp    x9, :gottprel:cj_carrier_tls_slot
    ldr     x9, [x9, #:gottprel_lo12:cj_carrier_tls_slot]
    mrs     x28, tpidr_el0
    ldr     x28, [x28, x9]
#else
    str     x0, [sp, #.Lmrt_a64_callee_x28]
    bl      MRT_GetThreadLocalData
    mov     x28, x0
    ldr     x0, [sp, #.Lmrt_a64_callee_x28]
    cfi_restore(x0)
#endif

    ldp     x19, x20, [sp, #.Lmrt_a64_callee_x19]
    cfi_restore(x19)
    cfi_restore(x20)
    ldp     x21, x22, [sp, #.Lmrt_a64_callee_x21]
    cfi_restore(x21)
    cfi_restore(x22)
    ldp     x23, x24, [sp, #.Lmrt_a64_callee_x23]
    cfi_restore(x23)
    cfi_restore(x24)
    ldp     x25, x26, [sp, #.Lmrt_a64_callee_x25]
    cfi_restore(x25)
    cfi_restore(x26)
    ldr     x27, [sp, #.Lmrt_a64_callee_x27]
    cfi_restore(x27)

    ldp     x29, x30, [sp], #C2R_STUB_FRAME_SIZE
    cfi_adjust_cfa_offset(-C2R_STUB_FRAME_SIZE)
    cfi_restore(x29)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .cfi_endproc
    .size   \funcNameStub, .-\funcNameStub
    .endm

    .macro LocalRegionStub, funcName, funcNameStub
    .p2align 2
    .global \funcNameStub
    .type   \funcNameStub, %function
\funcNameStub:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x29, x30, [sp, #-C2R_STUB_FRAME_SIZE]!
    cfi_adjust_cfa_offset(C2R_STUB_FRAME_SIZE)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)

    mov     x29, sp
    cfi_def_cfa_register(sp)

    stp     x19, x20, [sp, #C2R_CALLEE_SAVE_BASE]
    cfi_rel_offset(x19, C2R_CALLEE_SAVE_BASE)
    cfi_rel_offset(x20, C2R_CALLEE_SAVE_BASE+8)
    stp     x21, x22, [sp, #C2R_CALLEE_SAVE_BASE+0x10]
    cfi_rel_offset(x21, C2R_CALLEE_SAVE_BASE+0x10)
    cfi_rel_offset(x22, C2R_CALLEE_SAVE_BASE+0x18)
    stp     x23, x24, [sp, #C2R_CALLEE_SAVE_BASE+0x20]
    cfi_rel_offset(x23, C2R_CALLEE_SAVE_BASE+0x20)
    cfi_rel_offset(x24, C2R_CALLEE_SAVE_BASE+0x28)
    stp     x25, x26, [sp, #C2R_CALLEE_SAVE_BASE+0x30]
    cfi_rel_offset(x25, C2R_CALLEE_SAVE_BASE+0x30)
    cfi_rel_offset(x26, C2R_CALLEE_SAVE_BASE+0x38)
    stp     x27, x28, [sp, #C2R_CALLEE_SAVE_BASE+0x40]
    cfi_rel_offset(x27, C2R_CALLEE_SAVE_BASE+0x40)
    cfi_rel_offset(x28, C2R_CALLEE_SAVE_BASE+0x48)

    ldr     x0, [x29]
    bl      \funcName

    bl      MRT_GetThreadLocalData
    mov     x28, x0

    ldp     x19, x20, [sp, #C2R_CALLEE_SAVE_BASE]
    cfi_restore(x19)
    cfi_restore(x20)
    ldp     x21, x22, [sp, #C2R_CALLEE_SAVE_BASE+0x10]
    cfi_restore(x21)
    cfi_restore(x22)
    ldp     x23, x24, [sp, #C2R_CALLEE_SAVE_BASE+0x20]
    cfi_restore(x23)
    cfi_restore(x24)
    ldp     x25, x26, [sp, #C2R_CALLEE_SAVE_BASE+0x30]
    cfi_restore(x25)
    cfi_restore(x26)
    ldr     x27, [sp, #C2R_CALLEE_SAVE_BASE+0x40]
    cfi_restore(x27)

    ldp     x29, x30, [sp], #C2R_STUB_FRAME_SIZE
    cfi_adjust_cfa_offset(-C2R_STUB_FRAME_SIZE)
    cfi_restore(x29)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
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
    CalleeSavedRegistersStub CJ_SchedulePreemptCheck CJ_SchedulePreemptCheckStub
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
    CalleeSavedRegistersStub MCC_NewArrayGeneric CJ_MCC_NewArrayGeneric
    CalleeSavedRegistersStub MCC_DumpCJHeapData CJ_MCC_DumpCJHeapData
    CalleeSavedRegistersStub MCC_NewAndInitEnumTupleObject CJ_MCC_NewAndInitEnumTupleObject
    CalleeSavedRegistersStub MCC_GetAssociatedValues CJ_MCC_GetAssociatedValues
#ifndef CJCJ_DIRECT_THROW
    CalleeSavedRegistersStub RT_SYM_MCC_ThrowException CJ_MCC_ThrowException
#endif
    CalleeSavedRegistersStub RT_SYM_MCC_ThrowStackOverflowError CJ_MCC_ThrowStackOverflowError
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
    CalleeSavedRegistersStub RT_SYM_MCC_StartCpuProfiling CJ_MCC_StartCpuProfiling
    CalleeSavedRegistersStub RT_SYM_MCC_StopCpuProfiling CJ_MCC_StopCpuProfiling
    CalleeSavedRegistersStub MCC_SetReferenceMethods CJ_MCC_SetReferenceMethods
    CalleeSavedRegistersStub MRT_PreInitializePackage CJ_MRT_PreInitializePackage
    .global unwindPCForC2RStubEnd
unwindPCForC2RStubEnd:

// =============================================================================
// 5. HandleSafepointStub & HandleReturnSafepointStub
// =============================================================================
    .macro A64AllRegsSave
    stp     x0,  x1,  [sp, #.Lmrt_a64_all_x0]
    cfi_rel_offset(x0,  .Lmrt_a64_all_x0)
    cfi_rel_offset(x1,  .Lmrt_a64_all_x1)
    stp     x2,  x3,  [sp, #.Lmrt_a64_all_x2]
    cfi_rel_offset(x2,  .Lmrt_a64_all_x2)
    cfi_rel_offset(x3,  .Lmrt_a64_all_x3)
    stp     x4,  x5,  [sp, #.Lmrt_a64_all_x4]
    cfi_rel_offset(x4,  .Lmrt_a64_all_x4)
    cfi_rel_offset(x5,  .Lmrt_a64_all_x5)
    stp     x6,  x7,  [sp, #.Lmrt_a64_all_x6]
    cfi_rel_offset(x6,  .Lmrt_a64_all_x6)
    cfi_rel_offset(x7,  .Lmrt_a64_all_x7)
    stp     x8,  x9,  [sp, #.Lmrt_a64_all_x8]
    cfi_rel_offset(x8,  .Lmrt_a64_all_x8)
    cfi_rel_offset(x9,  .Lmrt_a64_all_x9)
    stp     x10, x11, [sp, #.Lmrt_a64_all_x10]
    cfi_rel_offset(x10, .Lmrt_a64_all_x10)
    cfi_rel_offset(x11, .Lmrt_a64_all_x11)
    stp     x12, x13, [sp, #.Lmrt_a64_all_x12]
    cfi_rel_offset(x12, .Lmrt_a64_all_x12)
    cfi_rel_offset(x13, .Lmrt_a64_all_x13)
    stp     x14, x15, [sp, #.Lmrt_a64_all_x14]
    cfi_rel_offset(x14, .Lmrt_a64_all_x14)
    cfi_rel_offset(x15, .Lmrt_a64_all_x15)
    stp     x16, x17, [sp, #.Lmrt_a64_all_x16]
    cfi_rel_offset(x16, .Lmrt_a64_all_x16)
    cfi_rel_offset(x17, .Lmrt_a64_all_x17)
    stp     x18, x19, [sp, #.Lmrt_a64_all_x18]
    cfi_rel_offset(x18, .Lmrt_a64_all_x18)
    cfi_rel_offset(x19, .Lmrt_a64_all_x19)
    stp     x20, x21, [sp, #.Lmrt_a64_all_x20]
    cfi_rel_offset(x20, .Lmrt_a64_all_x20)
    cfi_rel_offset(x21, .Lmrt_a64_all_x21)
    stp     x22, x23, [sp, #.Lmrt_a64_all_x22]
    cfi_rel_offset(x22, .Lmrt_a64_all_x22)
    cfi_rel_offset(x23, .Lmrt_a64_all_x23)
    stp     x24, x25, [sp, #.Lmrt_a64_all_x24]
    cfi_rel_offset(x24, .Lmrt_a64_all_x24)
    cfi_rel_offset(x25, .Lmrt_a64_all_x25)
    stp     x26, x27, [sp, #.Lmrt_a64_all_x26]
    cfi_rel_offset(x26, .Lmrt_a64_all_x26)
    cfi_rel_offset(x27, .Lmrt_a64_all_x27)
    stp     x28, x29, [sp, #.Lmrt_a64_all_x28]
    cfi_rel_offset(x28, .Lmrt_a64_all_x28)
    cfi_rel_offset(x29, .Lmrt_a64_all_x29)
    mrs     x30, nzcv
    str     x30, [sp, #0x100]
    stp     q0,  q1,  [sp, #0x110]
    stp     q2,  q3,  [sp, #0x130]
    stp     q4,  q5,  [sp, #0x150]
    stp     q6,  q7,  [sp, #0x170]
    stp     q8,  q9,  [sp, #0x190]
    stp     q10, q11, [sp, #0x1b0]
    stp     q12, q13, [sp, #0x1d0]
    stp     q14, q15, [sp, #0x1f0]
    stp     q16, q17, [sp, #0x210]
    stp     q18, q19, [sp, #0x230]
    stp     q20, q21, [sp, #0x250]
    stp     q22, q23, [sp, #0x270]
    stp     q24, q25, [sp, #0x290]
    stp     q26, q27, [sp, #0x2b0]
    stp     q28, q29, [sp, #0x2d0]
    stp     q30, q31, [sp, #0x2f0]
    .endm

    .macro A64AllRegsRestore
    ldp     q0,  q1,  [sp, #0x110]
    ldp     q2,  q3,  [sp, #0x130]
    ldp     q4,  q5,  [sp, #0x150]
    ldp     q6,  q7,  [sp, #0x170]
    ldp     q8,  q9,  [sp, #0x190]
    ldp     q10, q11, [sp, #0x1b0]
    ldp     q12, q13, [sp, #0x1d0]
    ldp     q14, q15, [sp, #0x1f0]
    ldp     q16, q17, [sp, #0x210]
    ldp     q18, q19, [sp, #0x230]
    ldp     q20, q21, [sp, #0x250]
    ldp     q22, q23, [sp, #0x270]
    ldp     q24, q25, [sp, #0x290]
    ldp     q26, q27, [sp, #0x2b0]
    ldp     q28, q29, [sp, #0x2d0]
    ldp     q30, q31, [sp, #0x2f0]
    ldp     x0,  x1,  [sp, #.Lmrt_a64_all_x0]
    cfi_restore(x0)
    cfi_restore(x1)
    ldp     x2,  x3,  [sp, #.Lmrt_a64_all_x2]
    cfi_restore(x2)
    cfi_restore(x3)
    ldp     x4,  x5,  [sp, #.Lmrt_a64_all_x4]
    cfi_restore(x4)
    cfi_restore(x5)
    ldp     x6,  x7,  [sp, #.Lmrt_a64_all_x6]
    cfi_restore(x6)
    cfi_restore(x7)
    ldp     x8,  x9,  [sp, #.Lmrt_a64_all_x8]
    cfi_restore(x8)
    cfi_restore(x9)
    ldp     x10, x11, [sp, #.Lmrt_a64_all_x10]
    cfi_restore(x10)
    cfi_restore(x11)
    ldp     x12, x13, [sp, #.Lmrt_a64_all_x12]
    cfi_restore(x12)
    cfi_restore(x13)
    ldp     x14, x15, [sp, #.Lmrt_a64_all_x14]
    cfi_restore(x14)
    cfi_restore(x15)
    ldp     x16, x17, [sp, #.Lmrt_a64_all_x16]
    cfi_restore(x16)
    cfi_restore(x17)
    ldp     x18, x19, [sp, #.Lmrt_a64_all_x18]
    cfi_restore(x18)
    cfi_restore(x19)
    ldp     x20, x21, [sp, #.Lmrt_a64_all_x20]
    cfi_restore(x20)
    cfi_restore(x21)
    ldp     x22, x23, [sp, #.Lmrt_a64_all_x22]
    cfi_restore(x22)
    cfi_restore(x23)
    ldp     x24, x25, [sp, #.Lmrt_a64_all_x24]
    cfi_restore(x24)
    cfi_restore(x25)
    ldp     x26, x27, [sp, #.Lmrt_a64_all_x26]
    cfi_restore(x26)
    cfi_restore(x27)
    ldp     x28, x29, [sp, #.Lmrt_a64_all_x28]
    cfi_restore(x28)
    cfi_restore(x29)
    ldr     x30, [sp, #0x100]
    msr     nzcv, x30
    ldp     x29, x30, [sp]
    cfi_restore(x29)
    cfi_restore(x30)
    .endm

    .p2align 2
    .global CJ_MCC_HandleSafepoint
    .type   CJ_MCC_HandleSafepoint, %function
CJ_MCC_HandleSafepoint:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    sub     sp, sp, #MRT_AARCH64_STUB_FRAME_BYTES
    cfi_adjust_cfa_offset(MRT_AARCH64_STUB_FRAME_BYTES)
    stp     x29, x30, [sp]
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    cfi_def_cfa_register(x29)

    A64AllRegsSave

    .global unwindPCForSafepointHandlerStubStart
unwindPCForSafepointHandlerStubStart:
    mov     x1, x29
    mov     x2, #3
    adr     x0, unwindPCForSafepointHandlerStub
    mov     x3, x28
    bl      MRT_UpdateUwContext

    mov     x0, x28
    bl      HandleSafepoint
    .global unwindPCForSafepointHandlerStub
unwindPCForSafepointHandlerStub:
    bl      MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    bl      MRT_DeleteC2NContext

    .global unwindPCForSafepointHandlerStubEnd
unwindPCForSafepointHandlerStubEnd:
    A64AllRegsRestore
    add     sp, sp, #MRT_AARCH64_STUB_FRAME_BYTES
    cfi_adjust_cfa_offset(-MRT_AARCH64_STUB_FRAME_BYTES)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .global unwindPCForSafepointStubEnd
unwindPCForSafepointStubEnd:
    .cfi_endproc
    .size   CJ_MCC_HandleSafepoint, .-CJ_MCC_HandleSafepoint

    .p2align 2
    .global CJ_MCC_HandleReturnSafepoint
    .type   CJ_MCC_HandleReturnSafepoint, %function
CJ_MCC_HandleReturnSafepoint:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    sub     sp, sp, #MRT_AARCH64_STUB_FRAME_BYTES
    cfi_adjust_cfa_offset(MRT_AARCH64_STUB_FRAME_BYTES)
    stp     x29, x30, [sp]
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    cfi_def_cfa_register(x29)

    A64AllRegsSave

    .global unwindPCForReturnSafepointHandlerStubStart
unwindPCForReturnSafepointHandlerStubStart:
    mov     x1, x29
    mov     x2, #3
    adr     x0, unwindPCForReturnSafepointHandlerStub
    mov     x3, x28
    bl      MRT_UpdateUwContext

    mov     x0, x28
    bl      HandleReturnSafepoint
    .global unwindPCForReturnSafepointHandlerStub
unwindPCForReturnSafepointHandlerStub:
    bl      MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    bl      MRT_DeleteC2NContext

    .global unwindPCForReturnSafepointHandlerStubEnd
unwindPCForReturnSafepointHandlerStubEnd:
    A64AllRegsRestore
    add     sp, sp, #MRT_AARCH64_STUB_FRAME_BYTES
    cfi_adjust_cfa_offset(-MRT_AARCH64_STUB_FRAME_BYTES)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .global unwindPCForReturnSafepointStubEnd
unwindPCForReturnSafepointStubEnd:
    .cfi_endproc
    .size   CJ_MCC_HandleReturnSafepoint, .-CJ_MCC_HandleReturnSafepoint

// =============================================================================
// 6. StackGrowStub (CJ_MCC_StackGrowStub)
// =============================================================================
    .p2align 2
    .global CJ_MCC_StackGrowStub
    .type   CJ_MCC_StackGrowStub, %function
CJ_MCC_StackGrowStub:
    .cfi_startproc
    .cfi_return_column x30
    sub     sp, sp, #MRT_AARCH64_STUB_FRAME_BYTES
    cfi_adjust_cfa_offset(MRT_AARCH64_STUB_FRAME_BYTES)
    stp     x29, x30, [sp]
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    cfi_def_cfa_register(x29)

    A64AllRegsSave

    .global unwindPCForStackGrowStubStart
unwindPCForStackGrowStubStart:
    mov     x1, x29
    mov     x2, #1
    adr     x0, unwindPCForStackGrowStub
    mov     x3, x28
    bl      MRT_UpdateUwContext

    mov     x0, x29
    ldur    x1, [sp, #.Lmrt_a64_all_x9] // adjustedSize passed in x9
    ldr     x2, [sp, #0x8]              // return address
    bl      MRT_StackGrow
    .global unwindPCForStackGrowStub
unwindPCForStackGrowStub:
    cmn     x0, #1
    b.eq    .Lstack_grow_overflow

    add     x29, x29, x0
    add     sp, sp, x0
    bl      MRT_FreeOldStack

    bl      MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    bl      MRT_DeleteC2NContext

    .global unwindPCForStackGrowStubEnd
unwindPCForStackGrowStubEnd:
    A64AllRegsRestore
    add     sp, sp, #MRT_AARCH64_STUB_FRAME_BYTES
    cfi_adjust_cfa_offset(-MRT_AARCH64_STUB_FRAME_BYTES)
    ret

.Lstack_grow_overflow:
    bl      MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    bl      MRT_DeleteC2NContext
    bl      _CN5rt_eh25ehTakeStackOverflowObjectHv
    str     x0, [sp, #.Lmrt_a64_all_x0]
    A64AllRegsRestore
    add     sp, sp, #MRT_AARCH64_STUB_FRAME_BYTES
    b       CJ_MCC_ThrowException
    .cfi_endproc
    .size   CJ_MCC_StackGrowStub, .-CJ_MCC_StackGrowStub

// =============================================================================
// 7. ExclusiveScope (CJ_MCC_ExclusiveScope, ExecuteExclusiveCangjieStub)
// =============================================================================
#define EXC_CJTHREAD_THREAD_OFFSET  0x10
#define EXC_CJTHREAD_CONTEXT_OFFSET 0x18
#define EXC_THREAD_PROCESSOR_OFFSET 0x38
#define EXC_STUB_FRAME_SIZE         (16 * 16)

#define EXC_CTX_X18                 0x00
#define EXC_CTX_X19                 0x08
#define EXC_CTX_X20                 0x10
#define EXC_CTX_X21                 0x18
#define EXC_CTX_X22                 0x20
#define EXC_CTX_X23                 0x28
#define EXC_CTX_X24                 0x30
#define EXC_CTX_X25                 0x38
#define EXC_CTX_X26                 0x40
#define EXC_CTX_X27                 0x48
#define EXC_CTX_X28                 0x50
#define EXC_CTX_X29_FP              0x58
#define EXC_CTX_X30_LR              0x60
#define EXC_CTX_PC                  0x68
#define EXC_CTX_SP                  0x70
#define EXC_CTX_D8                  0x78
#define EXC_CTX_D9                  0x80
#define EXC_CTX_D10                 0x88
#define EXC_CTX_D11                 0x90
#define EXC_CTX_D12                 0x98
#define EXC_CTX_D13                 0xa0
#define EXC_CTX_D14                 0xa8
#define EXC_CTX_D15                 0xb0
#define EXC_CTX_FPCR                0xb8

    .p2align 2
    .global CJ_MCC_ExclusiveScope
    .type   CJ_MCC_ExclusiveScope, %function
CJ_MCC_ExclusiveScope:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x29, x30, [sp, #-EXC_STUB_FRAME_SIZE]!
    cfi_adjust_cfa_offset(EXC_STUB_FRAME_SIZE)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    cfi_def_cfa_register(x29)

    stp     x19, x20, [x29, #.Lmrt_a64_callee_x19]
    cfi_rel_offset(x19, .Lmrt_a64_callee_x19)
    cfi_rel_offset(x20, .Lmrt_a64_callee_x20)
    stp     x21, x22, [x29, #.Lmrt_a64_callee_x21]
    cfi_rel_offset(x21, .Lmrt_a64_callee_x21)
    cfi_rel_offset(x22, .Lmrt_a64_callee_x22)
    stp     x23, x24, [x29, #.Lmrt_a64_callee_x23]
    cfi_rel_offset(x23, .Lmrt_a64_callee_x23)
    cfi_rel_offset(x24, .Lmrt_a64_callee_x24)
    stp     x25, x26, [x29, #.Lmrt_a64_callee_x25]
    cfi_rel_offset(x25, .Lmrt_a64_callee_x25)
    cfi_rel_offset(x26, .Lmrt_a64_callee_x26)
    stp     x27, x28, [x29, #.Lmrt_a64_callee_x27]
    cfi_rel_offset(x27, .Lmrt_a64_callee_x27)
    cfi_rel_offset(x28, .Lmrt_a64_callee_x28)

    stp     d8,  d9,  [x29, #0x70]
    stp     d10, d11, [x29, #0x80]
    stp     d12, d13, [x29, #0x90]
    stp     d14, d15, [x29, #0xa0]

    .global unwindPCForExclusiveStubStart
unwindPCForExclusiveStubStart:
    mov     x19, x0                // executeClosure
    mov     x20, x1                // closurePtr

    bl      RT_SYM_CJ_CJThreadGetHandle
    cbz     x0, .L_exc_no_cjthread
    str     x0, [x29, #0xe8]       // oldCJThread

    ldr     x1, [x0, #EXC_CJTHREAD_THREAD_OFFSET]
    cbz     x1, .L_exc_no_thread
    str     x1, [x29, #0xf0]       // thread

    ldr     x2, [x1, #EXC_THREAD_PROCESSOR_OFFSET]
    str     x2, [x29, #0xf8]       // oldProcessor

    mov     x0, x19
    mov     x1, x20
    mov     x2, xzr
    bl      MCC_NewExclusiveCJThread
    cbz     x0, .L_exc_cleanup
    str     x0, [x29, #0xe0]       // newCJThread

    .global unwindPCForExclusiveStub
unwindPCForExclusiveStub:
    adr     x0, unwindPCForExclusiveStub
    mov     x1, x29
    mov     x2, x28
    bl      MRT_SaveC2NContext

    mov     x0, #0
    bl      MRT_EnterSaferegion
    str     x0, [x29, #0xc0]       // enterSafe
    mov     x0, sp
    str     x0, [x29, #0xc8]       // saved sp

    ldr     x22, [x29, #0xe8]
    ldr     x23, [x29, #0xf0]
    add     x26, x22, #EXC_CJTHREAD_CONTEXT_OFFSET

    str     x18, [x26, #EXC_CTX_X18]
    str     x19, [x26, #EXC_CTX_X19]
    str     x20, [x26, #EXC_CTX_X20]
    str     x21, [x26, #EXC_CTX_X21]
    str     x22, [x26, #EXC_CTX_X22]
    str     x23, [x26, #EXC_CTX_X23]
    str     x24, [x26, #EXC_CTX_X24]
    str     x25, [x26, #EXC_CTX_X25]
    str     x26, [x26, #EXC_CTX_X26]
    str     x27, [x26, #EXC_CTX_X27]
    str     x28, [x26, #EXC_CTX_X28]
    str     x29, [x26, #EXC_CTX_X29_FP]
    str     x30, [x26, #EXC_CTX_X30_LR]
    adr     x0, .L_exc_return_point
    str     x0, [x26, #EXC_CTX_PC]
    mov     x0, sp
    str     x0, [x26, #EXC_CTX_SP]

    str     d8,  [x26, #EXC_CTX_D8]
    str     d9,  [x26, #EXC_CTX_D9]
    str     d10, [x26, #EXC_CTX_D10]
    str     d11, [x26, #EXC_CTX_D11]
    str     d12, [x26, #EXC_CTX_D12]
    str     d13, [x26, #EXC_CTX_D13]
    str     d14, [x26, #EXC_CTX_D14]
    str     d15, [x26, #EXC_CTX_D15]
    mrs     x0, fpcr
    str     w0, [x26, #EXC_CTX_FPCR]

    ldr     x0, [x29, #0xe8]
    bl      RT_SYM_IsExclusiveCJThread
    cbnz    x0, .L_exc_skip_stack_switch

    mov     x0, x23
    bl      ExclusiveGetThreadContext
    cbz     x0, .L_exc_skip_stack_switch
    mov     x27, x0
    ldr     x0, [x27, #EXC_CTX_SP]
    cbz     x0, .L_exc_skip_stack_switch
    mov     sp, x0
    ldr     w0, [x27, #EXC_CTX_FPCR]
    msr     fpcr, x0

    sub     sp, sp, #128
    mov     x0, sp
    bic     x0, x0, #0xF
    mov     sp, x0

    ldr     x0, [x29, #0xf0]
    ldr     x1, [x29, #0xe0]
    bl      ExclusiveExecutor
    b       .L_exc_after_executor

.L_exc_skip_stack_switch:
    ldr     x0, [x29, #0xf0]
    ldr     x1, [x29, #0xe0]
    bl      ExclusiveExecutor

.L_exc_after_executor:
    ldr     x0, [x29, #0xc8]
    mov     sp, x0

    ldr     x0, [x29, #0xe8]
    ldr     x1, [x29, #0xf0]
    ldr     x2, [x29, #0xe0]
    ldr     x3, [x29, #0xf8]
    bl      ExclusiveRestore

.L_exc_return_point:
    ldr     x0, [x29, #0xc8]
    mov     sp, x0

    ldr     x0, [x29, #0xc0]
    cbz     x0, .L_exc_skip_leave
    bl      MRT_LeaveNative
    bl      MRT_GetThreadLocalData
    mov     x19, x0
    b       .L_exc_do_delete

.L_exc_skip_leave:
    mov     x19, x28

.L_exc_do_delete:
    mov     x0, x19
    bl      MRT_DeleteC2NContext
    b       .L_exc_return_zero

.L_exc_no_cjthread:
.L_exc_no_thread:
    // Standalone carrier: AArch64 passes (closureObj, 0, executeClosure, tls, sret).
    bl      MRT_GetThreadLocalData
    cbz     x0, .L_exc_cleanup
    mov     x3, x0
    mov     x0, x20
    mov     x1, xzr
    mov     x2, x19
    add     x4, x29, #0xc0         // sret slot points to 16-byte Unit scratch
    add     x9, x29, #0xb0
    str     x9, [x4]
    bl      ExecuteExclusiveCangjieStub
.L_exc_return_zero:
    mov     x0, xzr

    .global unwindPCForExclusiveStubEnd
unwindPCForExclusiveStubEnd:
.L_exc_cleanup:
    ldp     d8,  d9,  [x29, #0x70]
    ldp     d10, d11, [x29, #0x80]
    ldp     d12, d13, [x29, #0x90]
    ldp     d14, d15, [x29, #0xa0]

    ldp     x19, x20, [x29, #.Lmrt_a64_callee_x19]
    cfi_restore(x19)
    cfi_restore(x20)
    ldp     x21, x22, [x29, #.Lmrt_a64_callee_x21]
    cfi_restore(x21)
    cfi_restore(x22)
    ldp     x23, x24, [x29, #.Lmrt_a64_callee_x23]
    cfi_restore(x23)
    cfi_restore(x24)
    ldp     x25, x26, [x29, #.Lmrt_a64_callee_x25]
    cfi_restore(x25)
    cfi_restore(x26)
    ldp     x27, x28, [x29, #.Lmrt_a64_callee_x27]
    cfi_restore(x27)
    cfi_restore(x28)

    ldp     x29, x30, [sp], #EXC_STUB_FRAME_SIZE
    cfi_adjust_cfa_offset(-EXC_STUB_FRAME_SIZE)
    cfi_restore(x29)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .cfi_endproc
    .size   CJ_MCC_ExclusiveScope, .-CJ_MCC_ExclusiveScope

    .p2align 2
    .global ExecuteExclusiveCangjieStub
    .type   ExecuteExclusiveCangjieStub, %function
ExecuteExclusiveCangjieStub:
    .cfi_startproc
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    paciasp
#endif
    stp     x29, x30, [sp, #-112]!
    cfi_adjust_cfa_offset(112)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    mov     x29, sp
    cfi_def_cfa_register(x29)

    stp     x19, x20, [sp, #0x48]
    cfi_rel_offset(x19, 0x48)
    cfi_rel_offset(x20, 0x50)
    str     x21, [sp, #0x58]
    cfi_rel_offset(x21, 0x58)
    stp     x27, x28, [sp, #0x60]
    cfi_rel_offset(x27, 0x60)
    cfi_rel_offset(x28, 0x68)

    str     x0, [sp, #0x30]
    str     x2, [sp, #0x38]
    str     x4, [sp, #0x40]

    mov     x28, x3
    mov     x0, x29
    bl      MRT_SaveTopManagedContextToN2CStub

    ldr     x19, [sp, #0x30]
    ldr     x20, [sp, #0x38]
    ldr     x21, [sp, #0x40]

    mov     x8, x21
    mov     x0, x21
    mov     x1, x19
    ldr     x9, [x20, #8]
    blr     x9

    .global unwindPCForExclusiveStubFull
unwindPCForExclusiveStubFull:
    mov     x19, x0
    mov     x0, x29
    bl      MRT_RestoreTopManagedContextFromN2CStub
    mov     x0, x19

    ldp     x19, x20, [sp, #0x48]
    cfi_restore(x19)
    cfi_restore(x20)
    ldr     x21, [sp, #0x58]
    cfi_restore(x21)
    ldp     x27, x28, [sp, #0x60]
    cfi_restore(x27)
    cfi_restore(x28)

    ldp     x29, x30, [sp], #112
    cfi_adjust_cfa_offset(-112)
    cfi_restore(x29)
    cfi_restore(x30)
#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    autiasp
#endif
    ret
    .cfi_endproc
    .size   ExecuteExclusiveCangjieStub, .-ExecuteExclusiveCangjieStub

// =============================================================================
// 8. RestoreContextForEH (EH Unwind Transfer)
// =============================================================================
#define EH_CONTEXT_SIZE (8 * 28)

    .p2align 2
    .global RestoreContextForEH
    .type   RestoreContextForEH, %function
RestoreContextForEH:
    .cfi_startproc
    mov     x1, sp
    sub     sp, sp, #EH_CONTEXT_SIZE
    stp     x29, x1, [sp, #208]
    .cfi_def_cfa sp, 224
    .cfi_offset x30, -8
    bl      RT_SYM_MRT_GetTopManagedPC
    ldr     x1, [sp, #216]
    str     x0, [sp, #216]

    stp     x19, x20, [sp, #0]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]
    stp     d8,  d9,  [sp, #96]
    stp     d10, d11, [sp, #112]
    stp     d12, d13, [sp, #128]
    stp     d14, d15, [sp, #144]
    str     x1,       [sp, #160]

    mov     x0, sp
    bl      MRT_RestoreContext
    mov     x9, x0

    ldp     x19, x20, [sp, #0]
    ldp     x21, x22, [sp, #16]
    ldp     x23, x24, [sp, #32]
    ldp     x25, x26, [sp, #48]
    ldp     x27, x28, [sp, #64]
    ldp     x29, x30, [sp, #80]
    ldp     d8,  d9,  [sp, #96]
    ldp     d10, d11, [sp, #112]
    ldp     d12, d13, [sp, #128]
    ldp     d14, d15, [sp, #144]
    ldr     x1,       [sp, #160]
    mov     sp, x1

#if defined(ENABLE_BACKWARD_PTRAUTH_CFI)
    mov     x16, sp
    mov     x17, x9
    autia1716
    mov     x9, x17
#endif
    mov     x0, xzr
    mov     x1, xzr
    mov     x2, xzr
    mov     x3, xzr
    mov     x8, xzr
    fmov    d0, xzr
    fmov    d1, xzr
    br      x9
    .cfi_endproc
    .size   RestoreContextForEH, .-RestoreContextForEH

// =============================================================================
// 9. CJThread Syscall Wrappers (Syscall3, Syscall6)
// =============================================================================
    .p2align 2
    .global Syscall3
    .type   Syscall3, %function
Syscall3:
    .cfi_startproc
    uxtw    x8, w0
    stp     x29, x30, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    stp     x8, x1, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    stp     x2, x3, [sp, #-16]!
    cfi_adjust_cfa_offset(16)

    bl      RT_SYM_CJ_SyscallEnter

    ldp     x1, x2, [sp], #16
    cfi_adjust_cfa_offset(-16)
    ldp     x8, x0, [sp], #16
    cfi_adjust_cfa_offset(-16)
    svc     #0
    str     x0, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    bl      RT_SYM_CJ_SyscallExit
    ldr     x0, [sp], #16
    cfi_adjust_cfa_offset(-16)
    cmn     x0, #4095
    bcc     .L_sys3_finish
    neg     x0, x0
    str     x0, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
#if defined(__ANDROID__)
    bl      __errno
#else
    bl      __errno_location
#endif
    ldr     x1, [sp], #16
    cfi_adjust_cfa_offset(-16)
    str     w1, [x0]
    mov     x0, #-1
.L_sys3_finish:
    ldp     x29, x30, [sp], #16
    cfi_adjust_cfa_offset(-16)
    cfi_restore(x29)
    cfi_restore(x30)
    ret
    .cfi_endproc
    .size   Syscall3, .-Syscall3

    .p2align 2
    .global Syscall6
    .type   Syscall6, %function
Syscall6:
    .cfi_startproc
    uxtw    x8, w0
    stp     x29, x30, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    cfi_rel_offset(x29, 0)
    cfi_rel_offset(x30, 8)
    stp     x8, x1, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    stp     x2, x3, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    stp     x4, x5, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    str     x6, [sp, #-16]!
    cfi_adjust_cfa_offset(16)

    bl      RT_SYM_CJ_SyscallEnter

    ldr     x5, [sp], #16
    cfi_adjust_cfa_offset(-16)
    ldp     x3, x4, [sp], #16
    cfi_adjust_cfa_offset(-16)
    ldp     x1, x2, [sp], #16
    cfi_adjust_cfa_offset(-16)
    ldp     x8, x0, [sp], #16
    cfi_adjust_cfa_offset(-16)

    svc     #0
    str     x0, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
    bl      RT_SYM_CJ_SyscallExit
    ldr     x0, [sp], #16
    cfi_adjust_cfa_offset(-16)

    cmn     x0, #4095
    bcc     .L_sys6_finish
    neg     x0, x0
    str     x0, [sp, #-16]!
    cfi_adjust_cfa_offset(16)
#if defined(__ANDROID__)
    bl      __errno
#else
    bl      __errno_location
#endif
    ldr     x1, [sp], #16
    cfi_adjust_cfa_offset(-16)
    str     w1, [x0]
    mov     x0, #-1
.L_sys6_finish:
    ldp     x29, x30, [sp], #16
    cfi_adjust_cfa_offset(-16)
    cfi_restore(x29)
    cfi_restore(x30)
    ret
    .cfi_endproc
    .size   Syscall6, .-Syscall6

    .section .note.GNU-stack,"",@progbits
