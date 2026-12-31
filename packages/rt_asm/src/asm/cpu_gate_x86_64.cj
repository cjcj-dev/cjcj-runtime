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

    ConstSection
.Lgate_head: .ascii "cjcj: CPU feature check failed; missing:"
.Lgate_head_end:
.Lgate_sep: .ascii " "
.Lgate_sep_end:
.Lgate_nl: .ascii "\n"
.Lgate_nl_end:
    TextSection
    .p2align 4

.macro CJCJ_GATE_CHECK reqbit, reg, bit, name, text
    ConstSection
.Lgate_\name: .ascii "\text"
.Lgate_\name\()_end:
    TextSection
    testq $(1 << \reqbit), %r15
    jz .Lgate_skip\@
    testl $(1 << \bit), \reg
    jnz .Lgate_skip\@
    testl %r14d, %r14d
    jnz .Lgate_have_head\@
    GateWrite .Lgate_head
.Lgate_have_head\@:
    GateWrite .Lgate_sep
    GateWrite .Lgate_\name
    movl $1, %r14d
.Lgate_skip\@:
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
    xorl %eax, %eax
    xorl %ecx, %ecx
    cpuid
    movl %eax, %r11d
    xorl %r12d, %r12d
    cmpl $1, %r11d
    jb .Lgate_no_leaf1
    movl $1, %eax
    xorl %ecx, %ecx
    cpuid
    movl %ecx, %r12d
.Lgate_no_leaf1:
    xorl %r13d, %r13d
    cmpl $7, %r11d
    jb .Lgate_no_leaf7
    movl $7, %eax
    xorl %ecx, %ecx
    cpuid
    movl %ebx, %r13d
.Lgate_no_leaf7:
    movl $0x80000000, %eax
    xorl %ecx, %ecx
    cpuid
    cmpl $0x80000001, %eax
    jb .Lgate_no_ext_leaf
    movl $0x80000001, %eax
    xorl %ecx, %ecx
    cpuid
.Lgate_no_ext_leaf:

    // Bit 63 is reserved for the surgical negative test, production codegen
    // never emits it. It makes the requested AVX512F appear absent on any host.
    btq $63, %r15
    jnc .Lgate_no_forced_missing
    andl $~(1 << 16), %r13d
.Lgate_no_forced_missing:
    xorl %r11d, %r11d
    testl $((1 << 6) | (1 << 7) | (1 << 8) | (1 << 11) | (0x1f << 13)), %r15d
    jz .Lgate_no_xgetbv
    // XGETBV is legal only when leaf 1 advertises OSXSAVE.
    testl $(1 << 27), %r12d
    jz .Lgate_no_xgetbv
    xorl %ecx, %ecx
    xgetbv
    movl %eax, %r11d
.Lgate_no_xgetbv:
    // Clear CPUID bits when the OS has not enabled the corresponding state.
    testl $6, %r11d
    jnz .Lgate_avx_os_ok
    andl $~((1 << 28) | (1 << 29) | (1 << 12)), %r12d
    andl $~(1 << 5), %r13d
.Lgate_avx_os_ok:
    testl $0xe6, %r11d
    jnz .Lgate_avx512_os_ok
    andl $~((1 << 16) | (1 << 17) | (1 << 28) | (1 << 30) | (1 << 31)), %r13d
.Lgate_avx512_os_ok:
    CJCJ_GATE_CHECK 0, %r12d, 0, sse3, "SSE3"
    CJCJ_GATE_CHECK 1, %r12d, 9, ssse3, "SSSE3"
    CJCJ_GATE_CHECK 2, %r12d, 19, sse41, "SSE4.1"
    CJCJ_GATE_CHECK 3, %r12d, 20, sse42, "SSE4.2"
    CJCJ_GATE_CHECK 4, %r12d, 23, popcnt, "POPCNT"
    CJCJ_GATE_CHECK 5, %r12d, 13, cx16, "CX16"
    CJCJ_GATE_CHECK 6, %r12d, 28, avx, "AVX"
    CJCJ_GATE_CHECK 7, %r12d, 29, f16c, "F16C"
    CJCJ_GATE_CHECK 8, %r12d, 12, fma, "FMA"
    CJCJ_GATE_CHECK 9, %r12d, 27, osxsave, "OSXSAVE"
    CJCJ_GATE_CHECK 10, %r13d, 3, bmi, "BMI"
    CJCJ_GATE_CHECK 11, %r13d, 5, avx2, "AVX2"
    CJCJ_GATE_CHECK 12, %r13d, 8, bmi2, "BMI2"
    CJCJ_GATE_CHECK 13, %r13d, 16, avx512f, "AVX512F"
    CJCJ_GATE_CHECK 14, %r13d, 30, avx512bw, "AVX512BW"
    CJCJ_GATE_CHECK 15, %r13d, 28, avx512cd, "AVX512CD"
    CJCJ_GATE_CHECK 16, %r13d, 17, avx512dq, "AVX512DQ"
    CJCJ_GATE_CHECK 17, %r13d, 31, avx512vl, "AVX512VL"
    CJCJ_GATE_CHECK 18, %r12d, 22, movbe, "MOVBE"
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
