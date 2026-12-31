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

// =============================================================================
// 1. C2NStub (CJ_MCC_C2NStub)
// =============================================================================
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
    stp     x29, x30, [sp, #-.LC2N_STUB_FRAME_SIZE]!
    .cfi_adjust_cfa_offset .LC2N_STUB_FRAME_SIZE
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    .cfi_def_cfa_register x29

    A64StpCfi x19, x20, .Lmrt_a64_callee_x19
    A64StpCfi x21, x22, .Lmrt_a64_callee_x21
    A64StpCfi x23, x24, .Lmrt_a64_callee_x23
    A64StpCfi x25, x26, .Lmrt_a64_callee_x25
    A64StpCfi x27, x28, .Lmrt_a64_callee_x27

    A64SignX9
    A64Stp  x8, x9, .LC2N_CALLEE_SAVE_BASE+0x50

    A64StpQ q0, q1, .LC2N_CALLEE_SAVE_BASE+0x60
    A64StpQ q2, q3, .LC2N_CALLEE_SAVE_BASE+0x80
    A64StpQ q4, q5, .LC2N_CALLEE_SAVE_BASE+0xa0
    A64StpQ q6, q7, .LC2N_CALLEE_SAVE_BASE+0xc0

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

    A64Ldp  q0, q1, .LC2N_CALLEE_SAVE_BASE+0x60
    A64Ldp  q2, q3, .LC2N_CALLEE_SAVE_BASE+0x80
    A64Ldp  q4, q5, .LC2N_CALLEE_SAVE_BASE+0xa0
    A64Ldp  q6, q7, .LC2N_CALLEE_SAVE_BASE+0xc0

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

    mov     x21, x0
    mov     x22, x1
    mov     x23, x2
    mov     x24, x3
    mov     x25, x8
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

    mov     x0, x21
    mov     x1, x22
    mov     x2, x23
    mov     x3, x24
    mov     x8, x25

    A64Label unwindPCForC2NStubEnd
    .cfi_remember_state
    A64Ldp  d0, d1, .LC2N_CALLEE_SAVE_BASE+0x60
    A64Ldp  d2, d3, .LC2N_CALLEE_SAVE_BASE+0x70

.L_c2n_stack_restore:
    A64LdpCfi x19, x20, .Lmrt_a64_callee_x19
    A64LdpCfi x21, x22, .Lmrt_a64_callee_x21
    A64LdpCfi x23, x24, .Lmrt_a64_callee_x23
    A64LdpCfi x25, x26, .Lmrt_a64_callee_x25
    A64LdpCfi x27, x28, .Lmrt_a64_callee_x27

    ldp     x29, x30, [sp], #.LC2N_STUB_FRAME_SIZE
    .cfi_adjust_cfa_offset -.LC2N_STUB_FRAME_SIZE
    .cfi_restore x29
    .cfi_restore x30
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
    ldp     x19, x20, [sp, #.Lmrt_a64_callee_x19]
    ldp     x21, x22, [sp, #.Lmrt_a64_callee_x21]
    ldp     x23, x24, [sp, #.Lmrt_a64_callee_x23]
    ldp     x25, x26, [sp, #.Lmrt_a64_callee_x25]
    ldp     x27, x28, [sp, #.Lmrt_a64_callee_x27]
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
    stp     x29, x30, [sp, #-.LN2C_STUB_FRAME_SIZE]!
    .cfi_adjust_cfa_offset .LN2C_STUB_FRAME_SIZE
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8

    A64StpCfi x19, x20, .LN2C_CALLEE_SAVE_BASE
    A64StpCfi x21, x22, .LN2C_CALLEE_SAVE_BASE+0x10
    A64StpCfi x23, x24, .LN2C_CALLEE_SAVE_BASE+0x20
    A64StpCfi x25, x26, .LN2C_CALLEE_SAVE_BASE+0x30
    A64StpCfi x27, x28, .LN2C_CALLEE_SAVE_BASE+0x40

    A64SignX9
    A64Stp  x8, x9, .LN2C_CALLEE_SAVE_BASE+0x50

    A64StpQ q0, q1, .LN2C_CALLEE_SAVE_BASE+0x60
    A64StpQ q2, q3, .LN2C_CALLEE_SAVE_BASE+0x80
    A64StpQ q4, q5, .LN2C_CALLEE_SAVE_BASE+0xa0
    A64StpQ q6, q7, .LN2C_CALLEE_SAVE_BASE+0xc0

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

    A64Ldp  q0, q1, .LN2C_CALLEE_SAVE_BASE+0x60
    A64Ldp  q2, q3, .LN2C_CALLEE_SAVE_BASE+0x80
    A64Ldp  q4, q5, .LN2C_CALLEE_SAVE_BASE+0xa0
    A64Ldp  q6, q7, .LN2C_CALLEE_SAVE_BASE+0xc0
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
    adr  x16, .Ln2c_range_end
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

    mov     x21, x0
    mov     x22, x1
    mov     x23, x2
    mov     x24, x3
    mov     x25, x8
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
    .ifdef .Ldarwin
    cbz  x0, .L_n2c_no_need_end
    .else
    cmp     x0, #0
    beq     .L_n2c_no_need_end
    .endif
    A64Call MRT_EndForeignCJThread
    cmp     x0, #1
    beq     .L_n2c_none_enter
.L_n2c_no_need_end:
    ldr     x0, [x29, #.LN2C_SAFE_STATE_OFFSET]
    .ifdef .Ldarwin
    cbz  x0, .L_n2c_none_enter
    .else
    cmp     x0, #0
    beq     .L_n2c_none_enter
    .endif
    mov     x0, #0
    A64Call MRT_EnterSaferegion
.L_n2c_none_enter:

    mov     x0, x21
    mov     x1, x22
    mov     x2, x23
    mov     x3, x24
    mov     x8, x25

    A64Ldp  d0, d1, .LN2C_CALLEE_SAVE_BASE+0x60
    A64Ldp  d2, d3, .LN2C_CALLEE_SAVE_BASE+0x70

    mov     sp, x29
    .cfi_def_cfa_register sp

    A64LdpCfi x19, x20, .LN2C_CALLEE_SAVE_BASE
    A64LdpCfi x21, x22, .LN2C_CALLEE_SAVE_BASE+0x10
    A64LdpCfi x23, x24, .LN2C_CALLEE_SAVE_BASE+0x20
    A64LdpCfi x25, x26, .LN2C_CALLEE_SAVE_BASE+0x30
    A64LdpCfi x27, x28, .LN2C_CALLEE_SAVE_BASE+0x40

    ldp     x29, x30, [sp], #.LN2C_STUB_FRAME_SIZE
    .cfi_adjust_cfa_offset -.LN2C_STUB_FRAME_SIZE
    .cfi_restore x29
    .cfi_restore x30
    A64AuthLr
    sub     x30, x30, #2
    ret
    .ifdef .Ldarwin
.Ln2c_range_end:
    .endif
    A64End CJ_MCC_N2CStub

    .ifdef .Ldarwin
    A64Func ExecuteCangjieStub
    .else
    .p2align 2
    .global ExecuteCangjieStub
    .type   ExecuteCangjieStub, %function
.L_n2c_range_end:
ExecuteCangjieStub:
    .cfi_startproc
    A64SignLr
    .endif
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
    .ifdef .Ldarwin
    A64End ExecuteCangjieStub
    .else
    .cfi_endproc
    A64Size ExecuteCangjieStub
    .endif

    .ifndef .Ldarwin
    A64Func InitCJLibraryStub
    stp     x29, x30, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    mov     x9, x0
    mov     x10, #0
    stp     x9, x10, [sp, #-16]!
    A64Call CJ_MCC_N2CStub
    ldp     x29, x30, [sp], #16
    .cfi_adjust_cfa_offset -16
    .cfi_restore x29
    .cfi_restore x30
    ret
    A64End InitCJLibraryStub

    A64Func ResolveCycleRefStub
    stp     x29, x30, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    mov     x9, x0
    mov     x10, #0
    mov     x8, x3
    stp     x9, x10, [sp, #-16]!
    A64Call CJ_MCC_N2CStub
    ldp     x29, x30, [sp], #16
    .cfi_adjust_cfa_offset -16
    .cfi_restore x29
    .cfi_restore x30
    ret
    A64End ResolveCycleRefStub
    .endif

    .ifdef .Lohos
    .p2align 2
    .global CJ_MRT_ARKTS_CreateEngineStub
    .type   CJ_MRT_ARKTS_CreateEngineStub, %function
CJ_MRT_ARKTS_CreateEngineStub:
    .cfi_startproc
    stp     x29, x30, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    bl      CJ_MRT_ARKTS_CreateEngine
    mov     sp, x29
    ldp     x29, x30, [sp], #16
    .cfi_adjust_cfa_offset -16
    .cfi_restore x29
    .cfi_restore x30
    ret
    .cfi_endproc
    .size   CJ_MRT_ARKTS_CreateEngineStub, .-CJ_MRT_ARKTS_CreateEngineStub
    .endif

    .p2align 2
    .ifdef .Ldarwin
    .globl _ApplyCangjieMethodStub
    .globl _ApplyCangjieMethodStubFloat32
    .globl _ApplyCangjieMethodStubFloat64
_ApplyCangjieMethodStub:
_ApplyCangjieMethodStubFloat32:
_ApplyCangjieMethodStubFloat64:
    .else
    .global ApplyCangjieMethodStub
    .type   ApplyCangjieMethodStub, %function
    .global ApplyCangjieMethodStubFloat32
    .type   ApplyCangjieMethodStubFloat32, %function
    .global ApplyCangjieMethodStubFloat64
    .type   ApplyCangjieMethodStubFloat64, %function
ApplyCangjieMethodStub:
ApplyCangjieMethodStubFloat32:
ApplyCangjieMethodStubFloat64:
    .endif
    .cfi_startproc
    A64SignLr
    stp     x29, x30, [sp, #-.LN2C_STUB_FRAME_SIZE]!
    .cfi_adjust_cfa_offset .LN2C_STUB_FRAME_SIZE
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8

    A64Stp  x19, x20, .LN2C_CALLEE_SAVE_BASE
    A64Stp  x21, x22, .LN2C_CALLEE_SAVE_BASE+0x10
    A64Stp  x23, x24, .LN2C_CALLEE_SAVE_BASE+0x20
    A64Stp  x25, x26, .LN2C_CALLEE_SAVE_BASE+0x30
    A64Stp  x27, x28, .LN2C_CALLEE_SAVE_BASE+0x40

    A64Stp  x8, x9, .LN2C_CALLEE_SAVE_BASE+0x50

    A64StpQ q0, q1, .LN2C_CALLEE_SAVE_BASE+0x60
    A64StpQ q2, q3, .LN2C_CALLEE_SAVE_BASE+0x80
    A64StpQ q4, q5, .LN2C_CALLEE_SAVE_BASE+0xa0
    A64StpQ q6, q7, .LN2C_CALLEE_SAVE_BASE+0xc0

    mov     x29, sp
    .cfi_def_cfa_register x29

    mov     x20, x0                // args
    mov     x21, x1                // stackSize
    mov     x22, x2                // func
    mov     x23, x3                // threadData
    mov     x8,  x4                // sret

    add     x21, x21, #15
    .ifdef .Ldarwin
    and  x21, x21, #-16
    add  x0, x20, #128
    add  x1, x0, x21
    .else
    and     x21, x21, #0xFFFFFFFFFFFFFFF0

    mov     x0, x20
    add     x0, x0, #128           // (8 + 8) * 8
    mov     x1, x20
    add     x1, x1, #128
    add     x1, x1, x21
    .endif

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
    stp     d0, d1, [x29, #.LN2C_CALLEE_SAVE_BASE+0x60]
    A64Cfi  rel_offset d0, .LN2C_CALLEE_SAVE_BASE+0x60
    A64Cfi  rel_offset d1, .LN2C_CALLEE_SAVE_BASE+0x68
    stp     d2, d3, [x29, #.LN2C_CALLEE_SAVE_BASE+0x70]
    A64Cfi  rel_offset d2, .LN2C_CALLEE_SAVE_BASE+0x70
    A64Cfi  rel_offset d3, .LN2C_CALLEE_SAVE_BASE+0x78

    mov     x0, x21
    mov     x1, x22
    mov     x2, x23
    mov     x3, x24
    mov     x8, x25

    ldp     d0, d1, [x29, #.LN2C_CALLEE_SAVE_BASE+0x60]
    A64Cfi  restore d0
    A64Cfi  restore d1
    ldp     d2, d3, [x29, #.LN2C_CALLEE_SAVE_BASE+0x70]
    A64Cfi  restore d2
    A64Cfi  restore d3

    mov     sp, x29
    .cfi_def_cfa_register sp

    A64Ldp  x19, x20, .LN2C_CALLEE_SAVE_BASE
    A64Ldp  x21, x22, .LN2C_CALLEE_SAVE_BASE+0x10
    A64Ldp  x23, x24, .LN2C_CALLEE_SAVE_BASE+0x20
    A64Ldp  x25, x26, .LN2C_CALLEE_SAVE_BASE+0x30
    A64Ldp  x27, x28, .LN2C_CALLEE_SAVE_BASE+0x40

    ldp     x29, x30, [sp], #.LN2C_STUB_FRAME_SIZE
    .cfi_adjust_cfa_offset -.LN2C_STUB_FRAME_SIZE
    A64Cfi  restore x29
    A64Cfi  restore x30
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
    stp     x29, x30, [sp, #-.LI2N_STUB_FRAME_SIZE]!
    .cfi_adjust_cfa_offset .LI2N_STUB_FRAME_SIZE
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    .cfi_def_cfa_register x29

    str     x28, [sp, #0x10]
    .cfi_rel_offset x28, 0x10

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
    A64Call MRT_SaveC2NContext

    mov     x0, #0
    A64Call MRT_EnterSaferegion
    and     x0, x0, #0xff
    str     x0, [sp, #.LI2N_SAFE_STATE_OFFSET]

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
    ldp     x29, x30, [sp], #.LI2N_STUB_FRAME_SIZE
    .cfi_adjust_cfa_offset -.LI2N_STUB_FRAME_SIZE
    .cfi_restore x29
    .cfi_restore x30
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
    stp     x29, x30, [sp, #-.LC2R_STUB_FRAME_SIZE]!
    .cfi_adjust_cfa_offset .LC2R_STUB_FRAME_SIZE
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    A64Cfi  def_cfa_register sp
    A64Stp  x19, x20, .Lmrt_a64_callee_x19
    A64Stp  x21, x22, .Lmrt_a64_callee_x21
    A64Stp  x23, x24, .Lmrt_a64_callee_x23
    A64Stp  x25, x26, .Lmrt_a64_callee_x25
    A64Stp  x27, x28, .Lmrt_a64_callee_x27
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
    ldp     x29, x30, [sp], #.LC2R_STUB_FRAME_SIZE
    .cfi_adjust_cfa_offset -.LC2R_STUB_FRAME_SIZE
    A64Cfi  restore x29
    A64Cfi  restore x30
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

.macro A64AllRegsSave
    A64XRegs A64Stp
    A64Stp  x18, x19, 0xa0
    A64HighRegs A64Stp
    A64Stp  x28, x29, 0xf0
    mrs     x30, nzcv
    str     x30, [sp, #0x100]
    A64QRegs stp
.endm

// Darwin reloads nzcv first and leaves the platform-reserved x18 alone.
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
    C2RStub CJ_MCC_PackageInitBegin, MCC_PackageInitBegin
    C2RStub CJ_MCC_PackageInitComplete, MCC_PackageInitComplete
    C2RStub CJ_MCC_PackageInitFail, MCC_PackageInitFail
    C2RStub CJ_MCC_PackageInitAbort, MCC_PackageInitAbort
    C2RStub CJ_MCC_NewObject, MCC_NewObject, 1
    C2RStub CJ_MCC_NewWeakRefObject, MCC_NewWeakRefObject, 1
    C2RStub CJ_MCC_NewObjArray, MCC_NewObjArray, 1
    C2RStub CJ_MCC_NewArray, MCC_NewArray, 1
    C2RStub CJ_MCC_NewArray8, MCC_NewArray8, 1
    C2RStub CJ_MCC_NewArray16, MCC_NewArray16, 1
    C2RStub CJ_MCC_NewArray32, MCC_NewArray32, 1
    C2RStub CJ_MCC_NewArray64, MCC_NewArray64, 1
    C2RStub CJ_MCC_InvokeGC, MCC_InvokeGCImpl
    C2RStub CJ_MCC_ReferenceInvokeFinalize, MCC_ReferenceInvokeFinalize
    C2RStub CJ_MCC_ReferenceWaitPending, MCC_ReferenceWaitPending
    C2RStub CJ_MCC_OnFinalizerCreated, MCC_OnFinalizerCreated
    C2RStub CJ_MCC_FillInStackTrace, MCC_FillInStackTraceImpl
    .ifdef .Ldarwin
    .globl _CJ_MCC_FillInStackTraceImpl
    .set _CJ_MCC_FillInStackTraceImpl, _CJ_MCC_FillInStackTrace
    C2RStub CJ_MCC_StringDedupCanonical, MCC_StringDedupCanonicalImpl
    .globl _CJ_MCC_StringDedupCanonicalImpl
    .set _CJ_MCC_StringDedupCanonicalImpl, _CJ_MCC_StringDedupCanonical
    .else
    .global CJ_MCC_FillInStackTraceImpl
    .set    CJ_MCC_FillInStackTraceImpl, CJ_MCC_FillInStackTrace
    C2RStub CJ_MCC_StringDedupCanonical, MCC_StringDedupCanonicalImpl
    .global CJ_MCC_StringDedupCanonicalImpl
    .set    CJ_MCC_StringDedupCanonicalImpl, CJ_MCC_StringDedupCanonical
    .endif
    C2RStub CJ_MCC_DecodeStackTrace, MCC_DecodeStackTraceImpl
    C2RStub CJ_MCC_GetAllThreadSnapshot, MCC_GetAllThreadSnapshotImpl
    C2RStub CJ_MCC_GetCurrentThreadSnapshot, MCC_GetCurrentThreadSnapshotImpl
    C2RStub CJ_SchedulePreemptCheckStub, CJ_SchedulePreemptCheck, ext=1
    C2RStub CJ_MCC_AcquireRawData, MCC_AcquireRawData
    C2RStub CJ_MCC_FutureWait, MRT_FutureWait, ext=1
    C2RStub CJ_MCC_MutexLock, MCC_MutexLock
    C2RStub CJ_MCC_MutexLockSlowPath, MCC_MutexLockSlowPath
    C2RStub CJ_MCC_MonitorWait, MCC_MonitorWait
    C2RStub CJ_MCC_MultiConditionMonitorWait, MCC_MultiConditionMonitorWait
    C2RStub CJ_MRT_Sleep, MRT_Sleep, ext=1
    C2RStub CJ_MRT_ThreadWait, MRT_ThreadWait, ext=1
    C2RStub CJ_MRT_ThreadResumeAndWait, MRT_ThreadResumeAndWait, ext=1
    C2RStub CJ_MRT_ThreadReady, MRT_ThreadReady, ext=1
    C2RStub CJ_MCC_NewPinnedObject, MCC_NewPinnedObject, 1
    C2RStub CJ_MCC_NewCJThread, MCC_NewCJThread
    C2RStub CJ_MCC_NewCJThreadNoReturn, MCC_NewCJThreadNoReturn
    C2RStub CJ_MCC_ApplyCJInstanceMethod, MCC_ApplyCJInstanceMethod
    C2RStub CJ_MCC_ApplyCJStaticMethod, MCC_ApplyCJStaticMethod
    C2RStub CJ_MCC_ApplyCJGenericInstanceMethod, MCC_ApplyCJGenericInstanceMethod
    C2RStub CJ_MCC_ApplyCJGenericStaticMethod, MCC_ApplyCJGenericStaticMethod
    C2RStub CJ_MCC_GetMethodAnnotations, MCC_GetMethodAnnotations
    C2RStub CJ_MCC_GetInstanceFieldAnnotations, MCC_GetInstanceFieldAnnotations
    C2RStub CJ_MCC_GetStaticFieldAnnotations, MCC_GetStaticFieldAnnotations
    C2RStub CJ_MCC_GetParameterAnnotations, MCC_GetParameterAnnotations
    C2RStub CJ_MCC_GetTypeInfoAnnotations, MCC_GetTypeInfoAnnotations
    C2RStub CJ_MCC_GetInstanceFieldValue, MCC_GetInstanceFieldValue
    C2RStub CJ_MCC_GetStaticFieldValue, MCC_GetStaticFieldValue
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
    C2RStub CJ_MCC_NewLocalObject, MCC_NewLocalObject
    C2RStub CJ_MCC_NewLocalFinalizer, MCC_NewLocalFinalizer
    C2RStub CJ_MCC_NewLocalArray, MCC_NewLocalArray
    C2RStub CJ_MCC_NewLocalObjArray, MCC_NewLocalObjArray
    C2RStub CJ_MCC_NewLocalArray8, MCC_NewLocalArray8
    C2RStub CJ_MCC_NewLocalArray16, MCC_NewLocalArray16
    C2RStub CJ_MCC_NewLocalArray32, MCC_NewLocalArray32
    C2RStub CJ_MCC_NewLocalArray64, MCC_NewLocalArray64
    C2RStub CJ_MCC_NewLocalGenericObject, MCC_NewLocalGenericObject
    C2RStub CJ_MCC_NewLocalGenericArray, MCC_NewLocalGenericArray
    C2RStub CJ_MCC_NewLocalWeakRefObject, MCC_NewLocalWeakRefObject
    C2RStub CJ_MCC_AddLocalFinalizer, MCC_AddLocalFinalizer
    C2RStub CJ_MCC_RemoveLocalFinalizer, MCC_RemoveLocalFinalizer
    .ifndef .Ldarwin
    C2RStub CJ_MCC_LoadPackage, MCC_LoadPackage
    C2RStub CJ_MCC_GetSubPackages, MCC_GetSubPackages
    C2RStub CJ_MCC_StartCpuProfiling, MCC_StartCpuProfiling
    C2RStub CJ_MCC_StopCpuProfiling, MCC_StopCpuProfiling
    C2RStub CJ_MCC_SetReferenceMethods, MCC_SetReferenceMethods
    C2RStub CJ_MRT_PreInitializePackage, MRT_PreInitializePackage, ext=1
    .endif

    .ifdef .Ldarwin
    C2RStub CJ_MCC_ThrowStackOverflowError, MCC_ThrowStackOverflowError, 0, 1
    C2RStub CJ_MCC_LoadPackage, MCC_LoadPackage
    C2RStub CJ_MCC_GetSubPackages, MCC_GetSubPackages
    C2RStub CJ_MCC_StartCpuProfiling, MCC_StartCpuProfiling
    C2RStub CJ_MCC_StopCpuProfiling, MCC_StopCpuProfiling
    C2RStub CJ_MCC_SetReferenceMethods, MCC_SetReferenceMethods
    C2RStub CJ_MRT_PreInitializePackage, MRT_PreInitializePackage, ext=1
    A64Raw unwindPCForC2RStubEnd

    .else
    A64Raw unwindPCForC2RStubEnd
    .endif

    A64Func CJ_MCC_HandleSafepoint
    A64SignLr
    sub     sp, sp, #.LSTUB_FRAME_BYTES
    .cfi_adjust_cfa_offset .LSTUB_FRAME_BYTES
    stp     x29, x30, [sp]
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    .cfi_def_cfa_register x29

    A64AllRegsSave

    A64Label unwindPCForSafepointHandlerStubStart
    mov     x1, x29
    mov     x2, #3
    A64Adr x0, unwindPCForSafepointHandlerStub
    mov     x3, x28
    A64Call MRT_UpdateUwContext

    mov     x0, x28
    A64Call HandleSafepoint
    A64Label unwindPCForSafepointHandlerStub
    A64Call MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    A64Call MRT_DeleteC2NContext

    A64Label unwindPCForSafepointHandlerStubEnd
    A64AllRegsRestore
    add     sp, sp, #.LSTUB_FRAME_BYTES
    .cfi_adjust_cfa_offset -.LSTUB_FRAME_BYTES
    A64AuthLr
    ret
    A64Label unwindPCForSafepointStubEnd
    A64End CJ_MCC_HandleSafepoint

    A64Func CJ_MCC_HandleReturnSafepoint
    A64SignLr
    sub     sp, sp, #.LSTUB_FRAME_BYTES
    .cfi_adjust_cfa_offset .LSTUB_FRAME_BYTES
    stp     x29, x30, [sp]
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    .cfi_def_cfa_register x29

    A64AllRegsSave

    A64Label unwindPCForReturnSafepointHandlerStubStart
    mov     x1, x29
    mov     x2, #3
    A64Adr x0, unwindPCForReturnSafepointHandlerStub
    mov     x3, x28
    A64Call MRT_UpdateUwContext

    mov     x0, x28
    A64Call HandleReturnSafepoint
    A64Label unwindPCForReturnSafepointHandlerStub
    A64Call MRT_GetThreadLocalData
    str     x0, [sp, #.Lmrt_a64_all_x28]
    A64Call MRT_DeleteC2NContext

    A64Label unwindPCForReturnSafepointHandlerStubEnd
    A64AllRegsRestore
    add     sp, sp, #.LSTUB_FRAME_BYTES
    .cfi_adjust_cfa_offset -.LSTUB_FRAME_BYTES
    A64AuthLr
    ret
    A64Label unwindPCForReturnSafepointStubEnd
    A64End CJ_MCC_HandleReturnSafepoint

// =============================================================================
// 6. StackGrowStub (CJ_MCC_StackGrowStub)
// =============================================================================
    A64Func CJ_MCC_StackGrowStub
    .cfi_return_column x30
    sub     sp, sp, #.LSTUB_FRAME_BYTES
    .cfi_adjust_cfa_offset .LSTUB_FRAME_BYTES
    stp     x29, x30, [sp]
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    .cfi_def_cfa_register x29

    A64AllRegsSave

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
    stp     x29, x30, [sp, #-.LEXC_STUB_FRAME_SIZE]!
    .cfi_adjust_cfa_offset .LEXC_STUB_FRAME_SIZE
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    mov     x29, sp
    .cfi_def_cfa_register x29

    stp     x19, x20, [x29, #.Lmrt_a64_callee_x19]
    A64Cfi  rel_offset x19, .Lmrt_a64_callee_x19
    A64Cfi  rel_offset x20, .Lmrt_a64_callee_x20
    stp     x21, x22, [x29, #.Lmrt_a64_callee_x21]
    A64Cfi  rel_offset x21, .Lmrt_a64_callee_x21
    A64Cfi  rel_offset x22, .Lmrt_a64_callee_x22
    stp     x23, x24, [x29, #.Lmrt_a64_callee_x23]
    A64Cfi  rel_offset x23, .Lmrt_a64_callee_x23
    A64Cfi  rel_offset x24, .Lmrt_a64_callee_x24
    stp     x25, x26, [x29, #.Lmrt_a64_callee_x25]
    A64Cfi  rel_offset x25, .Lmrt_a64_callee_x25
    A64Cfi  rel_offset x26, .Lmrt_a64_callee_x26
    stp     x27, x28, [x29, #.Lmrt_a64_callee_x27]
    A64Cfi  rel_offset x27, .Lmrt_a64_callee_x27
    A64Cfi  rel_offset x28, .Lmrt_a64_callee_x28

    stp     d8,  d9,  [x29, #0x70]
    stp     d10, d11, [x29, #0x80]
    stp     d12, d13, [x29, #0x90]
    stp     d14, d15, [x29, #0xa0]

    A64Label unwindPCForExclusiveStubStart
    mov     x19, x0                // executeClosure
    mov     x20, x1                // closurePtr

    A64Call CJ_CJThreadGetHandle
    .ifdef .Ldarwin
    cbz  x0, .Lexc_direct
    str  x0, [x29, #0xe8]
    ldr  x1, [x0, #LCJT_OFF_THREAD]
    cbz  x1, .Lexc_direct
    .else
    cbz     x0, .L_exc_no_cjthread
    str     x0, [x29, #0xe8]       // oldCJThread

    ldr     x1, [x0, #LCJT_OFF_THREAD]
    cbz     x1, .L_exc_no_thread
    .endif
    str     x1, [x29, #0xf0]       // thread

    ldr     x2, [x1, #LTHR_OFF_PROCESSOR]
    str     x2, [x29, #0xf8]       // oldProcessor

    mov     x0, x19
    mov     x1, x20
    mov     x2, xzr
    A64CallRt MCC_NewExclusiveCJThread
    .ifdef .Ldarwin
    cbz  x0, .Lexc_direct
    .else
    cbz     x0, .L_exc_no_thread
    .endif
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
    .ifdef .Ldarwin
    stp  x18, x19, [x26, #LA64_CTX_X18]
    stp  x20, x21, [x26, #LA64_CTX_X20]
    stp  x22, x23, [x26, #LA64_CTX_X22]
    stp  x24, x25, [x26, #LA64_CTX_X24]
    stp  x26, x27, [x26, #LA64_CTX_X26]
    stp  x28, x29, [x26, #LA64_CTX_X28]
    adr  x0, .Lexc_return_point
    stp  x30, x0,  [x26, #LA64_CTX_X30_LR]
    mov  x0, sp
    str  x0,       [x26, #LA64_CTX_SP]
    stp  d8,  d9,  [x26, #LA64_CTX_D8]
    stp  d10, d11, [x26, #LA64_CTX_D10]
    stp  d12, d13, [x26, #LA64_CTX_D12]
    stp  d14, d15, [x26, #LA64_CTX_D14]
    .else
    str     x18, [x26, #LA64_CTX_X18]
    str     x19, [x26, #LA64_CTX_X19]
    str     x20, [x26, #LA64_CTX_X20]
    str     x21, [x26, #LA64_CTX_X21]
    str     x22, [x26, #LA64_CTX_X22]
    str     x23, [x26, #LA64_CTX_X23]
    str     x24, [x26, #LA64_CTX_X24]
    str     x25, [x26, #LA64_CTX_X25]
    str     x26, [x26, #LA64_CTX_X26]
    str     x27, [x26, #LA64_CTX_X27]
    str     x28, [x26, #LA64_CTX_X28]
    str     x29, [x26, #LA64_CTX_X29_FP]
    str     x30, [x26, #LA64_CTX_X30_LR]
    adr     x0, .L_exc_return_point
    str     x0, [x26, #LA64_CTX_PC]
    mov     x0, sp
    str     x0, [x26, #LA64_CTX_SP]

    str     d8,  [x26, #LA64_CTX_D8]
    str     d9,  [x26, #LA64_CTX_D9]
    str     d10, [x26, #LA64_CTX_D10]
    str     d11, [x26, #LA64_CTX_D11]
    str     d12, [x26, #LA64_CTX_D12]
    str     d13, [x26, #LA64_CTX_D13]
    str     d14, [x26, #LA64_CTX_D14]
    str     d15, [x26, #LA64_CTX_D15]
    .endif
    mrs     x0, fpcr
    str     w0, [x26, #LA64_CTX_FPCR]

    ldr     x0, [x29, #0xe8]
    A64Call IsExclusiveCJThread
    .ifdef .Ldarwin
    cbnz w0, .Lexc_skip_switch
    mov  x0, x23
    A64Call ExclusiveGetThreadContext
    cbz  x0, .Lexc_skip_switch
    mov  x27, x0
    ldr  x0, [x27, #LA64_CTX_SP]
    cbz  x0, .Lexc_skip_switch
    tst  x0, x0
    bmi  .Lexc_skip_switch
    cmp  x0, #0x1000
    b.lo .Lexc_skip_switch
    .else
    cbnz    x0, .L_exc_skip_stack_switch

    mov     x0, x23
    A64Call ExclusiveGetThreadContext
    cbz     x0, .L_exc_skip_stack_switch
    mov     x27, x0
    ldr     x0, [x27, #LA64_CTX_SP]
    cbz     x0, .L_exc_skip_stack_switch
    .endif
    mov     sp, x0
    ldr     w0, [x27, #LA64_CTX_FPCR]
    msr     fpcr, x0

    sub     sp, sp, #128
    mov     x0, sp
    bic     x0, x0, #0xF
    mov     sp, x0
    .ifdef .Ldarwin
.Lexc_skip_switch:
    ldr  x0, [x29, #0xf0]
    ldr  x1, [x29, #0xe0]
    A64Call ExclusiveExecutor
    .else
    ldr     x0, [x29, #0xf0]
    ldr     x1, [x29, #0xe0]
    A64Call ExclusiveExecutor
    b       .L_exc_after_executor

.L_exc_skip_stack_switch:
    ldr     x0, [x29, #0xf0]
    ldr     x1, [x29, #0xe0]
    A64Call ExclusiveExecutor

.L_exc_after_executor:
    .endif
    ldr     x0, [x29, #0xc8]
    mov     sp, x0

    ldr     x0, [x29, #0xe8]
    ldr     x1, [x29, #0xf0]
    ldr     x2, [x29, #0xe0]
    ldr     x3, [x29, #0xf8]
    A64Call ExclusiveRestore
    .ifdef .Ldarwin
.Lexc_return_point:
    ldr  x0, [x29, #0xc8]
    mov  sp, x0
    ldr  x0, [x29, #0xc0]
    cbz  x0, .Lexc_skip_leave
    A64Call MRT_LeaveNative
    A64Call MRT_GetThreadLocalData
    mov  x19, x0
    b    .Lexc_do_delete
.Lexc_skip_leave:
    mov  x19, x28
.Lexc_do_delete:
    mov  x0, x19
    A64Call MRT_DeleteC2NContext
    b    .Lexc_return_zero
.Lexc_direct:
    // Standalone carrier: AArch64 passes (closureObj, 0, executeClosure, tls, sret).
    A64Call MRT_GetThreadLocalData
    cbz  x0, L_unwindPCForExclusiveStubEnd
    .else
.L_exc_return_point:
    ldr     x0, [x29, #0xc8]
    mov     sp, x0

    ldr     x0, [x29, #0xc0]
    cbz     x0, .L_exc_skip_leave
    A64Call MRT_LeaveNative
    A64Call MRT_GetThreadLocalData
    mov     x19, x0
    b       .L_exc_do_delete

.L_exc_skip_leave:
    mov     x19, x28

.L_exc_do_delete:
    mov     x0, x19
    A64Call MRT_DeleteC2NContext
    b       .L_exc_return_zero

.L_exc_no_cjthread:
.L_exc_no_thread:
    // Standalone carrier: AArch64 passes (closureObj, 0, executeClosure, tls, sret).
    A64Call MRT_GetThreadLocalData
    cbz     x0, .L_exc_cleanup
    .endif
    mov     x3, x0
    mov     x0, x20
    mov     x1, xzr
    mov     x2, x19
    add     x4, x29, #0xc0         // sret slot points to 16-byte Unit scratch
    add     x9, x29, #0xb0
    str     x9, [x4]
    A64Call ExecuteExclusiveCangjieStub
    .ifdef .Ldarwin
.Lexc_return_zero:
    mov  x0, xzr
    A64Label unwindPCForExclusiveStubEnd
    .else
.L_exc_return_zero:
    mov     x0, xzr

    A64Label unwindPCForExclusiveStubEnd
.L_exc_cleanup:
    .endif
    ldp     d8,  d9,  [x29, #0x70]
    ldp     d10, d11, [x29, #0x80]
    ldp     d12, d13, [x29, #0x90]
    ldp     d14, d15, [x29, #0xa0]

    ldp     x19, x20, [x29, #.Lmrt_a64_callee_x19]
    A64Cfi  restore x19
    A64Cfi  restore x20
    ldp     x21, x22, [x29, #.Lmrt_a64_callee_x21]
    A64Cfi  restore x21
    A64Cfi  restore x22
    ldp     x23, x24, [x29, #.Lmrt_a64_callee_x23]
    A64Cfi  restore x23
    A64Cfi  restore x24
    ldp     x25, x26, [x29, #.Lmrt_a64_callee_x25]
    A64Cfi  restore x25
    A64Cfi  restore x26
    ldp     x27, x28, [x29, #.Lmrt_a64_callee_x27]
    A64Cfi  restore x27
    A64Cfi  restore x28

    ldp     x29, x30, [sp], #.LEXC_STUB_FRAME_SIZE
    .cfi_adjust_cfa_offset -.LEXC_STUB_FRAME_SIZE
    A64Cfi  restore x29
    A64Cfi  restore x30
    A64AuthLr
    ret
    A64End CJ_MCC_ExclusiveScope

    A64Func ExecuteExclusiveCangjieStub
    A64SignLr
    stp     x29, x30, [sp, #-112]!
    .cfi_adjust_cfa_offset 112
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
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

    ldp     x29, x30, [sp], #112
    .cfi_adjust_cfa_offset -112
    A64Cfi  restore x29
    A64Cfi  restore x30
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
    A64Call MRT_RestoreContext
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

    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    mov     x16, sp
    mov     x17, x9
    autia1716
    mov     x9, x17
    .endif
    mov     x0, xzr
    mov     x1, xzr
    mov     x2, xzr
    mov     x3, xzr
    mov     x8, xzr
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
    stp  x19, x20, [sp, #24]
    stp  x21, x22, [sp, #40]
    stp  x23, x24, [sp, #56]
    stp  x25, x26, [sp, #72]
    stp  x27, x28, [sp, #88]
    stp  d8, d9, [sp, #120]
    stp  d10, d11, [sp, #136]
    stp  d12, d13, [sp, #152]
    stp  d14, d15, [sp, #168]
    mov  x1, sp
    A64Call _CN5rt_eh17ehPrepareTransferHmm
    cbz  x0, .Ldarwin_a64_throw_abort
    ldp  x2, x29, [sp, #8]
    ldp  x19, x20, [sp, #24]
    ldp  x21, x22, [sp, #40]
    ldp  x23, x24, [sp, #56]
    ldp  x25, x26, [sp, #72]
    ldp  x27, x28, [sp, #88]
    ldp  d8, d9, [sp, #120]
    ldp  d10, d11, [sp, #136]
    ldp  d12, d13, [sp, #152]
    ldp  d14, d15, [sp, #168]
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
    A64Func Syscall3
    uxtw    x8, w0
    stp     x29, x30, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    stp     x8, x1, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    stp     x2, x3, [sp, #-16]!
    .cfi_adjust_cfa_offset 16

    A64Call CJ_SyscallEnter

    ldp     x1, x2, [sp], #16
    .cfi_adjust_cfa_offset -16
    ldp     x8, x0, [sp], #16
    .cfi_adjust_cfa_offset -16
    svc     #0
    str     x0, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    A64Call CJ_SyscallExit
    ldr     x0, [sp], #16
    .cfi_adjust_cfa_offset -16
    cmn     x0, #4095
    bcc     .L_sys3_finish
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
.L_sys3_finish:
    ldp     x29, x30, [sp], #16
    .cfi_adjust_cfa_offset -16
    .cfi_restore x29
    .cfi_restore x30
    ret
    A64End Syscall3

    A64Func Syscall6
    uxtw    x8, w0
    stp     x29, x30, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    .cfi_rel_offset x29, 0
    .cfi_rel_offset x30, 8
    stp     x8, x1, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    stp     x2, x3, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    stp     x4, x5, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    str     x6, [sp, #-16]!
    .cfi_adjust_cfa_offset 16

    A64Call CJ_SyscallEnter

    ldr     x5, [sp], #16
    .cfi_adjust_cfa_offset -16
    ldp     x3, x4, [sp], #16
    .cfi_adjust_cfa_offset -16
    ldp     x1, x2, [sp], #16
    .cfi_adjust_cfa_offset -16
    ldp     x8, x0, [sp], #16
    .cfi_adjust_cfa_offset -16

    svc     #0
    str     x0, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    A64Call CJ_SyscallExit
    ldr     x0, [sp], #16
    .cfi_adjust_cfa_offset -16

    cmn     x0, #4095
    bcc     .L_sys6_finish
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
.L_sys6_finish:
    ldp     x29, x30, [sp], #16
    .cfi_adjust_cfa_offset -16
    .cfi_restore x29
    .cfi_restore x30
    ret
    A64End Syscall6

    .section .note.GNU-stack,"",@progbits
    .endif
"#, options(att_syntax))
