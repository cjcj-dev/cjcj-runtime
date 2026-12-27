// Compatibility archive ABI version. All executable code lives in the runtime.
#if defined(__APPLE__)
#define PREFIX(x) _##x
#define NAME(x) PREFIX(x)
    .const
#elif defined(_WIN32)
#define NAME(x) x
    .section .rdata,"dr"
#else
#define NAME(x) x
    .section .note.GNU-stack,"",%progbits
    .section .rodata
#endif
    .globl NAME(CJCJ_MARKER)
NAME(CJCJ_MARKER):
    .long 1
