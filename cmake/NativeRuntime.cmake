# Only ELF uses a relocatable link. Mach-O and COFF keep archive members.
set(CJCJ_SYSROOT "${CMAKE_SYSROOT}" CACHE PATH "Native target sysroot")
set(CJCJ_LINK_OPTIONS "" CACHE STRING "Additional native clang link arguments")
set(_target_flags)
if (_platform MATCHES "^darwin-")
    list(APPEND _target_flags -mmacosx-version-min=12.0)
endif()
if (CJCJ_SYSROOT)
    list(APPEND _target_flags "--sysroot=${CJCJ_SYSROOT}")
elseif (_target_kind STREQUAL "darwin" AND DEFINED ENV{SDKROOT})
    list(APPEND _target_flags -isysroot "$ENV{SDKROOT}")
endif()
set(_clang "${_cjcj_clang}" "--target=${_target_triple}" ${_target_flags})
set(_asm_dir "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/asm")
set(_src "${CMAKE_CURRENT_SOURCE_DIR}/src")
set(_runtime_a "${_lib_out}/libcangjie-runtime.a")
set(_shared "${_lib_out}/libcangjie-runtime${_runtime_suffix}")
set(_thread_a "${_lib_out}/libcangjie-thread.a")
set(_aio_a "${_lib_out}/libcangjie-aio.a")
set(_runtime_outputs "${_runtime_a}" "${_thread_a}" "${_aio_a}" "${_shared}")

function(_assemble output input)
    add_custom_command(OUTPUT "${output}"
        COMMAND ${_clang} -c "${input}" ${ARGN} -o "${output}"
        DEPENDS "${input}" VERBATIM)
endfunction()

set(_asm_objects)
set(_asm_ir)
include("${CMAKE_CURRENT_LIST_DIR}/NativeIR.cmake")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_ir_source}")

# Hosted imports call the lifecycle hooks pruned by --freestanding.
foreach(_pkg rt_obj rt_asm rt_sys rt_mem rt_loader rt_zgc rt_sched rt_zgc_cycle rt_sync rt_eh rt_api rt_diag rt_net)
    string(LENGTH "${_pkg}" _len)
    foreach(_hook ii il if)
        string(APPEND _native_ir "define void @_CGP${_len}${_pkg}${_hook}Hv() { ret void }\n")
    endforeach()
endforeach()

# Non-generic struct methods ignore the trailing TypeInfo argument. Preserve
# distinct, aligned 96-byte placeholders and the native symbol rewrites.
set(_ti_symbols
    rt_obj:FramePrologueView.ti rt_obj:GCTibSlotStream.ti rt_obj:StackMapTableView.ti
    rt_sched:ProcessorRunQueue.ti rt_sched:WorkStealDeque.ti
    rt_zgc:ZAllocBuffer.ti rt_zgc:ZColorState.ti rt_zgc:ZForwarding.ti
    rt_zgc:ZGranuleMap.ti rt_zgc:ZMarkStackEntry.ti rt_zgc:ZPage.ti rt_zgc_cycle:ZSlotIter.ti)
if (_target_kind STREQUAL "darwin")
    list(APPEND _ti_symbols ${_extra_ti_symbols})
endif()
foreach(_symbol IN LISTS _ti_symbols)
    if (_target_kind STREQUAL "darwin")
        # Keep the private extern spelling even in compile-only objects.
        string(MAKE_C_IDENTIFIER "${_symbol}" _id)
        set(_ti "@cjcj_${_id} = hidden")
    else()
        set(_ti "@\"${_symbol}\" =")
    endif()
    string(APPEND _native_ir "${_ti} constant [96 x i8] zeroinitializer, align 8\n")
endforeach()
set(_native_module "${_out}/atomics_and_hooks.ll")
file(GENERATE OUTPUT "${_native_module}" CONTENT "${_native_ir}")
if (_target_kind STREQUAL "elf")
    set(_stub_bindings "module asm \".equ .Ldirect_throw, 1\"\n")
    # Use assembler temporaries. A plain .set MCC_*, ... creates local
    # legacy symbols when llc also emits the Cangjie bodies during LTO.
    set(_stubs "${_asm_dir}/rt_stubs_${_target_arch}.cj")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_stubs}")
    file(READ "${_stubs}" _stub_code)
    foreach(_binding IN LISTS _bindings)
        # lld --defsym does not propagate st_size. Swap the two names
        # after resolution so the public data symbol has its real ABI size.
        if (_binding MATCHES "^(g_cj[^=]+|CJ_GGetTlsFunc|CJ_GScheduleManager|CJ_GPageSize)=(.+)$")
            list(APPEND _data_names "--redefine-sym=${CMAKE_MATCH_1}=${CMAKE_MATCH_2}"
                "--redefine-sym=${CMAKE_MATCH_2}=${CMAKE_MATCH_1}")
        endif()
        if (_binding MATCHES "^(MCC_[^=]+)=(.+)$")
            set(_callee "${CMAKE_MATCH_1}")
            set(_impl "${CMAKE_MATCH_2}")
            # AArch64 stubs name the callee and let the per-format macro add .L.
            set(_reference "[.]L")
            if (_target_arch STREQUAL "aarch64")
                set(_reference "(C2RStub [a-zA-Z0-9_]+, |A64CallRt )")
            endif()
            # C2RStubs lists its callees without the MCC_ prefix.
            string(REGEX REPLACE "^MCC_" "" _short "${_callee}")
            if (NOT _callee STREQUAL "MCC_ThrowException" AND (_stub_code MATCHES "${_reference}${_callee}[^a-zA-Z0-9_]"
                    OR _stub_code MATCHES "C2RStubs [01], ([a-zA-Z0-9]+, )*${_short}[,\n]"))
                string(APPEND _stub_bindings "module asm \".set .L${_callee}, ${_impl}\"\n")
            endif()
        else()
            list(APPEND _ld_alias_flags --defsym "${_binding}")
        endif()
    endforeach()
    file(GENERATE OUTPUT "${_out}/stub-bindings.ll" CONTENT "${_stub_bindings}")
    foreach(_name IN ITEMS ${_target_arch} cpu_gate_${_target_arch} rt_stubs_${_target_arch})
        set(_args)
        if (_name STREQUAL _target_arch)
            list(APPEND _args RUNTIME_IR "${_native_module}")
        elseif (_name MATCHES "^rt_stubs_")
            list(APPEND _args BINDINGS "${_out}/stub-bindings.ll")
        endif()
        if (NOT _name MATCHES "^cpu_gate_")
            list(APPEND _args LAYOUT)
        endif()
        if (_runtime_lto)
            set(_unit "${_out}/${_name}.ll")
            list(APPEND _asm_ir "${_unit}")
            list(APPEND _args LTO_MODULE "${CJCJ_PKG_rt_asm_A}")
        else()
            set(_unit "${_out}/${_name}.o")
            list(APPEND _asm_objects "${_unit}")
            list(APPEND _args FLAGS -fPIC)
        endif()
        _global_asm("${_unit}" "${_asm_dir}/${_name}.cj" ${_args})
    endforeach()
    _assemble("${_out}/cjcj_abi_bridge.o" "${_src}/cjcj_abi_bridge.S" -fPIC)
    list(APPEND _asm_objects "${_out}/cjcj_abi_bridge.o")
    # These belong to each final image, never the runtime DSO.
    # IR constants default to SHF_ALLOC. Keep the empty markers non-allocatable.
    set(_marker "${_lib_out}/cjNativeStartAndEnd.o")
    file(GENERATE OUTPUT "${_out}/bounds.ll" CONTENT "${_bounds_ir}")
    add_custom_command(OUTPUT "${_marker}"
        COMMAND ${_clang} -Wno-override-module -fno-addrsig -O2 -x ir -c "${_out}/bounds.ll" -o "${_out}/bounds.o"
        COMMAND "${_cjcj_objcopy}" --set-section-flags=.cjnative.start=readonly
            --set-section-flags=.cjnative.end=readonly "${_out}/bounds.o" "${_marker}"
        DEPENDS "${_out}/bounds.ll" BYPRODUCTS "${_out}/bounds.o" VERBATIM)
    list(APPEND _startup "${_marker}")
    foreach(_name IN ITEMS cjstart cjpgo)
        set(_file "${_name}_${_target_arch}")
        _global_asm("${_lib_out}/${_name}.o" "${_asm_dir}/${_file}.cj" FLAGS -fPIC)
        list(APPEND _startup "${_lib_out}/${_name}.o")
    endforeach()
else()
    include("${CMAKE_CURRENT_LIST_DIR}/NativeAliases.cmake")
    if (_target_kind STREQUAL "darwin")
        set(_name "${_target_arch}_darwin")
    else()
        set(_name x86_64_win)
        _global_asm("${_lib_out}/cjstartdllentry.o" "${_asm_dir}/cjstartdllentry_x86_64_win.cj")
        list(APPEND _startup "${_lib_out}/cjstartdllentry.o")
    endif()
    set(_asm_units ${_name})
    if (_name STREQUAL "x86_64_darwin")
        # Same sources as ELF x86_64; GlobalAsm.cmake lowers the symbol syntax.
        set(_asm_units x86_64 cpu_gate_x86_64 rt_stubs_x86_64)
    elseif (_name STREQUAL "aarch64_darwin")
        # Mach-O builds the same sources as ELF.
        set(_asm_units aarch64 rt_stubs_aarch64)
    endif()
    foreach(_unit IN LISTS _asm_units)
        set(_args LAYOUT)
        if (_unit STREQUAL "${_target_arch}" OR _unit STREQUAL "${_name}")
            list(APPEND _args RUNTIME_IR "${_native_module}")
        endif()
        _global_asm("${_out}/${_unit}.o" "${_asm_dir}/${_unit}.cj" ${_args})
        list(APPEND _asm_objects "${_out}/${_unit}.o")
    endforeach()
    _global_asm("${_lib_out}/cjstart.o" "${_asm_dir}/cjstart_${_name}.cj")
    list(APPEND _startup "${_lib_out}/cjstart.o")
endif()
install(FILES ${_startup} DESTINATION "lib/${_tuple}")
add_custom_target(cjcj-runtime-asm DEPENDS ${_asm_objects} ${_asm_ir} ${_startup})
add_custom_target(cjcj-runtime-objects ALL DEPENDS ${_all_pkg_archives} ${_all_pkg_cjos} ${_asm_objects} ${_asm_ir} ${_startup})
if (CJCJ_COMPILE_ONLY)
    return()
endif()

set(_link ${_clang} -fuse-ld=lld -nostdlib ${CJCJ_LINK_OPTIONS})
if (_target_kind STREQUAL "elf")
    if (_runtime_lto)
        # Optimize before resolving the stub/data aliases. Keep external linkage
        # for assembly entry points and share the same PIC object across .a/.so.
        # The larger inlining budget folds zAllocHeapBytesRetry into NewObject.
        # zMutatorPark and the stack walkers require a real frame chain.
        set(_bc "${_out}/runtime.bc")
        set(_prelink_bc "${_out}/runtime.prelink.bc")
        set(_opt_bc "${_out}/runtime.opt.bc")
        set(_lto_obj "${_out}/runtime.lto.o")
        add_custom_command(OUTPUT "${_lto_obj}" BYPRODUCTS "${_bc}" "${_prelink_bc}" "${_opt_bc}"
            COMMAND "${_cjcj_llvm-link}" ${_all_pkg_archives} ${_asm_ir} -o "${_bc}"
            # Run the cjc --lto=full prelink pass *after* llvm-link. Otherwise
            # CJFillMetadata treats imported rt_loader calls as read-only and
            # removes loaderSetRuntimeHook before its definition is visible.
            COMMAND "${_cjcj_opt}" "-load-pass-plugin=${_cjcj_passes}" -passes=cangjie-lto-prelink
                --cj-disable-lto-reflection --cangjie-lto "${_bc}" -o "${_prelink_bc}"
            # This freestanding frontend has no @NoInline annotation. Keep the
            # relocation frame out of the leaf even at the runtime's LTO threshold.
            COMMAND "${_cjcj_opt}" -O3 -inline-threshold=450
                -force-attribute=_CN12rt_zgc_cycle20zMccReadRefFieldSlowHmmmm:noinline
                "${_prelink_bc}" -o "${_opt_bc}"
            COMMAND "${_cjcj_llc}" -O3 -frame-pointer=all -relocation-model=pic -filetype=obj "${_opt_bc}" -o "${_lto_obj}"
            DEPENDS ${_all_pkg_archives} ${_asm_ir} "${_cjcj_passes}" VERBATIM)
        set(_package_inputs "${_lto_obj}")
    else()
        set(_package_inputs ${_all_pkg_archives})
    endif()
    set(_merged_o "${_out}/cjcj-runtime-merged.o")
    set(_raw "${_out}/runtime.unlocalized.o")
    add_custom_command(OUTPUT "${_merged_o}" BYPRODUCTS "${_raw}"
        COMMAND "${_cjcj_ld}" -r ${_ld_alias_flags} --whole-archive ${_package_inputs}
            --no-whole-archive ${_asm_objects} -o "${_raw}"
        COMMAND "${_cjcj_objcopy}" ${_data_names} --wildcard --localize-symbol=__atomic_* --localize-symbol=*.ti
            --localize-symbol=cjcj_wrap_* "${_raw}" "${_merged_o}"
        DEPENDS ${_package_inputs} ${_asm_objects} VERBATIM)
    add_custom_target(cjcj-runtime-merged DEPENDS "${_merged_o}")
    add_custom_command(OUTPUT "${_runtime_a}"
        COMMAND "${CMAKE_COMMAND}" -E rm -f "${_runtime_a}"
        COMMAND "${_cjcj_ar}" rcs "${_runtime_a}" "${_merged_o}"
        DEPENDS "${_merged_o}" VERBATIM)
    set(_libs -lc -ldl)
    if (NOT _platform MATCHES "^(android|ohos)")
        list(APPEND _libs -lpthread)
    endif()
    add_custom_command(OUTPUT "${_shared}"
        COMMAND ${_link} -shared -Wl,-z,defs "-Wl,--version-script=${_src}/local_export.map"
            -Wl,-soname,libcangjie-runtime.so "${_merged_o}" ${_libs} -o "${_shared}"
        DEPENDS "${_merged_o}" "${_src}/local_export.map" VERBATIM)
else()
    # Flatten package archives, then consistently rename references AND
    # definitions, including data referenced from other packages.
    set(_raw "${_out}/runtime.unbound.a")
    add_custom_command(OUTPUT "${_runtime_a}" BYPRODUCTS "${_raw}"
        COMMAND "${CMAKE_COMMAND}" -E rm -f "${_raw}"
        COMMAND "${_cjcj_ar}" qcL "${_raw}" ${_all_pkg_archives} ${_asm_objects}
        COMMAND "${_cjcj_objcopy}" "--redefine-syms=${_renames}" "${_raw}" "${_runtime_a}"
        COMMAND "${_cjcj_ar}" s "${_runtime_a}"
        DEPENDS ${_all_pkg_archives} ${_asm_objects} "${_renames}" VERBATIM)
    if (_target_kind STREQUAL "darwin")
        add_custom_command(OUTPUT "${_shared}"
            COMMAND ${_link} -dynamiclib -Wl,-all_load -Wl,-undefined,error
                -Wl,-install_name,@rpath/libcangjie-runtime.dylib "${_runtime_a}" -lSystem -o "${_shared}"
            DEPENDS "${_runtime_a}" VERBATIM)
    else()
        set(_import "${_lib_out}/libcangjie-runtime.dll.a")
        set(_def "${_src}/windows_x86_64_exports.def")
        execute_process(COMMAND ${_clang} --print-libgcc-file-name OUTPUT_VARIABLE _builtins
            OUTPUT_STRIP_TRAILING_WHITESPACE)
        # No CRT constructors. The runtime is initialized explicitly by InitCJRuntime.
        add_custom_command(OUTPUT "${_shared}" "${_import}"
            COMMAND ${_link} -shared -Wl,--entry,cjcj_dll_entry "-Wl,--out-implib=${_import}"
                "${_def}" -Wl,--whole-archive "${_runtime_a}" -Wl,--no-whole-archive
                -lkernel32 -lws2_32 -lsynchronization -lpsapi -lucrt "${_builtins}" -o "${_shared}"
            DEPENDS "${_runtime_a}" "${_def}" VERBATIM)
        list(APPEND _runtime_outputs "${_import}")
        install(FILES "${_import}" DESTINATION "runtime/lib/${_tuple}")
    endif()
endif()

# SDK consumers still pass -lcangjie-thread and -lcangjie-aio. Their code
# and mutable state live exclusively in the runtime. Give each compatibility
# archive a distinct version marker so even force-loading both is safe.
foreach(_part IN ITEMS thread aio)
    set(_obj "${_out}/${_part}.o")
    _global_asm("${_obj}" "${_src}/companion.cj" CFG ",archive=${_part}")
    set(_archive "${_lib_out}/libcangjie-${_part}.a")
    add_custom_command(OUTPUT "${_archive}"
        COMMAND "${CMAKE_COMMAND}" -E rm -f "${_archive}"
        COMMAND "${_cjcj_ar}" rcs "${_archive}" "${_obj}"
        DEPENDS "${_obj}" VERBATIM)
endforeach()
add_custom_target(cjcj-runtime-artifacts ALL DEPENDS ${_runtime_outputs})
install(FILES "${_runtime_a}" "${_thread_a}" "${_aio_a}" DESTINATION "lib/${_tuple}")
install(FILES ${_all_pkg_cjos} DESTINATION "modules/${_tuple}")
install(FILES "${_shared}" DESTINATION "runtime/lib/${_tuple}")

set(_guard "${CMAKE_CURRENT_LIST_DIR}/CheckNativeSymbols.cmake")
set(_manifest "${_src}/windows_x86_64_exports.def")
set(_guard_stamp "${CMAKE_BINARY_DIR}/runtime_symbol_guard.stamp")
add_custom_command(OUTPUT "${_guard_stamp}"
    COMMAND "${CMAKE_COMMAND}" "-DNM=${_cjcj_nm}" "-DKIND=${_target_kind}"
        "-DARTIFACTS=${_runtime_outputs}" "-DMANIFEST=${_manifest}" -P "${_guard}"
    COMMAND "${CMAKE_COMMAND}" -E touch "${_guard_stamp}"
    DEPENDS ${_runtime_outputs} "${_guard}" "${_manifest}"
    COMMENT "Checking native runtime symbols and ABI exports" VERBATIM)
add_custom_target(cjcj-runtime-symbol-guard ALL DEPENDS "${_guard_stamp}")
