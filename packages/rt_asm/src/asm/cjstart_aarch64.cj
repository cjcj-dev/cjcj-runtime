// Copyright (c) Huawei Technologies Co., Ltd. 2025-2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Standalone Linux AArch64 Cangjie module startup/metadata object (`cjstart.o`).
// Linked into user executables/DSOs (NOT into libcangjie-runtime.so).

package rt_asm

@When[asm_os == "android" || asm_os == "ohos"]
globalAsm(".equ .Lmobile, 1", options(att_syntax))

@When[asm_arch == "aarch64" && (asm_os == "linux" || asm_os == "ohos" || asm_os == "android")]
globalAsm(#"
    .text
    .p2align 2
    .type   __CJ_Init_Start, %function
__CJ_Init_Start:
    .cfi_startproc
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    paciasp
    .endif
    str     x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x30, -16
    adrp    x0, __CJMetadataStart
    add     x0, x0, :lo12:__CJMetadataStart
    mov     w1, #1
    .ifdef .Lmobile
    adrp    x2, __CJ_ImageRetainV1
    add     x2, x2, :lo12:__CJ_ImageRetainV1
    bl      _CN9rt_loader29loaderLibraryOnLoadRetainedV1Hmjm
    .else
    bl      _CN9rt_loader19loaderLibraryOnLoadHmj
    .endif
    ldr     x30, [sp], #16
    .cfi_def_cfa_offset 0
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    autiasp
    .endif
    ret
    .cfi_endproc
    .size   __CJ_Init_Start, .-__CJ_Init_Start

    .ifdef .Lmobile
    .globl  __CJ_ImageRetainV1
    .protected __CJ_ImageRetainV1
    .type   __CJ_ImageRetainV1, %function
__CJ_ImageRetainV1:
    .cfi_startproc
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    paciasp
    .cfi_negate_ra_state
    .endif
    str     x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x30, -16
    bl      dlopen
    ldr     x30, [sp], #16
    .cfi_restore x30
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    autiasp
    .cfi_negate_ra_state
    .endif
    .cfi_def_cfa_offset 0
    ret
    .cfi_endproc
    .size   __CJ_ImageRetainV1, .-__CJ_ImageRetainV1
    .endif

    .section .init_array.0,"aw",%init_array
    .p2align 3
    .xword  __CJ_Init_Start

    .text
    .p2align 2
    .type   __CJ_Fini_End, %function
__CJ_Fini_End:
    .cfi_startproc
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    paciasp
    .endif
    str     x30, [sp, #-16]!
    .cfi_def_cfa_offset 16
    .cfi_offset x30, -16
    adrp    x0, __CJMetadataStart
    add     x0, x0, :lo12:__CJMetadataStart
    bl      _CN9rt_loader19loaderLibraryUnLoadHm
    ldr     x30, [sp], #16
    .cfi_def_cfa_offset 0
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    autiasp
    .endif
    ret
    .cfi_endproc
    .size   __CJ_Fini_End, .-__CJ_Fini_End

    .section .fini_array.0,"aw",%fini_array
    .p2align 3
    .xword  __CJ_Fini_End

    .macro CJMETA_RANGE sec, flags
    .pushsection \sec,"\flags",%progbits
    .popsection
    .weak   __start_\sec
    .hidden __start_\sec
    .weak   __stop_\sec
    .hidden __stop_\sec
    .xword  __start_\sec
    .xword  __stop_\sec
    .endm

    .section cjmeta_header,"awR",%progbits
    .p2align 4
    .globl  __CJMetadataStart
    .hidden __CJMetadataStart
    .globl  _CJMetadataStart
    .protected _CJMetadataStart
_CJMetadataStart:
__CJMetadataStart:
    .long   0x12345678
    .long   0x80000001
    .xword  3 // CJ_HEADER_FLAG_MANAGED_CODE_MAP | CJ_HEADER_FLAG_COMPACT_FUNC_MAP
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

    .section .note.GNU-stack,"",%progbits
"#, options(att_syntax))
