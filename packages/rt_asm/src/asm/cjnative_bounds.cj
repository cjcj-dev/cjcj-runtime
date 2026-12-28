// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Standalone Linux ELF runtime section boundary markers (`cjNativeStartAndEnd.o`).

package rt_asm

@When[asm_os == "linux" || asm_os == "ohos" || asm_os == "android"]
globalAsm(#"
    .section .cjnative.start
    .p2align 4

    .section .cjnative.end
    .p2align 4

    .section .note.GNU-stack,"",%progbits
"#, options(att_syntax))
