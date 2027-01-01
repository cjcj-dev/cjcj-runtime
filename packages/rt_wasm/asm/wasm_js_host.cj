package rt_wasm

// JavaScript host imports for wasm32-js. build.cj archives this unit for that target only.
// Each trampoline keeps the import attributes in one object. The linker drops unused ones.
@When[asm_os == "js"]
globalAsm(#"
    .functype cjw_js_import_write (i32, i32, i32) -> (i32)
    .import_module cjw_js_import_write, cj
    .import_name cjw_js_import_write, write
    .globl cjw_js_write
cjw_js_write:
    .functype cjw_js_write (i32, i32, i32) -> (i32)
    local.get 0
    local.get 1
    local.get 2
    call cjw_js_import_write
    end_function

    .functype cjw_js_import_read (i32, i32, i32) -> (i32)
    .import_module cjw_js_import_read, cj
    .import_name cjw_js_import_read, read
    .globl cjw_js_read
cjw_js_read:
    .functype cjw_js_read (i32, i32, i32) -> (i32)
    local.get 0
    local.get 1
    local.get 2
    call cjw_js_import_read
    end_function

    .functype cjw_js_import_clock_wall_ns () -> (i64)
    .import_module cjw_js_import_clock_wall_ns, cj
    .import_name cjw_js_import_clock_wall_ns, clock_wall_ns
    .globl cjw_js_clock_wall_ns
cjw_js_clock_wall_ns:
    .functype cjw_js_clock_wall_ns () -> (i64)
    call cjw_js_import_clock_wall_ns
    end_function

    .functype cjw_js_import_clock_mono_ns () -> (i64)
    .import_module cjw_js_import_clock_mono_ns, cj
    .import_name cjw_js_import_clock_mono_ns, clock_mono_ns
    .globl cjw_js_clock_mono_ns
cjw_js_clock_mono_ns:
    .functype cjw_js_clock_mono_ns () -> (i64)
    call cjw_js_import_clock_mono_ns
    end_function

    .functype cjw_js_import_random_fill (i32, i32) -> (i32)
    .import_module cjw_js_import_random_fill, cj
    .import_name cjw_js_import_random_fill, random_fill
    .globl cjw_js_random_fill
cjw_js_random_fill:
    .functype cjw_js_random_fill (i32, i32) -> (i32)
    local.get 0
    local.get 1
    call cjw_js_import_random_fill
    end_function

    .functype cjw_js_import_sleep_ms (i64) -> (i32)
    .import_module cjw_js_import_sleep_ms, cj
    .import_name cjw_js_import_sleep_ms, sleep_ms
    .globl cjw_js_sleep_ms
cjw_js_sleep_ms:
    .functype cjw_js_sleep_ms (i64) -> (i32)
    local.get 0
    call cjw_js_import_sleep_ms
    end_function

    .functype cjw_js_import_exit (i32) -> ()
    .import_module cjw_js_import_exit, cj
    .import_name cjw_js_import_exit, exit
    .globl cjw_js_exit
cjw_js_exit:
    .functype cjw_js_exit (i32) -> ()
    local.get 0
    call cjw_js_import_exit
    end_function

    .functype cjw_js_import_panic (i32, i32) -> ()
    .import_module cjw_js_import_panic, cj
    .import_name cjw_js_import_panic, panic
    .globl cjw_js_panic
cjw_js_panic:
    .functype cjw_js_panic (i32, i32) -> ()
    local.get 0
    local.get 1
    call cjw_js_import_panic
    end_function

    .functype cjw_js_import_args_count () -> (i32)
    .import_module cjw_js_import_args_count, cj
    .import_name cjw_js_import_args_count, args_count
    .globl cjw_js_args_count
cjw_js_args_count:
    .functype cjw_js_args_count () -> (i32)
    call cjw_js_import_args_count
    end_function

    .functype cjw_js_import_args_len (i32) -> (i32)
    .import_module cjw_js_import_args_len, cj
    .import_name cjw_js_import_args_len, args_len
    .globl cjw_js_args_len
cjw_js_args_len:
    .functype cjw_js_args_len (i32) -> (i32)
    local.get 0
    call cjw_js_import_args_len
    end_function

    .functype cjw_js_import_args_read (i32, i32) -> (i32)
    .import_module cjw_js_import_args_read, cj
    .import_name cjw_js_import_args_read, args_read
    .globl cjw_js_args_read
cjw_js_args_read:
    .functype cjw_js_args_read (i32, i32) -> (i32)
    local.get 0
    local.get 1
    call cjw_js_import_args_read
    end_function

    .functype cjw_js_import_env_count () -> (i32)
    .import_module cjw_js_import_env_count, cj
    .import_name cjw_js_import_env_count, env_count
    .globl cjw_js_env_count
cjw_js_env_count:
    .functype cjw_js_env_count () -> (i32)
    call cjw_js_import_env_count
    end_function

    .functype cjw_js_import_env_len (i32) -> (i32)
    .import_module cjw_js_import_env_len, cj
    .import_name cjw_js_import_env_len, env_len
    .globl cjw_js_env_len
cjw_js_env_len:
    .functype cjw_js_env_len (i32) -> (i32)
    local.get 0
    call cjw_js_import_env_len
    end_function

    .functype cjw_js_import_env_read (i32, i32) -> (i32)
    .import_module cjw_js_import_env_read, cj
    .import_name cjw_js_import_env_read, env_read
    .globl cjw_js_env_read
cjw_js_env_read:
    .functype cjw_js_env_read (i32, i32) -> (i32)
    local.get 0
    local.get 1
    call cjw_js_import_env_read
    end_function

"#, options(att_syntax))

// The __wasi_* entry points without a JavaScript counterpart. Together with
// wasm_js_host.cj they replace every definition in wasi-libc's __wasilibc_real.o,
// so that object and its wasi_snapshot_preview1 imports are never linked.
// Only descriptors 0 to 2 exist. There are no preopened directories.
@When[asm_os == "js"]
globalAsm(#"
    // Return \err for a standard stream, EBADF for any other descriptor.
    .macro stream name, sig, err
    .globl \name
\name:
    .functype \name \sig
    i32.const \err
    i32.const 8
    local.get 0
    i32.const 3
    i32.lt_u
    i32.select
    end_function
    .endm

    // No directory descriptor can be valid.
    .macro nodir name, sig
    .globl \name
\name:
    .functype \name \sig
    i32.const 8
    end_function
    .endm

    stream __wasi_fd_advise, "(i32, i64, i64, i32) -> (i32)", 70
    stream __wasi_fd_allocate, "(i32, i64, i64) -> (i32)", 70
    stream __wasi_fd_close, "(i32) -> (i32)", 0
    stream __wasi_fd_datasync, "(i32) -> (i32)", 0
    stream __wasi_fd_fdstat_set_flags, "(i32, i32) -> (i32)", 58
    stream __wasi_fd_fdstat_set_rights, "(i32, i64, i64) -> (i32)", 58
    stream __wasi_fd_filestat_set_size, "(i32, i64) -> (i32)", 28
    stream __wasi_fd_filestat_set_times, "(i32, i64, i64, i32) -> (i32)", 58
    stream __wasi_fd_pread, "(i32, i32, i32, i64, i32) -> (i32)", 70
    stream __wasi_fd_pwrite, "(i32, i32, i32, i64, i32) -> (i32)", 70
    stream __wasi_fd_readdir, "(i32, i32, i32, i64, i32) -> (i32)", 54
    stream __wasi_fd_renumber, "(i32, i32) -> (i32)", 58
    stream __wasi_fd_seek, "(i32, i64, i32, i32) -> (i32)", 70
    stream __wasi_fd_sync, "(i32) -> (i32)", 0
    stream __wasi_fd_tell, "(i32, i32) -> (i32)", 70
    stream __wasi_sock_accept, "(i32, i32, i32) -> (i32)", 57
    stream __wasi_sock_recv, "(i32, i32, i32, i32, i32, i32) -> (i32)", 57
    stream __wasi_sock_send, "(i32, i32, i32, i32, i32) -> (i32)", 57
    stream __wasi_sock_shutdown, "(i32, i32) -> (i32)", 57

    nodir __wasi_fd_prestat_get, "(i32, i32) -> (i32)"
    nodir __wasi_fd_prestat_dir_name, "(i32, i32, i32) -> (i32)"
    nodir __wasi_path_create_directory, "(i32, i32) -> (i32)"
    nodir __wasi_path_filestat_get, "(i32, i32, i32, i32) -> (i32)"
    nodir __wasi_path_filestat_set_times, "(i32, i32, i32, i64, i64, i32) -> (i32)"
    nodir __wasi_path_link, "(i32, i32, i32, i32, i32) -> (i32)"
    nodir __wasi_path_open, "(i32, i32, i32, i32, i64, i64, i32, i32) -> (i32)"
    nodir __wasi_path_readlink, "(i32, i32, i32, i32, i32) -> (i32)"
    nodir __wasi_path_remove_directory, "(i32, i32) -> (i32)"
    nodir __wasi_path_rename, "(i32, i32, i32, i32) -> (i32)"
    nodir __wasi_path_symlink, "(i32, i32, i32) -> (i32)"
    nodir __wasi_path_unlink_file, "(i32, i32) -> (i32)"

    .globl __wasi_sched_yield
__wasi_sched_yield:
    .functype __wasi_sched_yield () -> (i32)
    i32.const 0
    end_function

    // The host leaves by throwing, and a guest catch_all can swallow that exception.
    // The uncaught-exception path then exits again, so keep the first code.
    .globl __wasi_proc_exit
__wasi_proc_exit:
    .functype __wasi_proc_exit (i32) -> ()
    i32.const cjw_js_exit_state
    i32.load 0
    i32.eqz
    if
    i32.const cjw_js_exit_state
    i32.const 1
    i32.store 0
    i32.const cjw_js_exit_state
    local.get 0
    i32.store 4
    end_if
    i32.const cjw_js_exit_state
    i32.load 4
    call cjw_js_exit
    unreachable
    end_function
"#, options(att_syntax))

// pthread_create in the threads libc shares the runtime's worker hook.
@When[cjw_threads == "on" && asm_os == "js"]
globalAsm(#"
    .functype cjw_default_spawn (i32) -> (i32)
    .globl __wasi_thread_spawn
__wasi_thread_spawn:
    .functype __wasi_thread_spawn (i32) -> (i32)
    local.get 0
    call cjw_default_spawn
    end_function
"#, options(att_syntax))

// Keep data last: later functions would otherwise land in this section.
@When[asm_os == "js"]
globalAsm(#"
    .section .bss.cjw_js_exit_state,"",@
    .p2align 2
    .type cjw_js_exit_state,@object
cjw_js_exit_state:
    .skip 8
    .size cjw_js_exit_state, 8
"#, options(att_syntax))
