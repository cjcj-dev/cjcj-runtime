// Baseline-ISA startup CPU gate for x86_64.
// Target ABI: System V AMD64 LP64. The caller passes the required feature mask
// in %rdi. Only baseline CPUID/XGETBV instructions and stderr writes (raw
// Linux syscalls, or libSystem on Darwin) are used before the gate accepts the process.

package rt_asm

@When[asm_arch == "x86_64" && asm_os != "windows"]
globalAsm(#"
// Write the string from label to label_end to standard error.
.macro GateWrite label
    .ifndef .Ldarwin
    movl    $1, %eax
    .endif
    movl    $2, %edi
    leaq    \label(%rip), %rsi
    movl    $(\label\()_end - \label), %edx
    .ifdef .Ldarwin
    callq   write@PLT               // five pushes keep the stack aligned
    .else
    syscall
    .endif
.endm

    GateStrings "cjcj: CPU feature check failed; missing:"
    .p2align 4

// Nothing to open: both writers use file descriptor 2.
.macro GateOpen handle
.endm

    Leaf    _CGP_cjcj_cpu_gate
    testq %rdi, %rdi
    jz .Lgate_return
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %rdi, %r15
    xorl %r14d, %r14d

    // Guard every CPUID leaf before executing it. Leaf 1 provides the basic
    // feature bits, leaf 7 provides BMI/AVX2/AVX-512, and the extended leaf is
    // probed only when the processor advertises it.
    GateProbe r15
    testl %r14d, %r14d
    jz .Lgate_ok
    GateWrite .Lgate_nl
    .ifdef .Ldarwin
    movl    $1, %edi
    callq   _exit@PLT
    .else
    movl    $231, %eax              // exit_group
    movl    $1, %edi
    syscall
    .endif
.Lgate_ok:
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
.Lgate_return:
    retq
    EndLeaf
    .ifndef .Ldarwin
    .size   _CGP_cjcj_cpu_gate, .-_CGP_cjcj_cpu_gate
    .endif

    EndAsm
"#, options(att_syntax))
