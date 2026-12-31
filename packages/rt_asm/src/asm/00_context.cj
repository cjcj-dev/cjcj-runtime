// Register offsets used by the scheduler switch and exclusive-scope stubs.
// The PC, frame pointer, sizes and thread offsets are supplied by sched_live.cj.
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
    .macro A64ElfAlias alias, name
    .globl  \alias
    .set    \alias, \name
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
    .macro A64Addr reg, name
    adrp    \reg, \name
    add     \reg, \reg, :lo12:\name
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
    .macro A64Addr reg, name
    adrp    \reg, _\name\()@PAGE
    add     \reg, \reg, _\name\()@PAGEOFF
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
    .macro A64StashArgs
    mov     x20, x0
    mov     x21, x1
    mov     x22, x2
    mov     x23, x3
    mov     x24, x4
    mov     x25, x5
    mov     x26, x6
    mov     x27, x7
    .endm
    .macro A64UnstashArgs
    mov     x0, x20
    mov     x1, x21
    mov     x2, x22
    mov     x3, x23
    mov     x4, x24
    mov     x5, x25
    mov     x6, x26
    mov     x7, x27
    .endm
    // CjSafepointFrameA64: x0-x17 at 0x10, x20-x27 at 0xb0, q0-q31 at 0x110.
    .macro A64XRegs op
    \op     x0,  x1,  0x10
    \op     x2,  x3,  0x20
    \op     x4,  x5,  0x30
    \op     x6,  x7,  0x40
    \op     x8,  x9,  0x50
    \op     x10, x11, 0x60
    \op     x12, x13, 0x70
    \op     x14, x15, 0x80
    \op     x16, x17, 0x90
    .endm
    .macro A64HighRegs op
    \op     x20, x21, 0xb0
    \op     x22, x23, 0xc0
    \op     x24, x25, 0xd0
    \op     x26, x27, 0xe0
    .endm
    .macro A64QRegs op
    \op     q0,  q1,  [sp, #0x110]
    \op     q2,  q3,  [sp, #0x130]
    \op     q4,  q5,  [sp, #0x150]
    \op     q6,  q7,  [sp, #0x170]
    \op     q8,  q9,  [sp, #0x190]
    \op     q10, q11, [sp, #0x1b0]
    \op     q12, q13, [sp, #0x1d0]
    \op     q14, q15, [sp, #0x1f0]
    \op     q16, q17, [sp, #0x210]
    \op     q18, q19, [sp, #0x230]
    \op     q20, q21, [sp, #0x250]
    \op     q22, q23, [sp, #0x270]
    \op     q24, q25, [sp, #0x290]
    \op     q26, q27, [sp, #0x2b0]
    \op     q28, q29, [sp, #0x2d0]
    \op     q30, q31, [sp, #0x2f0]
    .endm
    .endif
"#, options(att_syntax))
