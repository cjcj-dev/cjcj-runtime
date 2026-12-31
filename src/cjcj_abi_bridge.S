// Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// See https://cangjie-lang.cn/pages/LICENSE for license information.
//

#if !defined(__x86_64__) && !defined(__aarch64__)
#error "cjcj_abi_bridge.S supports only x86_64 and aarch64 ELF targets"
#endif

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
    .text
#if defined(__x86_64__)
    .p2align 4
#define GLIBC_VERSION GLIBC_2.2.5
#define BRANCH jmp
#else
    .p2align 2
#define GLIBC_VERSION GLIBC_2.17
#define BRANCH b
#endif

    .macro GlibcForward name
    .globl \name
    .type \name, %function
    .symver cjcj_glibc_\name, \name@GLIBC_VERSION
\name:
    BRANCH cjcj_glibc_\name
    .size \name, .-\name
    .endm

    GlibcForward signal
    GlibcForward sigprocmask
#endif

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
1:  ud2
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
1:  brk #1
#endif
    .cfi_endproc
    .size cjcj_throw, .-cjcj_throw
