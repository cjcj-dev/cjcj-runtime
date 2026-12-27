// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//
// Minimal freestanding package lifecycle return stubs (`1-byte retq` on x86_64,
// `4-byte ret` on AArch64) for all 13 `--freestanding` cjcj-runtime packages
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
// return stubs allow any hosted Cangjie package to import all 13 runtime `.cjo`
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
    FreestandingPkgInitStubs 7, rt_diag
    FreestandingPkgInitStubs 6, rt_net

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
    .cfi_startproc
    pushq %r15
    .cfi_adjust_cfa_offset 8
    .cfi_offset %r15, -16
    callq \targetName
    popq %r15
    .cfi_adjust_cfa_offset -8
    .cfi_restore %r15
    retq
    .cfi_endproc
    .size \publicName, .-\publicName
    .endm
#elif defined(__aarch64__)
    .macro PreserveTlsBridge, publicName, targetName
    .text
    .p2align 2
    .global \publicName
    .type \publicName, %function
\publicName:
    .cfi_startproc
    stp x28, x30, [sp, #-16]!
    .cfi_adjust_cfa_offset 16
    .cfi_offset x28, -16
    .cfi_offset x30, -8
    bl \targetName
    ldp x28, x30, [sp], #16
    .cfi_adjust_cfa_offset -16
    .cfi_restore x28
    .cfi_restore x30
    ret
    .cfi_endproc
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
PreserveTlsBridge cjcj_wrap_MCC_LoadBarrierOnOopFieldPreloaded, _CN12rt_zgc_cycle34zMccLoadBarrierOnOopFieldPreloadedHmm
PreserveTlsBridge cjcj_wrap_MCC_ReadRefField, _CN12rt_zgc_cycle16zMccReadRefFieldHmm
PreserveTlsBridge cjcj_wrap_MCC_ReadStaticRef, _CN12rt_zgc_cycle17zMccReadStaticRefHm
PreserveTlsBridge cjcj_wrap_MCC_WriteRefField, _CN12rt_zgc_cycle17zMccWriteRefFieldHmmm
PreserveTlsBridge cjcj_wrap_MCC_WriteRefField_Strong, _CN12rt_zgc_cycle23zMccWriteRefFieldStrongHmmm
PreserveTlsBridge cjcj_wrap_MCC_WriteRefField_Weak, _CN12rt_zgc_cycle21zMccWriteRefFieldWeakHmmm
PreserveTlsBridge cjcj_wrap_MCC_WriteStaticRef, _CN12rt_zgc_cycle18zMccWriteStaticRefHmm
PreserveTlsBridge cjcj_wrap_MCC_StoreBarrierOnHeapField, _CN12rt_zgc_cycle27zMccStoreBarrierOnHeapFieldHm
PreserveTlsBridge cjcj_wrap_MCC_StoreBarrierOnHeapFieldNoKeepAlive, _CN12rt_zgc_cycle38zMccStoreBarrierOnHeapFieldNoKeepAliveHm

#if defined(__GLIBC__) || (!defined(__ANDROID__) && !defined(__OHOS__))
// Hosted executables import these two functions at version CANGJIE.
// Bind the platform versions explicitly to avoid interposing on ourselves.
#if defined(__x86_64__)
    .text
    .p2align 4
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

#endif // glibc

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
    FreestandingStructTiStub rt_sched:WorkStealDeque.ti
    FreestandingStructTiStub rt_zgc:ZAllocBuffer.ti
    FreestandingStructTiStub rt_zgc:ZColorState.ti
    FreestandingStructTiStub rt_zgc:ZForwarding.ti
    FreestandingStructTiStub rt_zgc:ZGranuleMap.ti
    FreestandingStructTiStub rt_zgc:ZMarkStackEntry.ti
    FreestandingStructTiStub rt_zgc:ZPage.ti
    FreestandingStructTiStub rt_zgc_cycle:ZSlotIter.ti

    .section .note.GNU-stack,"",%progbits

// Capture the throw-site context before a managed prologue can reuse any
// nonvolatile register. ehPrepareTransfer unwinds the register image in place.
    .text
    .p2align 4
    .global cjcj_throw
    .type cjcj_throw, %function
cjcj_throw:
    .cfi_startproc
#if defined(__x86_64__)
    subq $72, %rsp
    .cfi_adjust_cfa_offset 72
    movq 72(%rsp), %rax
    movq %rax, (%rsp)
    leaq 80(%rsp), %rax
    movq %rax, 8(%rsp)
    movq %rbp, 16(%rsp)
    movq %rbx, 24(%rsp)
    movq %r12, 32(%rsp)
    movq %r13, 40(%rsp)
    movq %r14, 48(%rsp)
    movq %r15, 56(%rsp)
    movq %rsp, %rsi
    callq _CN5rt_eh17ehPrepareTransferHmm
    testq %rax, %rax
    je 1f
    movq 16(%rsp), %rbp
    movq 24(%rsp), %rbx
    movq 32(%rsp), %r12
    movq 40(%rsp), %r13
    movq 48(%rsp), %r14
    movq 56(%rsp), %r15
    movq 8(%rsp), %rsp
    jmp *%rax
1:  callq abort@PLT
#elif defined(__aarch64__)
    mov x2, sp
    sub sp, sp, #192
    .cfi_adjust_cfa_offset 192
    stp x30, x2, [sp]
    .cfi_offset x30, -192
    str x29, [sp, #16]
    stp x19, x20, [sp, #24]
    stp x21, x22, [sp, #40]
    stp x23, x24, [sp, #56]
    stp x25, x26, [sp, #72]
    stp x27, x28, [sp, #88]
    stp d8, d9, [sp, #120]
    stp d10, d11, [sp, #136]
    stp d12, d13, [sp, #152]
    stp d14, d15, [sp, #168]
    mov x1, sp
    bl _CN5rt_eh17ehPrepareTransferHmm
    cbz x0, 1f
    ldp x2, x29, [sp, #8]
    ldp x19, x20, [sp, #24]
    ldp x21, x22, [sp, #40]
    ldp x23, x24, [sp, #56]
    ldp x25, x26, [sp, #72]
    ldp x27, x28, [sp, #88]
    ldp d8, d9, [sp, #120]
    ldp d10, d11, [sp, #136]
    ldp d12, d13, [sp, #152]
    ldp d14, d15, [sp, #168]
    mov sp, x2
    br x0
1:  bl abort
#endif
    .cfi_endproc
    .size cjcj_throw, .-cjcj_throw
