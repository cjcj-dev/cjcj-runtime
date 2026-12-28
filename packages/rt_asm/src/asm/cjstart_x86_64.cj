// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Standalone Linux x86_64 Cangjie module startup/metadata object (`cjstart.o`).
// Linked into user executables/DSOs (NOT into libcangjie-runtime.so).

package rt_asm

@When[asm_os == "android" || asm_os == "ohos"]
globalAsm(".equ .Lmobile, 1", options(att_syntax))

@When[asm_arch == "x86_64" && (asm_os == "linux" || asm_os == "ohos" || asm_os == "android")]
globalAsm(#"
    .text
    .p2align 4, 0x90
__CJ_Init_Start:
    .cfi_startproc
    pushq   %rax
    .cfi_def_cfa_offset 16
    leaq    __CJMetadataStart(%rip), %rdi
    movl    $1, %esi
    .ifdef .Lmobile
    leaq    __CJ_ImageRetainV1(%rip), %rdx
    callq   _CN9rt_loader29loaderLibraryOnLoadRetainedV1Hmjm@PLT
    .else
    callq   _CN9rt_loader19loaderLibraryOnLoadHmj@PLT
    .endif
    popq    %rax
    .cfi_def_cfa_offset 8
    retq
    .cfi_endproc
    .size   __CJ_Init_Start, .-__CJ_Init_Start

    .ifdef .Lmobile
    .globl  __CJ_ImageRetainV1
    .protected __CJ_ImageRetainV1
    .type   __CJ_ImageRetainV1, @function
__CJ_ImageRetainV1:
    .cfi_startproc
    pushq   %rcx
    .cfi_def_cfa_offset 16
    callq   dlopen@PLT
    popq    %rcx
    .cfi_def_cfa_offset 8
    retq
    .cfi_endproc
    .size   __CJ_ImageRetainV1, .-__CJ_ImageRetainV1
    .endif

    .section .init_array.0,"aw",@init_array
    .p2align 3
    .quad   __CJ_Init_Start

    .text
    .p2align 4, 0x90
__CJ_Fini_End:
    .cfi_startproc
    pushq   %rax
    .cfi_def_cfa_offset 16
    leaq    __CJMetadataStart(%rip), %rdi
    callq   _CN9rt_loader19loaderLibraryUnLoadHm@PLT
    popq    %rax
    .cfi_def_cfa_offset 8
    retq
    .cfi_endproc
    .size   __CJ_Fini_End, .-__CJ_Fini_End

    .section .fini_array.0,"aw",@fini_array
    .p2align 3
    .quad   __CJ_Fini_End

    .macro CJMETA_RANGE sec, flags
    .pushsection \sec,"\flags",@progbits
    .popsection
    .weak   __start_\sec
    .hidden __start_\sec
    .weak   __stop_\sec
    .hidden __stop_\sec
    .quad   __start_\sec
    .quad   __stop_\sec
    .endm

    .section cjmeta_header,"awR",@progbits
    .p2align 4
    .globl  __CJMetadataStart
    .hidden __CJMetadataStart
    .globl  _CJMetadataStart
    .protected _CJMetadataStart
_CJMetadataStart:
__CJMetadataStart:
    .long   0x12345678
    .long   0x80000001
    .quad   3 // CJ_HEADER_FLAG_MANAGED_CODE_MAP | CJ_HEADER_FLAG_COMPACT_FUNC_MAP
    CJMETA_RANGE cjmeta_sdk_version, awR
    CJMETA_RANGE cjmeta_methodinfo, a
    CJMETA_RANGE cjmeta_globalinitfunc, awR
    CJMETA_RANGE cjmeta_stringpooldict, a
    CJMETA_RANGE cjmeta_stringpool, a
    CJMETA_RANGE cjmeta_stackmap, a
    CJMETA_RANGE cjmeta_gctib, a
    CJMETA_RANGE cjmeta_gcroots, awR
    CJMETA_RANGE cjmeta_typetemplate, aw
    CJMETA_RANGE cjmeta_typeinfo, awR
    CJMETA_RANGE cjmeta_type_fields, aw
    CJMETA_RANGE cjmeta_mtable, aw
    CJMETA_RANGE cjmeta_innerty_eds, aw
    CJMETA_RANGE cjmeta_outerty_eds, aR
    CJMETA_RANGE cjmeta_static_generic_ti, aR
    CJMETA_RANGE cjmeta_gcflags, aR
    CJMETA_RANGE cjmeta_reflect_pkginfo, awR
    CJMETA_RANGE cjmeta_reflect_gv, aw
    CJMETA_RANGE cjmeta_reflect_generic_ti, aw
    CJMETA_RANGE cjmeta_type_ext, awR
    CJMETA_RANGE cjmeta_funcmap, awR
    CJMETA_RANGE cjmeta_funcmap3, aR

    .section .note.GNU-stack,"",@progbits
"#, options(att_syntax))
