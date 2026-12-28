// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Standalone Linux AArch64 PGO profile-dump registration object (`cjpgo.o`).

package rt_asm

@When[asm_arch == "aarch64" && (asm_os == "linux" || asm_os == "ohos" || asm_os == "android")]
globalAsm(#"
    .text
    .p2align 2
    .type   __CJ_Register_PGO, %function
__CJ_Register_PGO:
    .cfi_startproc
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    paciasp
    .endif
    str     x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x30, -16
    adrp    x1, :got:CJ_MRT_RegisterProfDumpFunc
    ldr     x1, [x1, :got_lo12:CJ_MRT_RegisterProfDumpFunc]
    cbz     x1, .L_pgo_ret0
    adrp    x0, :got:__llvm_profile_write_file
    ldr     x0, [x0, :got_lo12:__llvm_profile_write_file]
    blr     x1
.L_pgo_ret0:
    ldr     x30, [sp], #16
    .cfi_def_cfa_offset 0
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    autiasp
    .endif
    ret
    .cfi_endproc
    .size   __CJ_Register_PGO, .-__CJ_Register_PGO

    .section .init_array.10,"aw",%init_array
    .p2align 3
    .xword  __CJ_Register_PGO

    .weak   CJ_MRT_RegisterProfDumpFunc

    .section .note.GNU-stack,"",%progbits
"#, options(att_syntax))
