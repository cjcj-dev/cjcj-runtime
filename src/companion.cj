// Each compatibility archive owns just one read-only version marker.
package companion

@When[asm_os == "darwin"]
globalAsm(".const", options(att_syntax))
@When[asm_os == "windows"]
globalAsm(".section .rdata,\"dr\"", options(att_syntax))
@When[asm_os != "darwin" && asm_os != "windows"]
globalAsm(".section .rodata", options(att_syntax))

@When[asm_os == "darwin" && archive == "thread"]
globalAsm(".globl _cjcj_thread_archive_v1\n_cjcj_thread_archive_v1:", options(att_syntax))
@When[asm_os == "darwin" && archive == "aio"]
globalAsm(".globl _cjcj_aio_archive_v1\n_cjcj_aio_archive_v1:", options(att_syntax))
@When[asm_os != "darwin" && archive == "thread"]
globalAsm(".globl cjcj_thread_archive_v1\ncjcj_thread_archive_v1:", options(att_syntax))
@When[asm_os != "darwin" && archive == "aio"]
globalAsm(".globl cjcj_aio_archive_v1\ncjcj_aio_archive_v1:", options(att_syntax))

globalAsm(".long 1", options(att_syntax))
