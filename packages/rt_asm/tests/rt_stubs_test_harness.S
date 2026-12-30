// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// Bare-metal x86_64 test harness for `rt_stubs_x86_64.cj` + `x86_64.cj`.
// Links with zero C/C++ files and zero libcangjie-runtime.so: proves every
// irreducible assembly stub preserves registers, stack alignment, arguments,
// return values, TLS (%r15) reload, unwind PC markers, EH transfer, exclusive
// stack switch, and syscall wrappers in live x86_64 execution.

#if !defined(__x86_64__)
#error "rt_stubs_test_harness.S is x86_64 Linux only"
#endif

    .bss
    .p2align 4
g_mock_tld:             .quad 0
g_mock_errno:           .long 0
                        .long 0
g_mock_guard:           .quad 0
g_mock_c2n_enter_cnt:   .quad 0
g_mock_c2n_enter_pc:    .quad 0
g_mock_c2n_leave_cnt:   .quad 0
g_mock_c2n_leave_arg:   .quad 0
g_mock_c2n_grow_cnt:    .quad 0
g_mock_c2n_grow_rc:     .quad 0
g_mock_sof_cnt:         .quad 0
g_mock_n2c_new_cnt:     .quad 0
g_mock_n2c_end_cnt:     .quad 0
g_mock_n2c_pin_cnt:     .quad 0
g_mock_n2c_save_cnt:    .quad 0
g_mock_n2c_rest_cnt:    .quad 0
g_mock_leave_safe_cnt:  .quad 0
g_mock_enter_safe_cnt:  .quad 0
g_mock_leave_nat_cnt:   .quad 0
g_mock_save_c2n_cnt:    .quad 0
g_mock_del_c2n_cnt:     .quad 0
g_mock_throw_pend_cnt:  .quad 0
g_mock_uw_update_cnt:   .quad 0
g_mock_uw_pc:           .quad 0
g_mock_uw_status:       .quad 0
g_mock_sp_cnt:          .quad 0
g_mock_rsp_cnt:         .quad 0
g_mock_sg_cnt:          .quad 0
g_mock_sg_size:         .quad 0
g_mock_free_old_cnt:    .quad 0
g_mock_local_fp:        .quad 0
g_mock_apply_arm_cnt:   .quad 0
g_mock_apply_grow_rem:  .quad 0
g_mock_apply_grow_cnt:  .quad 0
g_mock_apply_has_recv:  .quad 0
g_mock_apply_calls:     .quad 0
g_mock_sys_enter_cnt:   .quad 0
g_mock_sys_exit_cnt:    .quad 0
g_mock_exc_is_excl:     .quad 0
g_mock_exc_exec_cnt:    .quad 0
g_mock_exc_rest_cnt:    .quad 0
g_mock_exc_rest_proc:   .quad 0
g_mock_exc_exec_rsp:    .quad 0
g_mock_eh_top_pc:       .quad 0
g_mock_eh_saved_rsp:    .quad 0
g_mock_eh_saved_rbp:    .quad 0
g_mock_eh_saved_rbx:    .quad 0
g_mock_eh_saved_r12:    .quad 0
g_mock_eh_saved_r13:    .quad 0
g_mock_eh_saved_r14:    .quad 0
g_mock_eh_saved_r15:    .quad 0
g_mock_callee_tld:      .quad 0

    .p2align 4
g_mock_old_cjt:         .zero 256
g_mock_new_cjt:         .zero 256
g_mock_thread:          .zero 256
g_mock_thread_ctx:      .zero 128
    .p2align 4
g_mock_os_stack:        .zero 8192
g_mock_os_stack_top:
    .p2align 4
g_mock_apply_args:      .zero 256
g_mock_exc_closure_obj: .zero 32

    .text
    .p2align 4

// Freestanding entry point -> calls pure-Cangjie test_main() and exits with its code
    .globl  _start
    .type   _start, @function
_start:
    xorl    %ebp, %ebp
    andq    $-16, %rsp
    // No libc startup here. Point the single initial-exec TLS slot used by
    // Linux C2R stubs at the mock carrier word before making any calls.
    leaq    g_mock_tld(%rip), %rsi
    movq    cj_carrier_tls_slot@GOTTPOFF(%rip), %rax
    subq    %rax, %rsi
    movl    $0x1002, %edi          // ARCH_SET_FS
    movl    $158, %eax             // SYS_arch_prctl
    syscall
    testq   %rax, %rax
    jnz     .Ltest_exit
    callq   _CN12rt_asm_tests9test_mainHv
.Ltest_exit:
    movq    %rax, %rdi
    movl    $231, %eax             // SYS_exit_group
    syscall
    ud2
    .size   _start, .-_start

// =============================================================================
// Mock Runtime Bridge Targets
// =============================================================================
    .globl  MRT_GetThreadLocalData
MRT_GetThreadLocalData:
    movq    g_mock_tld(%rip), %rax
    retq

    .globl  __errno_location
__errno_location:
    leaq    g_mock_errno(%rip), %rax
    retq

    .globl  CJ_CJThreadStackGuardGet
CJ_CJThreadStackGuardGet:
    movq    g_mock_guard(%rip), %rax
    retq

    .globl  MRT_C2N_Enter
MRT_C2N_Enter:
    incq    g_mock_c2n_enter_cnt(%rip)
    movq    %rdi, g_mock_c2n_enter_pc(%rip)
    movl    $1, %eax
    retq

    .globl  MRT_C2N_Leave
MRT_C2N_Leave:
    incq    g_mock_c2n_leave_cnt(%rip)
    movq    %rdi, g_mock_c2n_leave_arg(%rip)
    movq    g_mock_tld(%rip), %rax
    retq

    .globl  MCC_ThrowStackOverflowError
MCC_ThrowStackOverflowError:
    incq    g_mock_sof_cnt(%rip)
    xorl    %eax, %eax
    retq

    .globl  MRT_C2N_TryGrowStack
MRT_C2N_TryGrowStack:
    incq    g_mock_c2n_grow_cnt(%rip)
    movq    g_mock_c2n_grow_rc(%rip), %rax
    retq

    .globl  MRT_NewForeignCJThread
MRT_NewForeignCJThread:
    incq    g_mock_n2c_new_cnt(%rip)
    movl    $1, %eax
    retq

    .globl  MRT_EndForeignCJThread
MRT_EndForeignCJThread:
    incq    g_mock_n2c_end_cnt(%rip)
    xorl    %eax, %eax             // 0 -> also test MRT_EnterSaferegion
    retq

    .globl  MRT_LeaveSaferegion
MRT_LeaveSaferegion:
    incq    g_mock_leave_safe_cnt(%rip)
    movl    $1, %eax
    retq

    .globl  MRT_EnterSaferegion
MRT_EnterSaferegion:
    incq    g_mock_enter_safe_cnt(%rip)
    movl    $1, %eax
    retq

    .globl  MRT_LeaveNative
MRT_LeaveNative:
    incq    g_mock_leave_nat_cnt(%rip)
    xorl    %eax, %eax
    retq

    .globl  MRT_SaveTopManagedContextToN2CStub
MRT_SaveTopManagedContextToN2CStub:
    incq    g_mock_n2c_save_cnt(%rip)
    // Mirror real ehExchangeN2C writing 24-byte N2CSlotData at [fa - 24 .. fa).
    movq    $0xdeadbeefcafebabe, %rax
    movq    %rax, -24(%rdi)
    movq    %rax, -16(%rdi)
    movq    %rax, -8(%rdi)
    retq

    .globl  MRT_RestoreTopManagedContextFromN2CStub
MRT_RestoreTopManagedContextFromN2CStub:
    incq    g_mock_n2c_rest_cnt(%rip)
    retq

    .globl  MRT_SetNativeStackPin
MRT_SetNativeStackPin:
    incq    g_mock_n2c_pin_cnt(%rip)
    retq

    .globl  MRT_SaveC2NContext
MRT_SaveC2NContext:
    incq    g_mock_save_c2n_cnt(%rip)
    retq

    .globl  MRT_DeleteC2NContext
MRT_DeleteC2NContext:
    incq    g_mock_del_c2n_cnt(%rip)
    retq

    .globl  MRT_ThrowPendingException
MRT_ThrowPendingException:
    incq    g_mock_throw_pend_cnt(%rip)
    retq

    .globl  MRT_UpdateUwContext
MRT_UpdateUwContext:
    incq    g_mock_uw_update_cnt(%rip)
    movq    %rdi, g_mock_uw_pc(%rip)
    movq    %rdx, g_mock_uw_status(%rip)
    retq

    .globl  HandleSafepoint
HandleSafepoint:
    incq    g_mock_sp_cnt(%rip)
    // Clobber caller-saved GPRs and XMMs to prove stub restores them all!
    movq    $0x5555555555555555, %rax
    movq    $0x6666666666666666, %rcx
    movq    $0x7777777777777777, %rdx
    movq    $0x8888888888888888, %rsi
    movq    $0x9999999999999999, %rdi
    movq    $0xaaaaaaaaaaaaaaaa, %r8
    movq    $0xbbbbbbbbbbbbbbbb, %r9
    movq    $0xcccccccccccccccc, %r10
    movq    $0xdddddddddddddddd, %r11
    pxor    %xmm0, %xmm0
    pxor    %xmm1, %xmm1
    retq

    .globl  HandleReturnSafepoint
HandleReturnSafepoint:
    incq    g_mock_rsp_cnt(%rip)
    movq    $0x5555555555555555, %rax
    movq    $0x6666666666666666, %r10
    movq    $0x7777777777777777, %r11
    pxor    %xmm0, %xmm0
    retq

    .globl  MRT_StackGrow
MRT_StackGrow:
    incq    g_mock_sg_cnt(%rip)
    movq    %rsi, g_mock_sg_size(%rip)
    xorl    %eax, %eax             // delta = 0 (in-place)
    retq

    .globl  _CN5rt_eh25ehTakeStackOverflowObjectHv
_CN5rt_eh25ehTakeStackOverflowObjectHv:
    xorl    %eax, %eax
    retq

    .globl  MRT_FreeOldStack
MRT_FreeOldStack:
    incq    g_mock_free_old_cnt(%rip)
    retq

    .globl  MRT_ArmEntryStackGrow
MRT_ArmEntryStackGrow:
    incq    g_mock_apply_arm_cnt(%rip)
    retq

    .globl  MRT_TakeEntryStackGrowRequest
MRT_TakeEntryStackGrowRequest:
    movq    g_mock_apply_grow_rem(%rip), %rax
    testq   %rax, %rax
    jz      1f
    decq    g_mock_apply_grow_rem(%rip)
    movq    $0x4000, %rax          // non-zero growth request
1:  retq

    .globl  MRT_EntryStackGrow
MRT_EntryStackGrow:
    incq    g_mock_apply_grow_cnt(%rip)
    movq    %rcx, g_mock_apply_has_recv(%rip)
    xorl    %eax, %eax             // delta = 0
    retq

    .globl  CJ_SyscallEnter
CJ_SyscallEnter:
    incq    g_mock_sys_enter_cnt(%rip)
    retq

    .globl  CJ_SyscallExit
CJ_SyscallExit:
    incq    g_mock_sys_exit_cnt(%rip)
    retq

    // CalleeSavedStub mock targets (verify args + return distinctive sum)
    .globl  MCC_MutexLockSlowPath
MCC_MutexLockSlowPath:
    movq    %rdi, %rax
    addq    $0x1000, %rax
    retq

    .globl  MCC_MonitorWait
MCC_MonitorWait:
    leaq    (%rdi,%rsi,1), %rax
    retq

    .globl  MRT_FutureWait
MRT_FutureWait:
    movq    %rdi, %rax
    xorq    %rsi, %rax
    retq

    .globl  MCC_NewObject
MCC_NewObject:
    leaq    0x2000(%rdi,%rsi,1), %rax
    retq

    .globl  MCC_StartLocalRegion
MCC_StartLocalRegion:
    movq    %rdi, g_mock_local_fp(%rip)
    retq

    .globl  MCC_EndLocalRegion
MCC_EndLocalRegion:
    movq    %rdi, g_mock_local_fp(%rip)
    retq

    .globl  MCC_ApplyCJInstanceMethod
MCC_ApplyCJInstanceMethod:
    incq    g_mock_apply_calls(%rip)
    movq    %rdi, %rax
    addq    %rsi, %rax
    addq    %rdx, %rax
    addq    %rcx, %rax
    retq

    .globl  MCC_ApplyCJStaticMethod
MCC_ApplyCJStaticMethod:
    incq    g_mock_apply_calls(%rip)
    movq    %rdi, %rax
    addq    %rsi, %rax
    addq    %rdx, %rax
    addq    %rcx, %rax
    retq

    // ExclusiveScope mock targets
    .globl  CJ_CJThreadGetHandle
CJ_CJThreadGetHandle:
    leaq    g_mock_old_cjt(%rip), %rax
    retq

    .globl  MCC_NewExclusiveCJThread
MCC_NewExclusiveCJThread:
    leaq    g_mock_new_cjt(%rip), %rax
    retq

    .globl  IsExclusiveCJThread
IsExclusiveCJThread:
    movl    g_mock_exc_is_excl(%rip), %eax
    retq

    .globl  ExclusiveGetThreadContext
ExclusiveGetThreadContext:
    leaq    g_mock_thread_ctx(%rip), %rax
    retq

    .globl  ExclusiveExecutor
ExclusiveExecutor:
    incq    g_mock_exc_exec_cnt(%rip)
    movq    %rsp, g_mock_exc_exec_rsp(%rip)
    movq    $0x0000123456789abc, %rax
    retq

    .globl  ExclusiveRestore
ExclusiveRestore:
    incq    g_mock_exc_rest_cnt(%rip)
    movq    %rcx, g_mock_exc_rest_proc(%rip)
    retq

    // RestoreContextForEH mock targets
    .globl  MRT_GetTopManagedPC
MRT_GetTopManagedPC:
    movq    g_mock_eh_top_pc(%rip), %rax
    retq

    .globl  MRT_RestoreContext
MRT_RestoreContext:
    // Fill CalleeSavedRegisterContext (%rdi) with test landing-pad state
    movabsq $0x1111222233334444, %rax; movq %rax, 0x00(%rdi) // rbx
    movabsq $0x2222333344445555, %rax; movq %rax, 0x08(%rdi) // r12
    movabsq $0x3333444455556666, %rax; movq %rax, 0x10(%rdi) // r13
    movabsq $0x4444555566667777, %rax; movq %rax, 0x18(%rdi) // r14
    movabsq $0x5555666677778888, %rax; movq %rax, 0x20(%rdi) // r15
    movq    g_mock_eh_saved_rbp(%rip), %rax
    movq    %rax, 0x28(%rdi)                // rbp
    movq    g_mock_eh_saved_rsp(%rip), %rax
    movq    %rax, 0x30(%rdi)                // rsp
    leaq    .L_eh_landing_pad(%rip), %rax
    retq

    // Stubbed no-op targets for the remaining CalleeSavedStub symbols so the
    // single rt_stubs_x86_64.o links cleanly into this freestanding test binary
    .macro StubNoop name
    .globl \name
\name:
    xorl %eax, %eax
    retq
    .endm

    StubNoop MCC_PackageInitBegin
    StubNoop MCC_PackageInitComplete
    StubNoop MCC_PackageInitFail
    StubNoop MCC_PackageInitAbort
    StubNoop MCC_NewWeakRefObject
    StubNoop MCC_NewObjArray
    StubNoop MCC_NewArray
    StubNoop MCC_NewArray8
    StubNoop MCC_NewArray16
    StubNoop MCC_NewArray32
    StubNoop MCC_NewArray64
    StubNoop MCC_InvokeGCImpl
    StubNoop MCC_ReferenceInvokeFinalize
    StubNoop MCC_ReferenceWaitPending
    StubNoop MCC_OnFinalizerCreated
    StubNoop MCC_FillInStackTraceImpl
    StubNoop MCC_StringDedupCanonicalImpl
    StubNoop MCC_DecodeStackTraceImpl
    StubNoop MCC_GetAllThreadSnapshotImpl
    StubNoop MCC_GetCurrentThreadSnapshotImpl
    StubNoop MCC_AcquireRawData
    StubNoop MCC_MutexLock
    StubNoop MCC_MultiConditionMonitorWait
    StubNoop MRT_Sleep
    StubNoop MRT_ThreadWait
    StubNoop MRT_ThreadResumeAndWait
    StubNoop MRT_ThreadReady
    StubNoop MCC_NewPinnedObject
    StubNoop MCC_NewCJThread
    StubNoop MCC_NewCJThreadNoReturn
    StubNoop MCC_ApplyCJGenericInstanceMethod
    StubNoop MCC_ApplyCJGenericStaticMethod
    StubNoop MCC_GetMethodAnnotations
    StubNoop MCC_GetInstanceFieldAnnotations
    StubNoop MCC_GetStaticFieldAnnotations
    StubNoop MCC_GetParameterAnnotations
    StubNoop MCC_GetTypeInfoAnnotations
    StubNoop MCC_GetInstanceFieldValue
    StubNoop MCC_GetStaticFieldValue
    StubNoop MCC_NewArrayGeneric
    StubNoop MCC_DumpCJHeapData
    StubNoop MCC_NewAndInitEnumTupleObject
    StubNoop MCC_GetAssociatedValues
    StubNoop MCC_NewLocalObject
    StubNoop MCC_NewLocalFinalizer
    StubNoop MCC_NewLocalArray
    StubNoop MCC_NewLocalObjArray
    StubNoop MCC_NewLocalArray8
    StubNoop MCC_NewLocalArray16
    StubNoop MCC_NewLocalArray32
    StubNoop MCC_NewLocalArray64
    StubNoop MCC_NewLocalGenericObject
    StubNoop MCC_NewLocalGenericArray
    StubNoop MCC_NewLocalWeakRefObject
    StubNoop MCC_AddLocalFinalizer
    StubNoop MCC_RemoveLocalFinalizer
    StubNoop MCC_ThrowException
    StubNoop MCC_LoadPackage
    StubNoop MCC_GetSubPackages
    StubNoop MCC_StartCpuProfiling
    StubNoop MCC_StopCpuProfiling
    StubNoop MCC_SetReferenceMethods
    StubNoop MRT_PreInitializePackage

// =============================================================================
// Live Probe Entry Points (called from rt_stubs_test.cj via @FastNative)
// =============================================================================

// Probe 1: CalleeSavedStub register preservation + %r15 TLS reload + arg/ret
// Returns 0 on PASS, non-zero bitmask on FAIL.
    .globl  probe_callee_saved_stub
probe_callee_saved_stub:
    pushq   %rbp
    movq    %rsp, %rbp
    pushq   %rbx
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
    subq    $8, %rsp               // 16B align

    movq    $0xdeadbeefcafe1515, %rax
    movq    %rax, g_mock_tld(%rip)

    movq    $0x0101010101010101, %rbx
    movq    $0x0202020202020202, %r12
    movq    $0x0303030303030303, %r13
    movq    $0x0404040404040404, %r14
    movq    $0x0505050505050505, %r15

    movq    $0x234, %rdi
    callq   CJ_MCC_MutexLockSlowPath

    xorl    %ecx, %ecx
    cmpq    $0x1234, %rax
    je      1f
    orl     $1, %ecx
1:  movq    $0x0101010101010101, %rdx
    cmpq    %rdx, %rbx
    je      2f
    orl     $2, %ecx
2:  movq    $0x0202020202020202, %rdx
    cmpq    %rdx, %r12
    je      3f
    orl     $4, %ecx
3:  movq    $0x0303030303030303, %rdx
    cmpq    %rdx, %r13
    je      4f
    orl     $8, %ecx
4:  movq    $0x0404040404040404, %rdx
    cmpq    %rdx, %r14
    je      5f
    orl     $16, %ecx
5:  movq    $0xdeadbeefcafe1515, %rdx
    cmpq    %rdx, %r15
    je      6f
    orl     $32, %ecx
6:  movl    %ecx, %eax

    addq    $8, %rsp
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %rbx
    popq    %rbp
    retq

// Probe 2: LocalRegionStub passes caller %rbp as arg0
    .globl  probe_local_region_stub
probe_local_region_stub:
    pushq   %rbp
    movq    %rsp, %rbp
    pushq   %r15
    subq    $8, %rsp
    movq    $0, g_mock_local_fp(%rip)
    callq   CJ_MCC_StartLocalRegion
    xorl    %eax, %eax
    cmpq    %rbp, g_mock_local_fp(%rip)
    je      1f
    movl    $1, %eax
1:  addq    $8, %rsp
    popq    %r15
    popq    %rbp
    retq

// Probe 3: ApplyCJRegistersStub normal + stack-grow retry path
    .globl  probe_apply_cj_stub
probe_apply_cj_stub:
    pushq   %rbp
    movq    %rsp, %rbp
    pushq   %rbx
    pushq   %r15

    movq    $0xdeadbeefcafe2222, %rax
    movq    %rax, g_mock_tld(%rip)
    movq    $0, g_mock_apply_arm_cnt(%rip)
    movq    $1, g_mock_apply_grow_rem(%rip)   // force 1 grow retry!
    movq    $0, g_mock_apply_grow_cnt(%rip)
    movq    $99, g_mock_apply_has_recv(%rip)
    movq    $0, g_mock_apply_calls(%rip)
    movq    $0, g_mock_free_old_cnt(%rip)
    movq    $0, g_mock_del_c2n_cnt(%rip)

    movq    $0x7777777777777777, %rbx
    movq    $10, %rdi
    movq    $20, %rsi
    movq    $30, %rdx
    movq    $40, %rcx
    callq   CJ_MCC_ApplyCJInstanceMethod

    xorl    %r8d, %r8d
    cmpq    $100, %rax
    je      1f
    orl     $1, %r8d
1:  cmpq    $1, g_mock_apply_arm_cnt(%rip)
    je      2f
    orl     $2, %r8d
2:  cmpq    $2, g_mock_apply_calls(%rip)
    je      3f
    orl     $4, %r8d
3:  cmpq    $1, g_mock_apply_grow_cnt(%rip)
    je      4f
    orl     $8, %r8d
4:  cmpq    $1, g_mock_apply_has_recv(%rip)   // Instance -> hasReceiver=1
    je      5f
    orl     $16, %r8d
5:  movq    $0x7777777777777777, %rdx
    cmpq    %rdx, %rbx
    je      6f
    orl     $32, %r8d
6:  movq    $0xdeadbeefcafe2222, %rdx
    cmpq    %rdx, %r15
    je      7f
    orl     $64, %r8d
7:  // Also test Static (hasReceiver=0) with 1 retry
    movq    $1, g_mock_apply_grow_rem(%rip)
    movq    $99, g_mock_apply_has_recv(%rip)
    movq    $1, %rdi
    movq    $2, %rsi
    movq    $3, %rdx
    movq    $4, %rcx
    callq   CJ_MCC_ApplyCJStaticMethod
    cmpq    $10, %rax
    je      8f
    orl     $128, %r8d
8:  cmpq    $0, g_mock_apply_has_recv(%rip)   // Static -> hasReceiver=0
    je      9f
    orl     $256, %r8d
9:  movl    %r8d, %eax
    popq    %r15
    popq    %rbx
    popq    %rbp
    retq

// Target function for C2N & N2C & ApplyCangjieMethod:
// Sums 6 GPR args + 2 stack args (8(%rsp), 16(%rsp)) -> %rax,
// sets %rdx = arg0 ^ arg7, records %r15 into g_mock_callee_tld, adds xmm0+xmm1 -> xmm0.
.L_target_8args:
    movq    %r15, g_mock_callee_tld(%rip)
    movq    %rdi, %rax
    addq    %rsi, %rax
    addq    %rdx, %rax
    addq    %rcx, %rax
    addq    %r8,  %rax
    addq    %r9,  %rax
    addq    8(%rsp), %rax
    addq    16(%rsp), %rax
    movq    %rdi, %rdx
    xorq    16(%rsp), %rdx
    addsd   %xmm1, %xmm0
    retq

// Probe 4: C2NStub & C2NStubNoFP + stack-check-fail path
    .globl  probe_c2n_stub
probe_c2n_stub:
    pushq   %rbp
    movq    %rsp, %rbp
    pushq   %rbx
    pushq   %r12
    pushq   %r15
    subq    $8, %rsp               // 16B aligned

    movq    $0xdeadbeefcafe3333, %rax
    movq    %rax, g_mock_tld(%rip)
    movq    $0x1000, g_mock_guard(%rip)
    movq    $0, g_mock_c2n_enter_cnt(%rip)
    movq    $0, g_mock_c2n_leave_cnt(%rip)
    movq    $0, g_mock_sof_cnt(%rip)

    movq    %rsp, %r12             // record rsp before stack args

    // Push stack args: arg7=80, arg6=70, calleeAddr, cpStackSize=16
    pushq   $80
    pushq   $70
    leaq    .L_target_8args(%rip), %rax
    pushq   %rax
    pushq   $16

    movq    $10, %rdi
    movq    $20, %rsi
    movq    $30, %rdx
    movq    $40, %rcx
    movq    $50, %r8
    movq    $60, %r9
    movq    $0x4010000000000000, %rax // 4.0
    movq    %rax, %xmm0
    movq    $0x4008000000000000, %rax // 3.0
    movq    %rax, %xmm1
    movq    $0x1122334455667788, %rbx
    callq   CJ_MCC_C2NStub
    // C2NStub popped calleeAddr+cpStackSize (16B); caller pops arg6+arg7 (16B)
    addq    $16, %rsp

    xorl    %ecx, %ecx
    cmpq    $360, %rax             // 10+20+30+40+50+60+70+80 = 360
    je      1f
    orl     $1, %ecx
1:  cmpq    $(10 ^ 80), %rdx
    je      2f
    orl     $2, %ecx
2:  movq    %xmm0, %rax
    movq    $0x401c000000000000, %rsi // 7.0 (4.0 + 3.0)
    cmpq    %rsi, %rax
    je      3f
    orl     $4, %ecx
3:  cmpq    %r12, %rsp
    je      4f
    orl     $8, %ecx
4:  leaq    unwindPCForC2NStub(%rip), %rsi
    cmpq    %rsi, g_mock_c2n_enter_pc(%rip)
    je      5f
    orl     $16, %ecx
5:  movq    $0xdeadbeefcafe3333, %rsi
    cmpq    %rsi, %r15
    je      6f
    orl     $32, %ecx
6:  testl   %ecx, %ecx
    jz      60f
    movl    %ecx, %eax
    jmp     9f
60: // Now test CJ_MCC_C2NStubNoFP
    pushq   $8
    pushq   $7
    leaq    .L_target_8args(%rip), %rax
    pushq   %rax
    pushq   $16
    movq    $1, %rdi
    movq    $2, %rsi
    movq    $3, %rdx
    movq    $4, %rcx
    movq    $5, %r8
    movq    $6, %r9
    callq   CJ_MCC_C2NStubNoFP
    addq    $16, %rsp
    cmpq    $36, %rax              // 1+2+3+4+5+6+7+8 = 36
    je      7f
    movl    $64, %eax
    jmp     9f
7:  // Test stack guard grow-then-continue path (MRT_C2N_TryGrowStack returns 1)
    movq    $-1, %rax
    shrq    $1, %rax               // huge guard > rsp
    movq    %rax, g_mock_guard(%rip)
    movq    $0, g_mock_c2n_grow_cnt(%rip)
    movq    $1, g_mock_c2n_grow_rc(%rip)
    pushq   $8
    pushq   $7
    leaq    .L_target_8args(%rip), %rax
    pushq   %rax
    pushq   $16
    movq    $1, %rdi
    movq    $2, %rsi
    movq    $3, %rdx
    movq    $4, %rcx
    movq    $5, %r8
    movq    $6, %r9
    callq   CJ_MCC_C2NStub
    addq    $16, %rsp
    cmpq    $36, %rax
    jne     71f
    cmpq    $1, g_mock_c2n_grow_cnt(%rip)
    jne     71f
    cmpq    $0, g_mock_sof_cnt(%rip)
    je      72f
71: movl    $256, %eax
    jmp     9f
72: // Test stack guard failure path (MRT_C2N_TryGrowStack returns 0 -> SOF)
    movq    $0, g_mock_c2n_grow_rc(%rip)
    leaq    .L_target_8args(%rip), %rax
    pushq   %rax
    pushq   $0
    callq   CJ_MCC_C2NStub
    cmpq    $1, g_mock_sof_cnt(%rip)
    je      8f
    movl    $128, %eax
    jmp     9f
8:  xorl    %eax, %eax
9:  addq    $8, %rsp
    popq    %r15
    popq    %r12
    popq    %rbx
    popq    %rbp
    retq

// Probe 5: N2CStub + ExecuteCangjieStub + InitCJLibraryStub + ResolveCycleRefStub + ApplyCangjieMethodStub
.L_exec_target:
    movq    %r15, g_mock_callee_tld(%rip)
    leaq    (%rdi,%rsi,1), %rax
    retq

.L_init_target:
    movq    $0x4242, %rax
    retq

.L_resolve_target:
    leaq    (%rdi,%rsi,1), %rax
    retq

    .globl  probe_n2c_and_apply_stubs
probe_n2c_and_apply_stubs:
    pushq   %rbp
    movq    %rsp, %rbp
    pushq   %rbx
    pushq   %r12
    pushq   %r15
    subq    $8, %rsp

    movq    $0xdeadbeefcafe4444, %rax
    movq    %rax, g_mock_tld(%rip)
    movq    $0, g_mock_n2c_new_cnt(%rip)
    movq    $0, g_mock_n2c_end_cnt(%rip)
    movq    $0, g_mock_callee_tld(%rip)

    // 5a: CJ_MCC_N2CStub with 8 args + xmm0/xmm1
    pushq   $800
    pushq   $700
    leaq    .L_target_8args(%rip), %rax
    pushq   %rax
    pushq   $16
    movq    $100, %rdi
    movq    $200, %rsi
    movq    $300, %rdx
    movq    $400, %rcx
    movq    $500, %r8
    movq    $600, %r9
    movq    $0x4014000000000000, %rax // 5.0
    movq    %rax, %xmm0
    movq    $0x4000000000000000, %rax // 2.0
    movq    %rax, %xmm1
    movq    $0x9988776655443322, %r15
    callq   CJ_MCC_N2CStub
    addq    $16, %rsp

    cmpq    $3600, %rax
    jne     .L_p5_fail1
    movq    $0xdeadbeefcafe4444, %rsi
    cmpq    %rsi, g_mock_callee_tld(%rip)
    jne     .L_p5_fail2
    movq    $0x9988776655443322, %rsi
    cmpq    %rsi, %r15             // caller %r15 restored by N2CStub!
    jne     .L_p5_fail3
    movq    %xmm0, %rax
    movq    $0x401c000000000000, %rsi // 7.0
    cmpq    %rsi, %rax
    jne     .L_p5_fail4

    // 5b: ExecuteCangjieStub(a0, a1, a2, fn, tld)
    movq    $11, %rdi
    movq    $22, %rsi
    xorl    %edx, %edx
    leaq    .L_exec_target(%rip), %rcx
    movq    $0xdeadbeefcafe5555, %r8
    callq   ExecuteCangjieStub
    cmpq    $33, %rax
    jne     .L_p5_fail5
    movq    $0xdeadbeefcafe5555, %rsi
    cmpq    %rsi, g_mock_callee_tld(%rip)
    jne     .L_p5_fail6

    // 5c: InitCJLibraryStub(fn)
    leaq    .L_init_target(%rip), %rdi
    callq   InitCJLibraryStub
    cmpq    $0x4242, %rax
    jne     .L_p5_fail7

    // 5d: ResolveCycleRefStub(fn, a0, a1)
    leaq    .L_resolve_target(%rip), %rdi
    movq    $1000, %rsi
    movq    $234, %rdx
    callq   ResolveCycleRefStub
    cmpq    $1234, %rax
    jne     .L_p5_fail8

    // 5e: ApplyCangjieMethodStub(argsBuf, 16, fn, tld)
    leaq    g_mock_apply_args(%rip), %r12
    movq    $1, 0(%r12)
    movq    $2, 8(%r12)
    movq    $3, 16(%r12)
    movq    $4, 24(%r12)
    movq    $5, 32(%r12)
    movq    $6, 40(%r12)
    movq    $0x4020000000000000, %rax // 8.0 -> xmm0
    movq    %rax, 48(%r12)
    movq    $0x3ff0000000000000, %rax // 1.0 -> xmm1
    movq    %rax, 56(%r12)
    movq    $7, 112(%r12)          // stack arg6
    movq    $8, 120(%r12)          // stack arg7

    movq    %r12, %rdi
    movq    $16, %rsi
    leaq    .L_target_8args(%rip), %rdx
    movq    $0xdeadbeefcafe6666, %rcx
    callq   ApplyCangjieMethodStub
    cmpq    $36, %rax
    jne     .L_p5_fail9
    movq    %xmm0, %rax
    movq    $0x4022000000000000, %rsi // 9.0 (8.0 + 1.0)
    cmpq    %rsi, %rax
    jne     .L_p5_fail10
    movq    $0xdeadbeefcafe6666, %rsi
    cmpq    %rsi, g_mock_callee_tld(%rip)
    jne     .L_p5_fail11

    xorl    %eax, %eax
    jmp     .L_p5_done
.L_p5_fail1:  movl $1,  %eax; jmp .L_p5_done
.L_p5_fail2:  movl $2,  %eax; jmp .L_p5_done
.L_p5_fail3:  movl $3,  %eax; jmp .L_p5_done
.L_p5_fail4:  movl $4,  %eax; jmp .L_p5_done
.L_p5_fail5:  movl $5,  %eax; jmp .L_p5_done
.L_p5_fail6:  movl $6,  %eax; jmp .L_p5_done
.L_p5_fail7:  movl $7,  %eax; jmp .L_p5_done
.L_p5_fail8:  movl $8,  %eax; jmp .L_p5_done
.L_p5_fail9:  movl $9,  %eax; jmp .L_p5_done
.L_p5_fail10: movl $10, %eax; jmp .L_p5_done
.L_p5_fail11: movl $11, %eax
.L_p5_done:
    addq    $8, %rsp
    popq    %r15
    popq    %r12
    popq    %rbx
    popq    %rbp
    retq

// Probe 6: I2NStub
.L_i2n_target:
    movq    %rdi, %rax
    addq    %rsi, %rax
    addq    %rdx, %rax
    addq    %rcx, %rax
    movq    %rdi, %rdx
    addsd   %xmm1, %xmm0
    retq

    .globl  probe_i2n_stub
probe_i2n_stub:
    pushq   %rbp
    movq    %rsp, %rbp
    movq    $0, g_mock_save_c2n_cnt(%rip)
    movq    $0, g_mock_del_c2n_cnt(%rip)
    movq    $0, g_mock_throw_pend_cnt(%rip)

    movq    $10, %rdi
    movq    $20, %rsi
    movq    $30, %rdx
    movq    $40, %rcx
    leaq    .L_i2n_target(%rip), %r8
    movq    $0xdeadbeefcafe7777, %r9
    movq    $0x4000000000000000, %rax // 2.0
    movq    %rax, %xmm0
    movq    $0x4008000000000000, %rax // 3.0
    movq    %rax, %xmm1
    callq   CJ_MCC_I2NStub

    cmpq    $100, %rax
    jne     1f
    cmpq    $10, %rdx
    jne     2f
    movq    %xmm0, %rax
    movq    $0x4014000000000000, %rcx // 5.0
    cmpq    %rcx, %rax
    jne     3f
    cmpq    $1, g_mock_save_c2n_cnt(%rip)
    jne     4f
    cmpq    $1, g_mock_del_c2n_cnt(%rip)
    jne     5f
    cmpq    $1, g_mock_throw_pend_cnt(%rip)
    jne     6f
    xorl    %eax, %eax
    popq    %rbp
    retq
1:  movl $1, %eax; popq %rbp; retq
2:  movl $2, %eax; popq %rbp; retq
3:  movl $3, %eax; popq %rbp; retq
4:  movl $4, %eax; popq %rbp; retq
5:  movl $5, %eax; popq %rbp; retq
6:  movl $6, %eax; popq %rbp; retq

// Probe 7: HandleSafepointStub, HandleReturnSafepointStub & StackGrowStub
    .globl  probe_safepoint_and_stackgrow_stubs
probe_safepoint_and_stackgrow_stubs:
    pushq   %rbp
    movq    %rsp, %rbp
    pushq   %rbx
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
    subq    $8, %rsp

    movq    $0xdeadbeefcafe8888, %rax
    movq    %rax, g_mock_tld(%rip)
    movq    $0, g_mock_sp_cnt(%rip)
    movq    $0, g_mock_rsp_cnt(%rip)
    movq    $0, g_mock_sg_cnt(%rip)

    // 7a: CJ_MCC_HandleSafepoint preserves ALL GPRs & XMM0 + reloads %r15
    movq    $0x1111111111111111, %rax
    movq    $0x2222222222222222, %rbx
    movq    $0x3333333333333333, %rcx
    movq    $0x4444444444444444, %rdx
    movq    $0x5555555555555555, %rdi
    movq    $0x6666666666666666, %rsi
    movq    $0x7777777777777777, %r8
    movq    $0x8888888888888888, %r9
    movq    $0x9999999999999999, %r10
    movq    $0xaaaaaaaaaaaaaaaa, %r11
    movq    $0xbbbbbbbbbbbbbbbb, %r12
    movq    $0xcccccccccccccccc, %r13
    movq    $0xdddddddddddddddd, %r14
    movq    $0x4024000000000000, %r15
    movq    %r15, %xmm0
    callq   CJ_MCC_HandleSafepoint

    movq    $0x1111111111111111, %r15
    cmpq    %r15, %rax; jne .L_p7_fail1
    movq    $0x2222222222222222, %r15
    cmpq    %r15, %rbx; jne .L_p7_fail2
    movq    $0x3333333333333333, %r15
    cmpq    %r15, %rcx; jne .L_p7_fail3
    movq    $0x4444444444444444, %r15
    cmpq    %r15, %rdx; jne .L_p7_fail4
    movq    $0x5555555555555555, %r15
    cmpq    %r15, %rdi; jne .L_p7_fail5
    movq    $0x6666666666666666, %r15
    cmpq    %r15, %rsi; jne .L_p7_fail6
    movq    $0x9999999999999999, %r15
    cmpq    %r15, %r10; jne .L_p7_fail7
    movq    $0xaaaaaaaaaaaaaaaa, %r15
    cmpq    %r15, %r11; jne .L_p7_fail8
    movq    %xmm0, %rax
    movq    $0x4024000000000000, %rcx
    cmpq    %rcx, %rax; jne .L_p7_fail9
    cmpq    $1, g_mock_sp_cnt(%rip); jne .L_p7_fail10
    leaq    unwindPCForSafepointHandlerStub(%rip), %rax
    cmpq    %rax, g_mock_uw_pc(%rip); jne .L_p7_fail11

    // 7b: CJ_MCC_HandleReturnSafepoint preserves %rax/%r10/%r11/%xmm0 + sets uw_pc
    movq    $0x123456789abcdef0, %rax
    movq    $0x0fedcba987654321, %r10
    movq    $0xabcdef0123456789, %r11
    movq    %rax, %xmm0
    callq   CJ_MCC_HandleReturnSafepoint
    movq    $0x123456789abcdef0, %rcx
    cmpq    %rcx, %rax; jne .L_p7_fail12
    movq    $0x0fedcba987654321, %rcx
    cmpq    %rcx, %r10; jne .L_p7_fail13
    movq    $0xabcdef0123456789, %rcx
    cmpq    %rcx, %r11; jne .L_p7_fail14
    movq    %xmm0, %rdx
    cmpq    %rcx, %rdx
    movq    $0x123456789abcdef0, %rcx
    cmpq    %rcx, %rdx; jne .L_p7_fail15
    leaq    unwindPCForReturnSafepointHandlerStub(%rip), %rcx
    cmpq    %rcx, g_mock_uw_pc(%rip); jne .L_p7_fail16
    movq    $0xdeadbeefcafe8888, %rcx
    cmpq    %rcx, %r15; jne .L_p7_fail17

    // 7c: CJ_MCC_StackGrowStub passes saved %rax (adjustedSize) to MRT_StackGrow
    movq    $0x2000, %rax
    movq    $0x5566778899aabbcc, %rsi
    callq   CJ_MCC_StackGrowStub
    cmpq    $0x2000, %rax; jne .L_p7_fail18
    movq    $0x5566778899aabbcc, %rcx
    cmpq    %rcx, %rsi; jne .L_p7_fail19
    cmpq    $0x2000, g_mock_sg_size(%rip); jne .L_p7_fail20
    leaq    unwindPCForStackGrowStub(%rip), %rcx
    cmpq    %rcx, g_mock_uw_pc(%rip); jne .L_p7_fail21
    cmpq    $1, g_mock_sg_cnt(%rip); jne .L_p7_fail22

    xorl    %eax, %eax
    jmp     .L_p7_done
.L_p7_fail1:  movl $1,  %eax; jmp .L_p7_done
.L_p7_fail2:  movl $2,  %eax; jmp .L_p7_done
.L_p7_fail3:  movl $3,  %eax; jmp .L_p7_done
.L_p7_fail4:  movl $4,  %eax; jmp .L_p7_done
.L_p7_fail5:  movl $5,  %eax; jmp .L_p7_done
.L_p7_fail6:  movl $6,  %eax; jmp .L_p7_done
.L_p7_fail7:  movl $7,  %eax; jmp .L_p7_done
.L_p7_fail8:  movl $8,  %eax; jmp .L_p7_done
.L_p7_fail9:  movl $9,  %eax; jmp .L_p7_done
.L_p7_fail10: movl $10, %eax; jmp .L_p7_done
.L_p7_fail11: movl $11, %eax; jmp .L_p7_done
.L_p7_fail12: movl $12, %eax; jmp .L_p7_done
.L_p7_fail13: movl $13, %eax; jmp .L_p7_done
.L_p7_fail14: movl $14, %eax; jmp .L_p7_done
.L_p7_fail15: movl $15, %eax; jmp .L_p7_done
.L_p7_fail16: movl $16, %eax; jmp .L_p7_done
.L_p7_fail17: movl $17, %eax; jmp .L_p7_done
.L_p7_fail18: movl $18, %eax; jmp .L_p7_done
.L_p7_fail19: movl $19, %eax; jmp .L_p7_done
.L_p7_fail20: movl $20, %eax; jmp .L_p7_done
.L_p7_fail21: movl $21, %eax; jmp .L_p7_done
.L_p7_fail22: movl $22, %eax
.L_p7_done:
    addq    $8, %rsp
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %rbx
    popq    %rbp
    retq

// Probe 8: RestoreContextForEH restores callee-saved regs + zeroes C ret regs
    .globl  probe_restore_context_eh
probe_restore_context_eh:
    pushq   %rbp
    movq    %rsp, %rbp
    pushq   %rbx
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
    subq    $8, %rsp

    movq    %rsp, g_mock_eh_saved_rsp(%rip)
    movq    %rbp, g_mock_eh_saved_rbp(%rip)
    movq    $0xdeadbeef00001111, %rax
    movq    %rax, g_mock_eh_top_pc(%rip)
    // Put non-zero garbage in C return regs before jumping to RestoreContextForEH
    movq    $0xffffffffffffffff, %rax
    movq    $0xffffffffffffffff, %rdx
    movq    %rax, %xmm0
    movq    %rax, %xmm1
    jmp     RestoreContextForEH

.L_eh_landing_pad:
    // Verify rax==0, rdx==0, xmm0==0, xmm1==0 and rbx/r12..r15 == restored values!
    xorl    %ecx, %ecx
    testq   %rax, %rax; jz 1f; orl $1, %ecx
1:  testq   %rdx, %rdx; jz 2f; orl $2, %ecx
2:  movq    %xmm0, %rsi; testq %rsi, %rsi; jz 3f; orl $4, %ecx
3:  movq    %xmm1, %rsi; testq %rsi, %rsi; jz 4f; orl $8, %ecx
4:  movq    $0x1111222233334444, %rsi; cmpq %rsi, %rbx; je 5f; orl $16, %ecx
5:  movq    $0x2222333344445555, %rsi; cmpq %rsi, %r12; je 6f; orl $32, %ecx
6:  movq    $0x3333444455556666, %rsi; cmpq %rsi, %r13; je 7f; orl $64, %ecx
7:  movq    $0x4444555566667777, %rsi; cmpq %rsi, %r14; je 8f; orl $128, %ecx
8:  movq    $0x5555666677778888, %rsi; cmpq %rsi, %r15; je 9f; orl $256, %ecx
9:  movl    %ecx, %eax
    addq    $8, %rsp
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %rbx
    popq    %rbp
    retq

// Probe 9: ExclusiveScope (both stack-switch OS-thread path & nested path) + ExecuteExclusiveCangjieStub
.L_exc_closure_fn:
    movq    %r15, g_mock_callee_tld(%rip)
    leaq    (%rdi,%rdx,1), %rax
    retq

    .globl  probe_exclusive_scope_stub
probe_exclusive_scope_stub:
    pushq   %rbp
    movq    %rsp, %rbp
    pushq   %rbx
    pushq   %r15

    // Wire old_cjt->thread = &g_mock_thread, thread->processor(@0x38) = 0xfeedface
    leaq    g_mock_old_cjt(%rip), %rax
    leaq    g_mock_thread(%rip), %rcx
    movq    %rcx, 0x10(%rax)
    movq    $0x00000000feedface, %rdx
    movq    %rdx, 0x38(%rcx)

    // Wire g_mock_thread_ctx with real OS stack pointer & valid FPU/MXCSR
    leaq    g_mock_thread_ctx(%rip), %rcx
    leaq    g_mock_os_stack_top(%rip), %rdx
    movq    %rdx, 0x00(%rcx)
    stmxcsr 0x40(%rcx)
    fnstcw  0x44(%rcx)

    movq    $0, g_mock_exc_is_excl(%rip)      // trigger real stack switch!
    movq    $0, g_mock_exc_exec_cnt(%rip)
    movq    $0, g_mock_exc_rest_cnt(%rip)
    movq    $0, g_mock_exc_rest_proc(%rip)
    movq    $0, g_mock_exc_exec_rsp(%rip)
    movq    $0x0102030405060708, %rbx

    movq    $0x111, %rdi
    movq    $0x222, %rsi
    callq   CJ_MCC_ExclusiveScope

    movq    $0x0000123456789abc, %rcx
    cmpq    %rcx, %rax; jne 1f
    cmpq    $1, g_mock_exc_exec_cnt(%rip); jne 2f
    cmpq    $1, g_mock_exc_rest_cnt(%rip); jne 3f
    movq    $0x00000000feedface, %rcx
    cmpq    %rcx, g_mock_exc_rest_proc(%rip); jne 4f
    // Prove ExclusiveExecutor actually ran on g_mock_os_stack!
    leaq    g_mock_os_stack(%rip), %rcx
    cmpq    %rcx, g_mock_exc_exec_rsp(%rip); jb 5f
    leaq    g_mock_os_stack_top(%rip), %rcx
    cmpq    %rcx, g_mock_exc_exec_rsp(%rip); ja 5f
    movq    $0x0102030405060708, %rcx
    cmpq    %rcx, %rbx; jne 6f

    // Also test ExecuteExclusiveCangjieStub (verify callee-saved r13/r14/r15
    // survive N2CSlotData writes to -24(%rbp)..-8(%rbp)).
    pushq   %r13
    pushq   %r14
    movq    $0x1313131313131313, %r13
    movq    $0x1414141414141414, %r14
    movq    $0x1515151515151515, %r15
    leaq    g_mock_exc_closure_obj(%rip), %rcx
    leaq    .L_exc_closure_fn(%rip), %rdx
    movq    %rdx, 8(%rcx)
    movq    $300, %rdi             // sret
    xorl    %esi, %esi
    movq    $45, %rdx              // closureObj
    movq    $0xdeadbeefcafe9999, %r8
    callq   ExecuteExclusiveCangjieStub
    movq    $0x1313131313131313, %rcx
    cmpq    %rcx, %r13; jne 9f
    movq    $0x1414141414141414, %rcx
    cmpq    %rcx, %r14; jne 9f
    movq    $0x1515151515151515, %rcx
    cmpq    %rcx, %r15; jne 9f
    popq    %r14
    popq    %r13
    cmpq    $345, %rax; jne 7f
    movq    $0xdeadbeefcafe9999, %rcx
    cmpq    %rcx, g_mock_callee_tld(%rip); jne 8f

    xorl    %eax, %eax
    popq    %r15
    popq    %rbx
    popq    %rbp
    retq
1:  movl $1, %eax; popq %r15; popq %rbx; popq %rbp; retq
2:  movl $2, %eax; popq %r15; popq %rbx; popq %rbp; retq
3:  movl $3, %eax; popq %r15; popq %rbx; popq %rbp; retq
4:  movl $4, %eax; popq %r15; popq %rbx; popq %rbp; retq
5:  movl $5, %eax; popq %r15; popq %rbx; popq %rbp; retq
6:  movl $6, %eax; popq %r15; popq %rbx; popq %rbp; retq
7:  movl $7, %eax; popq %r15; popq %rbx; popq %rbp; retq
8:  movl $8, %eax; popq %r15; popq %rbx; popq %rbp; retq
9:  movl $9, %eax; popq %r14; popq %r13; popq %r15; popq %rbx; popq %rbp; retq

// Probe 10: Syscall3 (SYS_getpid=39) & Syscall6 (SYS_close=-1 -> -1 + EBADF=9)
    .globl  probe_syscall_wrap_stubs
probe_syscall_wrap_stubs:
    pushq   %rbp
    movq    %rsp, %rbp

    movq    $0, g_mock_sys_enter_cnt(%rip)
    movq    $0, g_mock_sys_exit_cnt(%rip)
    movl    $0, g_mock_errno(%rip)

    movq    $39, %rdi              // SYS_getpid
    xorl    %esi, %esi
    xorl    %edx, %edx
    xorl    %ecx, %ecx
    callq   Syscall3
    cmpq    $0, %rax
    jle     1f
    cmpq    $1, g_mock_sys_enter_cnt(%rip)
    jne     2f
    cmpq    $1, g_mock_sys_exit_cnt(%rip)
    jne     3f

    // Syscall6(SYS_close=3, -1, 0, 0, 0, 0, 0) -> -1, errno=EBADF(9)
    subq    $8, %rsp
    pushq   $0                     // arg6
    movq    $3, %rdi               // SYS_close
    movq    $-1, %rsi              // bad fd
    xorl    %edx, %edx
    xorl    %ecx, %ecx
    xorl    %r8d, %r8d
    xorl    %r9d, %r9d
    callq   Syscall6
    addq    $16, %rsp
    cmpq    $-1, %rax
    jne     4f
    cmpl    $9, g_mock_errno(%rip)
    jne     5f
    cmpq    $2, g_mock_sys_enter_cnt(%rip)
    jne     6f
    cmpq    $2, g_mock_sys_exit_cnt(%rip)
    jne     7f

    xorl    %eax, %eax
    popq    %rbp
    retq
1:  movl $1, %eax; popq %rbp; retq
2:  movl $2, %eax; popq %rbp; retq
3:  movl $3, %eax; popq %rbp; retq
4:  movl $4, %eax; popq %rbp; retq
5:  movl $5, %eax; popq %rbp; retq
6:  movl $6, %eax; popq %rbp; retq
7:  movl $7, %eax; popq %rbp; retq

// Probe 11: Unwind PC range ordering invariants
    .globl  probe_unwind_ranges
probe_unwind_ranges:
    leaq    unwindPCForC2NStubStart(%rip), %rax
    leaq    unwindPCForC2NStub(%rip), %rcx
    leaq    unwindPCForC2NStubEnd(%rip), %rdx
    cmpq    %rcx, %rax; jae 1f
    cmpq    %rdx, %rcx; jae 1f

    leaq    unwindPCForC2NFailureStart(%rip), %rax
    leaq    unwindPCForC2NFailureEnd(%rip), %rcx
    cmpq    %rcx, %rax; jae 2f

    leaq    unwindPCForC2RStubStart(%rip), %rax
    leaq    CJ_MCC_MutexLockSlowPath(%rip), %rcx
    leaq    CJ_MCC_NewObject(%rip), %rdx
    leaq    CJ_MCC_ApplyCJInstanceMethod(%rip), %r8
    leaq    CJ_MCC_StartLocalRegion(%rip), %r9
    leaq    unwindPCForC2RStubEnd(%rip), %r10
    cmpq    %rcx, %rax; ja 3f
    cmpq    %r10, %rcx; jae 3f
    cmpq    %rdx, %rax; ja 3f
    cmpq    %r10, %rdx; jae 3f
    cmpq    %r8,  %rax; ja 3f
    cmpq    %r10, %r8;  jae 3f
    cmpq    %r9,  %rax; ja 3f
    cmpq    %r10, %r9;  jae 3f

    leaq    unwindPCForSafepointHandlerStubStart(%rip), %rax
    leaq    unwindPCForSafepointHandlerStub(%rip), %rcx
    leaq    unwindPCForSafepointHandlerStubEnd(%rip), %rdx
    cmpq    %rcx, %rax; jae 4f
    cmpq    %rdx, %rcx; jae 4f

    leaq    unwindPCForReturnSafepointHandlerStubStart(%rip), %rax
    leaq    unwindPCForReturnSafepointHandlerStub(%rip), %rcx
    leaq    unwindPCForReturnSafepointHandlerStubEnd(%rip), %rdx
    cmpq    %rcx, %rax; jae 5f
    cmpq    %rdx, %rcx; jae 5f

    leaq    unwindPCForStackGrowStubStart(%rip), %rax
    leaq    unwindPCForStackGrowStub(%rip), %rcx
    leaq    unwindPCForStackGrowStubEnd(%rip), %rdx
    cmpq    %rcx, %rax; jae 6f
    cmpq    %rdx, %rcx; jae 6f

    leaq    unwindPCForExclusiveStubStart(%rip), %rax
    leaq    unwindPCForExclusiveStub(%rip), %rcx
    leaq    unwindPCForExclusiveStubEnd(%rip), %rdx
    cmpq    %rcx, %rax; jae 7f
    cmpq    %rdx, %rcx; jae 7f

    xorl    %eax, %eax
    retq
1:  movl $1, %eax; retq
2:  movl $2, %eax; retq
3:  movl $3, %eax; retq
4:  movl $4, %eax; retq
5:  movl $5, %eax; retq
6:  movl $6, %eax; retq
7:  movl $7, %eax; retq

    .section .note.GNU-stack,"",@progbits
