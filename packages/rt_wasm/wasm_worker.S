// wasi-libc initializes __tls_base separately on the main and pthread stacks.
// Five u32 slots and one CjwExecContext (76 bytes) live in the TLS template.
    .globaltype __tls_base, i32
    .globl cjw_worker_base
cjw_worker_base:
    .functype cjw_worker_base () -> (i32)
    global.get __tls_base
    i32.const cjw_worker@TLSREL
    i32.add
    end_function

// Preserve the host's spawn contract. The argument is the wasi-libc startup
// block consumed by wasi_thread_start, not a task or a function pointer.
    .functype cjw_host_spawn (i32) -> (i32)
#ifdef CJW_JS
    .import_module cjw_host_spawn, env
    .import_name cjw_host_spawn, cjw_thread_spawn
#else
    .import_module cjw_host_spawn, wasi
    .import_name cjw_host_spawn, "thread-spawn"
#endif
    .globl cjw_default_spawn
cjw_default_spawn:
    .functype cjw_default_spawn (i32) -> (i32)
    local.get 0
    call cjw_host_spawn
    end_function

    .section .tbss.cjw_worker,"T",@
    .p2align 2
cjw_worker:
    .skip 96
    .size cjw_worker, 96
