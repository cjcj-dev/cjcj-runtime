package rt_wasm

// wasi-libc initializes __tls_base separately on the main and pthread stacks.
// The host consumes the wasi-libc startup block passed to wasi_thread_start.
@When[cjw_threads == "on"]
globalAsm(#"
    .globaltype __tls_base, i32
    .globl cjw_worker_base
cjw_worker_base:
    .functype cjw_worker_base () -> (i32)
    global.get __tls_base
    i32.const cjw_worker@TLSREL
    i32.add
    end_function

    .functype cjw_host_spawn (i32) -> (i32)
"#, options(att_syntax))

@When[cjw_threads == "on" && asm_os == "js"]
globalAsm(#"
    .import_module cjw_host_spawn, env
    .import_name cjw_host_spawn, cjw_thread_spawn
"#, options(att_syntax))

@When[cjw_threads == "on" && asm_os != "js"]
globalAsm(#"
    .import_module cjw_host_spawn, wasi
    .import_name cjw_host_spawn, "thread-spawn"
"#, options(att_syntax))

@When[cjw_threads == "on"]
globalAsm(#"
    .globl cjw_default_spawn
cjw_default_spawn:
    .functype cjw_default_spawn (i32) -> (i32)
    local.get 0
    call cjw_host_spawn
    end_function

    .section .tbss.cjw_worker,"T",@
"#, options(att_syntax))

@When[cjw_threads == "off"]
globalAsm(#"
    .globl cjw_worker_base
cjw_worker_base:
    .functype cjw_worker_base () -> (i32)
    i32.const cjw_worker
    end_function

    .section .bss.cjw_worker,"",@
"#, options(att_syntax))

// The compiler root and WORKER_ROOT share the first of five u32 slots,
// followed by the 76-byte CjwExecContext.
globalAsm(#"
    .p2align 2
    .globl __cj_root_top
    .type __cj_root_top,@object
cjw_worker:
__cj_root_top:
    .skip 96
    .size __cj_root_top, 4
    .size cjw_worker, 96
"#, options(att_syntax))
