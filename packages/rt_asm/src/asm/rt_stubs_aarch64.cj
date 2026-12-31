// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Layer 0a (`rt_asm`) — Irreducible AArch64 Runtime Assembly Stubs (ELF and Mach-O).
// Zero C++ / zero C-header dependencies, AAPCS64 LP64 ABI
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

package rt_asm

@When[asm_os == "linux"]
globalAsm(".equ .Llinux, 1", options(att_syntax))

@When[asm_os == "android"]
globalAsm(".equ .Landroid, 1", options(att_syntax))

@When[asm_os == "ohos"]
globalAsm(".equ .Lohos, 1", options(att_syntax))

@When[asm_arch == "aarch64"]
globalAsm(#"
// Shared AArch64 Register-Save Layout (inlined from Common/Aarch64StubLayout.h)
// =============================================================================
    .equ .LSTUB_FRAME_BYTES, 0x310
    .equ .LSTUB_CALLEE_BASE, 0x20

// Register numbers directly determine the all-register and callee-save slots.
.irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29
    .equ .Lmrt_a64_all_x\n, 16 + 8 * \n
    .if \n >= 19 && \n <= 28
        .equ .Lmrt_a64_callee_x\n, .LSTUB_CALLEE_BASE + 8 * (\n - 19)
    .endif
    .endr
// Push and pop the frame record. cfi=0 leaves the restores to A64Cfi, which Mach-O omits.
.macro A64Enter size
    stp     x29, x30, [sp, #-\size]!
    .cfi_adjust_cfa_offset \size
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
.endm
.macro A64Leave size, cfi=1
    ldp     x29, x30, [sp], #\size
    .cfi_adjust_cfa_offset -\size
    .if \cfi
    .cfi_restore x29
    .cfi_restore x30
    .else
    A64Cfi restore x29
    A64Cfi restore x30
    .endif
.endm
.macro A64StpFp a, b, off
    stp     \a, \b, [x29, #\off]
    A64Cfi rel_offset \a, \off
    A64Cfi rel_offset \b, \off+8
.endm
.macro A64LdpFp a, b, off
    ldp     \a, \b, [x29, #\off]
    A64Cfi restore \a
    A64Cfi restore \b
.endm
.macro A64CalleeRegs op, off=.LSTUB_CALLEE_BASE
    A64Each \op, \off, 16, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28
.endm
.macro A64ArgQRegs op, off
    A64Each \op, \off, 32, q0, q1, q2, q3, q4, q5, q6, q7
.endm
// Keep the C and managed result registers across runtime calls.
.macro A64StashResult
    A64Mov x21, x0, x22, x1, x23, x2, x24, x3, x25, x8
.endm
.macro A64UnstashResult
    A64Mov x0, x21, x1, x22, x2, x23, x3, x24, x8, x25
.endm

    .equ .LC2N_STUB_FRAME_SIZE, (8 * 32)
    .equ .LC2N_CALLEE_SAVE_BASE, .LSTUB_CALLEE_BASE
    .equ .LC2N_ARGS_PAIR_OFFSET, (8 * 2)
    .equ .LC2N_SAFE_STATE_OFFSET, (8 * 2)

    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    .global C2NStubFrameSize
C2NStubFrameSize:
    .quad .LC2N_STUB_FRAME_SIZE
    .endif

    .text
    A64Entry CJ_MCC_C2NStub
    // x10 = cpStackSize, x9 = calleeAddr
    ldp     x9, x10, [sp]
    add     sp, sp, #.LC2N_ARGS_PAIR_OFFSET

    .cfi_startproc
    A64SignLr
    A64Enter .LC2N_STUB_FRAME_SIZE
    mov     x29, sp
    .cfi_def_cfa_register x29

    A64CalleeRegs A64StpCfi

    A64SignX9
    A64Stp  x8, x9, .LC2N_CALLEE_SAVE_BASE+0x50

    A64ArgQRegs A64StpQ, .LC2N_CALLEE_SAVE_BASE+0x60

    A64Label unwindPCForC2NStubStart
    A64StashArgs
    mov     x19, x10

    A64Call CJ_CJThreadStackGuardGet
    add     x0, x19, x0
    mov     x1, sp
    cmp     x1, x0
    ble     .L_c2n_stack_check_fail
.L_c2n_stack_ok:

    mov     x2, x28
    add     x28, sp, #.LC2N_STUB_FRAME_SIZE
    add     x19, x28, x19

    mov     x1, x29
    A64Adr x0, unwindPCForC2NStub
    A64Label unwindPCForC2NStub
    A64Call MRT_C2N_Enter
    str     x0, [sp, #.LC2N_SAFE_STATE_OFFSET]
    .ifdef .Lohos
    mov     x0, sp
    bl      MRT_UpdateStackTop
    str     x0, [sp, #.LC2N_SAFE_STATE_OFFSET+0x8]
    .endif

    ldp     x8, x9, [sp, #.LC2N_CALLEE_SAVE_BASE+0x50]
    A64AuthX9
    A64Cfi  restore x8
    A64Cfi  restore x9

    A64ArgQRegs A64Ldp, .LC2N_CALLEE_SAVE_BASE+0x60

    .ifdef .Lohos
    cbz     x0, .L_c2n_copy
    mov     sp, x0
    .endif

.L_c2n_copy:
    cmp     x19, x28
    ble     .L_c2n_copy_end
    ldp     x1, x2, [x19, #-16]!
    stp     x1, x2, [sp, #-16]!
    b       .L_c2n_copy
.L_c2n_copy_end:

    A64UnstashArgs
    blr     x9

    A64StashResult
    .ifdef .Ldarwin
    mov  sp, x29
    .cfi_def_cfa_register sp
    stp  d0, d1, [sp, #0x80]
    stp  d2, d3, [sp, #0x90]
    ldr  x0, [x29, #0x10]
    mov  x1, xzr
    .else
    stp     d0, d1, [x29, #.LC2N_CALLEE_SAVE_BASE+0x60]
    .cfi_rel_offset d0, .LC2N_CALLEE_SAVE_BASE+0x60
    .cfi_rel_offset d1, .LC2N_CALLEE_SAVE_BASE+0x68
    stp     d2, d3, [x29, #.LC2N_CALLEE_SAVE_BASE+0x70]
    .cfi_rel_offset d2, .LC2N_CALLEE_SAVE_BASE+0x70
    .cfi_rel_offset d3, .LC2N_CALLEE_SAVE_BASE+0x78

    mov     sp, x29
    .cfi_def_cfa_register sp
    ldp     x0, x1, [x29, #.LC2N_SAFE_STATE_OFFSET]
    .endif
    A64Call MRT_C2N_Leave
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    .global unwindPCForC2NStubExceptionReturn
unwindPCForC2NStubExceptionReturn:
    .endif
    str     x0, [sp, #.Lmrt_a64_callee_x28]

    A64UnstashResult

    A64Label unwindPCForC2NStubEnd
    .cfi_remember_state
    A64Ldp  d0, d1, .LC2N_CALLEE_SAVE_BASE+0x60
    A64Ldp  d2, d3, .LC2N_CALLEE_SAVE_BASE+0x70

.L_c2n_stack_restore:
    A64CalleeRegs A64LdpCfi

    A64Leave .LC2N_STUB_FRAME_SIZE
    A64AuthLr
    ret
    .cfi_restore_state
    A64Label unwindPCForC2NFailureStart
.L_c2n_stack_check_fail:
    mov     x0, sp
    mov     x1, x19
    A64Call MRT_C2N_TryGrowStack
    cbnz    x0, .L_c2n_stack_ok
    mov     w0, #0
    A64CallRt MCC_ThrowStackOverflowError
    cbnz    x0, .L_c2n_throw_sof
    A64Call MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_callee_x28]
    b       .L_c2n_stack_restore
.L_c2n_throw_sof:
    A64Regs ldp, sp, .LSTUB_CALLEE_BASE, 16, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28
    ldp     x29, x30, [sp], #.LC2N_STUB_FRAME_SIZE
    A64AuthLr
    A64Jump CJ_MCC_ThrowException
    A64Label unwindPCForC2NFailureEnd
    A64End CJ_MCC_C2NStub

// =============================================================================
// 2. N2CStub & Native-to-Managed Entry Stubs
// =============================================================================
    .ifdef .Ldarwin
    .equ .LN2C_STUB_FRAME_SIZE, (8 * 38)
    .equ .LN2C_CALLEE_SAVE_BASE, (8 * 10)
    .else
    .equ .LN2C_STUB_FRAME_SIZE, (8 * 40)
    .equ .LN2C_CALLEE_SAVE_BASE, (8 * 12)
    .endif
    .equ .LN2C_ARGS_PAIR_OFFSET, (8 * 2)
    .equ .LN2C_SAFE_STATE_OFFSET, (8 * 8)
    .equ .LN2C_TLD_OFFSET, (8 * 10)

    A64Entry CJ_MCC_N2CStub
.L_n2c_range_start:
    ldp     x9, x10, [sp]
    add     sp, sp, #.LN2C_ARGS_PAIR_OFFSET

    .cfi_startproc
    add     x30, x30, #2
    A64SignLr
    A64Enter .LN2C_STUB_FRAME_SIZE

    A64CalleeRegs A64StpCfi, .LN2C_CALLEE_SAVE_BASE

    A64SignX9
    A64Stp  x8, x9, .LN2C_CALLEE_SAVE_BASE+0x50

    A64ArgQRegs A64StpQ, .LN2C_CALLEE_SAVE_BASE+0x60

    A64StashArgs

    add     x28, sp, #.LN2C_STUB_FRAME_SIZE
    add     x19, x28, x10

    mov     x29, sp
    .cfi_def_cfa_register x29

    A64Call MRT_NewForeignCJThread
    str     x0, [sp, #.LN2C_SAFE_STATE_OFFSET+0x8]

    A64Call MRT_LeaveSaferegion
    str     x0, [sp, #.LN2C_SAFE_STATE_OFFSET]

    mov     x0, x29
    A64Call MRT_SaveTopManagedContextToN2CStub
    mov     x0, #0x0
    A64Call MRT_SetNativeStackPin
    A64Call MRT_GetThreadLocalData
    .ifndef .Ldarwin
    str     x0, [sp, #.LN2C_TLD_OFFSET]
    .ifdef .Lohos
    bl      CJ_GetUIThreadStackTop
    cbz     x0, .L_n2c_setstack_end
    str     x0, [sp, #.LN2C_TLD_OFFSET+0x8]
    mov     x0, sp
    bl      CJ_PushUIThreadStackTop
    ldr     x0, [sp, #.LN2C_TLD_OFFSET+0x8]
.L_n2c_setstack_end:
    .endif
    .endif

    ldp     x8, x9, [sp, #.LN2C_CALLEE_SAVE_BASE+0x50]
    A64AuthX9
    A64Cfi  restore x8
    A64Cfi  restore x9

    A64ArgQRegs A64Ldp, .LN2C_CALLEE_SAVE_BASE+0x60
    .ifdef .Ldarwin
    sub  x10, x19, x28
    .else
    .ifdef .Lohos
    mov     x1, x0
    ldr     x0, [sp, #.LN2C_TLD_OFFSET]
    cbz     x1, .L_n2c_copy
    mov     sp, x1
    .endif
    .endif

.L_n2c_copy:
    cmp     x19, x28
    ble     .L_n2c_copy_end
    ldp     x1, x2, [x19, #-16]!
    stp     x1, x2, [sp, #-16]!
    b       .L_n2c_copy
.L_n2c_copy_end:
    mov     x19, x10
    mov     x28, x0

    A64UnstashArgs
    blr     x9
    A64Label unwindPCForN2CStub
    .ifdef .Ldarwin
    adr  x16, .L_n2c_range_start
    cmp  x0, x16
    b.lo .L_n2c_ret_ok
    adr     x16, .L_n2c_range_end
    .else
    // EH resume may leave landing-pad PC in x0 (inside this stub). Null it so
    // C callers do not observe a code address as a return value.
    adrp    x16, .L_n2c_range_start
    add     x16, x16, :lo12:.L_n2c_range_start
    cmp     x0, x16
    b.lo    .L_n2c_ret_ok
    adrp    x16, .L_n2c_range_end
    add     x16, x16, :lo12:.L_n2c_range_end
    .endif
    cmp     x0, x16
    b.hs    .L_n2c_ret_ok
    mov     x0, xzr
    mov     x1, xzr
.L_n2c_ret_ok:

    A64StashResult
    stp     d0, d1, [x29, #.LN2C_CALLEE_SAVE_BASE+0x60]
    A64Cfi  rel_offset d0, .LN2C_CALLEE_SAVE_BASE+0x60
    A64Cfi  rel_offset d1, .LN2C_CALLEE_SAVE_BASE+0x68
    stp     d2, d3, [x29, #.LN2C_CALLEE_SAVE_BASE+0x70]
    .ifdef .Ldarwin
    mov  sp, x29
    .else
    .cfi_rel_offset d2, .LN2C_CALLEE_SAVE_BASE+0x70
    .cfi_rel_offset d3, .LN2C_CALLEE_SAVE_BASE+0x78

    .ifdef .Lohos
    bl      CJ_GetUIThreadStackTop
    cbz     x0, .L_n2c_restore_sp
    mov     sp, x0
    bl      CJ_PopUIThreadStackTop
    .cfi_def_cfa_register sp
    b       .L_n2c_restore_sp_end
    .endif
.L_n2c_restore_sp:
    mov     sp, x29
    .cfi_def_cfa_register sp
.L_n2c_restore_sp_end:
    .endif

    mov     x0, #0x1
    A64Call MRT_SetNativeStackPin

    mov     x0, x29
    A64Call MRT_RestoreTopManagedContextFromN2CStub
    ldr     x0, [x29, #.LN2C_SAFE_STATE_OFFSET+0x8]
    cbz     x0, .L_n2c_no_need_end
    A64Call MRT_EndForeignCJThread
    cmp     x0, #1
    beq     .L_n2c_none_enter
.L_n2c_no_need_end:
    ldr     x0, [x29, #.LN2C_SAFE_STATE_OFFSET]
    cbz     x0, .L_n2c_none_enter
    mov     x0, #0
    A64Call MRT_EnterSaferegion
.L_n2c_none_enter:

    A64UnstashResult

    A64Ldp  d0, d1, .LN2C_CALLEE_SAVE_BASE+0x60
    A64Ldp  d2, d3, .LN2C_CALLEE_SAVE_BASE+0x70

    mov     sp, x29
    .cfi_def_cfa_register sp

    A64CalleeRegs A64LdpCfi, .LN2C_CALLEE_SAVE_BASE

    A64Leave .LN2C_STUB_FRAME_SIZE
    A64AuthLr
    sub     x30, x30, #2
    ret
.L_n2c_range_end:
    A64End CJ_MCC_N2CStub

    A64Func ExecuteCangjieStub
    A64SignLr
    stp     x28, x30, [sp, #-16]!
    A64Cfi  adjust_cfa_offset 16
    A64Cfi  rel_offset x28, 0
    A64Cfi  rel_offset x30, 8
    mov     x28, x4
    mov     x8, x5
    blr     x3
    ldp     x28, x30, [sp], #16
    A64Cfi  adjust_cfa_offset -16
    A64Cfi  restore x28
    A64Cfi  restore x30
    A64AuthLr
    ret
    A64End ExecuteCangjieStub

    .ifndef .Ldarwin
    A64Func InitCJLibraryStub
    A64Enter 16
    mov     x29, sp
    mov     x9, x0
    mov     x10, #0
    stp     x9, x10, [sp, #-16]!
    A64Call CJ_MCC_N2CStub
    A64Leave 16
    ret
    A64End InitCJLibraryStub

    A64Func ResolveCycleRefStub
    A64Enter 16
    mov     x29, sp
    mov     x9, x0
    mov     x10, #0
    mov     x8, x3
    stp     x9, x10, [sp, #-16]!
    A64Call CJ_MCC_N2CStub
    A64Leave 16
    ret
    A64End ResolveCycleRefStub
    .endif

    .ifdef .Lohos
    A64Func CJ_MRT_ARKTS_CreateEngineStub
    A64Enter 16
    mov     x29, sp
    bl      CJ_MRT_ARKTS_CreateEngine
    mov     sp, x29
    A64Leave 16
    ret
    A64End  CJ_MRT_ARKTS_CreateEngineStub
    .endif

    .p2align 2
    .ifndef .Ldarwin
    .type ApplyCangjieMethodStub, %function
    .type ApplyCangjieMethodStubFloat32, %function
    .type ApplyCangjieMethodStubFloat64, %function
    .endif
    A64Raw ApplyCangjieMethodStub
    A64Raw ApplyCangjieMethodStubFloat32
    A64Raw ApplyCangjieMethodStubFloat64
    .cfi_startproc
    A64SignLr
    A64Enter .LN2C_STUB_FRAME_SIZE

    A64CalleeRegs A64Stp, .LN2C_CALLEE_SAVE_BASE

    A64Stp  x8, x9, .LN2C_CALLEE_SAVE_BASE+0x50

    A64ArgQRegs A64StpQ, .LN2C_CALLEE_SAVE_BASE+0x60

    mov     x29, sp
    .cfi_def_cfa_register x29

    mov     x20, x0                // args
    mov     x21, x1                // stackSize
    mov     x22, x2                // func
    mov     x23, x3                // threadData
    mov     x8,  x4                // sret

    add     x21, x21, #15
    and     x21, x21, #-16
    add     x0, x20, #128            // (8 + 8) * 8
    add     x1, x0, x21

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

    A64StashResult
    stp     d0, d1, [x29, #.LN2C_CALLEE_SAVE_BASE+0x60]
    A64Cfi  rel_offset d0, .LN2C_CALLEE_SAVE_BASE+0x60
    A64Cfi  rel_offset d1, .LN2C_CALLEE_SAVE_BASE+0x68
    stp     d2, d3, [x29, #.LN2C_CALLEE_SAVE_BASE+0x70]
    A64Cfi  rel_offset d2, .LN2C_CALLEE_SAVE_BASE+0x70
    A64Cfi  rel_offset d3, .LN2C_CALLEE_SAVE_BASE+0x78

    A64UnstashResult

    ldp     d0, d1, [x29, #.LN2C_CALLEE_SAVE_BASE+0x60]
    A64Cfi  restore d0
    A64Cfi  restore d1
    ldp     d2, d3, [x29, #.LN2C_CALLEE_SAVE_BASE+0x70]
    A64Cfi  restore d2
    A64Cfi  restore d3

    mov     sp, x29
    .cfi_def_cfa_register sp

    A64CalleeRegs A64Ldp, .LN2C_CALLEE_SAVE_BASE

    A64Leave .LN2C_STUB_FRAME_SIZE, 0
    A64AuthLr
    ret
    .cfi_endproc
    A64Size ApplyCangjieMethodStub

// =============================================================================
// 3. I2NStub (CJ_MCC_I2NStub, CJ_MCC_I2NStubEnd)
// =============================================================================
    .equ .LI2N_STUB_FRAME_SIZE, (8 * 26)
    .equ .LI2N_SAFE_STATE_OFFSET, 0xC0

    A64Func CJ_MCC_I2NStub
    A64SignLr
    A64Enter .LI2N_STUB_FRAME_SIZE
    mov     x29, sp
    .cfi_def_cfa_register x29

    str     x28, [sp, #0x10]
    .cfi_rel_offset x28, 0x10

    str     x4, [sp, #0x18]
    stp     x0, x1, [sp, #0x20]
    stp     x2, x3, [sp, #0x30]

    A64Regs stp, sp, 0x40, 32, q0, q1, q2, q3, q4, q5, q6, q7

    mov     x28, x5

    mov     x1, x29
    adr     x0, .L_i2n_unwind_pc
.L_i2n_unwind_pc:
    mov     x2, x28
    A64Call MRT_SaveC2NContext

    mov     x0, #0
    A64Call MRT_EnterSaferegion
    and     x0, x0, #0xff
    str     x0, [sp, #.LI2N_SAFE_STATE_OFFSET]

    ldp     x0, x1, [sp, #0x20]
    ldp     x2, x3, [sp, #0x30]
    A64Regs ldp, sp, 0x40, 32, q0, q1, q2, q3, q4, q5, q6, q7

    ldr     x9, [sp, #0x18]
    blr     x9

    stp     x0, x1, [sp, #0x20]
    stp     x2, x3, [sp, #0x30]
    str     x8, [sp, #0x18]
    stp     d0, d1, [sp, #0x40]
    stp     d2, d3, [sp, #0x50]

    ldr     x9, [sp, #.LI2N_SAFE_STATE_OFFSET]
    cbz     x9, .L_i2n_no_leave
    A64Call MRT_LeaveNative
.L_i2n_no_leave:

    A64Call MRT_GetThreadLocalData
    A64Call MRT_DeleteC2NContext

    mov     x0, #0
    A64Call MRT_ThrowPendingException

    ldp     x0, x1, [sp, #0x20]
    ldp     x2, x3, [sp, #0x30]
    ldr     x8, [sp, #0x18]
    ldp     d0, d1, [sp, #0x40]
    ldp     d2, d3, [sp, #0x50]

    ldr     x28, [sp, #0x10]
    .cfi_restore x28
    A64Leave .LI2N_STUB_FRAME_SIZE
    A64AuthLr
    ret
    A64End CJ_MCC_I2NStub

    A64Entry CJ_MCC_I2NStubEnd, 0
    nop
    A64Size CJ_MCC_I2NStubEnd

    .ifdef .Ldarwin
    A64Func __cj_personality_v0$, 4
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
    A64End __cj_personality_v0$

    .p2align 4
    .globl l___cj_personality_v0$
l___cj_personality_v0$:
    .cfi_startproc
    stp x29, x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x29, -16
    .cfi_offset x30, -8
    mov x29, sp
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
    .cfi_endproc
    .endif

// =============================================================================
// 4. CalleeSavedStub & LocalRegionStub (C2R range)
// =============================================================================
    .equ .LC2R_STUB_FRAME_SIZE, (8 * 14)
    .equ .LC2R_CALLEE_SAVE_BASE, .LSTUB_CALLEE_BASE

    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    .global CalleeSavedStubFrameSize
CalleeSavedStubFrameSize:
    .quad .LC2R_STUB_FRAME_SIZE
    .endif
// region=1 passes the caller frame, ext=1 names a public callee instead of a bound MCC_* one.
.macro C2RStub pub, target, allocation=0, throwRet=0, ext=0, region=0
    A64Func \pub
    A64SignLr
    A64Enter .LC2R_STUB_FRAME_SIZE
    mov     x29, sp
    A64Cfi  def_cfa_register sp
    A64CalleeRegs A64Stp
    .if \region
    ldr     x0, [x29]
    .endif
    A64CallRt \target, \ext
    .if \region
    A64Call MRT_GetThreadLocalData
    mov     x28, x0
    .else
    .ifdef .Llinux
    adrp    x9, :gottprel:cj_carrier_tls_slot
    ldr     x9, [x9, #:gottprel_lo12:cj_carrier_tls_slot]
    mrs     x28, tpidr_el0
    ldr     x28, [x28, x9]
    .else
    str     x0, [sp, #.Lmrt_a64_callee_x28]
    A64Call MRT_GetThreadLocalData
    mov     x28, x0
    .ifndef .Ldarwin
    ldr     x0, [sp, #.Lmrt_a64_callee_x28]
    .cfi_restore x0
    .endif
    .endif
    .endif
    A64Ldp  x19, x20, .Lmrt_a64_callee_x19
    A64Ldp  x21, x22, .Lmrt_a64_callee_x21
    A64Ldp  x23, x24, .Lmrt_a64_callee_x23
    A64Ldp  x25, x26, .Lmrt_a64_callee_x25
    ldr     x27, [sp, #.Lmrt_a64_callee_x27]
    A64Cfi  restore x27
    .ifdef .Ldarwin
    .if \region == 0
    ldr     x0, [sp, #.Lmrt_a64_callee_x28]
    .endif
    .endif
    A64Leave .LC2R_STUB_FRAME_SIZE, 0
    A64AuthLr
    .ifdef .Ldirect_throw
    .if \allocation
    cbnz    x0, 9f
    stp     x29, x30, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    A64Call _CN5rt_eh19ehAllocationFailureHv
    ldp     x29, x30, [sp], #16
    .cfi_adjust_cfa_offset -16
    A64Jump CJ_MCC_ThrowException
9:
    .endif
    .if \throwRet
    cbz     x0, 9f
    A64Jump CJ_MCC_ThrowException
9:
    .endif
    .endif
    ret
    A64End  \pub
.endm

.macro A64EnterAllRegs
    sub     sp, sp, #.LSTUB_FRAME_BYTES
    .cfi_adjust_cfa_offset .LSTUB_FRAME_BYTES
    stp     x29, x30, [sp]
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    .cfi_def_cfa_register x29
    A64XRegs A64Stp
    A64Stp  x18, x19, 0xa0
    A64HighRegs A64Stp
    A64Stp  x28, x29, 0xf0
    mrs     x30, nzcv
    str     x30, [sp, #0x100]
    A64QRegs stp
.endm

// Darwin reloads nzcv first and leaves the platform-reserved x18 alone.
.macro C2RStubs allocation, names:vararg
    .irp name, \names
    C2RStub CJ_MCC_\name, MCC_\name, \allocation
    .endr
.endm
.macro A64AllRegsRestore
    A64QRegs ldp
    .ifdef .Ldarwin
    ldr     x30, [sp, #0x100]
    msr     nzcv, x30
    A64XRegs A64Ldp
    ldr     x19, [sp, #0xa8]
    A64HighRegs A64Ldp
    ldr     x28, [sp, #0xf0]
    .else
    A64XRegs A64Ldp
    A64Ldp  x18, x19, 0xa0
    A64HighRegs A64Ldp
    A64Ldp  x28, x29, 0xf0
    ldr     x30, [sp, #0x100]
    msr     nzcv, x30
    .endif
    ldp     x29, x30, [sp]
    .cfi_restore x29
    .cfi_restore x30
.endm

    A64Raw unwindPCForC2RStubStart
    C2RStubs 0, PackageInitBegin, PackageInitComplete, PackageInitFail, PackageInitAbort
    C2RStubs 1, NewObject, NewWeakRefObject, NewObjArray, NewArray, NewArray8, NewArray16, NewArray32
    C2RStubs 1, NewArray64
    C2RStub CJ_MCC_InvokeGC, MCC_InvokeGCImpl
    C2RStubs 0, ReferenceInvokeFinalize, ReferenceWaitPending, OnFinalizerCreated
    C2RStub CJ_MCC_FillInStackTrace, MCC_FillInStackTraceImpl
    A64Alias CJ_MCC_FillInStackTraceImpl, CJ_MCC_FillInStackTrace
    C2RStub CJ_MCC_StringDedupCanonical, MCC_StringDedupCanonicalImpl
    A64Alias CJ_MCC_StringDedupCanonicalImpl, CJ_MCC_StringDedupCanonical
    C2RStub CJ_MCC_DecodeStackTrace, MCC_DecodeStackTraceImpl
    C2RStub CJ_MCC_GetAllThreadSnapshot, MCC_GetAllThreadSnapshotImpl
    C2RStub CJ_MCC_GetCurrentThreadSnapshot, MCC_GetCurrentThreadSnapshotImpl
    C2RStub CJ_SchedulePreemptCheckStub, CJ_SchedulePreemptCheck, ext=1
    C2RStub CJ_MCC_AcquireRawData, MCC_AcquireRawData
    C2RStub CJ_MCC_FutureWait, MRT_FutureWait, ext=1
    C2RStubs 0, MutexLock, MutexLockSlowPath, MonitorWait, MultiConditionMonitorWait
    C2RStub CJ_MRT_Sleep, MRT_Sleep, ext=1
    C2RStub CJ_MRT_ThreadWait, MRT_ThreadWait, ext=1
    C2RStub CJ_MRT_ThreadResumeAndWait, MRT_ThreadResumeAndWait, ext=1
    C2RStub CJ_MRT_ThreadReady, MRT_ThreadReady, ext=1
    C2RStub CJ_MCC_NewPinnedObject, MCC_NewPinnedObject, 1
    C2RStubs 0, NewCJThread, NewCJThreadNoReturn, ApplyCJInstanceMethod, ApplyCJStaticMethod
    C2RStubs 0, ApplyCJGenericInstanceMethod, ApplyCJGenericStaticMethod, GetMethodAnnotations
    C2RStubs 0, GetInstanceFieldAnnotations, GetStaticFieldAnnotations, GetParameterAnnotations
    C2RStubs 0, GetTypeInfoAnnotations, GetInstanceFieldValue, GetStaticFieldValue
    C2RStub CJ_MCC_NewArrayGeneric, MCC_NewArrayGeneric, 1
    C2RStub CJ_MCC_DumpCJHeapData, MCC_DumpCJHeapData
    C2RStub CJ_MCC_NewAndInitEnumTupleObject, MCC_NewAndInitEnumTupleObject, 1
    C2RStub CJ_MCC_GetAssociatedValues, MCC_GetAssociatedValues
    .ifndef .Ldarwin
    .ifndef .Ldirect_throw
    C2RStub CJ_MCC_ThrowException, MCC_ThrowException
    .endif
    C2RStub CJ_MCC_ThrowStackOverflowError, MCC_ThrowStackOverflowError, 0 1
    .endif
    C2RStub CJ_MCC_StartLocalRegion, MCC_StartLocalRegion, region=1
    C2RStub CJ_MCC_EndLocalRegion, MCC_EndLocalRegion, region=1
    C2RStubs 0, NewLocalObject, NewLocalFinalizer, NewLocalArray, NewLocalObjArray, NewLocalArray8
    C2RStubs 0, NewLocalArray16, NewLocalArray32, NewLocalArray64, NewLocalGenericObject
    C2RStubs 0, NewLocalGenericArray, NewLocalWeakRefObject, AddLocalFinalizer, RemoveLocalFinalizer
    .ifdef .Ldarwin
    C2RStub CJ_MCC_ThrowStackOverflowError, MCC_ThrowStackOverflowError, 0, 1
    .endif
    C2RStubs 0, LoadPackage, GetSubPackages, StartCpuProfiling, StopCpuProfiling, SetReferenceMethods
    C2RStub CJ_MRT_PreInitializePackage, MRT_PreInitializePackage, ext=1
    A64Raw unwindPCForC2RStubEnd

.macro A64SafepointStub name, handler, pc
    A64Func \name
    A64SignLr
    A64EnterAllRegs
    A64Label \pc\()HandlerStubStart
    mov     x1, x29
    mov     x2, #3
    A64Adr x0, \pc\()HandlerStub
    mov     x3, x28
    A64Call MRT_UpdateUwContext
    mov     x0, x28
    A64Call \handler
    A64Label \pc\()HandlerStub
    A64Call MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    A64Call MRT_DeleteC2NContext
    A64Label \pc\()HandlerStubEnd
    A64AllRegsRestore
    add     sp, sp, #.LSTUB_FRAME_BYTES
    .cfi_adjust_cfa_offset -.LSTUB_FRAME_BYTES
    A64AuthLr
    ret
    A64Label \pc\()StubEnd
    A64End \name
.endm

    A64SafepointStub CJ_MCC_HandleSafepoint, HandleSafepoint, unwindPCForSafepoint
    A64SafepointStub CJ_MCC_HandleReturnSafepoint, HandleReturnSafepoint, unwindPCForReturnSafepoint

// =============================================================================
// 6. StackGrowStub (CJ_MCC_StackGrowStub)
// =============================================================================
    A64Func CJ_MCC_StackGrowStub
    .cfi_return_column x30
    A64EnterAllRegs

    A64Label unwindPCForStackGrowStubStart
    mov     x1, x29
    mov     x2, #1
    A64Adr x0, unwindPCForStackGrowStub
    mov     x3, x28
    A64Call MRT_UpdateUwContext

    mov     x0, x29
    ldur    x1, [sp, #.Lmrt_a64_all_x9] // adjustedSize passed in x9
    ldr     x2, [sp, #0x8]              // return address
    A64Call MRT_StackGrow
    A64Label unwindPCForStackGrowStub
    cmn     x0, #1
    b.eq    .Lstack_grow_overflow

    add     x29, x29, x0
    add     sp, sp, x0
    A64Call MRT_FreeOldStack

    A64Call MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    A64Call MRT_DeleteC2NContext

    A64Label unwindPCForStackGrowStubEnd
    A64AllRegsRestore
    add     sp, sp, #.LSTUB_FRAME_BYTES
    .cfi_adjust_cfa_offset -.LSTUB_FRAME_BYTES
    ret

.Lstack_grow_overflow:
    .ifdef .Ldarwin
    A64Call rtCarrierTls
    str  x0, [sp, #0xf0]
    A64Call rtDeleteC2N
    .else
    A64Call MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    A64Call MRT_DeleteC2NContext
    .endif
    A64Call _CN5rt_eh25ehTakeStackOverflowObjectHv
    str     x0, [sp, #.Lmrt_a64_all_x0]
    A64AllRegsRestore
    add     sp, sp, #.LSTUB_FRAME_BYTES
    .ifdef .Ldarwin
    .cfi_adjust_cfa_offset -0x310
    .endif
    A64Jump CJ_MCC_ThrowException
    A64End CJ_MCC_StackGrowStub

// =============================================================================
// 7. ExclusiveScope (CJ_MCC_ExclusiveScope, ExecuteExclusiveCangjieStub)
// =============================================================================
    .equ .LEXC_STUB_FRAME_SIZE, (16 * 16)

    A64Func CJ_MCC_ExclusiveScope
    A64SignLr
    A64Enter .LEXC_STUB_FRAME_SIZE
    mov     x29, sp
    .cfi_def_cfa_register x29

    A64CalleeRegs A64StpFp
    A64Regs stp, x29, 0x70, 16, d8, d9, d10, d11, d12, d13, d14, d15

    A64Label unwindPCForExclusiveStubStart
    mov     x19, x0                // executeClosure
    mov     x20, x1                // closurePtr

    A64Call CJ_CJThreadGetHandle
    cbz     x0, .Lexc_direct
    str     x0, [x29, #0xe8]       // oldCJThread
    ldr     x1, [x0, #LCJT_OFF_THREAD]
    cbz     x1, .Lexc_direct
    str     x1, [x29, #0xf0]       // thread

    ldr     x2, [x1, #LTHR_OFF_PROCESSOR]
    str     x2, [x29, #0xf8]       // oldProcessor

    mov     x0, x19
    mov     x1, x20
    mov     x2, xzr
    A64CallRt MCC_NewExclusiveCJThread
    cbz     x0, .Lexc_direct
    str     x0, [x29, #0xe0]       // newCJThread

    A64Label unwindPCForExclusiveStub
    A64Adr x0, unwindPCForExclusiveStub
    mov     x1, x29
    mov     x2, x28
    A64Call MRT_SaveC2NContext

    mov     x0, #0
    A64Call MRT_EnterSaferegion
    str     x0, [x29, #0xc0]       // enterSafe
    mov     x0, sp
    str     x0, [x29, #0xc8]       // saved sp

    ldr     x22, [x29, #0xe8]
    ldr     x23, [x29, #0xf0]
    add     x26, x22, #LCJT_OFF_CONTEXT
    A64Regs stp, x26, LA64_CTX_X18, 16, x18, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29
    adr     x0, .Lexc_return_point
    stp     x30, x0, [x26, #LA64_CTX_X30_LR]
    mov     x0, sp
    str     x0, [x26, #LA64_CTX_SP]
    A64Regs stp, x26, LA64_CTX_D8, 16, d8, d9, d10, d11, d12, d13, d14, d15
    mrs     x0, fpcr
    str     w0, [x26, #LA64_CTX_FPCR]

    ldr     x0, [x29, #0xe8]
    A64Call IsExclusiveCJThread
    .ifdef .Ldarwin
    cbnz    w0, .Lexc_skip_switch
    .else
    cbnz    x0, .Lexc_skip_switch
    .endif
    mov     x0, x23
    A64Call ExclusiveGetThreadContext
    cbz     x0, .Lexc_skip_switch
    mov     x27, x0
    ldr     x0, [x27, #LA64_CTX_SP]
    cbz     x0, .Lexc_skip_switch
    .ifdef .Ldarwin
    tst     x0, x0
    bmi     .Lexc_skip_switch
    cmp     x0, #0x1000
    b.lo    .Lexc_skip_switch
    .endif
    mov     sp, x0
    ldr     w0, [x27, #LA64_CTX_FPCR]
    msr     fpcr, x0

    sub     sp, sp, #128
    mov     x0, sp
    bic     x0, x0, #0xF
    mov     sp, x0
.Lexc_skip_switch:
    ldr     x0, [x29, #0xf0]
    ldr     x1, [x29, #0xe0]
    A64Call ExclusiveExecutor
    ldr     x0, [x29, #0xc8]
    mov     sp, x0

    ldr     x0, [x29, #0xe8]
    ldr     x1, [x29, #0xf0]
    ldr     x2, [x29, #0xe0]
    ldr     x3, [x29, #0xf8]
    A64Call ExclusiveRestore
.Lexc_return_point:
    ldr     x0, [x29, #0xc8]
    mov     sp, x0
    ldr     x0, [x29, #0xc0]
    cbz     x0, .Lexc_skip_leave
    A64Call MRT_LeaveNative
    A64Call MRT_GetThreadLocalData
    mov     x19, x0
    b       .Lexc_do_delete
.Lexc_skip_leave:
    mov     x19, x28
.Lexc_do_delete:
    mov     x0, x19
    A64Call MRT_DeleteC2NContext
    b       .Lexc_return_zero
.Lexc_direct:
// Standalone carrier: AArch64 passes (closureObj, 0, executeClosure, tls, sret).
    A64Call MRT_GetThreadLocalData
    cbz     x0, .Lexc_cleanup
    mov     x3, x0
    mov     x0, x20
    mov     x1, xzr
    mov     x2, x19
    add     x4, x29, #0xc0         // sret slot points to 16-byte Unit scratch
    add     x9, x29, #0xb0
    str     x9, [x4]
    A64Call ExecuteExclusiveCangjieStub
.Lexc_return_zero:
    mov     x0, xzr
    A64Label unwindPCForExclusiveStubEnd
.Lexc_cleanup:
    A64Regs ldp, x29, 0x70, 16, d8, d9, d10, d11, d12, d13, d14, d15
    A64CalleeRegs A64LdpFp

    A64Leave .LEXC_STUB_FRAME_SIZE, 0
    A64AuthLr
    ret
    A64End CJ_MCC_ExclusiveScope

    A64Func ExecuteExclusiveCangjieStub
    A64SignLr
    A64Enter 112
    mov     x29, sp
    .cfi_def_cfa_register x29

    A64Stp  x19, x20, 0x48
    str     x21, [sp, #0x58]
    A64Cfi  rel_offset x21, 0x58
    A64Stp  x27, x28, 0x60

    str     x0, [sp, #0x30]
    str     x2, [sp, #0x38]
    str     x4, [sp, #0x40]

    mov     x28, x3
    mov     x0, x29
    A64Call MRT_SaveTopManagedContextToN2CStub

    ldr     x19, [sp, #0x30]
    ldr     x20, [sp, #0x38]
    ldr     x21, [sp, #0x40]

    mov     x8, x21
    mov     x0, x21
    mov     x1, x19
    ldr     x9, [x20, #8]
    blr     x9

    A64Label unwindPCForExclusiveStubFull
    mov     x19, x0
    mov     x0, x29
    A64Call MRT_RestoreTopManagedContextFromN2CStub
    mov     x0, x19

    A64Ldp  x19, x20, 0x48
    ldr     x21, [sp, #0x58]
    A64Cfi  restore x21
    A64Ldp  x27, x28, 0x60

    A64Leave 112, 0
    A64AuthLr
    ret
    A64End ExecuteExclusiveCangjieStub

// =============================================================================
// 8. RestoreContextForEH (EH Unwind Transfer)
// =============================================================================
    .equ .LEH_CONTEXT_SIZE, (8 * 28)

    A64Func RestoreContextForEH
    mov     x1, sp
    sub     sp, sp, #.LEH_CONTEXT_SIZE
    stp     x29, x1, [sp, #208]
    .cfi_def_cfa sp, 224
    .cfi_offset x30, -8
    A64Call MRT_GetTopManagedPC
    ldr     x1, [sp, #216]
    str     x0, [sp, #216]

    A64Regs stp, sp, 0, 16, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30
    A64Regs stp, sp, 96, 16, d8, d9, d10, d11, d12, d13, d14, d15
    str     x1,       [sp, #160]

    mov     x0, sp
    A64Call MRT_RestoreContext
    mov     x9, x0

    A64Regs ldp, sp, 0, 16, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30
    A64Regs ldp, sp, 96, 16, d8, d9, d10, d11, d12, d13, d14, d15
    ldr     x1,       [sp, #160]
    mov     sp, x1

    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    mov     x16, sp
    mov     x17, x9
    autia1716
    mov     x9, x17
    .endif
    A64Mov x0, xzr, x1, xzr, x2, xzr, x3, xzr, x8, xzr
    fmov    d0, xzr
    fmov    d1, xzr
    br      x9
    A64End RestoreContextForEH

    .ifdef .Ldarwin
    A64Func CJ_MCC_ThrowException
    mov  x2, sp
    sub  sp, sp, #192
    .cfi_adjust_cfa_offset 192
    stp  x30, x2, [sp]
    .cfi_offset x30, -192
    str  x29, [sp, #16]
    A64Regs stp, sp, 24, 16, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28
    A64Regs stp, sp, 120, 16, d8, d9, d10, d11, d12, d13, d14, d15
    mov  x1, sp
    A64Call _CN5rt_eh17ehPrepareTransferHmm
    cbz  x0, .Ldarwin_a64_throw_abort
    ldp  x2, x29, [sp, #8]
    A64Regs ldp, sp, 24, 16, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28
    A64Regs ldp, sp, 120, 16, d8, d9, d10, d11, d12, d13, d14, d15
    mov  sp, x2
    br   x0
.Ldarwin_a64_throw_abort:
    brk #1
    A64End CJ_MCC_ThrowException
    .endif

    .ifndef .Ldarwin
// =============================================================================
// 9. CJThread Syscall Wrappers (Syscall3, Syscall6)
// =============================================================================
.macro A64Push a, b
    stp     \a, \b, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
.endm
.macro A64Pop a, b
    ldp     \a, \b, [sp], #16
    .cfi_adjust_cfa_offset -16
.endm
// Issue the syscall, report completion and turn a kernel error into errno and -1.
.macro A64SyscallEnd n
    svc     #0
    str     x0, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    A64Call CJ_SyscallExit
    ldr     x0, [sp], #16
    .cfi_adjust_cfa_offset -16
    cmn     x0, #4095
    bcc     .L_sys\n\()_finish
    neg     x0, x0
    str     x0, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    .ifdef .Landroid
    bl      __errno
    .else
    bl      __errno_location
    .endif
    ldr     x1, [sp], #16
    .cfi_adjust_cfa_offset -16
    str     w1, [x0]
    mov     x0, #-1
.L_sys\n\()_finish:
    A64Leave 16
    ret
    A64End Syscall\n
.endm

    A64Func Syscall3
    uxtw    x8, w0
    A64Enter 16
    A64Push x8, x1
    A64Push x2, x3

    A64Call CJ_SyscallEnter

    A64Pop x1, x2
    A64Pop x8, x0
    A64SyscallEnd 3

    A64Func Syscall6
    uxtw    x8, w0
    A64Enter 16
    A64Push x8, x1
    A64Push x2, x3
    A64Push x4, x5
    str     x6, [sp, #-16]!
    .cfi_adjust_cfa_offset 16

    A64Call CJ_SyscallEnter

    ldr     x5, [sp], #16
    .cfi_adjust_cfa_offset -16
    A64Pop x3, x4
    A64Pop x1, x2
    A64Pop x8, x0

    A64SyscallEnd 6

    .section .note.GNU-stack,"",@progbits
    .endif
"#, options(att_syntax))
