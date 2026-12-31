// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Layer 0a (`rt_asm`) — x86_64 System V Runtime Assembly Stubs.
// Zero C++ / zero C-header dependencies; ELF and Mach-O, System V AMD64 LP64 ABI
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

package rt_asm

@When[asm_arch == "x86_64" && asm_os != "windows"]
globalAsm(#"
// Shared x86_64 All-Register Save Layout (inlined from Common/X86StubLayout.h)
// =============================================================================
// Shared by HandleSafepoint, HandleReturnSafepoint, and StackGrow stubs.
    .equ .LSTUB_GPR_BYTES, 120
    .equ .LSTUB_VECTOR_BYTES, 264

// Check each slot as the pushes advance the stack.
.macro StubPush reg, off
    pushq %\reg
    .set mrt_stub_depth, mrt_stub_depth + 8
    .if -mrt_stub_depth != \off
        .error "stub GPR offset mismatch"
    .endif
    .cfi_rel_offset %\reg, \off
.endm

.macro StubPushGPRs
    StubPush rax, -8
    StubPush rbx, -16
    StubPush rcx, -24
    StubPush rdx, -32
    StubPush rdi, -40
    StubPush rsi, -48
    StubPush rsp, -56
    StubPush r8, -64
    StubPush r9, -72
    StubPush r10, -80
    StubPush r11, -88
    StubPush r12, -96
    StubPush r13, -104
    StubPush r14, -112
    StubPush r15, -120
.endm

.macro StubXMMs save
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
        .if \save
            movapd %xmm\n, 16*\n(%rsp)
        .else
            movapd 16*\n(%rsp), %xmm\n
        .endif
    .endr
.endm

// =============================================================================
// 1. C2NStub (CJ_MCC_C2NStub, CJ_MCC_C2NStubNoFP)
// =============================================================================
// Move the saved %rbp and return address over the two pushed stub arguments,
// then drop the frame. The following pop and return then use the moved pair.
.macro PopC2NFrame frame=.LC2N_STUB_FRAME_SIZE
    movq    0(%rbp), %r12
    movq    %r12, 16(%rbp)
    movq    8(%rbp), %r12
    movq    %r12, 24(%rbp)
    addq    $16, %rsp
    addq    $\frame, %rsp
    RestoreCallee -8
.endm
    .equ .LC2N_STUB_FRAME_SIZE, (8 * 30)

    TextSection
    .p2align 4
    .ifdef .Llinux
    // Separate initial-state FDE, merges into CJ_MCC_C2NStub framed body and
    // shares canonical unwindPCForC2NStub.
    Func    CJ_MCC_C2NStubNoFP
    movl    $1, %r10d
    jmp     .L_c2n_common
    EndFunc CJ_MCC_C2NStubNoFP
    .endif

    .p2align 4
    Func    CJ_MCC_C2NStub
    .ifdef .Llinux
    xorl    %r10d, %r10d
.L_c2n_common:
    .endif
    Enter   .LC2N_STUB_FRAME_SIZE
    .ifdef .Llinux
    movl    %r10d, -228(%rbp)
    .endif

    SaveCallee -8

    // Save arg0..arg5 + %rax (varargs vector count)
    Spill   -48, rdi, rsi, rdx, rcx, r8, r9, rax
    .ifdef .Llinux
    cmpl    $0, -228(%rbp)
    jne     .L_c2n_args_saved
    .endif
    SpillXMM 0, 7, -112
    .ifdef .Llinux
.L_c2n_args_saved:
    .endif

    Mark    unwindPCForC2NStubStart
    .ifdef .Llinux
    // Only dispatched M:N tasks mirror the guard at TLD+40. A native
    // caller may reuse r15, and overflow handling can disarm this word.
    testq   %r15, %r15
    jz      .L_c2n_guard_slow
    testq   $7, %r15              // task TLS is naturally aligned
    jnz     .L_c2n_guard_slow
    movq    cj_carrier_tls_slot@GOTTPOFF(%rip), %rax
    cmpq    %fs:(%rax), %r15
    jne     .L_c2n_guard_slow
    cmpq    $0, 112(%r15)         // TASK_WORKER
    je      .L_c2n_guard_slow
    movq    24(%r15), %rax
    testq   %rax, %rax
    jz      .L_c2n_guard_slow
    cmpl    $0, 4(%rax)          // SCHD_TYPE_DEFAULT
    jne     .L_c2n_guard_slow
    movq    40(%r15), %rax
    testq   %rax, %rax
    jnz     .L_c2n_guard_ready
.L_c2n_guard_slow:
    .endif
    callq   CJ_CJThreadStackGuardGet@PLT
.L_c2n_guard_ready:
    // rbx = cpStackSize
    movq    16(%rbp), %rbx
    addq    %rbx, %rax
    cmpq    %rax, %rsp
    jbe     .L_c2n_stack_check_fail
.L_c2n_stack_ok:

    movq    %rbp, %rsi             // fa = rbp
    leaq    .L_unwindPCForC2NStub(%rip), %rdi
    Mark    unwindPCForC2NStub
    movq    %r15, %rdx             // threadLocalData
    callq   MRT_C2N_Enter@PLT      // merged: SaveC2NContext + EnterSaferegion
    // Preserve the full 64-bit saferegion token in a nonvolatile register.
    // The adjacent -228(%rbp) word holds the NoFP / OHOS flag.
    movq    %rax, %rbx
    .ifdef .Lohos
    movl    $0, -228(%rbp)
    movq    %rsp, %rdi
    callq   MRT_UpdateStackTop@PLT
    .endif

    // Save rsp before copying stack arguments arg6, arg7, ...
    movq    %rsp, -240(%rbp)

    // rbx = saferegion token, r12 = calleeAddr
    movq    24(%rbp), %r12

    movq    %rbp, %r14
    addq    $32,  %r14
    addq    16(%rbp), %r14
    movq    %rbp, %r13
    addq    $32,  %r13

    .ifdef .Lohos
    testq   %rax, %rax
    jz      .L_c2n_copy
    movq    %rax, %rsp
    movl    $1, -228(%rbp)
    .endif
.L_c2n_copy:
    cmpq    %r13, %r14
    jle     .L_c2n_copy_end
    subq    $8, %r14
    movq    0(%r14), %r15
    pushq   %r15
    jmp     .L_c2n_copy
.L_c2n_copy_end:

    // Restore arg0..arg5 + %rax + xmm0..xmm7
    Reload  -48, rdi, rsi, rdx, rcx, r8, r9, rax
    .ifdef .Llinux
    cmpl    $0, -228(%rbp)
    jne     .L_c2n_args_restored
    .endif
    ReloadXMM 0, 7, -112
    .ifdef .Llinux
.L_c2n_args_restored:
    .endif

    callq   *%r12

    // Save return registers (%rax, %rdx, %xmm0, %xmm1)
    movq    %rdx, -48(%rbp)
    movq    %rax, -56(%rbp)
    .ifdef .Llinux
    cmpl    $0, -228(%rbp)
    jne     .L_c2n_result_saved
    .endif
    movapd  %xmm0, -80(%rbp)
    movapd  %xmm1, -96(%rbp)
    .ifdef .Llinux
.L_c2n_result_saved:
    .endif

    // Restore rsp prior to arg copy and leave saferegion / C2N context
    movq    -240(%rbp), %rsp
    movq    %rbx, %rdi
    .ifdef .Lohos
    movl    -228(%rbp), %esi
    .endif
    .ifdef .Ldarwin
    xorl    %esi, %esi
    .endif
    callq   MRT_C2N_Leave@PLT      // returns refreshed ThreadLocalData*
    movq    %rax, -8(%rbp)

    // Restore return registers
    movq    -48(%rbp), %rdx
    movq    -56(%rbp), %rax
    .ifdef .Llinux
    cmpl    $0, -228(%rbp)
    jne     .L_c2n_result_restored
    .endif
    movapd  -80(%rbp), %xmm0
    movapd  -96(%rbp), %xmm1
    .ifdef .Llinux
.L_c2n_result_restored:
    .endif

    Mark    unwindPCForC2NStubEnd
    .cfi_remember_state
.L_c2n_stack_check:
    // Drop caller-pushed calleeAddr & cpStackSize (16 bytes) while preserving caller rbp & ra
    PopC2NFrame

    Leave
    .cfi_restore_state
    Mark    unwindPCForC2NFailureStart
.L_c2n_stack_check_fail:
    movq    %rsp, %rdi
    movq    16(%rbp), %rsi
    callq   MRT_C2N_TryGrowStack@PLT
    testq   %rax, %rax
    jnz     .L_c2n_stack_ok
    xorl    %edi, %edi
    callq   .LMCC_ThrowStackOverflowError@PLT
    testq   %rax, %rax
    jnz     .L_c2n_throw_sof
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, -8(%rbp)
    jmp     .L_c2n_stack_check
.L_c2n_throw_sof:
    movq    %rax, %rdi
    PopC2NFrame
    popq    %rbp
    jmp     CJ_MCC_ThrowException@PLT
    Mark    unwindPCForC2NFailureEnd
    EndFunc CJ_MCC_C2NStub

// =============================================================================
// 2. N2CStub & Native-to-Managed Entry Stubs
// =============================================================================
    .equ .LN2C_STUB_FRAME_SIZE, (8 * 38)

    .p2align 4
    Func    CJ_MCC_N2CStub
.L_n2c_range_start:
    Enter   .LN2C_STUB_FRAME_SIZE

    SaveCallee -72

    // Save arg0..arg5 + %rax + xmm0..xmm7
    Spill   -112, rdi, rsi, rdx, rcx, r8, r9, rax
    SpillXMM 0, 7, -176

    callq   MRT_NewForeignCJThread@PLT
    movb    %al, -60(%rbp)

    callq   MRT_LeaveSaferegion@PLT
    movb    %al, -64(%rbp)

    movq    %rbp, %rdi
    callq   MRT_SaveTopManagedContextToN2CStub@PLT
    .ifdef .Lohos
    callq   CJ_GetUIThreadStackTop@PLT
    testq   %rax, %rax
    jz      .L_n2c_setstack_end
    movq    %rax, -296(%rbp)
    movq    %rsp, %rdi
    callq   CJ_PushUIThreadStackTop@PLT
    movq    -296(%rbp), %rax
.L_n2c_setstack_end:
    .endif

    movq    %rsp, -296(%rbp)

    // rbx = cpStackSize, r12 = calleeAddr
    movq    16(%rbp), %rbx
    movq    24(%rbp), %r12

    movq    %rbp, %r14
    addq    $32,  %r14
    addq    %rbx, %r14
    movq    %rbp, %r13
    addq    $32,  %r13

    .ifdef .Lohos
    testq   %rax, %rax
    jz      .L_n2c_copy
    movq    %rax, %rsp
    .endif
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

    Reload  -112, rdi, rsi, rdx, rcx, r8, r9, rax
    ReloadXMM 0, 7, -176

    callq   *%r12
    Mark    unwindPCForN2CStub

    leaq    .L_n2c_range_start(%rip), %r11
    cmpq    %r11, %rax
    jb      .L_n2c_ret_ok
    leaq    .L_n2c_range_end(%rip), %r11
    cmpq    %r11, %rax
    jae     .L_n2c_ret_ok
    xorq    %rax, %rax
    xorq    %rdx, %rdx
.L_n2c_ret_ok:

    movq    %rdx,  -112(%rbp)
    movq    %rax,  -120(%rbp)
    movapd  %xmm0, -144(%rbp)
    movapd  %xmm1, -160(%rbp)

    .ifdef .Lohos
    callq   CJ_GetUIThreadStackTop@PLT
    testq   %rax, %rax
    jz      .L_n2c_restore_sp
    movq    %rax, %rsp
    callq   CJ_PopUIThreadStackTop@PLT
    jmp     .L_n2c_restore_sp_end
    .endif
.L_n2c_restore_sp:
    movq    -296(%rbp), %rsp
.L_n2c_restore_sp_end:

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

    movq    -112(%rbp), %rdx
    movq    -120(%rbp), %rax
    movapd  -144(%rbp), %xmm0
    movapd  -160(%rbp), %xmm1

    addq    $.LN2C_STUB_FRAME_SIZE, %rsp

    movq    0(%rbp), %r12
    movq    %r12, 16(%rbp)
    movq    8(%rbp), %r12
    movq    %r12, 24(%rbp)
    addq    $16, %rsp

    RestoreCallee -72

    Leave
.L_n2c_range_end:
    EndFunc CJ_MCC_N2CStub

    .p2align 4
    Func    ExecuteCangjieStub
    PushCfi r15
    movq    %r8, %r15
    callq   *%rcx
    PopCfi  r15
    retq
    EndFunc ExecuteCangjieStub

    .ifndef .Ldarwin
    .p2align 4
    Func    InitCJLibraryStub
    Enter
    movq    %rdi, %r11
    pushq   %r11
    pushq   $0
    callq   CJ_MCC_N2CStub@PLT
    Leave
    EndFunc InitCJLibraryStub

    .p2align 4
    Func    ResolveCycleRefStub
    Enter
    movq    %rdi, %r11
    pushq   %r11
    pushq   $0
    movq    %rsi, %rdi
    movq    %rdx, %rsi
    callq   CJ_MCC_N2CStub@PLT
    Leave
    EndFunc ResolveCycleRefStub
    .endif

    .ifdef .Lohos
    .p2align 4
    Func    CJ_MRT_ARKTS_CreateEngineStub
    Enter
    callq   CJ_MRT_ARKTS_CreateEngine@PLT
    movq    %rbp, %rsp
    Leave
    EndFunc CJ_MRT_ARKTS_CreateEngineStub
    .endif

    .p2align 4
    Func    ApplyCangjieMethodStub
    Alias   ApplyCangjieMethodStubFloat32, ApplyCangjieMethodStub
    Alias   ApplyCangjieMethodStubFloat64, ApplyCangjieMethodStub
    Enter   .LN2C_STUB_FRAME_SIZE

    SaveCallee -72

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

    ReloadAt 0, 8, r10, rdi, rsi, rdx, rcx, r8, r9

    addq    $48, %r10
    ReloadXMM 0, 7, 0, 8, r10, movsd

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
    addq    $.LN2C_STUB_FRAME_SIZE, %rsp

    RestoreCallee -72

    PopCfi  rbp
    retq
    EndFunc ApplyCangjieMethodStub

// =============================================================================
// 3. I2NStub (CJ_MCC_I2NStub, CJ_MCC_I2NStubEnd)
// =============================================================================
    .ifdef .Ldarwin
    .equ .LI2N_STUB_FRAME_SIZE, (8 * 32)
    .else
    .equ .LI2N_STUB_FRAME_SIZE, (8 * 30)
    .endif

    .p2align 4
    Func    CJ_MCC_I2NStub
    Enter   .LI2N_STUB_FRAME_SIZE
    .ifdef .Ldarwin
    // The managed caller passes its ThreadLocalData* in %r9 only.
    movq    %r15, -248(%rbp)
    .cfi_rel_offset %r15, -248
    movq    %r9, %r15
    .endif
    Spill   -8, rdi, rsi, rdx, rcx, r8, r9, rax
    SpillXMM 0, 7, -80
    call    .L_i2n_current_pc
.L_i2n_current_pc:
    popq    %rdi
    movq    %rbp, %rsi
    movq    -48(%rbp), %rdx
    callq   MRT_SaveC2NContext@PLT
    movq    $0, %rdi
    callq   MRT_EnterSaferegion@PLT
    .ifdef .Ldarwin
    movzbl  %al, %eax
    movq    %rax, -256(%rbp)        // nonzero if this stub entered the region
    .endif
    Reload  -8, rdi, rsi, rdx, rcx
    movq    -56(%rbp), %rax
    ReloadXMM 0, 7, -80
    movq    -40(%rbp), %r10
    callq   *%r10
    movq    %rax,  -200(%rbp)
    movq    %rdx,  -208(%rbp)
    movapd  %xmm0, -224(%rbp)
    movapd  %xmm1, -240(%rbp)
    .ifdef .Ldarwin
    cmpq    $0, -256(%rbp)
    je      1f
    .endif
    callq   MRT_LeaveNative@PLT
    .ifdef .Ldarwin
1:  callq   MRT_GetThreadLocalData@PLT  // the native call may have moved threads
    movq    %rax, %rdi
    .else
    movq    -48(%rbp), %rdi
    .endif
    callq   MRT_DeleteC2NContext@PLT
    movq    $0, %rdi
    callq   MRT_ThrowPendingException@PLT
    movq    -200(%rbp), %rax
    movq    -208(%rbp), %rdx
    movapd  -224(%rbp), %xmm0
    movapd  -240(%rbp), %xmm1
    .ifdef .Ldarwin
    movq    -248(%rbp), %r15
    .cfi_restore %r15
    .endif
    movq    %rbp, %rsp
    Leave
    EndFunc CJ_MCC_I2NStub

    Leaf    CJ_MCC_I2NStubEnd
    nop
    EndLeaf

// =============================================================================
// 4. CalleeSavedStub, ApplyCJRegistersStub & CalleeSavedRegistersStub (C2R range) 0 0 1
// =============================================================================
// All C2R stubs MUST stay contiguous between unwindPCForC2RStubStart and
// unwindPCForC2RStubEnd so rt_eh::ehFrameIsC2R classifies them accurately.
    .equ .LC2R_STUB_FRAME_SIZE, (8 * 8)
    .equ .LAPPLYCJ_STUB_FRAME_SIZE, (8 * 12)

    .macro CalleeSavedRegistersStub, funcName, funcNameStub, allocation=0, throwRet=0, region=0
    .p2align 4
    Func    \funcNameStub
    Enter   .LC2R_STUB_FRAME_SIZE

    SaveCallee -8

    .if \region
    movq    0(%rbp), %rdi           // managed caller frame owns the region
    .endif
    callq   \funcName@PLT
    .if \region
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15
    .else
    .ifdef .Llinux
    movq    cj_carrier_tls_slot@GOTTPOFF(%rip), %r15
    movq    %fs:(%r15), %r15
    .else
    movq    %rax, -8(%rbp)
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15
    movq    -8(%rbp), %rax
    .endif
    .endif
    addq    $.LC2R_STUB_FRAME_SIZE, %rsp

    Reload  -16, r14, r13, r12
    movq    -40(%rbp), %rbx

    popq    %rbp
    .cfi_def_cfa %rsp, 8
    .ifdef .Ldirect_throw
    .if \allocation
    testq   %rax, %rax
    jne     9f
    PushCfi rbp
    callq   _CN5rt_eh19ehAllocationFailureHv@PLT
    PopCfi  rbp
    movq    %rax, %rdi
    jmp     CJ_MCC_ThrowException@PLT
9:
    .endif
    .if \throwRet
    testq   %rax, %rax
    jz      9f
    movq    %rax, %rdi
    jmp     CJ_MCC_ThrowException@PLT
9:
    .endif
    .endif
    retq
    EndFunc \funcNameStub
    .endm

    .macro ApplyCJRegistersStub, funcName, funcNameStub, hasReceiver
    .ifdef .Ldarwin
    // Mach-O enters managed reflection calls without entry stack growth.
    CalleeSavedRegistersStub \funcName, \funcNameStub
    .else
    .p2align 4
    Func    \funcNameStub
    Enter   .LAPPLYCJ_STUB_FRAME_SIZE

    SaveCallee -8

    SpillAt -72, 8, rbp, rdi, rsi, rdx, rcx
    callq   MRT_ArmEntryStackGrow@PLT
1:
    ReloadAt -72, 8, rbp, rdi, rsi, rdx, rcx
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

    addq    $.LAPPLYCJ_STUB_FRAME_SIZE, %rsp

    movq    -80(%rbp), %rax
    Reload  -16, r14, r13, r12, rbx

    Leave
    EndFunc \funcNameStub
    .endif
    .endm

    .p2align 6
    Global  unwindPCForC2RStubStart
    Label   unwindPCForC2RStubStart
    CalleeSavedRegistersStub .LMCC_PackageInitBegin, CJ_MCC_PackageInitBegin
    CalleeSavedRegistersStub .LMCC_PackageInitComplete, CJ_MCC_PackageInitComplete
    CalleeSavedRegistersStub .LMCC_PackageInitFail, CJ_MCC_PackageInitFail
    CalleeSavedRegistersStub .LMCC_PackageInitAbort, CJ_MCC_PackageInitAbort
    CalleeSavedRegistersStub .LMCC_NewObject, CJ_MCC_NewObject, 1
    CalleeSavedRegistersStub .LMCC_NewWeakRefObject, CJ_MCC_NewWeakRefObject, 1
    CalleeSavedRegistersStub .LMCC_NewObjArray, CJ_MCC_NewObjArray, 1
    CalleeSavedRegistersStub .LMCC_NewArray, CJ_MCC_NewArray, 1
    CalleeSavedRegistersStub .LMCC_NewArray8, CJ_MCC_NewArray8, 1
    CalleeSavedRegistersStub .LMCC_NewArray16, CJ_MCC_NewArray16, 1
    CalleeSavedRegistersStub .LMCC_NewArray32, CJ_MCC_NewArray32, 1
    CalleeSavedRegistersStub .LMCC_NewArray64, CJ_MCC_NewArray64, 1
    CalleeSavedRegistersStub .LMCC_InvokeGCImpl, CJ_MCC_InvokeGC
    CalleeSavedRegistersStub .LMCC_ReferenceInvokeFinalize, CJ_MCC_ReferenceInvokeFinalize
    CalleeSavedRegistersStub .LMCC_ReferenceWaitPending, CJ_MCC_ReferenceWaitPending
    CalleeSavedRegistersStub .LMCC_OnFinalizerCreated, CJ_MCC_OnFinalizerCreated
    CalleeSavedRegistersStub .LMCC_FillInStackTraceImpl, CJ_MCC_FillInStackTrace
    Alias   CJ_MCC_FillInStackTraceImpl, CJ_MCC_FillInStackTrace
    CalleeSavedRegistersStub .LMCC_StringDedupCanonicalImpl, CJ_MCC_StringDedupCanonical
    Alias   CJ_MCC_StringDedupCanonicalImpl, CJ_MCC_StringDedupCanonical
    CalleeSavedRegistersStub .LMCC_DecodeStackTraceImpl, CJ_MCC_DecodeStackTrace
    CalleeSavedRegistersStub .LMCC_GetAllThreadSnapshotImpl, CJ_MCC_GetAllThreadSnapshot
    CalleeSavedRegistersStub .LMCC_GetCurrentThreadSnapshotImpl, CJ_MCC_GetCurrentThreadSnapshot
    .ifdef .Ldarwin
    CalleeSavedRegistersStub CJ_SchedulePreemptCheck, CJ_SchedulePreemptCheckStub
    .endif
    CalleeSavedRegistersStub .LMCC_AcquireRawData, CJ_MCC_AcquireRawData
    CalleeSavedRegistersStub MRT_FutureWait, CJ_MCC_FutureWait
    CalleeSavedRegistersStub .LMCC_MutexLock, CJ_MCC_MutexLock
    CalleeSavedRegistersStub .LMCC_MutexLockSlowPath, CJ_MCC_MutexLockSlowPath
    CalleeSavedRegistersStub .LMCC_MonitorWait, CJ_MCC_MonitorWait
    CalleeSavedRegistersStub .LMCC_MultiConditionMonitorWait, CJ_MCC_MultiConditionMonitorWait
    CalleeSavedRegistersStub MRT_Sleep, CJ_MRT_Sleep
    CalleeSavedRegistersStub MRT_ThreadWait, CJ_MRT_ThreadWait
    CalleeSavedRegistersStub MRT_ThreadResumeAndWait, CJ_MRT_ThreadResumeAndWait
    CalleeSavedRegistersStub MRT_ThreadReady, CJ_MRT_ThreadReady
    CalleeSavedRegistersStub .LMCC_NewPinnedObject, CJ_MCC_NewPinnedObject, 1
    CalleeSavedRegistersStub .LMCC_NewCJThread, CJ_MCC_NewCJThread
    CalleeSavedRegistersStub .LMCC_NewCJThreadNoReturn, CJ_MCC_NewCJThreadNoReturn
    ApplyCJRegistersStub .LMCC_ApplyCJInstanceMethod, CJ_MCC_ApplyCJInstanceMethod, 1
    ApplyCJRegistersStub .LMCC_ApplyCJStaticMethod, CJ_MCC_ApplyCJStaticMethod, 0
    ApplyCJRegistersStub .LMCC_ApplyCJGenericInstanceMethod, CJ_MCC_ApplyCJGenericInstanceMethod, 1
    ApplyCJRegistersStub .LMCC_ApplyCJGenericStaticMethod, CJ_MCC_ApplyCJGenericStaticMethod, 0
    CalleeSavedRegistersStub .LMCC_GetMethodAnnotations, CJ_MCC_GetMethodAnnotations
    CalleeSavedRegistersStub .LMCC_GetInstanceFieldAnnotations, CJ_MCC_GetInstanceFieldAnnotations
    CalleeSavedRegistersStub .LMCC_GetStaticFieldAnnotations, CJ_MCC_GetStaticFieldAnnotations
    CalleeSavedRegistersStub .LMCC_GetParameterAnnotations, CJ_MCC_GetParameterAnnotations
    CalleeSavedRegistersStub .LMCC_GetTypeInfoAnnotations, CJ_MCC_GetTypeInfoAnnotations
    CalleeSavedRegistersStub .LMCC_GetInstanceFieldValue, CJ_MCC_GetInstanceFieldValue
    CalleeSavedRegistersStub .LMCC_GetStaticFieldValue, CJ_MCC_GetStaticFieldValue
    CalleeSavedRegistersStub .LMCC_NewArrayGeneric, CJ_MCC_NewArrayGeneric, 1
    CalleeSavedRegistersStub .LMCC_DumpCJHeapData, CJ_MCC_DumpCJHeapData
    CalleeSavedRegistersStub .LMCC_NewAndInitEnumTupleObject, CJ_MCC_NewAndInitEnumTupleObject, 1
    CalleeSavedRegistersStub .LMCC_GetAssociatedValues, CJ_MCC_GetAssociatedValues
    CalleeSavedRegistersStub .LMCC_StartLocalRegion, CJ_MCC_StartLocalRegion, 0, 0, 1
    CalleeSavedRegistersStub .LMCC_EndLocalRegion, CJ_MCC_EndLocalRegion, 0, 0, 1
    CalleeSavedRegistersStub .LMCC_NewLocalObject, CJ_MCC_NewLocalObject
    CalleeSavedRegistersStub .LMCC_NewLocalFinalizer, CJ_MCC_NewLocalFinalizer
    CalleeSavedRegistersStub .LMCC_NewLocalArray, CJ_MCC_NewLocalArray
    CalleeSavedRegistersStub .LMCC_NewLocalObjArray, CJ_MCC_NewLocalObjArray
    CalleeSavedRegistersStub .LMCC_NewLocalArray8, CJ_MCC_NewLocalArray8
    CalleeSavedRegistersStub .LMCC_NewLocalArray16, CJ_MCC_NewLocalArray16
    CalleeSavedRegistersStub .LMCC_NewLocalArray32, CJ_MCC_NewLocalArray32
    CalleeSavedRegistersStub .LMCC_NewLocalArray64, CJ_MCC_NewLocalArray64
    CalleeSavedRegistersStub .LMCC_NewLocalGenericObject, CJ_MCC_NewLocalGenericObject
    CalleeSavedRegistersStub .LMCC_NewLocalGenericArray, CJ_MCC_NewLocalGenericArray
    CalleeSavedRegistersStub .LMCC_NewLocalWeakRefObject, CJ_MCC_NewLocalWeakRefObject
    CalleeSavedRegistersStub .LMCC_AddLocalFinalizer, CJ_MCC_AddLocalFinalizer
    CalleeSavedRegistersStub .LMCC_RemoveLocalFinalizer, CJ_MCC_RemoveLocalFinalizer
    .ifndef .Ldirect_throw
    CalleeSavedRegistersStub .LMCC_ThrowException, CJ_MCC_ThrowException
    .endif
    .ifdef .Ldarwin
    // Capture pc, rsp and the callee-saved registers, let rt_eh pick the landing pad, then resume it.
    .p2align 4
    Func    CJ_MCC_ThrowException
    subq    $72, %rsp
    .cfi_adjust_cfa_offset 72
    movq    72(%rsp), %rax
    movq    %rax, (%rsp)
    leaq    80(%rsp), %rax
    movq    %rax, 8(%rsp)
    SpillAt 16, 8, rsp, rbp, rbx, r12, r13, r14, r15
    movq    %rsp, %rsi
    callq   _CN5rt_eh17ehPrepareTransferHmm@PLT
    testq   %rax, %rax
    je      1f
    ReloadAt 16, 8, rsp, rbp, rbx, r12, r13, r14, r15
    movq    8(%rsp), %rsp
    jmpq    *%rax
1:  ud2
    EndFunc CJ_MCC_ThrowException
    .endif
    CalleeSavedRegistersStub .LMCC_ThrowStackOverflowError, CJ_MCC_ThrowStackOverflowError, 0, 1
    CalleeSavedRegistersStub .LMCC_LoadPackage, CJ_MCC_LoadPackage
    CalleeSavedRegistersStub .LMCC_GetSubPackages, CJ_MCC_GetSubPackages
    CalleeSavedRegistersStub .LMCC_StartCpuProfiling, CJ_MCC_StartCpuProfiling
    CalleeSavedRegistersStub .LMCC_StopCpuProfiling, CJ_MCC_StopCpuProfiling
    CalleeSavedRegistersStub .LMCC_SetReferenceMethods, CJ_MCC_SetReferenceMethods
    CalleeSavedRegistersStub MRT_PreInitializePackage, CJ_MRT_PreInitializePackage
    Global  unwindPCForC2RStubEnd
    Label   unwindPCForC2RStubEnd

// =============================================================================
// 5. HandleSafepointStub (CJ_MCC_HandleSafepoint)
// =============================================================================
// The stack may have moved, so leave the stale saved %rsp in %rsi and overwrite it.
.macro PopStubFrame
    StubXMMs 0
    addq    $.LSTUB_VECTOR_BYTES, %rsp
    .irp r, rax, r14, r13, r12, r11, r10, r9, r8, rsi, rsi, rdi, rdx, rcx, rbx, rax, rbp
    popq    %\r
    .endr
.endm
// Enter the all-register frame shared by the safepoint and stack-grow stubs.
.macro EnterStubFrame prefix
    Enter
    .set mrt_stub_depth, 0
    StubPushGPRs
    .if mrt_stub_depth != .LSTUB_GPR_BYTES
    .error "stub GPR area size mismatch"
    .endif
    subq    $.LSTUB_VECTOR_BYTES, %rsp
    StubXMMs 1
    Mark    \prefix\()Start
.endm
.macro SafepointStub name, handler, prefix
    .p2align 4
    Func    \name
    EnterStubFrame \prefix
    movq    %rbp, %rsi              // frame address
    movq    %r15, %rcx              // ThreadLocalData*
    movq    $3, %rdx                // UnwindContextStatus::SIGNAL_STATUS
    leaq    .L_\prefix(%rip), %rdi
    callq   MRT_UpdateUwContext@PLT
    movq    %r15, %rdi
    callq   \handler@PLT
    Mark    \prefix
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15              // refresh after a possible thread switch
    movq    %rax, %rdi
    callq   MRT_DeleteC2NContext@PLT
    Mark    \prefix\()End
    StubXMMs 0
    addq    $.LSTUB_VECTOR_BYTES, %rsp
    .irp r, rax, r14, r13, r12, r11, r10, r9, r8, rsp, rsi, rdi, rdx, rcx, rbx, rax, rbp
    popq    %\r                     // first %rax only discards the %r15 slot
    .cfi_restore %\r
    .endr
    .cfi_def_cfa %rsp, 8
    retq
    EndFunc \name
.endm
    SafepointStub CJ_MCC_HandleSafepoint, HandleSafepoint, unwindPCForSafepointHandlerStub
    SafepointStub CJ_MCC_HandleReturnSafepoint, HandleReturnSafepoint, unwindPCForReturnSafepointHandlerStub

// =============================================================================
// 7. StackGrowStub (CJ_MCC_StackGrowStub)
// =============================================================================
    .p2align 4
    Func    CJ_MCC_StackGrowStub
    EnterStubFrame unwindPCForStackGrowStub
    movq    %rbp, %rsi
    movq    $1,   %rdx
    movq    %r15, %rcx
    leaq    .L_unwindPCForStackGrowStub(%rip), %rdi
    callq   MRT_UpdateUwContext@PLT

    movq    %rbp,    %rdi
    movq    -8(%rbp), %rsi         // saved %rax (adjustedSize)
    movq    8(%rbp),  %rdx         // return address
    callq   MRT_StackGrow@PLT
    Mark    unwindPCForStackGrowStub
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

    Mark    unwindPCForStackGrowStubEnd
    // Discard saved %r15 (into %rax) and old %rsp (into %rsi before popping %rsi)
    PopStubFrame
    .irp r, rax, r14, r13, r12, r11, r10, r9, r8, rsi, rdi, rdx, rcx, rbx, rbp
    .cfi_restore %\r
    .endr
    .cfi_def_cfa %rsp, 8

    retq

.Lstack_grow_overflow:
    callq   MRT_GetThreadLocalData@PLT
    movq    %rax, %r15
    movq    %rax, %rdi
    callq   MRT_DeleteC2NContext@PLT
    callq   _CN5rt_eh25ehTakeStackOverflowObjectHv@PLT
    movq    %rax, -40(%rbp)
    PopStubFrame
    jmp     CJ_MCC_ThrowException@PLT
    EndFunc CJ_MCC_StackGrowStub

// =============================================================================
// 8. ExclusiveScope (CJ_MCC_ExclusiveScope, ExecuteExclusiveCangjieStub)
// =============================================================================

    .equ .LEXC_STUB_FRAME_SIZE, (8 * 22)

    .p2align 4
    Func    CJ_MCC_ExclusiveScope
    Enter   .LEXC_STUB_FRAME_SIZE

    SaveCallee -8

    Mark    unwindPCForExclusiveStubStart
    movq    %rdi, -48(%rbp)        // executeClosure
    movq    %rsi, -56(%rbp)        // closurePtr

    callq   CJ_CJThreadGetHandle@PLT
    testq   %rax, %rax
    jz      .L_exc_no_cjthread
    movq    %rax, -80(%rbp)        // oldCJThread

    movq    LCJT_OFF_THREAD(%rax), %r12
    testq   %r12, %r12
    jz      .L_exc_no_thread
    movq    %r12, -88(%rbp)        // thread

    movq    LTHR_OFF_PROCESSOR(%r12), %r11
    movq    %r11, -168(%rbp)       // oldProcessor

    movq    -48(%rbp), %rdi
    movq    -56(%rbp), %rsi
    movq    $0, %rdx               // futureTi = 0
    callq   .LMCC_NewExclusiveCJThread@PLT
    testq   %rax, %rax
    jz      .L_exc_no_thread
    movq    %rax, -160(%rbp)       // newCJThread

    movq    %rbp, %rsi
    call    .L_exc_get_pc
.L_exc_get_pc:
    Mark    unwindPCForExclusiveStub
    popq    %rdi
    movq    %r15, %rdx
    callq   MRT_SaveC2NContext@PLT

    movq    $0, %rdi
    callq   MRT_EnterSaferegion@PLT
    movq    %rax, -96(%rbp)        // enterSafe

    movq    %rsp, -104(%rbp)

    // Save oldCJThread context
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

    // Nested exclusive scope is already on OS thread stack
    movq    -80(%rbp), %rdi
    callq   IsExclusiveCJThread@PLT
    testl   %eax, %eax
    jnz     .L_exc_skip_stack_switch

    // Switch to OS thread stack
    movq    -88(%rbp), %rdi
    callq   ExclusiveGetThreadContext@PLT
    testq   %rax, %rax
    jz      .L_exc_skip_stack_switch
    movq    %rax, %r15

    movq    LX64_CTX_RSP(%r15), %r11
    testq   %r11, %r11
    jz      .L_exc_skip_stack_switch
    js      .L_exc_skip_stack_switch
    cmpq    $0x1000, %r11
    jb      .L_exc_skip_stack_switch
    movq    %r11, %rsp
    ldmxcsr LX64_CTX_MXCSR(%r15)
    fldcw   LX64_CTX_FPU_CW(%r15)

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

    Mark    unwindPCForExclusiveStubEnd
.L_exc_cleanup:
    RestoreCallee -8

    addq    $.LEXC_STUB_FRAME_SIZE, %rsp
    Leave
    EndFunc CJ_MCC_ExclusiveScope

    .p2align 4
    Func    ExecuteExclusiveCangjieStub
    Enter   128

    // Reserve -24(%rbp)..-1(%rbp) for N2CSlotData written by MRT_SaveTopManagedContextToN2CStub.
    SaveCallee -32

    Spill   -72, rdi, rdx, rcx, r8

    movq    %r8, %r15

    movq    %rbp, %rdi
    callq   MRT_SaveTopManagedContextToN2CStub@PLT

    Reload  -72, rdi, rdx, r11
    movq    8(%r11),   %r11

    callq   *%r11
    Mark    unwindPCForExclusiveStubFull

    movq    %rbp, %rdi
    callq   MRT_RestoreTopManagedContextFromN2CStub@PLT

    RestoreCallee -32

    addq    $128, %rsp
    Leave
    EndFunc ExecuteExclusiveCangjieStub

// =============================================================================
// 9. RestoreContextForEH (EH Unwind Transfer)
// =============================================================================
    .equ .LEH_CONTEXT_SIZE, (8 * 8)

    .p2align 4
    Func    RestoreContextForEH
    pushq   %rsp
    pushq   %rbp
    .cfi_def_cfa_register %rsp
    .cfi_def_cfa_offset 16
    callq   MRT_GetTopManagedPC@PLT
    movq    0x08(%rsp), %rdi
    movq    %rax, 0x08(%rsp)

    subq    $.LEH_CONTEXT_SIZE, %rsp
    .cfi_def_cfa_offset 80
    SpillAt 0, 8, rsp, rbx, r12, r13, r14, r15, rbp, rdi

    movq    %rsp, %rdi
    callq   MRT_RestoreContext@PLT

    // Zero C return regs so N2CStub/ExecuteCangjieStub never return landing-pad PC
    movq    %rax, %r11
    xorq    %rax, %rax
    xorq    %rdx, %rdx
    xorps   %xmm0, %xmm0
    xorps   %xmm1, %xmm1

    ReloadAt 0, 8, rsp, rbx, r12, r13, r14, r15, rbp, rsp

    jmpq    *%r11
    EndFunc RestoreContextForEH

// =============================================================================
// 10. CJThread Syscall Wrappers (Syscall3, Syscall6)
// =============================================================================
    .ifndef .Ldarwin
    .p2align 4
    Func    Syscall3
    PushCfi rdi, rsi, rdx, rcx
    subq    $0x08, %rsp
    .cfi_adjust_cfa_offset 8

    callq   CJ_SyscallEnter@PLT

    addq    $0x08, %rsp
    .cfi_adjust_cfa_offset -8
    PopCfi  rdx, rsi, rdi, rax

    syscall

    PushCfi rax
    callq   CJ_SyscallExit@PLT
    PopCfi  rax
    cmpq    $-4095, %rax
    jae     .L_sys3_error
    retq
.L_sys3_error:
    negq    %rax
    PushCfi rax
    callq   __errno_location@PLT
    PopCfi  rdi
    movl    %edi, (%rax)
    movq    $-1, %rax
    retq
    EndFunc Syscall3

    .p2align 4
    Func    Syscall6
    movq    8(%rsp), %rax          // arg6

    PushCfi rdi, rsi, rdx, rcx, r8, r9, rax

    callq   CJ_SyscallEnter@PLT

    PopCfi  r9, r8, r10, rdx, rsi, rdi, rax

    syscall

    PushCfi rax
    callq   CJ_SyscallExit@PLT
    PopCfi  rax
    cmpq    $-4095, %rax
    jae     .L_sys6_error
    retq
.L_sys6_error:
    negq    %rax
    PushCfi rax
    callq   __errno_location@PLT
    PopCfi  rdi
    movl    %edi, (%rax)
    movq    $-1, %rax
    retq
    EndFunc Syscall6
    .endif

    EndAsm
"#, options(att_syntax))
