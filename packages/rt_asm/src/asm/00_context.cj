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

// Like FreestandingStructTiStub in the ELF bridge, supply private storage
// for unused trailing thisTypeInfo pointers on cross-package value calls.
@When[asm_os == "darwin"]
globalAsm(#"
    .const
    .p2align 3
    .private_extern "_rt_loader:TimBoundList.ti"
"_rt_loader:TimBoundList.ti":
    .space 96
    .private_extern "_rt_obj:PrologueRegStream.ti"
"_rt_obj:PrologueRegStream.ti":
    .space 96
    .private_extern "_rt_obj:StackSlotStream.ti"
"_rt_obj:StackSlotStream.ti":
    .space 96
    .private_extern "_rt_zgc_cycle:ZMarkStats.ti"
"_rt_zgc_cycle:ZMarkStats.ti":
    .space 96
"#, options(att_syntax))
