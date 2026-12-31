// Shared x86_64 assembly vocabulary for ELF, Mach-O and COFF.
//
// GlobalAsm.cmake places this file before every x86_64 unit. It emits no bytes.
// The first half selects the platform's symbol, section and directive syntax;
// the second half holds the frame and register-save sequences. For Mach-O,
// GlobalAsm.cmake also lowers `.Lfoo` to `Lfoo` and `foo@PLT` to `_foo`.
//
// Mach-O pitfalls these helpers encode:
//   - A non-private label starts a new atom, so labels inside a function must be
//     `_name = L_name` assignments (see Mark).
//   - `$0`-`$9` in a .macro without parameters expands to nothing.
package rt_asm

// Whole-program LTO concatenates the units, so define everything only once.
@When[asm_arch == "x86_64"]
globalAsm(".ifndef .Lx86_64_vocabulary", options(att_syntax))

@When[asm_os == "linux"]
globalAsm(".equ .Llinux, 1", options(att_syntax))
@When[asm_os == "ohos"]
globalAsm(".equ .Lohos, 1", options(att_syntax))
@When[asm_os == "darwin"]
globalAsm(#"
    .equ .Ldarwin, 1
    .equ .Ldirect_throw, 1
"#, options(att_syntax))

@When[asm_arch == "x86_64" && asm_os == "darwin"]
globalAsm(#"
.macro Global name
    .globl _\name
.endm
.macro Label name
_\name:
.endm
.macro Alias name, target
    .globl _\name
    .set _\name, _\target
.endm
.macro Func name
    .globl _\name
_\name:
    .cfi_startproc
.endm
.macro EndFunc name
    .cfi_endproc
.endm
.macro Leaf name
    Func \name
.endm
.macro EndLeaf
    .cfi_endproc
.endm
.macro Mark name
L_\name:
    .globl _\name
    _\name = L_\name
.endm
.macro DataLabel name
    .globl _\name
_\name:
\name:
.endm
.macro BssSection
    .section __DATA,__bss
.endm
.macro ConstSection
    .section __TEXT,__const
.endm
.macro TextSection
    .section __TEXT,__text,regular,pure_instructions
.endm
.macro EndAsm
    .subsections_via_symbols
.endm
.macro ReadThreadBase reg
    movq    %gs:0, %\reg
.endm
"#, options(att_syntax))

@When[asm_arch == "x86_64" && asm_os != "darwin" && asm_os != "windows"]
globalAsm(#"
.macro Global name
    .globl \name
.endm
.macro Label name
\name:
.endm
.macro Alias name, target
    .globl \name
    .set \name, \target
.endm
.macro Func name
    .globl \name
    .type \name, @function
\name:
    .cfi_startproc
.endm
.macro EndFunc name
    .cfi_endproc
    .size \name, .-\name
.endm
.macro Leaf name
    .globl \name
    .type \name, @function
\name:
.endm
.macro EndLeaf
.endm
.macro Mark name
    .globl \name
\name:
.L_\name:
.endm
.macro DataLabel name
\name:
.endm
.macro BssSection
    .bss
.endm
.macro ConstSection
    .section .rodata
.endm
.macro TextSection
    .text
.endm
.macro EndAsm
    .section .note.GNU-stack,"",@progbits
.endm
.macro ReadThreadBase reg
    movq    %fs:0, %\reg
.endm
"#, options(att_syntax))

@When[asm_arch == "x86_64" && asm_os == "windows"]
globalAsm(#"
.macro Mark name
    .globl \name
\name:
.endm
.macro ConstSection
    .section .rdata,"dr"
.endm
.macro TextSection
    .text
.endm
"#, options(att_syntax))

@When[asm_arch == "x86_64"]
globalAsm(#"
// One-instruction leaf function.
.macro LeafOp name, insn:vararg
    Leaf \name
    \insn
    retq
    EndLeaf
.endm

// Store or load consecutive 8-byte slots, starting at off(%base).
.macro SpillAt off, step, base, regs:vararg
    .set .Lslot, \off
    .irp r, \regs
    movq    %\r, .Lslot(%\base)
    .set .Lslot, .Lslot + (\step)
    .endr
.endm
.macro ReloadAt off, step, base, regs:vararg
    .set .Lslot, \off
    .irp r, \regs
    movq    .Lslot(%\base), %\r
    .set .Lslot, .Lslot + (\step)
    .endr
.endm
// The common case descends from %rbp.
.macro Spill off, regs:vararg
    SpillAt \off, -8, rbp, \regs
.endm
.macro Reload off, regs:vararg
    ReloadAt \off, -8, rbp, \regs
.endm
// Store or load xmm<first>..xmm<last> in consecutive 16-byte slots.
.macro SpillXMM first, last, off, step=-16, base=rbp, op=movapd
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
    .if (\n >= \first) && (\n <= \last)
    \op     %xmm\n, (\off) + (\step) * (\n - \first)(%\base)
    .endif
    .endr
.endm
.macro ReloadXMM first, last, off, step=-16, base=rbp, op=movapd
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
    .if (\n >= \first) && (\n <= \last)
    \op     (\off) + (\step) * (\n - \first)(%\base), %xmm\n
    .endif
    .endr
.endm

// DWARF frame setup and teardown.
.macro Enter frame=0
    pushq   %rbp
    .cfi_def_cfa_offset 16
    .cfi_offset %rbp, -16
    movq    %rsp, %rbp
    .cfi_def_cfa_register %rbp
    .if \frame
    subq    $\frame, %rsp
    .endif
.endm
.macro Leave
    popq    %rbp
    .cfi_def_cfa %rsp, 8
    retq
.endm
// System V callee-saved registers: %r15 at off(%rbp), then downwards.
.macro SaveCallee off
    Spill   \off, r15, r14, r13, r12, rbx
    .cfi_rel_offset %rbx, \off - 32
    .cfi_rel_offset %r12, \off - 24
    .cfi_rel_offset %r13, \off - 16
    .cfi_rel_offset %r14, \off - 8
    .cfi_rel_offset %r15, \off
.endm
.macro RestoreCallee off
    Reload  \off, r15, r14, r13, r12, rbx
.endm
.macro PushCfi regs:vararg
    .irp r, \regs
    pushq   %\r
    .cfi_adjust_cfa_offset 8
    .endr
.endm
.macro PopCfi regs:vararg
    .irp r, \regs
    popq    %\r
    .cfi_adjust_cfa_offset -8
    .endr
.endm
// CPU feature gate shared by the ELF, Mach-O and COFF entry points, which supply
// GateOpen and GateWrite. Expects the required-feature mask in req and %r14d = 0.
.macro GateCheck reqbit, reg, bit, name, text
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
    GateOpen -12
    GateWrite .Lgate_head
.Lgate_have_head\@:
    GateWrite .Lgate_sep
    GateWrite .Lgate_\name
    movl $1, %r14d
.Lgate_skip\@:
.endm
.macro GateProbe req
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
    btq $63, %\req
    jnc .Lgate_no_forced_missing
    andl $~(1 << 16), %r13d
.Lgate_no_forced_missing:
    xorl %r11d, %r11d
    testl $((1 << 6) | (1 << 7) | (1 << 8) | (1 << 11) | (0x1f << 13)), %\req\()d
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
    GateCheck 0, %r12d, 0, sse3, "SSE3"
    GateCheck 1, %r12d, 9, ssse3, "SSSE3"
    GateCheck 2, %r12d, 19, sse41, "SSE4.1"
    GateCheck 3, %r12d, 20, sse42, "SSE4.2"
    GateCheck 4, %r12d, 23, popcnt, "POPCNT"
    GateCheck 5, %r12d, 13, cx16, "CX16"
    GateCheck 6, %r12d, 28, avx, "AVX"
    GateCheck 7, %r12d, 29, f16c, "F16C"
    GateCheck 8, %r12d, 12, fma, "FMA"
    GateCheck 9, %r12d, 27, osxsave, "OSXSAVE"
    GateCheck 10, %r13d, 3, bmi, "BMI"
    GateCheck 11, %r13d, 5, avx2, "AVX2"
    GateCheck 12, %r13d, 8, bmi2, "BMI2"
    GateCheck 13, %r13d, 16, avx512f, "AVX512F"
    GateCheck 14, %r13d, 30, avx512bw, "AVX512BW"
    GateCheck 15, %r13d, 28, avx512cd, "AVX512CD"
    GateCheck 16, %r13d, 17, avx512dq, "AVX512DQ"
    GateCheck 17, %r13d, 31, avx512vl, "AVX512VL"
    GateCheck 18, %r12d, 22, movbe, "MOVBE"
.endm
// Push the stack arguments in (%r13, %r14) from the top down, clobbering %r15.
.macro CopyArgs tag
.L_\tag\()_copy:
    cmpq    %r13, %r14
    jle     .L_\tag\()_copy_end
    subq    $8, %r14
    movq    0(%r14), %r15
    pushq   %r15
    jmp     .L_\tag\()_copy
.L_\tag\()_copy_end:
.endm
.macro GateStrings head
    ConstSection
    .Lgate_head: .ascii "\head"
.Lgate_head_end:
    .Lgate_sep: .ascii " "
.Lgate_sep_end:
    .Lgate_nl: .ascii "\n"
.Lgate_nl_end:
    TextSection
.endm
    .equ .Lx86_64_vocabulary, 1
    .endif
"#, options(att_syntax))
