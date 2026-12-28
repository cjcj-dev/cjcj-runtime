// Baseline-ISA startup CPU gate for x86_64.
// Target ABI: System V AMD64 LP64. The caller passes the required feature mask
// in %rdi. Only baseline CPUID/XGETBV instructions and raw Linux syscalls are
// used before the gate accepts the process.

package rt_asm

@When[asm_arch == "x86_64" && (asm_os == "linux" || asm_os == "ohos" || asm_os == "android")]
globalAsm(#"
    .section .rodata
.Lgate_head: .ascii "cjcj: CPU feature check failed; missing:"
.Lgate_head_end:
.Lgate_sep: .ascii " "
.Lgate_sep_end:
.Lgate_nl: .ascii "\n"
.Lgate_nl_end:
.Lgate_sse3: .ascii "SSE3"
.Lgate_sse3_end:
.Lgate_ssse3: .ascii "SSSE3"
.Lgate_ssse3_end:
.Lgate_sse41: .ascii "SSE4.1"
.Lgate_sse41_end:
.Lgate_sse42: .ascii "SSE4.2"
.Lgate_sse42_end:
.Lgate_popcnt: .ascii "POPCNT"
.Lgate_popcnt_end:
.Lgate_cx16: .ascii "CX16"
.Lgate_cx16_end:
.Lgate_avx: .ascii "AVX"
.Lgate_avx_end:
.Lgate_f16c: .ascii "F16C"
.Lgate_f16c_end:
.Lgate_fma: .ascii "FMA"
.Lgate_fma_end:
.Lgate_osxsave: .ascii "OSXSAVE"
.Lgate_osxsave_end:
.Lgate_bmi: .ascii "BMI"
.Lgate_bmi_end:
.Lgate_avx2: .ascii "AVX2"
.Lgate_avx2_end:
.Lgate_bmi2: .ascii "BMI2"
.Lgate_bmi2_end:
.Lgate_avx512f: .ascii "AVX512F"
.Lgate_avx512f_end:
.Lgate_avx512bw: .ascii "AVX512BW"
.Lgate_avx512bw_end:
.Lgate_avx512cd: .ascii "AVX512CD"
.Lgate_avx512cd_end:
.Lgate_avx512dq: .ascii "AVX512DQ"
.Lgate_avx512dq_end:
.Lgate_avx512vl: .ascii "AVX512VL"
.Lgate_avx512vl_end:
.Lgate_movbe: .ascii "MOVBE"
.Lgate_movbe_end:
    .text
    .p2align 4

.macro CJCJ_GATE_CHECK reqbit, reg, mask, name, name_end
    testq $(1 << \reqbit), %r15
    jz .Lgate_skip\@
    testl $\mask, \reg
    jnz .Lgate_skip\@
    testl %r14d, %r14d
    jnz .Lgate_have_head\@
    movl $1, %eax
    movl $2, %edi
    leaq .Lgate_head(%rip), %rsi
    movl $(.Lgate_head_end-.Lgate_head), %edx
    syscall
.Lgate_have_head\@:
    movl $1, %eax
    movl $2, %edi
    leaq .Lgate_sep(%rip), %rsi
    movl $(.Lgate_sep_end-.Lgate_sep), %edx
    syscall
    movl $1, %eax
    movl $2, %edi
    leaq \name(%rip), %rsi
    movl $(\name_end-\name), %edx
    syscall
    movl $1, %r14d
.Lgate_skip\@:
.endm

    .globl  _CGP_cjcj_cpu_gate
    .type   _CGP_cjcj_cpu_gate, @function
_CGP_cjcj_cpu_gate:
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
    CJCJ_GATE_CHECK 0, %r12d, (1 << 0), .Lgate_sse3, .Lgate_sse3_end
    CJCJ_GATE_CHECK 1, %r12d, (1 << 9), .Lgate_ssse3, .Lgate_ssse3_end
    CJCJ_GATE_CHECK 2, %r12d, (1 << 19), .Lgate_sse41, .Lgate_sse41_end
    CJCJ_GATE_CHECK 3, %r12d, (1 << 20), .Lgate_sse42, .Lgate_sse42_end
    CJCJ_GATE_CHECK 4, %r12d, (1 << 23), .Lgate_popcnt, .Lgate_popcnt_end
    CJCJ_GATE_CHECK 5, %r12d, (1 << 13), .Lgate_cx16, .Lgate_cx16_end
    CJCJ_GATE_CHECK 6, %r12d, (1 << 28), .Lgate_avx, .Lgate_avx_end
    CJCJ_GATE_CHECK 7, %r12d, (1 << 29), .Lgate_f16c, .Lgate_f16c_end
    CJCJ_GATE_CHECK 8, %r12d, (1 << 12), .Lgate_fma, .Lgate_fma_end
    CJCJ_GATE_CHECK 9, %r12d, (1 << 27), .Lgate_osxsave, .Lgate_osxsave_end
    CJCJ_GATE_CHECK 10, %r13d, (1 << 3), .Lgate_bmi, .Lgate_bmi_end
    CJCJ_GATE_CHECK 11, %r13d, (1 << 5), .Lgate_avx2, .Lgate_avx2_end
    CJCJ_GATE_CHECK 12, %r13d, (1 << 8), .Lgate_bmi2, .Lgate_bmi2_end
    CJCJ_GATE_CHECK 13, %r13d, (1 << 16), .Lgate_avx512f, .Lgate_avx512f_end
    CJCJ_GATE_CHECK 14, %r13d, (1 << 30), .Lgate_avx512bw, .Lgate_avx512bw_end
    CJCJ_GATE_CHECK 15, %r13d, (1 << 28), .Lgate_avx512cd, .Lgate_avx512cd_end
    CJCJ_GATE_CHECK 16, %r13d, (1 << 17), .Lgate_avx512dq, .Lgate_avx512dq_end
    CJCJ_GATE_CHECK 17, %r13d, (1 << 31), .Lgate_avx512vl, .Lgate_avx512vl_end
    CJCJ_GATE_CHECK 18, %r12d, (1 << 22), .Lgate_movbe, .Lgate_movbe_end
    testl %r14d, %r14d
    jz .Lgate_ok
    movl $1, %eax
    movl $2, %edi
    leaq .Lgate_nl(%rip), %rsi
    movl $(.Lgate_nl_end-.Lgate_nl), %edx
    syscall
    movl $231, %eax
    movl $1, %edi
    syscall
.Lgate_ok:
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
.Lgate_return:
    retq
    .size   _CGP_cjcj_cpu_gate, .-_CGP_cjcj_cpu_gate

    .section .note.GNU-stack,"",@progbits
"#, options(att_syntax))
