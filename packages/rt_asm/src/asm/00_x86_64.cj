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
    .equ .Lx86_64_vocabulary, 1
    .endif
"#, options(att_syntax))
