package rt_wasm

// A WASI 0.3 reactor can retain cjw_wasip3_run without defining a command.
@When[asm_os == "wasip3"]
globalAsm(#"
    .weak main
"#, options(att_syntax))

// cjc emits void main(argc, argv). Keep its name distinct from Cangjie main().
globalAsm(#"
    .functype main (i32, i32) -> ()
    .globl cjw_call_main
cjw_call_main:
    .functype cjw_call_main (i32, i32) -> ()
    local.get 0
    local.get 1
    call main
    end_function
"#, options(att_syntax))

// The JS reactor starts with address zero. Resolve it to the same CFileTable
// that compiler-generated package initializers pass explicitly.
@When[asm_os == "js"]
globalAsm(#"
    .globl cjw_linked_metadata
cjw_linked_metadata:
    .functype cjw_linked_metadata () -> (i32)
    i32.const __CJMetadataStart
    end_function

    // wasm-ld supplies the bounds for linked sections. Absent sections use (0, 0).
    .section .rodata.__CJMetadataStart,"",@
    .p2align 2
    .globl __CJMetadataStart
    .type __CJMetadataStart,@object
__CJMetadataStart:
    .int32 0x12345678
    .int32 0x80000000
    .int32 0
    .int32 172
    .int32 0
    .macro bounds table
    .weak __start_cjmetadata_\table
    .weak __stop_cjmetadata_\table
    .int32 __start_cjmetadata_\table
    .int32 __stop_cjmetadata_\table
    .endm
    bounds methodinfo
    bounds globalinitfunc
    bounds stringpooldict
    bounds stringpool
    bounds stackmap
    bounds gctib
    bounds gcroots
    bounds typetemplate
    bounds typeinfo
    bounds type_fields
    bounds mtable
    bounds innerty_eds
    bounds outerty_eds
    bounds static_generic_ti
    bounds gcflags
    bounds reflect_pkginfo
    bounds reflect_gv
    bounds reflect_generic_ti
    bounds type_ext
    .size __CJMetadataStart, 172
"#, options(att_syntax))
