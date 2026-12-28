// Baseline-ISA startup CPU gate for AArch64.
// The gate is Linux-freestanding: it reads AT_HWCAP from /proc/self/auxv with
// openat/read/close syscalls and reports failures with write/exit_group.

package rt_asm

@When[asm_arch == "aarch64" && (asm_os == "linux" || asm_os == "ohos" || asm_os == "android")]
globalAsm(#"
    .section .rodata
.Lgate_auxv_path: .asciz "/proc/self/auxv"
.Lgate_head: .ascii "cjcj: CPU feature check failed; missing:"
.Lgate_head_end:
.Lgate_sep: .ascii " "
.Lgate_sep_end:
.Lgate_nl: .ascii "\n"
.Lgate_nl_end:
.Lgate_lse: .ascii "LSE"
.Lgate_lse_end:
    .text
    .p2align 2
    .globl  _CGP_cjcj_cpu_gate
    .type   _CGP_cjcj_cpu_gate, %function
_CGP_cjcj_cpu_gate:
    cbz x0, .Lgate_return
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    stp x29, x30, [sp, #-16]!
    mov x19, x0
    mov x20, xzr
    sub sp, sp, #512

    // openat(AT_FDCWD, "/proc/self/auxv", O_RDONLY, 0)
    mov x0, #-100
    adrp x1, .Lgate_auxv_path
    add x1, x1, :lo12:.Lgate_auxv_path
    mov x2, #0
    mov x3, #0
    mov x8, #56
    svc #0
    cmp x0, #0
    b.lt .Lgate_auxv_unavailable
    mov x21, x0

    // read(fd, buffer, 512), then scan 16-byte (type, value) pairs for
    // AT_HWCAP (16). A missing or short auxv is handled as an unavailable
    // feature source and returns without dereferencing anything external.
    mov x0, x21
    mov x1, sp
    mov x2, #512
    mov x8, #63
    svc #0
    cmp x0, #0
    b.le .Lgate_close_unavailable
    mov x1, sp
    add x2, sp, x0
.Lgate_auxv_scan:
    cmp x1, x2
    b.hs .Lgate_close
    ldp x3, x4, [x1], #16
    cbz x3, .Lgate_close
    cmp x3, #16
    b.ne .Lgate_auxv_scan
    mov x20, x4
.Lgate_close:
    mov x0, x21
    mov x8, #57
    svc #0
    b .Lgate_check
.Lgate_close_unavailable:
    mov x0, x21
    mov x8, #57
    svc #0
.Lgate_auxv_unavailable:
    // /proc/self/auxv is optional for freestanding startup. Do not leave a
    // syscall error or an unresolved libc call on the caller's return path.
    add sp, sp, #512
    ldp x29, x30, [sp], #16
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
.Lgate_return:
    ret

.Lgate_check:
    tbz x19, #32, .Lgate_return_auxv
    tst x20, #(1 << 8)
    b.ne .Lgate_return_auxv
    // Bit 63 is reserved for the surgical negative test, production codegen
    // never emits it. A missing LSE feature always takes the diagnostic path.
.Lgate_report:
    mov x0, #2
    adrp x1, .Lgate_head
    add x1, x1, :lo12:.Lgate_head
    mov x2, #(.Lgate_head_end-.Lgate_head)
    mov x8, #64
    svc #0
    mov x0, #2
    adrp x1, .Lgate_sep
    add x1, x1, :lo12:.Lgate_sep
    mov x2, #(.Lgate_sep_end-.Lgate_sep)
    mov x8, #64
    svc #0
    mov x0, #2
    adrp x1, .Lgate_lse
    add x1, x1, :lo12:.Lgate_lse
    mov x2, #(.Lgate_lse_end-.Lgate_lse)
    mov x8, #64
    svc #0
    mov x0, #2
    adrp x1, .Lgate_nl
    add x1, x1, :lo12:.Lgate_nl
    mov x2, #(.Lgate_nl_end-.Lgate_nl)
    mov x8, #64
    svc #0
    mov x0, #1
    mov x8, #94
    svc #0
.Lgate_return_auxv:
    add sp, sp, #512
    ldp x29, x30, [sp], #16
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    b .Lgate_return
    .size   _CGP_cjcj_cpu_gate, .-_CGP_cjcj_cpu_gate

    .section .note.GNU-stack,"",@progbits
"#, options(att_syntax))
