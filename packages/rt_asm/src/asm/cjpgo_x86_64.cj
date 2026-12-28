// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Standalone Linux x86_64 PGO profile-dump registration object (`cjpgo.o`).

package rt_asm

@When[asm_arch == "x86_64" && (asm_os == "linux" || asm_os == "ohos" || asm_os == "android")]
globalAsm(#"
    .text
    .p2align 4, 0x90
    .type   __CJ_Register_PGO, @function
__CJ_Register_PGO:
    .cfi_startproc
    pushq   %rax
    .cfi_def_cfa_offset 16
    movq    CJ_MRT_RegisterProfDumpFunc@GOTPCREL(%rip), %rax
    testq   %rax, %rax
    je      .L_pgo_ret0
    leaq    __llvm_profile_write_file(%rip), %rdi
    callq   CJ_MRT_RegisterProfDumpFunc@PLT
.L_pgo_ret0:
    popq    %rax
    .cfi_def_cfa_offset 8
    retq
    .cfi_endproc
    .size   __CJ_Register_PGO, .-__CJ_Register_PGO

    .section .init_array.10,"aw",@init_array
    .p2align 3
    .quad   __CJ_Register_PGO

    .weak   CJ_MRT_RegisterProfDumpFunc

    .section .note.GNU-stack,"",@progbits
"#, options(att_syntax))
