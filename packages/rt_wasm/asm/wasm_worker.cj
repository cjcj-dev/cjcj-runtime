package rt_wasm

// wasi-libc clockid_t is a pointer to a descriptor, including on wasm32-js.
globalAsm(#"
    .globl cjw_monotonic_clock_id
cjw_monotonic_clock_id:
    .functype cjw_monotonic_clock_id () -> (i32)
    i32.const _CLOCK_MONOTONIC
    end_function

    // Linear memory has no query for its declared maximum. The final
    // linker can override this default with the module's page limit.
    .weak cjw_memory_max_pages
cjw_memory_max_pages:
    .functype cjw_memory_max_pages () -> (i32)
    i32.const 65535
    end_function

    // Direct Wasm `memory.size 0` query (returns exact 0..65536 pages without
    // sbrk(0) 32-bit byte-wrap at 4 GiB / 65536 pages).
    .globl cjw_wasm_memory_size_pages
cjw_wasm_memory_size_pages:
    .functype cjw_wasm_memory_size_pages () -> (i32)
    memory.size 0
    end_function
"#, options(att_syntax))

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

    .globl cjw_default_atomic_wait32
cjw_default_atomic_wait32:
    .functype cjw_default_atomic_wait32 (i32, i32, i64) -> (i32)
    local.get 0
    local.get 1
    local.get 2
    memory.atomic.wait32 0
    end_function

    .globl cjw_default_atomic_notify
cjw_default_atomic_notify:
    .functype cjw_default_atomic_notify (i32, i32) -> (i32)
    local.get 0
    local.get 1
    memory.atomic.notify 0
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
// followed by the 76-byte CjwExecContext and four per-worker JSPI/EH u32 slots
// (WORKER_ACTIVE_FIBER@96, WORKER_HOST_SUSPENSION@100, WORKER_SYNC_FIBER@104,
// WORKER_UNWIND_EXC@108). Total = 116 bytes (4-byte aligned).
globalAsm(#"
    .p2align 2
    .globl __cj_root_top
    .type __cj_root_top,@object
cjw_worker:
__cj_root_top:
    .skip 116
    .size __cj_root_top, 4
    .size cjw_worker, 116
"#, options(att_syntax))
