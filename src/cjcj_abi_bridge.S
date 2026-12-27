// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Minimal freestanding package lifecycle return stubs (`1-byte retq` on x86_64,
// `4-byte ret` on AArch64) for all 11 `--freestanding` cjcj-runtime packages
// linked into libcjcj-runtime-selfhost.a / libcangjie-runtime.{so,a}, plus
// internal hardware acquire/release atomic helpers and unused non-generic
// struct `TypeInfo` ABI placeholders (all localized by
// `objcopy --keep-global-symbols` so zero `__atomic_*` or `*.ti` symbols are
// exported).
//
// Hosted Cangjie callers (stdlib or user code) that `import rt_*.*` emit calls
// to `_CGP<len><pkg>{ii,il,if}Hv` in their package init/literal/fini hooks.
// Because `--freestanding` prunes package init hooks (freestanding runtime
// packages use compile-time constants / zero-initialized BSS globals), these
// return stubs allow any hosted Cangjie package to import all 11 runtime `.cjo`
// modules and link directly against `-l:libcangjie-runtime.so` with zero
// `foreign func`, zero `@C`, and zero extra `.a` archives on both Linux x86_64
// and Linux AArch64.

#if !defined(__x86_64__) && !defined(__aarch64__)
#error "cjcj_abi_bridge.S supports only x86_64 and aarch64 ELF targets"
#endif

    .macro FreestandingPkgInitStub, symName
    .section .text.\symName,"ax",%progbits
#if defined(__x86_64__)
    .p2align 4
#elif defined(__aarch64__)
    .p2align 2
#endif
    .global \symName
    .type \symName, %function
\symName:
    .cfi_startproc
#if defined(__x86_64__)
    retq
#elif defined(__aarch64__)
    ret
#endif
    .cfi_endproc
    .size \symName, .-\symName
    .endm

    .macro FreestandingPkgInitStubs, pkgLen, pkgName
    FreestandingPkgInitStub _CGP\pkgLen\pkgName\()iiHv
    FreestandingPkgInitStub _CGP\pkgLen\pkgName\()ilHv
    FreestandingPkgInitStub _CGP\pkgLen\pkgName\()ifHv
    .endm

    FreestandingPkgInitStubs 6, rt_obj
    FreestandingPkgInitStubs 6, rt_asm
    FreestandingPkgInitStubs 6, rt_sys
    FreestandingPkgInitStubs 6, rt_mem
    FreestandingPkgInitStubs 9, rt_loader
    FreestandingPkgInitStubs 6, rt_zgc
    FreestandingPkgInitStubs 8, rt_sched
    FreestandingPkgInitStubs 12, rt_zgc_cycle
    FreestandingPkgInitStubs 7, rt_sync
    FreestandingPkgInitStubs 5, rt_eh
    FreestandingPkgInitStubs 6, rt_api

// Direct compiler-call entrypoints are linked to managed `_CN*` bodies. Keep
// the historical symbol aliases zero-C++ while restoring the pinned TLS
// register at the C-shaped call boundary.
#if defined(__x86_64__)
    .macro PreserveTlsBridge, publicName, targetName
    .text
    .p2align 4
    .global \publicName
    .type \publicName, @function
\publicName:
    pushq %r15
    callq \targetName
    popq %r15
    retq
    .size \publicName, .-\publicName
    .endm
#elif defined(__aarch64__)
    .macro PreserveTlsBridge, publicName, targetName
    .text
    .p2align 2
    .global \publicName
    .type \publicName, %function
\publicName:
    stp x28, x30, [sp, #-16]!
    bl \targetName
    ldp x28, x30, [sp], #16
    ret
    .size \publicName, .-\publicName
    .endm
#endif

#if defined(__x86_64__)
    .macro ArrayWidthBridge, publicName, width
    .text
    .p2align 4
    .global \publicName
    .type \publicName, @function
\publicName:
    pushq %r15
    movl $\width, %edx
    callq _CN6rt_api13rtApiNewArrayHPRN6rt_obj11TypeInfoRawElj
    popq %r15
    retq
    .size \publicName, .-\publicName
    .endm
    .macro ReadRefAbiBridge, publicName
    .text
    .p2align 4
    .global \publicName
    .type \publicName, @function
\publicName:
    pushq %r15
    movq %rsi, %rdi
    callq _CN6rt_api17rtApiReadRefFieldHm
    popq %r15
    retq
    .size \publicName, .-\publicName
    .endm
    .macro WriteRefAbiBridge, publicName
    .text
    .p2align 4
    .global \publicName
    .type \publicName, @function
\publicName:
    pushq %r15
    testq %rdi, %rdi
    je 1f
    movq %rdi, %rax
    shlq $16, %rax
    movq _CN6rt_zgc17g_cjStoreGoodMaskE@GOTPCREL(%rip), %rcx
    orq (%rcx), %rax
    movq %rax, (%rdx)
    jmp 2f
1:
    movq $0, (%rdx)
2:
    xorl %eax, %eax
    popq %r15
    retq
    .size \publicName, .-\publicName
    .endm
#elif defined(__aarch64__)
    .macro ArrayWidthBridge, publicName, width
    .text
    .p2align 2
    .global \publicName
    .type \publicName, %function
\publicName:
    stp x28, x30, [sp, #-16]!
    mov w2, #\width
    bl _CN6rt_api13rtApiNewArrayHPRN6rt_obj11TypeInfoRawElj
    ldp x28, x30, [sp], #16
    ret
    .size \publicName, .-\publicName
    .endm
    .macro ReadRefAbiBridge, publicName
    .text
    .p2align 2
    .global \publicName
    .type \publicName, %function
\publicName:
    stp x28, x30, [sp, #-16]!
    mov x0, x1
    bl _CN6rt_api17rtApiReadRefFieldHm
    ldp x28, x30, [sp], #16
    ret
    .size \publicName, .-\publicName
    .endm
    .macro WriteRefAbiBridge, publicName
    .text
    .p2align 2
    .global \publicName
    .type \publicName, %function
\publicName:
    stp x28, x30, [sp, #-16]!
    cbz x0, 1f
    lsl x3, x0, #16
    adrp x4, :got:_CN6rt_zgc17g_cjStoreGoodMaskE
    ldr x4, [x4, :got_lo12:_CN6rt_zgc17g_cjStoreGoodMaskE]
    ldr x5, [x4]
    orr x3, x3, x5
    str x3, [x2]
    b 2f
1:
    str xzr, [x2]
2:
    mov x0, xzr
    ldp x28, x30, [sp], #16
    ret
    .size \publicName, .-\publicName
    .endm
#endif

PreserveTlsBridge cjcj_wrap_MCC_NewObject, _CN12rt_zgc_cycle13zMccNewObjectHmj
PreserveTlsBridge cjcj_wrap_MCC_NewArray8, _CN12rt_zgc_cycle13zMccNewArray8Hml
PreserveTlsBridge cjcj_wrap_MCC_NewArray16, _CN12rt_zgc_cycle14zMccNewArray16Hml
PreserveTlsBridge cjcj_wrap_MCC_NewArray32, _CN12rt_zgc_cycle14zMccNewArray32Hml
PreserveTlsBridge cjcj_wrap_MCC_NewArray64, _CN12rt_zgc_cycle14zMccNewArray64Hml
PreserveTlsBridge cjcj_wrap_MCC_NewObjArray, _CN12rt_zgc_cycle15zMccNewObjArrayHml
PreserveTlsBridge cjcj_wrap_MCC_NewArrayGeneric, _CN12rt_zgc_cycle19zMccNewArrayGenericHml
PreserveTlsBridge cjcj_wrap_MCC_NewArray, _CN12rt_zgc_cycle12zMccNewArrayHml
PreserveTlsBridge cjcj_wrap_MCC_NewPinnedObject, _CN12rt_zgc_cycle19zMccNewPinnedObjectHmj
PreserveTlsBridge cjcj_wrap_MCC_NewWeakRefObject, _CN12rt_zgc_cycle20zMccNewWeakRefObjectHmj
PreserveTlsBridge cjcj_wrap_MCC_LoadBarrierOnOopFieldPreloaded, _CN6rt_api25rtApiLoadBarrierPreloadedHmm
ReadRefAbiBridge cjcj_wrap_MCC_ReadRefField
PreserveTlsBridge cjcj_wrap_MCC_ReadStaticRef, _CN6rt_api18rtApiReadStaticRefHm
WriteRefAbiBridge cjcj_wrap_MCC_WriteRefField
WriteRefAbiBridge cjcj_wrap_MCC_WriteRefField_Strong
WriteRefAbiBridge cjcj_wrap_MCC_WriteRefField_Weak
PreserveTlsBridge cjcj_wrap_MCC_WriteStaticRef, _CN6rt_api19rtApiWriteStaticRefHmm
PreserveTlsBridge cjcj_wrap_MCC_StoreBarrierOnHeapField, _CN6rt_api28rtApiStoreBarrierOnHeapFieldHm
PreserveTlsBridge cjcj_wrap_MCC_StoreBarrierOnHeapFieldNoKeepAlive, _CN6rt_api28rtApiStoreBarrierOnHeapFieldHm

// A few historical assembly entry points have no separate runtime operation
// in the pure-Cangjie substrate.  Keep their ABI targets as `_CN*` symbols so
// the relocatable link can bind them with `--defsym`; callers that need the
// real operation use the package implementations above.
#if defined(__x86_64__)
    .text
    .p2align 4
    .global _CN6rt_asm15legacyNoopHv
    .type _CN6rt_asm15legacyNoopHv, @function
_CN6rt_asm15legacyNoopHv:
    xorl %eax, %eax
    retq
    .size _CN6rt_asm15legacyNoopHv, .-_CN6rt_asm15legacyNoopHv

    .global _CN6rt_asm22returnManagedTlsHv
    .type _CN6rt_asm22returnManagedTlsHv, @function
_CN6rt_asm22returnManagedTlsHv:
    movq %r15, %rax
    retq
    .size _CN6rt_asm22returnManagedTlsHv, .-_CN6rt_asm22returnManagedTlsHv

    .globl signal
    .type signal, @function
    .symver cjcj_glibc_signal, signal@GLIBC_2.2.5
signal:
    jmp cjcj_glibc_signal
    .size signal, .-signal

    .globl sigprocmask
    .type sigprocmask, @function
    .symver cjcj_glibc_sigprocmask, sigprocmask@GLIBC_2.2.5
sigprocmask:
    jmp cjcj_glibc_sigprocmask
    .size sigprocmask, .-sigprocmask
#elif defined(__aarch64__)
    .text
    .p2align 2
    .global _CN6rt_asm15legacyNoopHv
    .type _CN6rt_asm15legacyNoopHv, %function
_CN6rt_asm15legacyNoopHv:
    mov w0, wzr
    ret
    .size _CN6rt_asm15legacyNoopHv, .-_CN6rt_asm15legacyNoopHv

    .global _CN6rt_asm22returnManagedTlsHv
    .type _CN6rt_asm22returnManagedTlsHv, %function
_CN6rt_asm22returnManagedTlsHv:
    mov x0, x28
    ret
    .size _CN6rt_asm22returnManagedTlsHv, .-_CN6rt_asm22returnManagedTlsHv

    .globl signal
    .type signal, %function
    .symver cjcj_glibc_signal, signal@GLIBC_2.17
signal:
    b cjcj_glibc_signal
    .size signal, .-signal

    .globl sigprocmask
    .type sigprocmask, %function
    .symver cjcj_glibc_sigprocmask, sigprocmask@GLIBC_2.17
sigprocmask:
    b cjcj_glibc_sigprocmask
    .size sigprocmask, .-sigprocmask
#endif

// Internal-only hardware acquire/release atomic helpers matching the
// `rt_obj/object_header.cj` `@FastNative foreign` atomic surface.
// Each helper resides in its own `.text.__atomic_*` section so `ld -r --gc-sections`
// discards unreferenced helpers and `objcopy --keep-global-symbols` localizes
// any referenced helper (`0` `__atomic_*` symbols exported).

#if defined(__x86_64__)

    .section .text.__atomic_load_2,"ax",%progbits
    .p2align 4
    .global __atomic_load_2
    .type __atomic_load_2, %function
__atomic_load_2:
    .cfi_startproc
    movzwl  (%rdi), %eax
    retq
    .cfi_endproc
    .size __atomic_load_2, .-__atomic_load_2

    .section .text.__atomic_load_4,"ax",%progbits
    .p2align 4
    .global __atomic_load_4
    .type __atomic_load_4, %function
__atomic_load_4:
    .cfi_startproc
    movl    (%rdi), %eax
    retq
    .cfi_endproc
    .size __atomic_load_4, .-__atomic_load_4

    .section .text.__atomic_load_8,"ax",%progbits
    .p2align 4
    .global __atomic_load_8
    .type __atomic_load_8, %function
__atomic_load_8:
    .cfi_startproc
    movq    (%rdi), %rax
    retq
    .cfi_endproc
    .size __atomic_load_8, .-__atomic_load_8

    .section .text.__atomic_store_2,"ax",%progbits
    .p2align 4
    .global __atomic_store_2
    .type __atomic_store_2, %function
__atomic_store_2:
    .cfi_startproc
    xchgw   %si, (%rdi)
    retq
    .cfi_endproc
    .size __atomic_store_2, .-__atomic_store_2

    .section .text.__atomic_store_4,"ax",%progbits
    .p2align 4
    .global __atomic_store_4
    .type __atomic_store_4, %function
__atomic_store_4:
    .cfi_startproc
    cmpl    $5, %edx
    je      1f
    movl    %esi, (%rdi)
    retq
1:
    xchgl   %esi, (%rdi)
    retq
    .cfi_endproc
    .size __atomic_store_4, .-__atomic_store_4

    .section .text.__atomic_store_8,"ax",%progbits
    .p2align 4
    .global __atomic_store_8
    .type __atomic_store_8, %function
__atomic_store_8:
    .cfi_startproc
    cmpl    $5, %edx
    je      1f
    movq    %rsi, (%rdi)
    retq
1:
    xchgq   %rsi, (%rdi)
    retq
    .cfi_endproc
    .size __atomic_store_8, .-__atomic_store_8

    .section .text.__atomic_fetch_or_2,"ax",%progbits
    .p2align 4
    .global __atomic_fetch_or_2
    .type __atomic_fetch_or_2, %function
__atomic_fetch_or_2:
    .cfi_startproc
    movzwl  (%rdi), %eax
1:
    movl    %eax, %ecx
    orl     %esi, %ecx
    lock cmpxchgw %cx, (%rdi)
    jne     1b
    movzwl  %ax, %eax
    retq
    .cfi_endproc
    .size __atomic_fetch_or_2, .-__atomic_fetch_or_2

    .section .text.__atomic_fetch_and_2,"ax",%progbits
    .p2align 4
    .global __atomic_fetch_and_2
    .type __atomic_fetch_and_2, %function
__atomic_fetch_and_2:
    .cfi_startproc
    movzwl  (%rdi), %eax
1:
    movl    %eax, %ecx
    andl    %esi, %ecx
    lock cmpxchgw %cx, (%rdi)
    jne     1b
    movzwl  %ax, %eax
    retq
    .cfi_endproc
    .size __atomic_fetch_and_2, .-__atomic_fetch_and_2

#elif defined(__aarch64__)

    .section .text.__atomic_load_2,"ax",%progbits
    .p2align 2
    .global __atomic_load_2
    .type __atomic_load_2, %function
__atomic_load_2:
    .cfi_startproc
    ldarh   w0, [x0]
    ret
    .cfi_endproc
    .size __atomic_load_2, .-__atomic_load_2

    .section .text.__atomic_load_4,"ax",%progbits
    .p2align 2
    .global __atomic_load_4
    .type __atomic_load_4, %function
__atomic_load_4:
    .cfi_startproc
    ldar    w0, [x0]
    ret
    .cfi_endproc
    .size __atomic_load_4, .-__atomic_load_4

    .section .text.__atomic_load_8,"ax",%progbits
    .p2align 2
    .global __atomic_load_8
    .type __atomic_load_8, %function
__atomic_load_8:
    .cfi_startproc
    ldar    x0, [x0]
    ret
    .cfi_endproc
    .size __atomic_load_8, .-__atomic_load_8

    .section .text.__atomic_store_2,"ax",%progbits
    .p2align 2
    .global __atomic_store_2
    .type __atomic_store_2, %function
__atomic_store_2:
    .cfi_startproc
    stlrh   w1, [x0]
    ret
    .cfi_endproc
    .size __atomic_store_2, .-__atomic_store_2

    .section .text.__atomic_store_4,"ax",%progbits
    .p2align 2
    .global __atomic_store_4
    .type __atomic_store_4, %function
__atomic_store_4:
    .cfi_startproc
    stlr    w1, [x0]
    ret
    .cfi_endproc
    .size __atomic_store_4, .-__atomic_store_4

    .section .text.__atomic_store_8,"ax",%progbits
    .p2align 2
    .global __atomic_store_8
    .type __atomic_store_8, %function
__atomic_store_8:
    .cfi_startproc
    stlr    x1, [x0]
    ret
    .cfi_endproc
    .size __atomic_store_8, .-__atomic_store_8

    .section .text.__atomic_fetch_or_2,"ax",%progbits
    .p2align 2
    .global __atomic_fetch_or_2
    .type __atomic_fetch_or_2, %function
__atomic_fetch_or_2:
    .cfi_startproc
1:
    ldaxrh  w2, [x0]
    orr     w3, w2, w1
    stlxrh  w4, w3, [x0]
    cbnz    w4, 1b
    mov     w0, w2
    ret
    .cfi_endproc
    .size __atomic_fetch_or_2, .-__atomic_fetch_or_2

    .section .text.__atomic_fetch_and_2,"ax",%progbits
    .p2align 2
    .global __atomic_fetch_and_2
    .type __atomic_fetch_and_2, %function
__atomic_fetch_and_2:
    .cfi_startproc
1:
    ldaxrh  w2, [x0]
    and     w3, w2, w1
    stlxrh  w4, w3, [x0]
    cbnz    w4, 1b
    mov     w0, w2
    ret
    .cfi_endproc
    .size __atomic_fetch_and_2, .-__atomic_fetch_and_2

#endif

// Internal-only 96-byte zeroed TypeInfo ABI placeholders for cross-package
// non-generic freestanding value-struct method calls (`thisTypeInfo` trailing
// ABI parameter is never read by non-generic struct methods; localized by
// `objcopy --keep-global-symbols` so zero `*.ti` symbols are exported).
    .macro FreestandingStructTiStub, symName
    .section .rodata.cjcj_ti_stub,"a",%progbits
    .p2align 3
    .global "\symName"
    .type "\symName", %object
"\symName":
    .zero 96
    .size "\symName", 96
    .endm

    FreestandingStructTiStub rt_obj:FramePrologueView.ti
    FreestandingStructTiStub rt_obj:GCTibSlotStream.ti
    FreestandingStructTiStub rt_obj:StackMapTableView.ti
    FreestandingStructTiStub rt_sched:ProcessorRunQueue.ti
    FreestandingStructTiStub rt_zgc:ZAllocBuffer.ti
    FreestandingStructTiStub rt_zgc:ZColorState.ti
    FreestandingStructTiStub rt_zgc:ZForwarding.ti
    FreestandingStructTiStub rt_zgc:ZGranuleMap.ti
    FreestandingStructTiStub rt_zgc:ZMarkStackEntry.ti
    FreestandingStructTiStub rt_zgc:ZPage.ti
    FreestandingStructTiStub rt_zgc_cycle:ZSlotIter.ti

    .section .note.GNU-stack,"",%progbits
