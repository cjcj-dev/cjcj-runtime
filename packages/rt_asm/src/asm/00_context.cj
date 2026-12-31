// Register offsets used by the scheduler switch and exclusive-scope stubs.
// The PC, frame pointer, sizes and thread offsets are supplied by sched_layout.cj.
package rt_asm

@When[asm_arch == "x86_64"]
globalAsm(#"
    .equ LX64_CTX_RSP, 0x00
    .equ LX64_CTX_RBX, 0x10
    .equ LX64_CTX_R12, 0x20
    .equ LX64_CTX_R13, 0x28
    .equ LX64_CTX_R14, 0x30
    .equ LX64_CTX_R15, 0x38
    .equ LX64_CTX_MXCSR, 0x40
    .equ LX64_CTX_FPU_CW, 0x44
    .equ LX64_CTX_RDI, 0x48
    .equ LX64_CTX_RSI, 0x50
    .equ LX64_CTX_XMM6, 0x58
    .equ LX64_CTX_XMM7, 0x68
    .equ LX64_CTX_XMM8, 0x78
    .equ LX64_CTX_XMM9, 0x88
    .equ LX64_CTX_XMM10, 0x98
    .equ LX64_CTX_XMM11, 0xA8
    .equ LX64_CTX_XMM12, 0xB8
    .equ LX64_CTX_XMM13, 0xC8
    .equ LX64_CTX_XMM14, 0xD8
    .equ LX64_CTX_XMM15, 0xE8
    .equ LX64_CTX_GS_STACK_LOW, 0xF8
    .equ LX64_CTX_GS_STACK_HIGH, 0x100
    .equ LX64_CTX_GS_STACK_DEALLOC, 0x108
    .if LX64_CTX_FPU_CW + 4 != LX64_CTX_SIZE || LX64_CTX_GS_STACK_DEALLOC + 8 != LWIN64_CTX_SIZE
        .error "x86_64 scheduler context size mismatch"
    .endif
"#, options(att_syntax))

@When[asm_arch == "aarch64"]
globalAsm(#"
    .equ LA64_CTX_X18, 0x00
    .equ LA64_CTX_X19, 0x08
    .equ LA64_CTX_X20, 0x10
    .equ LA64_CTX_X21, 0x18
    .equ LA64_CTX_X22, 0x20
    .equ LA64_CTX_X23, 0x28
    .equ LA64_CTX_X24, 0x30
    .equ LA64_CTX_X25, 0x38
    .equ LA64_CTX_X26, 0x40
    .equ LA64_CTX_X27, 0x48
    .equ LA64_CTX_X28, 0x50
    .equ LA64_CTX_X30_LR, 0x60
    .equ LA64_CTX_SP, 0x70
    .equ LA64_CTX_D8, 0x78
    .equ LA64_CTX_D9, 0x80
    .equ LA64_CTX_D10, 0x88
    .equ LA64_CTX_D11, 0x90
    .equ LA64_CTX_D12, 0x98
    .equ LA64_CTX_D13, 0xa0
    .equ LA64_CTX_D14, 0xa8
    .equ LA64_CTX_D15, 0xb0
    .equ LA64_CTX_FPCR, 0xb8
    .if LA64_CTX_FPCR + 8 != LA64_CTX_SIZE
        .error "AArch64 scheduler context size mismatch"
    .endif
"#, options(att_syntax))

// Object-format helpers for the shared AArch64 sources. `.L` names are assembler
// temporaries; GlobalAsm.cmake spells them `L` for Mach-O. LTO merges the ELF
// units into one module, so helper macros are defined once.
@When[asm_arch == "aarch64" && asm_os != "darwin"]
globalAsm(#"
    .ifndef .La64_helpers
    .macro A64Raw name
    .globl  \name
\name:
    .endm
    .macro A64Entry name, align=2
    .p2align \align
    .globl  \name
    .type   \name, %function
\name:
    .endm
    .macro A64Func name, align=2
    A64Entry \name, \align
    .cfi_startproc
    .endm
    .macro A64Leaf name, align=2
    A64Entry \name, \align
    .endm
    .macro A64Size name
    .size   \name, .-\name
    .endm
    .macro A64LeafEnd name
    A64Size \name
    .endm
    .macro A64End name
    .cfi_endproc
    A64Size \name
    .endm
.macro A64Alias alias, name
    .globl \alias
    .set \alias, \name
.endm
.macro A64ElfAlias alias, name
    A64Alias \alias, \name
.endm
    .macro A64Label name
    A64Raw  \name
    .endm
    .macro A64Call name
    bl      \name
    .endm
    .macro A64CallRt name, ext=0
    .if \ext
    bl      \name
    .else
    bl      .L\name
    .endif
    .endm
    .macro A64Jump name
    b       \name
    .endm
    .macro A64Adr reg, name
    adr     \reg, \name
    .endm
    .macro A64Load reg, tmp, name
    adrp    \tmp, \name
    ldr     \reg, [\tmp, :lo12:\name]
    .endm
    .macro A64Store reg, tmp, name
    adrp    \tmp, \name
    str     \reg, [\tmp, :lo12:\name]
    .endm
    .macro A64Cfi op:vararg
    .cfi_\op
    .endm
    .macro A64Stp a, b, off
    A64StpCfi \a, \b, \off
    .endm
    .macro A64Ldp a, b, off
    A64LdpCfi \a, \b, \off
    .endm
    .endif
"#, options(att_syntax))

@When[asm_arch == "aarch64" && asm_os == "darwin"]
globalAsm(#"
    .subsections_via_symbols
    .equ .Ldarwin, 1
    .equ .Ldirect_throw, 1
    .macro A64Raw name
    .globl  _\name
_\name:
    .endm
    .macro A64Entry name, align=2
    .p2align \align
    A64Raw  \name
    .endm
    .macro A64Func name, align=2
    A64Entry \name, \align
    .cfi_startproc
    .endm
    .macro A64Leaf name, align=2
    A64Func \name, \align
    .endm
    .macro A64Size name
    .endm
    .macro A64End name
    .cfi_endproc
    .endm
    .macro A64LeafEnd name
    .cfi_endproc
    .endm
.macro A64Alias alias, name
    .globl _\alias
    .set _\alias, _\name
.endm
    .macro A64ElfAlias alias, name
    .endm
    // A public label inside a function must not start a new ld64 atom.
    .macro A64Label name
L_\name:
    .globl  _\name
    _\name = L_\name
    .endm
    .macro A64Call name
    bl      _\name
    .endm
    .macro A64CallRt name, ext=0
    bl      _\name
    .endm
    .macro A64Jump name
    b       _\name
    .endm
    .macro A64Adr reg, name
    adr     \reg, L_\name
    .endm
    .macro A64Load reg, tmp, name
    adrp    \tmp, _\name\()@PAGE
    ldr     \reg, [\tmp, _\name\()@PAGEOFF]
    .endm
    .macro A64Store reg, tmp, name
    adrp    \tmp, _\name\()@PAGE
    str     \reg, [\tmp, _\name\()@PAGEOFF]
    .endm
    .macro A64Cfi op:vararg
    .endm
    .macro A64Stp a, b, off
    stp     \a, \b, [sp, #\off]
    .endm
    .macro A64Ldp a, b, off
    ldp     \a, \b, [sp, #\off]
    .endm
"#, options(att_syntax))

@When[asm_arch == "aarch64"]
globalAsm(#"
    .ifndef .La64_helpers
    .equ .La64_helpers, 1
    .macro A64StpCfi a, b, off
    stp     \a, \b, [sp, #\off]
    .cfi_rel_offset \a, \off
    .cfi_rel_offset \b, \off+8
    .endm
    .macro A64LdpCfi a, b, off
    ldp     \a, \b, [sp, #\off]
    .cfi_restore \a
    .cfi_restore \b
    .endm
    .macro A64StpQ a, b, off
    stp     \a, \b, [sp, #\off]
    A64Cfi  rel_offset \a, \off
    A64Cfi  rel_offset \b, \off+0x10
    .endm
    .macro A64SignLr
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    paciasp
    .endif
    .endm
    .macro A64AuthLr
    .ifdef .LENABLE_BACKWARD_PTRAUTH_CFI
    autiasp
    .endif
    .endm
    .macro A64SignX9
    .ifdef .LENABLE_FORWARD_PTRAUTH_CFI
    mov     x16, sp
    mov     x17, x9
    pacia1716
    mov     x9, x17
    .endif
    .endm
    .macro A64AuthX9
    .ifdef .LENABLE_FORWARD_PTRAUTH_CFI
    mov     x16, sp
    mov     x17, x9
    autia1716
    mov     x9, x17
    .endif
    .endm
// Copy register pairs: dst, src, dst, src, ...
.macro A64Mov d, s, rest:vararg
    mov     \d, \s
    .ifnb \rest
    A64Mov \rest
    .endif
.endm
// Apply a load or store pair instruction to registers in consecutive slots.
.macro A64Regs op, base, off, step, a, b, rest:vararg
    \op \a, \b, [\base, #\off]
    .ifnb \rest
    A64Regs \op, \base, \off+\step, \step, \rest
    .endif
.endm
// The same for the A64Stp/A64Ldp macro family, which is relative to sp.
.macro A64Each op, off, step, a, b, rest:vararg
    \op \a, \b, \off
    .ifnb \rest
    A64Each \op, \off+\step, \step, \rest
    .endif
.endm
.macro A64StashArgs
    A64Mov x20, x0, x21, x1, x22, x2, x23, x3, x24, x4, x25, x5, x26, x6, x27, x7
.endm
.macro A64UnstashArgs
    A64Mov x0, x20, x1, x21, x2, x22, x3, x23, x4, x24, x5, x25, x6, x26, x7, x27
.endm
    // CjSafepointFrameA64: x0-x17 at 0x10, x20-x27 at 0xb0, q0-q31 at 0x110.
.macro A64XRegs op
    A64Each \op, 0x10, 16, x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15, x16, x17
.endm
.macro A64HighRegs op
    A64Each \op, 0xb0, 16, x20, x21, x22, x23, x24, x25, x26, x27
.endm
.macro A64QRegs op
    A64Regs \op, sp, 0x110, 32, q0, q1, q2, q3, q4, q5, q6, q7, q8, q9, q10, q11, q12, q13, q14, q15
    A64Regs \op, sp, 0x210, 32, q16, q17, q18, q19, q20, q21, q22, q23, q24, q25, q26, q27, q28, q29, q30, q31
.endm
    .endif
"#, options(att_syntax))
