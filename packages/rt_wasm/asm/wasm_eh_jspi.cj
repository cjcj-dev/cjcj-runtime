package rt_wasm

// Wasm32 exception handling (`__cpp_exception`, `cjw_wasm_throw`,
// `cjw_call_catching`, `cjw_call_with_cleanup`) and JSPI fiber stack-pivot
// trampolines (`cjw_jspi_entry`, `cjw_fiber_import`).
//
// Encoding matches `cjc` (`ToolOptions.cj` / `FrontendBridge.cj`):
//   - `wasm32-wasi` and `wasm32-js`: legacy Wasm EH (`try` / `catch_all` / `rethrow 0`).
//   - `wasm32-wasip2` and `wasm32-wasip3`: standard Wasm EH (`try_table` / `exnref` / `throw_ref`).
//
// Both encodings share `.tagtype __cpp_exception i32` and `throw __cpp_exception`.
// Define `__cpp_exception` weak+hidden so standalone links resolve without
// exporting it under `--export-dynamic`, while yielding to libunwind if linked.
globalAsm(#"
    .globaltype __stack_pointer, i32
    .weak __cpp_exception
    .hidden __cpp_exception
    .tagtype __cpp_exception i32
__cpp_exception:

    .functype cjw_fiber_create (i32) -> (i32)
    .functype cjw_fiber_destroy (i32, i32) -> ()
    .functype cjw_fiber_destroy_unwind (i32, i32) -> ()
    .functype cjw_fiber_suspend (i32, i32) -> (i32)
    .functype cjw_fiber_resume (i32, i32) -> ()
    .functype cjw_fiber_resume_unwind (i32, i32, i32) -> ()

    .section .text.cjw_wasm_throw,"",@
    .hidden cjw_wasm_throw
    .globl cjw_wasm_throw
    .type cjw_wasm_throw,@function
cjw_wasm_throw:
    .functype cjw_wasm_throw (i32) -> ()
    local.get 0
    throw __cpp_exception
    end_function

    .section .text.cjw_wasm_sp,"",@
    .hidden cjw_wasm_sp
    .globl cjw_wasm_sp
    .type cjw_wasm_sp,@function
cjw_wasm_sp:
    .functype cjw_wasm_sp () -> (i32)
    global.get __stack_pointer
    end_function
"#, options(att_syntax))

// Core-module targets (`wasm32-wasi`, `wasm32-js`): legacy EH (`try` / `catch_all` / `rethrow`).
@When[asm_os != "wasip2" && asm_os != "wasip3"]
globalAsm(#"
    // bool cjw_call_catching(CjwCall call, void* data): false if `call` threw.
    .section .text.cjw_call_catching,"",@
    .hidden cjw_call_catching
    .globl cjw_call_catching
    .type cjw_call_catching,@function
cjw_call_catching:
    .functype cjw_call_catching (i32, i32) -> (i32)
    .local i32, i32
    global.get __stack_pointer
    local.set 2
    try
    local.get 1
    local.get 0
    call_indirect (i32) -> ()
    i32.const 1
    local.set 3
    catch_all
    local.get 2
    global.set __stack_pointer
    end_try
    local.get 3
    end_function

    // void cjw_call_with_cleanup(CjwCall call, void* data, CjwCleanup cleanup)
    .section .text.cjw_call_with_cleanup,"",@
    .hidden cjw_call_with_cleanup
    .globl cjw_call_with_cleanup
    .type cjw_call_with_cleanup,@function
cjw_call_with_cleanup:
    .functype cjw_call_with_cleanup (i32, i32, i32) -> ()
    .local i32
    global.get __stack_pointer
    local.set 3
    try
    local.get 1
    local.get 0
    call_indirect (i32) -> ()
    catch_all
    local.get 3
    global.set __stack_pointer
    local.get 1
    i32.const 1
    local.get 2
    call_indirect (i32, i32) -> ()
    rethrow 0
    end_try
    local.get 1
    i32.const 0
    local.get 2
    call_indirect (i32, i32) -> ()
    end_function

    // void cjw_jspi_entry(body, arg). Control block CjwJspiFiber sits just above the 1 MiB slab,
    // with hostSP at offset 0. Only Wasm locals survive the __stack_pointer pivot.
    .section .text.cjw_jspi_entry,"",@
    .hidden cjw_jspi_entry
    .globl cjw_jspi_entry
    .type cjw_jspi_entry,@function
cjw_jspi_entry:
    .functype cjw_jspi_entry (i32, i32) -> ()
    .local i32
    global.get __stack_pointer
    call cjw_fiber_create
    local.tee 2
    global.set __stack_pointer
    try
    local.get 2
    local.get 1
    local.get 0
    call_indirect (i32, i32) -> ()
    catch_all
    local.get 2
    global.get __stack_pointer
    local.get 2
    i32.load 0
    global.set __stack_pointer
    call cjw_fiber_destroy_unwind
    rethrow 0
    end_try
    local.get 2
    global.get __stack_pointer
    local.get 2
    i32.load 0
    global.set __stack_pointer
    call cjw_fiber_destroy
    end_function

    // void cjw_fiber_import(fiber, importFn, arg). Pivots back to hostSP across the import.
    // Pass both current __stack_pointer and suspension-time hostSP (local 4) to
    // cjw_fiber_resume_unwind so synchronous throws discard the import's frame while
    // asynchronous JSPI rejections resume with the live event-loop __stack_pointer.
    .section .text.cjw_fiber_import,"",@
    .hidden cjw_fiber_import
    .globl cjw_fiber_import
    .type cjw_fiber_import,@function
cjw_fiber_import:
    .functype cjw_fiber_import (i32, i32, i32) -> ()
    .local i32, i32
    local.get 0
    global.get __stack_pointer
    local.tee 3
    call cjw_fiber_suspend
    local.tee 4
    global.set __stack_pointer
    try
    local.get 2
    local.get 1
    call_indirect (i32) -> ()
    catch_all
    local.get 0
    global.get __stack_pointer
    local.get 4
    local.get 3
    global.set __stack_pointer
    call cjw_fiber_resume_unwind
    rethrow 0
    end_try
    local.get 0
    global.get __stack_pointer
    local.get 3
    global.set __stack_pointer
    call cjw_fiber_resume
    end_function
"#, options(att_syntax))

// WASI component targets (`wasm32-wasip2`, `wasm32-wasip3`): standard EH (`try_table` / `exnref`).
@When[asm_os == "wasip2" || asm_os == "wasip3"]
globalAsm(#"
    // bool cjw_call_catching(CjwCall call, void* data): false if `call` threw.
    .section .text.cjw_call_catching,"",@
    .hidden cjw_call_catching
    .globl cjw_call_catching
    .type cjw_call_catching,@function
cjw_call_catching:
    .functype cjw_call_catching (i32, i32) -> (i32)
    .local i32, i32
    global.get __stack_pointer
    local.set 2
    block
    try_table (catch_all 0)
    local.get 1
    local.get 0
    call_indirect (i32) -> ()
    i32.const 1
    return
    end_try_table
    end_block
    local.get 2
    global.set __stack_pointer
    local.get 3
    end_function

    // void cjw_call_with_cleanup(CjwCall call, void* data, CjwCleanup cleanup)
    .section .text.cjw_call_with_cleanup,"",@
    .hidden cjw_call_with_cleanup
    .globl cjw_call_with_cleanup
    .type cjw_call_with_cleanup,@function
cjw_call_with_cleanup:
    .functype cjw_call_with_cleanup (i32, i32, i32) -> ()
    .local i32, exnref
    global.get __stack_pointer
    local.set 3
    block () -> (exnref)
    try_table (catch_all_ref 0)
    local.get 1
    local.get 0
    call_indirect (i32) -> ()
    end_try_table
    local.get 1
    i32.const 0
    local.get 2
    call_indirect (i32, i32) -> ()
    return
    end_block
    local.set 4
    local.get 3
    global.set __stack_pointer
    local.get 1
    i32.const 1
    local.get 2
    call_indirect (i32, i32) -> ()
    local.get 4
    throw_ref
    end_function

    // void cjw_jspi_entry(body, arg) in standard try_table encoding.
    .section .text.cjw_jspi_entry,"",@
    .hidden cjw_jspi_entry
    .globl cjw_jspi_entry
    .type cjw_jspi_entry,@function
cjw_jspi_entry:
    .functype cjw_jspi_entry (i32, i32) -> ()
    .local i32, exnref
    global.get __stack_pointer
    call cjw_fiber_create
    local.tee 2
    global.set __stack_pointer
    block () -> (exnref)
    try_table (catch_all_ref 0)
    local.get 2
    local.get 1
    local.get 0
    call_indirect (i32, i32) -> ()
    end_try_table
    local.get 2
    global.get __stack_pointer
    local.get 2
    i32.load 0
    global.set __stack_pointer
    call cjw_fiber_destroy
    return
    end_block
    local.set 3
    local.get 2
    global.get __stack_pointer
    local.get 2
    i32.load 0
    global.set __stack_pointer
    call cjw_fiber_destroy_unwind
    local.get 3
    throw_ref
    end_function

    // void cjw_fiber_import(fiber, importFn, arg) in standard try_table encoding.
    // Pass both current __stack_pointer and suspension-time hostSP (local 4) to
    // cjw_fiber_resume_unwind so synchronous throws discard the import's frame while
    // asynchronous JSPI rejections resume with the live event-loop __stack_pointer.
    .section .text.cjw_fiber_import,"",@
    .hidden cjw_fiber_import
    .globl cjw_fiber_import
    .type cjw_fiber_import,@function
cjw_fiber_import:
    .functype cjw_fiber_import (i32, i32, i32) -> ()
    .local i32, i32, exnref
    local.get 0
    global.get __stack_pointer
    local.tee 3
    call cjw_fiber_suspend
    local.tee 4
    global.set __stack_pointer
    block () -> (exnref)
    try_table (catch_all_ref 0)
    local.get 2
    local.get 1
    call_indirect (i32) -> ()
    end_try_table
    local.get 0
    global.get __stack_pointer
    local.get 3
    global.set __stack_pointer
    call cjw_fiber_resume
    return
    end_block
    local.set 5
    local.get 0
    global.get __stack_pointer
    local.get 4
    local.get 3
    global.set __stack_pointer
    call cjw_fiber_resume_unwind
    local.get 5
    throw_ref
    end_function
"#, options(att_syntax))
