// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Standalone Apple AArch64 (macOS / iOS / iOS Simulator) Cangjie module
// startup/metadata object (`cjstart.o`).

package rt_asm

@When[asm_arch == "aarch64" && asm_os == "darwin"]
globalAsm(#"
    .macro CjSectionRange segment, section
    .quad section$start$\segment\()$\section
    .quad section$end$\segment\()$\section
    .endm

    .text
    .globl __CJ_Init_Start
    .p2align 2
__CJ_Init_Start:
    .cfi_startproc
    str     x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset w30, -16
    adrp    x0, L_CJMetadataHeader@PAGE
    add     x0, x0, L_CJMetadataHeader@PAGEOFF
    mov     w1, #1
    // GOT-indirect call supports code-model=large, x16 (IP0) is scratch.
    adrp    x16, __CN9rt_loader19loaderLibraryOnLoadHmj@GOTPAGE
    ldr     x16, [x16, __CN9rt_loader19loaderLibraryOnLoadHmj@GOTPAGEOFF]
    blr     x16
    ldr     x30, [sp], #16
    ret
    .cfi_endproc

    .text
    .globl __CJ_Fini_End
    .p2align 2
__CJ_Fini_End:
    .cfi_startproc
    str     x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset w30, -16
    adrp    x0, L_CJMetadataHeader@PAGE
    add     x0, x0, L_CJMetadataHeader@PAGEOFF
    adrp    x16, __CN9rt_loader19loaderLibraryUnLoadHm@GOTPAGE
    ldr     x16, [x16, __CN9rt_loader19loaderLibraryUnLoadHm@GOTPAGEOFF]
    blr     x16
    ldr     x30, [sp], #16
    ret
    .cfi_endproc

    .section  __DATA_CONST,__cjmetaheader
    .p2align  4
L_CJMetadataHeader:
    .long 0x12345678
    .long 0x80000001
    .quad 3 // flags: CJ_HEADER_FLAG_MANAGED_CODE_MAP | CJ_HEADER_FLAG_COMPACT_FUNC_MAP
    CjSectionRange __DATA_CONST, __cjsdkversion
    CjSectionRange __DATA_CONST, __cjmethodinfo
    CjSectionRange __DATA_CONST, __cjglobalFunc
    CjSectionRange __DATA_CONST, __cjstrpooldict
    CjSectionRange __DATA_CONST, __cjstrpool
    CjSectionRange __DATA_CONST, __cjstackmap
    CjSectionRange __DATA_CONST, __cjgctib
    CjSectionRange __DATA_CONST, __cjgcroots
    CjSectionRange __CJ_METADATA, __cjtemplate
    CjSectionRange __CJ_METADATA, __cjtypeinfo
    CjSectionRange __DATA_CONST, __cj_fields
    CjSectionRange __CJ_METADATA, __cjmtable
    CjSectionRange __DATA_CONST, __cjinnerty_eds
    CjSectionRange __DATA_CONST, __cjouterty_eds
    CjSectionRange __DATA_CONST, __cjstatic_gi
    CjSectionRange __DATA_CONST, __cjgcflags
    CjSectionRange __DATA_CONST, __cjref_pkginfo
    CjSectionRange __CJ_METADATA, __cjref_gv
    CjSectionRange __DATA_CONST, __cjref_gi
    CjSectionRange __DATA_CONST, __cjtype_ext
    CjSectionRange __CJ_METADATA, __cjfuncmap
    CjSectionRange __DATA_CONST, __cjfuncmap3

    // Public exact-image witness used by Mach-O metadata lookup and retention.
    .section __DATA_CONST,__const
    .p2align 3
    .globl __CJMetadataStart
__CJMetadataStart:
    .quad L_CJMetadataHeader

    .section __DATA,__mod_init_func,mod_init_funcs
    .p2align 3
    .xword __CJ_Init_Start

    .section __DATA,__mod_term_func,mod_term_funcs
    .p2align 3
    .xword __CJ_Fini_End
"#, options(att_syntax))
