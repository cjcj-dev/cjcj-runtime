# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.

cmake_minimum_required(VERSION 3.16)
project(cjcj_runtime LANGUAGES NONE)

option(CJCJ_BUILD_NATIVE "Build the native pure-Cangjie runtime" ON)
option(CJCJ_BUILD_WASM "Build the Wasm32 pure-Cangjie runtime" OFF)
option(CJCJ_COMPILE_ONLY "Compile target objects/packages without producing a shared library" OFF)
option(CJW_THREADS "Enable Wasm shared memory and atomics" OFF)
set(CJCJ_TARGET_PLATFORM "" CACHE STRING "Target platform (linux-x64, linux-aarch64, darwin-arm64, darwin-x64, windows-x64, android-aarch64, ohos-aarch64, ohos-x86_64, ios-aarch64, ios-simulator-aarch64, ios-simulator-x86_64, wasm32-wasi, wasm32-wasip2, wasm32-wasip3, wasm32-js)")
set(CJCJ_TARGET_TRIPLE "" CACHE STRING "Target triple override")
set(CJCJ_TARGET_ARCH "" CACHE STRING "Deprecated native architecture override (x86_64 or aarch64)")
set(CJCJ_WASM_TARGET "" CACHE STRING "Deprecated Wasm target triple override")
set(CJCJ_LD "" CACHE FILEPATH "Optional linker override")
set(CJCJ_AR "" CACHE FILEPATH "Optional archiver override")
set(CJCJ_NM "" CACHE FILEPATH "Optional symbol dumper override")
set(CJCJ_OBJCOPY "" CACHE FILEPATH "Optional objcopy override")

if (NOT CANGJIE_HOME AND DEFINED ENV{CANGJIE_HOME} AND NOT "$ENV{CANGJIE_HOME}" STREQUAL "")
    set(CANGJIE_HOME "$ENV{CANGJIE_HOME}" CACHE PATH "Cangjie SDK" FORCE)
endif()
if (NOT CANGJIE_HOME)
    message(FATAL_ERROR "CANGJIE_HOME is not set. Pass -DCANGJIE_HOME=<sdk> or export CANGJIE_HOME=<sdk>.")
endif()
get_filename_component(CANGJIE_HOME "${CANGJIE_HOME}" ABSOLUTE)
set(CJCJ_CJC "${CANGJIE_HOME}/bin/cjc")
if (CMAKE_HOST_WIN32)
    string(APPEND CJCJ_CJC ".exe")
endif()
if (NOT EXISTS "${CJCJ_CJC}")
    message(FATAL_ERROR "CANGJIE_HOME='${CANGJIE_HOME}' has no bin/cjc.")
endif()

macro(_cjcj_normalize_arch raw out)
    string(TOLOWER "${raw}" _arch)
    if (_arch MATCHES "^(x86_64|amd64)$")
        set(${out} x86_64)
    elseif (_arch MATCHES "^(aarch64|arm64)$")
        set(${out} aarch64)
    else()
        set(${out} "")
    endif()
endmacro()

_cjcj_normalize_arch("${CMAKE_HOST_SYSTEM_PROCESSOR}" _host_arch)
if ("${_host_arch}" STREQUAL "")
    message(FATAL_ERROR "Unsupported host architecture '${CMAKE_HOST_SYSTEM_PROCESSOR}'.")
endif()

set(_platform "${CJCJ_TARGET_PLATFORM}")
if ("${_platform}" STREQUAL "" AND NOT "${CJCJ_WASM_TARGET}" STREQUAL "")
    set(_platform "${CJCJ_WASM_TARGET}")
endif()
if ("${_platform}" STREQUAL "")
    if (NOT "${CJCJ_TARGET_TRIPLE}" STREQUAL "")
        foreach(_candidate IN ITEMS linux-x64 linux-aarch64 darwin-arm64 darwin-x64 windows-x64
                android-aarch64 ohos-aarch64 ohos-x86_64 ios-aarch64 ios-simulator-aarch64
                ios-simulator-x86_64 wasm32-wasi wasm32-wasip2 wasm32-wasip3 wasm32-js)
            if ("${CJCJ_TARGET_TRIPLE}" STREQUAL "${_candidate}")
                set(_platform "${_candidate}")
            endif()
        endforeach()
        if ("${_platform}" STREQUAL "")
            if ("${CJCJ_TARGET_TRIPLE}" STREQUAL "x86_64-unknown-linux-gnu")
                set(_platform linux-x64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "aarch64-unknown-linux-gnu")
                set(_platform linux-aarch64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "aarch64-apple-darwin")
                set(_platform darwin-arm64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "x86_64-apple-darwin")
                set(_platform darwin-x64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "x86_64-w64-mingw32")
                set(_platform windows-x64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "aarch64-linux-android23")
                set(_platform android-aarch64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "aarch64-linux-ohos")
                set(_platform ohos-aarch64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "x86_64-linux-ohos")
                set(_platform ohos-x86_64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "arm64-apple-ios11")
                set(_platform ios-aarch64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "arm64-apple-ios11-simulator")
                set(_platform ios-simulator-aarch64)
            elseif ("${CJCJ_TARGET_TRIPLE}" STREQUAL "x86_64-apple-ios11-simulator")
                set(_platform ios-simulator-x86_64)
            elseif ("${CJCJ_TARGET_TRIPLE}" MATCHES "^wasm32-wasi$")
                set(_platform wasm32-wasi)
            elseif ("${CJCJ_TARGET_TRIPLE}" MATCHES "^wasm32-wasip2$")
                set(_platform wasm32-wasip2)
            elseif ("${CJCJ_TARGET_TRIPLE}" MATCHES "^wasm32-wasip3$")
                set(_platform wasm32-wasip3)
            elseif ("${CJCJ_TARGET_TRIPLE}" MATCHES "^wasm32-js$")
                set(_platform wasm32-js)
            endif()
        endif()
    endif()
endif()
if ("${_platform}" STREQUAL "")
    _cjcj_normalize_arch("${CJCJ_TARGET_ARCH}" _requested_arch)
    if ("${_requested_arch}" STREQUAL "")
        set(_requested_arch "${_host_arch}")
    endif()
    if ("${CMAKE_HOST_SYSTEM_NAME}" STREQUAL "Darwin")
        if ("${_requested_arch}" STREQUAL "aarch64")
            set(_platform darwin-arm64)
        else()
            set(_platform darwin-x64)
        endif()
    elseif ("${CMAKE_HOST_SYSTEM_NAME}" STREQUAL "Windows")
        set(_platform windows-x64)
    elseif ("${_requested_arch}" STREQUAL "aarch64")
        set(_platform linux-aarch64)
    else()
        set(_platform linux-x64)
    endif()
endif()

set(_target_triple "")
set(_tuple "")
set(_target_kind "")
set(_asm_source "")
set(_cpu_gate_source "")
set(_bridge_source "")
set(_runtime_suffix "")
set(_target_arch "")
set(_is_wasm FALSE)

if ("${_platform}" STREQUAL "linux-x64")
    set(_target_triple x86_64-unknown-linux-gnu)
    set(_tuple linux_x86_64_cjnative)
    set(_target_kind elf)
    set(_target_arch x86_64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/x86_64.S")
    set(_cpu_gate_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/cpu_gate_x86_64.S")
    set(_bridge_source "${CMAKE_CURRENT_SOURCE_DIR}/src/cjcj_abi_bridge.S")
    set(_runtime_suffix .so)
elseif ("${_platform}" STREQUAL "linux-aarch64")
    set(_target_triple aarch64-unknown-linux-gnu)
    set(_tuple linux_aarch64_cjnative)
    set(_target_kind elf)
    set(_target_arch aarch64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/aarch64.S")
    set(_cpu_gate_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/cpu_gate_aarch64.S")
    set(_bridge_source "${CMAKE_CURRENT_SOURCE_DIR}/src/cjcj_abi_bridge.S")
    set(_runtime_suffix .so)
elseif ("${_platform}" STREQUAL "darwin-arm64")
    set(_target_triple aarch64-apple-darwin)
    set(_tuple darwin_arm64_cjnative)
    set(_target_kind darwin)
    set(_target_arch aarch64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/aarch64_darwin.S")
    set(_runtime_suffix .dylib)
elseif ("${_platform}" STREQUAL "darwin-x64")
    set(_target_triple x86_64-apple-darwin)
    set(_tuple darwin_x86_64_cjnative)
    set(_target_kind darwin)
    set(_target_arch x86_64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/x86_64_darwin.S")
    set(_runtime_suffix .dylib)
elseif ("${_platform}" STREQUAL "windows-x64")
    set(_target_triple x86_64-w64-mingw32)
    set(_tuple windows_x86_64_cjnative)
    set(_target_kind windows)
    set(_target_arch x86_64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/x86_64_win.S")
    set(_runtime_suffix .dll)
elseif ("${_platform}" STREQUAL "android-aarch64")
    set(_target_triple aarch64-linux-android23)
    set(_tuple android_aarch64_cjnative)
    set(_target_kind elf)
    set(_target_arch aarch64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/aarch64.S")
    set(_cpu_gate_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/cpu_gate_aarch64.S")
    set(_bridge_source "${CMAKE_CURRENT_SOURCE_DIR}/src/cjcj_abi_bridge.S")
    set(_runtime_suffix .so)
elseif ("${_platform}" STREQUAL "ohos-aarch64")
    set(_target_triple aarch64-linux-ohos)
    set(_tuple ohos_aarch64_cjnative)
    set(_target_kind elf)
    set(_target_arch aarch64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/aarch64.S")
    set(_cpu_gate_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/cpu_gate_aarch64.S")
    set(_bridge_source "${CMAKE_CURRENT_SOURCE_DIR}/src/cjcj_abi_bridge.S")
    set(_runtime_suffix .so)
elseif ("${_platform}" STREQUAL "ohos-x86_64")
    set(_target_triple x86_64-linux-ohos)
    set(_tuple ohos_x86_64_cjnative)
    set(_target_kind elf)
    set(_target_arch x86_64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/x86_64.S")
    set(_cpu_gate_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/cpu_gate_x86_64.S")
    set(_bridge_source "${CMAKE_CURRENT_SOURCE_DIR}/src/cjcj_abi_bridge.S")
    set(_runtime_suffix .so)
elseif ("${_platform}" STREQUAL "ios-aarch64")
    set(_target_triple arm64-apple-ios11)
    set(_tuple ios_arm64_cjnative)
    set(_target_kind darwin)
    set(_target_arch aarch64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/aarch64_darwin.S")
    set(_runtime_suffix .dylib)
elseif ("${_platform}" STREQUAL "ios-simulator-aarch64")
    set(_target_triple arm64-apple-ios11-simulator)
    set(_tuple ios_simulator_arm64_cjnative)
    set(_target_kind darwin)
    set(_target_arch aarch64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/aarch64_darwin.S")
    set(_runtime_suffix .dylib)
elseif ("${_platform}" STREQUAL "ios-simulator-x86_64")
    set(_target_triple x86_64-apple-ios11-simulator)
    set(_tuple ios_simulator_x86_64_cjnative)
    set(_target_kind darwin)
    set(_target_arch x86_64)
    set(_asm_source "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/x86_64_darwin.S")
    set(_runtime_suffix .dylib)
elseif ("${_platform}" STREQUAL "wasm32-wasi" OR "${_platform}" STREQUAL "wasm32-wasip2"
        OR "${_platform}" STREQUAL "wasm32-wasip3" OR "${_platform}" STREQUAL "wasm32-js")
    set(_target_triple "${_platform}")
    set(_tuple "${_platform}")
    string(REPLACE "-" "_" _tuple "${_tuple}_cjnative")
    set(_target_kind wasm)
    set(_is_wasm TRUE)
else()
    message(FATAL_ERROR "Unsupported CJCJ_TARGET_PLATFORM='${_platform}'.")
endif()

if (CJCJ_TARGET_TRIPLE AND NOT CJCJ_TARGET_TRIPLE STREQUAL _platform)
    set(_target_triple "${CJCJ_TARGET_TRIPLE}")
endif()
if (NOT "${CJCJ_WASM_TARGET}" STREQUAL "" AND _is_wasm)
    set(_target_triple "${CJCJ_WASM_TARGET}")
endif()
if (_is_wasm)
    set(CJCJ_BUILD_NATIVE OFF)
    set(CJCJ_BUILD_WASM ON)
endif()
if (NOT _is_wasm AND CJCJ_BUILD_WASM AND NOT CJCJ_BUILD_NATIVE)
    message(FATAL_ERROR "CJCJ_BUILD_WASM requires a wasm32 target platform.")
endif()
if (NOT _is_wasm AND NOT CJCJ_BUILD_NATIVE)
    message(FATAL_ERROR "Native target '${_platform}' requires CJCJ_BUILD_NATIVE=ON.")
endif()

# Include test harnesses in the same source hygiene check as the SDK driver.
file(GLOB_RECURSE _cxx_sources CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/*.c"
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/*.cc"
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/*.cpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/*.cxx"
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/*.hpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.c"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.cc"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.cpp"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.cxx"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.hpp")
if (_cxx_sources)
    message(FATAL_ERROR "Zero-C/C++ hygiene violation in packages/ or src/: ${_cxx_sources}")
endif()

set(_llvm_bin "${CANGJIE_HOME}/third_party/llvm/bin")
find_program(_cjcj_clang NAMES clang clang-23 HINTS "${_llvm_bin}" REQUIRED)
if (CJCJ_LD)
    set(_cjcj_ld "${CJCJ_LD}")
else()
    if (_target_kind STREQUAL "elf")
        find_program(_cjcj_ld NAMES ld.lld ld HINTS "${_llvm_bin}" REQUIRED)
    endif()
endif()
if (CJCJ_AR)
    set(_cjcj_ar "${CJCJ_AR}")
else()
    find_program(_cjcj_ar NAMES llvm-ar ar HINTS "${_llvm_bin}" REQUIRED)
endif()
if (CJCJ_NM)
    set(_cjcj_nm "${CJCJ_NM}")
else()
    find_program(_cjcj_nm NAMES llvm-nm nm HINTS "${_llvm_bin}" REQUIRED)
endif()
if (CJCJ_OBJCOPY)
    set(_cjcj_objcopy "${CJCJ_OBJCOPY}")
else()
    find_program(_cjcj_objcopy NAMES llvm-objcopy objcopy HINTS "${_llvm_bin}" REQUIRED)
endif()

set(_compiler_env "CANGJIE_HOME=${CANGJIE_HOME}")
if (CMAKE_HOST_SYSTEM_NAME STREQUAL "Linux")
    list(APPEND _compiler_env "LD_LIBRARY_PATH=${CANGJIE_HOME}/runtime/lib/linux_${_host_arch}_cjnative:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/third_party/llvm/lib:$ENV{LD_LIBRARY_PATH}")
elseif (CMAKE_HOST_APPLE)
    list(APPEND _compiler_env "DYLD_LIBRARY_PATH=${CANGJIE_HOME}/runtime/lib/darwin_${_host_arch}_cjnative:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/third_party/llvm/lib:$ENV{DYLD_LIBRARY_PATH}")
endif()

# Keep the archive pipeline for other platforms and compile-only consumers.
option(CJCJ_RUNTIME_LTO "Optimize native Linux runtime packages together" ON)
if (CJCJ_RUNTIME_LTO AND _platform MATCHES "^linux-" AND NOT CJCJ_COMPILE_ONLY)
    set(_runtime_lto TRUE)
    foreach(_tool llvm-link opt llc)
        find_program(_cjcj_${_tool} NAMES ${_tool} HINTS "${_llvm_bin}" REQUIRED)
    endforeach()
    find_program(_cjcj_frontend NAMES cjc-frontend HINTS "${CANGJIE_HOME}/bin" NO_DEFAULT_PATH REQUIRED)
    find_file(_cjcj_passes NAMES libcjcj-llvm-passes-plugin.so libcjcj-llvm-passes-plugin.dylib
        libcjcj-llvm-passes-plugin.dll HINTS "${CANGJIE_HOME}/third_party/llvm/lib" NO_DEFAULT_PATH REQUIRED)
    set(CJCJ_CJC "${_cjcj_frontend}")
endif()

set(_cjc_cmd
    "${CMAKE_COMMAND}" -E env ${_compiler_env}
    "${CJCJ_CJC}" --freestanding "--target=${_target_triple}" -O2 -Woff unused)
set(CJCJ_CJC_JOBS "" CACHE STRING "Optional per-package compiler parallelism")
if (CJCJ_CJC_JOBS)
    list(APPEND _cjc_cmd "-j${CJCJ_CJC_JOBS}")
endif()
if (_is_wasm AND CJW_THREADS)
    list(APPEND _cjc_cmd --wasm-threads --cfg=cjw_threads=on)
elseif (_is_wasm)
    list(APPEND _cjc_cmd --cfg=cjw_threads=off)
endif()

set(_out "${CMAKE_BINARY_DIR}/target")
set(_module_out "${CMAKE_BINARY_DIR}/modules/${_tuple}")
set(_lib_out "${CMAKE_BINARY_DIR}/lib/${_tuple}")
file(MAKE_DIRECTORY "${_out}" "${_module_out}" "${_lib_out}")

function(_cjcj_add_package pkg)
    set(options)
    set(one_value_args DIR)
    set(multi_value_args SOURCES DEPS)
    cmake_parse_arguments(PKG "" "DIR" "SOURCES;DEPS" ${ARGN})
    if (_runtime_lto)
        set(_archive "${_out}/${pkg}.bc")
    else()
        set(_archive "${_out}/lib${pkg}.a")
    endif()
    set(_raw_cjo "${_out}/${pkg}.cjo")
    set(_module_cjo "${_module_out}/${pkg}.cjo")
    if (PKG_DIR)
        set(_compile_args -p "${PKG_DIR}")
    else()
        set(_compile_args ${PKG_SOURCES})
    endif()
    add_custom_command(
        OUTPUT "${_archive}" "${_raw_cjo}" "${_module_cjo}"
        COMMAND ${_cjc_cmd} ${_compile_args} --import-path "${_out}"
            --output-type=staticlib -o "${_archive}"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${_raw_cjo}" "${_module_cjo}"
        WORKING_DIRECTORY "${_out}"
        DEPENDS ${PKG_SOURCES} ${PKG_DEPS} "${CJCJ_CJC}"
        COMMENT "cjc --freestanding --target=${_target_triple}: ${pkg}"
        VERBATIM)
    set(CJCJ_PKG_${pkg}_A "${_archive}" PARENT_SCOPE)
    set(CJCJ_PKG_${pkg}_CJO "${_raw_cjo}" PARENT_SCOPE)
    set(CJCJ_PKG_${pkg}_MODULE "${_module_cjo}" PARENT_SCOPE)
endfunction()

set(_rt_asm_srcs)
file(GLOB _rt_asm_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/*.cj")
set(_rt_sys_srcs)
file(GLOB _rt_sys_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sys/src/*.cj")
set(_rt_mem_srcs)
file(GLOB _rt_mem_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_mem/src/*.cj")
set(_rt_loader_srcs)
file(GLOB _rt_loader_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_loader/src/*.cj")
set(_rt_zgc_cycle_srcs)
file(GLOB _rt_zgc_cycle_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc_cycle/src/*.cj")
set(_rt_sync_srcs)
file(GLOB _rt_sync_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sync/src/*.cj")
set(_rt_eh_srcs)
file(GLOB _rt_eh_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_eh/src/*.cj")
set(_rt_api_srcs)
file(GLOB _rt_api_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_api/src/*.cj")
set(_rt_diag_srcs)
file(GLOB _rt_diag_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_diag/src/*.cj")
set(_rt_obj_srcs
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_obj/object_header.cj"
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_obj/stackmap.cj"
    "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_obj/eh_lsda.cj")
set(_rt_zgc_srcs)
file(GLOB _rt_zgc_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/src/*.cj")
list(FILTER _rt_zgc_srcs EXCLUDE REGEX "_test\\.cj$")
set(_rt_sched_srcs)
file(GLOB _rt_sched_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/*.cj")

if (CJCJ_BUILD_NATIVE)
    foreach(_pkg rt_asm rt_sys rt_mem rt_obj rt_loader rt_zgc rt_sched rt_zgc_cycle rt_sync rt_eh rt_api rt_diag)
        if (NOT IS_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/packages/${_pkg}")
            message(FATAL_ERROR "Missing required package directory: packages/${_pkg}")
        endif()
    endforeach()

    _cjcj_add_package(rt_asm SOURCES ${_rt_asm_srcs})
    _cjcj_add_package(rt_sys SOURCES ${_rt_sys_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}")
    _cjcj_add_package(rt_mem SOURCES ${_rt_mem_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_sys_CJO}")
    _cjcj_add_package(rt_obj SOURCES ${_rt_obj_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}")
    _cjcj_add_package(rt_loader SOURCES ${_rt_loader_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}")
    _cjcj_add_package(rt_zgc SOURCES ${_rt_zgc_srcs} DEPS "${CJCJ_PKG_rt_mem_CJO}")
    _cjcj_add_package(rt_sched SOURCES ${_rt_sched_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}")
    _cjcj_add_package(rt_zgc_cycle SOURCES ${_rt_zgc_cycle_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_obj_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}" "${CJCJ_PKG_rt_zgc_CJO}" "${CJCJ_PKG_rt_sched_CJO}")
    _cjcj_add_package(rt_sync SOURCES ${_rt_sync_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}" "${CJCJ_PKG_rt_sched_CJO}")
    _cjcj_add_package(rt_eh SOURCES ${_rt_eh_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}" "${CJCJ_PKG_rt_obj_CJO}" "${CJCJ_PKG_rt_loader_CJO}")
    _cjcj_add_package(rt_api SOURCES ${_rt_api_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}" "${CJCJ_PKG_rt_obj_CJO}" "${CJCJ_PKG_rt_loader_CJO}" "${CJCJ_PKG_rt_zgc_CJO}" "${CJCJ_PKG_rt_sched_CJO}" "${CJCJ_PKG_rt_zgc_cycle_CJO}" "${CJCJ_PKG_rt_sync_CJO}" "${CJCJ_PKG_rt_eh_CJO}")
    _cjcj_add_package(rt_diag SOURCES ${_rt_diag_srcs} DEPS "${CJCJ_PKG_rt_asm_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}")

    set(_have_rt_net FALSE)
    if (IS_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_net")
        file(GLOB _rt_net_srcs CONFIGURE_DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_net/src/*.cj"
            "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_net/*.cj")
        _cjcj_add_package(rt_net SOURCES ${_rt_net_srcs}
            DEPS "${CJCJ_PKG_rt_sched_CJO}" "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}")
        set(_have_rt_net TRUE)
    endif()

    set(_all_pkg_archives
        "${CJCJ_PKG_rt_api_A}" "${CJCJ_PKG_rt_eh_A}" "${CJCJ_PKG_rt_sync_A}"
        "${CJCJ_PKG_rt_zgc_cycle_A}" "${CJCJ_PKG_rt_sched_A}" "${CJCJ_PKG_rt_zgc_A}"
        "${CJCJ_PKG_rt_loader_A}" "${CJCJ_PKG_rt_obj_A}" "${CJCJ_PKG_rt_mem_A}"
        "${CJCJ_PKG_rt_sys_A}" "${CJCJ_PKG_rt_asm_A}" "${CJCJ_PKG_rt_diag_A}")
    set(_all_pkg_cjos
        "${CJCJ_PKG_rt_asm_MODULE}" "${CJCJ_PKG_rt_sys_MODULE}" "${CJCJ_PKG_rt_mem_MODULE}"
        "${CJCJ_PKG_rt_obj_MODULE}" "${CJCJ_PKG_rt_loader_MODULE}" "${CJCJ_PKG_rt_zgc_MODULE}"
        "${CJCJ_PKG_rt_sched_MODULE}" "${CJCJ_PKG_rt_zgc_cycle_MODULE}" "${CJCJ_PKG_rt_sync_MODULE}"
        "${CJCJ_PKG_rt_eh_MODULE}" "${CJCJ_PKG_rt_api_MODULE}" "${CJCJ_PKG_rt_diag_MODULE}")
    if (_have_rt_net)
        list(APPEND _all_pkg_archives "${CJCJ_PKG_rt_net_A}")
        list(APPEND _all_pkg_cjos "${CJCJ_PKG_rt_net_MODULE}")
    endif()

    # The freestanding package ABI is pure Cangjie, while the native entry
    # stubs own the public callee-save entries. MCC_* names here identify
    # call targets inside those stubs and must never become archive symbols.
    set(_bindings
        "CJ_MCC_GetObjClass=_CN6rt_obj16rtObjGetObjClassHPu"
        "CJ_MCC_GetTypeForAny=_CN6rt_obj18rtObjGetTypeForAnyHPu"
        "CJ_MCC_GetTypeName=_CN6rt_obj16rtObjGetTypeNameHPu"
        "CJ_MCC_IsInterface=_CN6rt_obj16rtObjIsInterfaceHPu"
        "CJ_MCC_IsClass=_CN6rt_obj12rtObjIsClassHPu"
        "CJ_MCC_IsStruct=_CN6rt_obj13rtObjIsStructHPu"
        "CJ_MCC_IsPrimitive=_CN6rt_obj16rtObjIsPrimitiveHPu"
        "CJ_MCC_IsGeneric=_CN6rt_obj14rtObjIsGenericHPu"
        "CJ_MCC_IsEnum=_CN6rt_obj11rtObjIsEnumHPu"
        "CJ_MCC_IsFunction=_CN6rt_obj15rtObjIsFunctionHPu"
        "CJ_MCC_IsTuple=_CN6rt_obj12rtObjIsTupleHPu"
        "CJ_MCC_IsReflectUnsupportedType=_CN6rt_obj29rtObjIsReflectUnsupportedTypeHPu"
        "CJ_MCC_GetTypeArgs=_CN6rt_obj16rtObjGetTypeArgsHPu"
        "CJ_MCC_GetSuperTypeInfo=_CN6rt_obj21rtObjGetSuperTypeInfoHPu"
        "CJ_MCC_IsWrapperClassForAutoEnv=_CN6rt_obj29rtObjIsWrapperClassForAutoEnvHPu"
        "CJ_MCC_GetNumOfFunctionSignatureTypes=_CN6rt_obj35rtObjGetNumOfFunctionSignatureTypesHPu"
        "CJ_MCC_GetFunctionSignatureTypes=_CN6rt_obj30rtObjGetFunctionSignatureTypesHPu"
        "CJ_MCC_GetTypeInfoModifier=_CN9rt_loader25loaderGetTypeInfoModifierHPu"
        "CJ_MCC_IsBox=_CN9rt_loader11loaderIsBoxHPu"
        "CJ_MCC_GetQualifiedNameLength=_CN9rt_loader28loaderGetQualifiedNameLengthHPu"
        "CJ_MCC_GetQualifiedName=_CN9rt_loader22loaderGetQualifiedNameHPuPh"
        "CJ_MCC_GetNumOfInstanceMethodInfos=_CN9rt_loader33loaderGetNumOfInstanceMethodInfosHPu"
        "CJ_MCC_GetInstanceMethodInfo=_CN9rt_loader27loaderGetInstanceMethodInfoHPuj"
        "CJ_MCC_GetNumOfStaticMethodInfos=_CN9rt_loader31loaderGetNumOfStaticMethodInfosHPu"
        "CJ_MCC_GetStaticMethodInfo=_CN9rt_loader25loaderGetStaticMethodInfoHPuj"
        "CJ_MCC_GetMethodName=_CN9rt_loader19loaderGetMethodNameHPu"
        "CJ_MCC_GetMethodModifier=_CN9rt_loader23loaderGetMethodModifierHPu"
        "CJ_MCC_MethodEntryPointIsNull=_CN9rt_loader28loaderMethodEntryPointIsNullHPu"
        "CJ_MCC_GetNumOfActualParameters=_CN9rt_loader30loaderGetNumOfActualParametersHPu"
        "CJ_MCC_GetNumOfGenericParameters=_CN9rt_loader31loaderGetNumOfGenericParametersHPu"
        "CJ_MCC_GetGenericParameterInfo=_CN9rt_loader29loaderGetGenericParameterInfoHPuj"
        "CJ_MCC_GetNumOfInstanceFieldInfos=_CN9rt_loader32loaderGetNumOfInstanceFieldInfosHPu"
        "CJ_MCC_GetInstanceFieldInfo=_CN9rt_loader26loaderGetInstanceFieldInfoHPuj"
        "CJ_MCC_GetNumOfStaticFieldInfos=_CN9rt_loader30loaderGetNumOfStaticFieldInfosHPu"
        "CJ_MCC_GetStaticFieldInfo=_CN9rt_loader24loaderGetStaticFieldInfoHPuj"
        "CJ_MCC_GetInstanceFieldModifier=_CN9rt_loader30loaderGetInstanceFieldModifierHPu"
        "CJ_MCC_GetInstanceFieldName=_CN9rt_loader26loaderGetInstanceFieldNameHPuPu"
        "CJ_MCC_GetInstanceFieldType=_CN9rt_loader26loaderGetInstanceFieldTypeHPuPu"
        "CJ_MCC_GetStaticFieldModifier=_CN9rt_loader28loaderGetStaticFieldModifierHPu"
        "CJ_MCC_GetStaticFieldName=_CN9rt_loader24loaderGetStaticFieldNameHPu"
        "CJ_MCC_GetStaticFieldType=_CN9rt_loader24loaderGetStaticFieldTypeHPu"
        "CJ_MCC_GetParameterName=_CN9rt_loader22loaderGetParameterNameHPu"
        "CJ_MCC_GetParameterIndex=_CN9rt_loader23loaderGetParameterIndexHPu"
        "CJ_MCC_GetParameterType=_CN9rt_loader22loaderGetParameterTypeHPu"
        "CJ_MCC_GetNumOfEnumConstructorInfos=_CN9rt_loader34loaderGetNumOfEnumConstructorInfosHPu"
        "CJ_MCC_GetEnumConstructorInfo=_CN9rt_loader28loaderGetEnumConstructorInfoHPuj"
        "CJ_MCC_GetEnumConstructorName=_CN9rt_loader28loaderGetEnumConstructorNameHPu"
        "CJ_MCC_EndCatch=_CN5rt_eh10ehEndCatchHv"
        "__ccc_personality_v0=_CN5rt_eh15ehPersonalityV0Hv"
        "MCC_FutureInit=_CN7rt_sync18syncLiveFutureInitHm"
        "CJ_MCC_FutureInit=_CN7rt_sync18syncLiveFutureInitHm"
        "MCC_FutureIsComplete=_CN7rt_sync24syncLiveFutureIsCompleteHm"
        "CJ_MCC_FutureIsComplete=_CN7rt_sync24syncLiveFutureIsCompleteHm"
        "MRT_FutureWait=_CN7rt_sync18syncLiveFutureWaitHml"
        "MCC_FutureNotifyAll=_CN7rt_sync23syncLiveFutureNotifyAllHm"
        "CJ_MCC_FutureNotifyAll=_CN7rt_sync23syncLiveFutureNotifyAllHm"
        "MCC_MutexInit=_CN7rt_sync17syncLiveMutexInitHm"
        "CJ_MCC_MutexInit=_CN7rt_sync17syncLiveMutexInitHm"
        "MCC_MutexLock=_CN7rt_sync17syncLiveMutexLockHm"
        "MCC_MutexLockSlowPath=_CN7rt_sync25syncLiveMutexLockSlowPathHm"
        "MCC_MutexTryLock=_CN7rt_sync20syncLiveMutexTryLockHm"
        "CJ_MCC_MutexTryLock=_CN7rt_sync20syncLiveMutexTryLockHm"
        "MCC_MutexCheckStatus=_CN7rt_sync24syncLiveMutexCheckStatusHm"
        "CJ_MCC_MutexCheckStatus=_CN7rt_sync24syncLiveMutexCheckStatusHm"
        "MCC_MutexUnlock=_CN7rt_sync19syncLiveMutexUnlockHm"
        "CJ_MCC_MutexUnlock=_CN7rt_sync19syncLiveMutexUnlockHm"
        "MCC_WaitQueueInit=_CN7rt_sync21syncLiveWaitQueueInitHm"
        "CJ_MCC_WaitQueueInit=_CN7rt_sync21syncLiveWaitQueueInitHm"
        "MCC_WaitQueueForMonitorInit=_CN7rt_sync31syncLiveWaitQueueForMonitorInitHm"
        "CJ_MCC_WaitQueueForMonitorInit=_CN7rt_sync31syncLiveWaitQueueForMonitorInitHm"
        "MonitorWait=_CN7rt_sync19syncLiveMonitorParkHmml"
        "MCC_MonitorWait=_CN7rt_sync19syncLiveMonitorWaitHml"
        "MCC_MonitorNotify=_CN7rt_sync21syncLiveMonitorNotifyHm"
        "CJ_MCC_MonitorNotify=_CN7rt_sync21syncLiveMonitorNotifyHm"
        "MCC_MonitorNotifyAll=_CN7rt_sync24syncLiveMonitorNotifyAllHm"
        "CJ_MCC_MonitorNotifyAll=_CN7rt_sync24syncLiveMonitorNotifyAllHm"
        "MCC_MultiConditionMonitorWait=_CN7rt_sync24syncLiveMultiMonitorWaitHmml"
        "MCC_MultiConditionMonitorNotify=_CN7rt_sync26syncLiveMultiMonitorNotifyHmm"
        "CJ_MCC_MultiConditionMonitorNotify=_CN7rt_sync26syncLiveMultiMonitorNotifyHmm"
        "MCC_MultiConditionMonitorNotifyAll=_CN7rt_sync29syncLiveMultiMonitorNotifyAllHmm"
        "CJ_MCC_MultiConditionMonitorNotifyAll=_CN7rt_sync29syncLiveMultiMonitorNotifyAllHmm"
        "MRT_Sleep=_CN7rt_sync13syncLiveSleepHl"
        "CJCJ_SyncFutureNodeIsComplete=_CN7rt_sync28syncLiveFutureNodeIsCompleteHm"
        "CJCJ_SyncMutexFullyUnlock=_CN7rt_sync24syncLiveMutexFullyUnlockHm"
        "CJCJ_SyncSetSaferegionHooks=_CN7rt_sync22syncSetSaferegionHooksHFCmmmEY2_m"
        "CJCJ_SyncSetRefResolveHook=_CN7rt_sync21syncSetRefResolveHookHFCmmmEm"
        "CJ_CJThreadStackGuardGet=_CN8rt_sched22schedLiveStackGuardGetHv"
        "CJ_CJThreadGetHandle=_CN8rt_sched26schedLiveCJThreadGetHandleHv"
        "IsExclusiveCJThread=_CN8rt_sched28schedLiveIsExclusiveCJThreadHm"
        "CJ_SyscallEnter=_CN8rt_sched21schedLiveSyscallEnterHv"
        "CJ_SyscallExit=_CN8rt_sched20schedLiveSyscallExitHv"
        "ExclusiveGetThreadContext=_CN8rt_sched34schedLiveExclusiveGetThreadContextHm"
        "ExclusiveExecutor=_CN8rt_sched26schedLiveExclusiveExecutorHmm"
        "ExclusiveRestore=_CN8rt_sched25schedLiveExclusiveRestoreHmmmm"
        "MCC_NewExclusiveCJThread=_CN8rt_sched32schedLiveMccNewExclusiveCJThreadHmmm"
        "MCC_ThrowException=_CN5rt_eh19ehMccThrowExceptionHm"
        "CJ_MCC_ThrowException=cjcj_throw"
        "MCC_ThrowStackOverflowError=_CN5rt_eh20ehThrowStackOverflowHj"
        "MCC_StartCpuProfiling=_CN6rt_api26rtApiLiveStartCpuProfilingHv"
        "MCC_StopCpuProfiling=_CN6rt_api25rtApiLiveStopCpuProfilingHi"
        "MCC_AcquireRawData=_CN9rt_loader20loaderAcquireRawDataHmm"
        "MCC_DumpCJHeapData=_CN12rt_zgc_cycle18zMccDumpCJHeapDataHi"
        "MCC_InvokeGCImpl=_CN12rt_zgc_cycle12zMccInvokeGCHb"
        # The allocation stubs already spill the managed callee-saves and
        # reload TLS after the call. No second PreserveTlsBridge is needed.
        "MCC_NewObject=_CN12rt_zgc_cycle13zMccNewObjectHmj"
        "MCC_NewArray=_CN12rt_zgc_cycle12zMccNewArrayHml"
        "MCC_NewArray8=_CN12rt_zgc_cycle13zMccNewArray8Hml"
        "MCC_NewArray16=_CN12rt_zgc_cycle14zMccNewArray16Hml"
        "MCC_NewArray32=_CN12rt_zgc_cycle14zMccNewArray32Hml"
        "MCC_NewArray64=_CN12rt_zgc_cycle14zMccNewArray64Hml"
        "MCC_NewArrayGeneric=_CN12rt_zgc_cycle19zMccNewArrayGenericHml"
        "MCC_NewObjArray=_CN12rt_zgc_cycle15zMccNewObjArrayHml"
        "MCC_NewPinnedObject=_CN12rt_zgc_cycle19zMccNewPinnedObjectHmj"
        "MCC_NewWeakRefObject=_CN12rt_zgc_cycle20zMccNewWeakRefObjectHmj"
        "MCC_NewAndInitEnumTupleObject=_CN12rt_zgc_cycle29zMccNewAndInitEnumTupleObjectHmm"
        "MCC_NewLocalObject=_CN12rt_zgc_cycle18zMccNewLocalObjectHmj"
        "MCC_NewLocalArray=_CN12rt_zgc_cycle17zMccNewLocalArrayHml"
        "MCC_NewLocalArray8=_CN12rt_zgc_cycle18zMccNewLocalArray8Hml"
        "MCC_NewLocalArray16=_CN12rt_zgc_cycle19zMccNewLocalArray16Hml"
        "MCC_NewLocalArray32=_CN12rt_zgc_cycle19zMccNewLocalArray32Hml"
        "MCC_NewLocalArray64=_CN12rt_zgc_cycle19zMccNewLocalArray64Hml"
        "MCC_NewLocalObjArray=_CN12rt_zgc_cycle20zMccNewLocalObjArrayHml"
        "MCC_NewLocalGenericObject=_CN12rt_zgc_cycle25zMccNewLocalGenericObjectHmj"
        "MCC_NewLocalGenericArray=_CN12rt_zgc_cycle24zMccNewLocalGenericArrayHml"
        "MCC_NewLocalWeakRefObject=_CN12rt_zgc_cycle25zMccNewLocalWeakRefObjectHmj"
        "MCC_NewLocalFinalizer=_CN12rt_zgc_cycle21zMccNewLocalFinalizerHmj"
        "MCC_AddLocalFinalizer=_CN12rt_zgc_cycle21zMccAddLocalFinalizerHm"
        "MCC_RemoveLocalFinalizer=_CN12rt_zgc_cycle24zMccRemoveLocalFinalizerHm"
        "MCC_OnFinalizerCreated=_CN12rt_zgc_cycle22zMccOnFinalizerCreatedHm"
        "MCC_StartLocalRegion=_CN12rt_zgc_cycle20zMccStartLocalRegionHm"
        "MCC_EndLocalRegion=_CN12rt_zgc_cycle18zMccEndLocalRegionHm"
        "MCC_SetReferenceMethods=_CN12rt_zgc_cycle23zMccSetReferenceMethodsHmmm"
        "MCC_ReferenceInvokeFinalize=_CN12rt_zgc_cycle27zMccReferenceInvokeFinalizeHm"
        "MCC_ReferenceWaitPending=_CN12rt_zgc_cycle24zMccReferenceWaitPendingHv"
        "MCC_StringDedupCanonicalImpl=_CN12rt_zgc_cycle24zMccStringDedupCanonicalHmm"
        "MCC_LoadPackage=_CN9rt_loader17loaderLoadPackageHm"
        "MCC_PackageInitBegin=_CN9rt_loader22loaderPackageInitBeginHmmjm"
        "MCC_PackageInitComplete=_CN9rt_loader25loaderPackageInitCompleteHm"
        "MCC_PackageInitFail=_CN9rt_loader21loaderPackageInitFailHmj"
        "MCC_PackageInitAbort=_CN9rt_loader22loaderPackageInitAbortHmmjj"
        "MRT_PreInitializePackage=_CN9rt_loader26loaderPreInitializePackageHm"
        "MCC_DecodeStackTraceImpl=rtDecodeTrace"
        "MCC_FillInStackTraceImpl=_CN6rt_api11rtFillTraceHmm"
        "MCC_GetAllThreadSnapshotImpl=_CN8rt_sched32schedLiveMccGetAllThreadSnapshotHmmml"
        "MCC_GetCurrentThreadSnapshotImpl=_CN8rt_sched36schedLiveMccGetCurrentThreadSnapshotHmml"
        "MCC_GetMethodAnnotations=_CN9rt_loader26loaderGetMethodAnnotationsHmm"
        "MCC_GetInstanceFieldAnnotations=_CN9rt_loader33loaderGetInstanceFieldAnnotationsHmm"
        "MCC_GetStaticFieldAnnotations=_CN9rt_loader31loaderGetStaticFieldAnnotationsHmm"
        "MCC_GetParameterAnnotations=_CN9rt_loader29loaderGetParameterAnnotationsHmm"
        "MCC_GetTypeInfoAnnotations=_CN9rt_loader28loaderGetTypeInfoAnnotationsHmm"
        "MCC_GetInstanceFieldValue=_CN9rt_loader27loaderGetInstanceFieldValueHmmm"
        "MCC_GetStaticFieldValue=_CN9rt_loader25loaderGetStaticFieldValueHm"
        "MCC_GetAssociatedValues=_CN9rt_loader25loaderGetAssociatedValuesHmm"
        "MCC_GetSubPackages=_CN9rt_loader20loaderGetSubPackagesHmm"
        "MCC_NewCJThread=_CN6rt_api7rtSpawnHmmm"
        "MCC_NewCJThreadNoReturn=_CN6rt_api14rtSpawnClosureHmmmm"
        "MRT_ThreadWait=_CN7rt_sync18syncLiveThreadWaitHv"
        "MRT_ThreadResumeAndWait=_CN7rt_sync27syncLiveThreadResumeAndWaitHm"
        "MRT_ThreadReady=_CN7rt_sync19syncLiveThreadReadyHm"
        "MRT_GetTopManagedPC=_CN5rt_eh14ehTopManagedPcHv"
        "MRT_ThrowPendingException=_CN5rt_eh14ehThrowPendingHm"
        "MRT_EnterSaferegion=_CN7rt_sync19syncEnterSaferegionHv"
        "MRT_LeaveSaferegion=rtLeaveNative"
        "MRT_C2N_Enter=rtEnterC2N"
        "MRT_C2N_Leave=rtLeaveC2N"
        "MRT_GetThreadLocalData=rtCarrierTls"
        "MRT_StackGrow=rtStackGrow"
        "MRT_NewForeignCJThread=rtAttachForeign"
        "MRT_EndForeignCJThread=rtDetachForeign"
        "MRT_SaveC2NContext=rtSaveC2N"
        "MRT_DeleteC2NContext=rtDeleteC2N"
        "MRT_SaveTopManagedContextToN2CStub=rtSaveN2C"
        "MRT_RestoreTopManagedContextFromN2CStub=rtRestoreN2C"
        "MRT_SetNativeStackPin=rtPinNativeStack"
        "MRT_LeaveNative=rtLeaveNative"
        "MRT_RestoreContext=rtRestoreContext"
        "MRT_ArmEntryStackGrow=rtArmEntry"
        "MRT_EntryStackGrow=rtEntryGrow"
        "MRT_TakeEntryStackGrowRequest=rtTakeEntry"
        "MRT_UpdateUwContext=rtUpdateUw"
        "MRT_FreeOldStack=rtFreeOldStack"
        "HandleSafepoint=rtSafepoint"
        "HandleReturnSafepoint=rtSafepoint"
        "MCC_ApplyCJInstanceMethod=rtApplyInstance"
        "MCC_ApplyCJStaticMethod=rtApplyStatic"
        "MCC_ApplyCJGenericInstanceMethod=rtApplyGenericInstance"
        "MCC_ApplyCJGenericStaticMethod=rtApplyGenericStatic"
        "CJ_SchdpollAdd=_CN8rt_sched20schedLiveSchdpollAddHi"
        "CJ_SchdpollDel=_CN8rt_sched20schedLiveSchdpollDelHmimi"
        "CJ_SchdpollWait=rtWaitIO"
        "CJ_SchdpollReady=_CN8rt_sched22schedLiveSchdpollReadyHmib"
        "CJ_ProcessorLocalWrite=_CN8rt_sched28schedLiveProcessorLocalWriteHmb"
        "CJ_ProcessorWake=_CN8rt_sched22schedLiveProcessorWakeHmm"
        "CJ_CJThreadResched=_CN8rt_sched16schedLiveReschedHv"
        "CJ_GGetTlsFunc=_CN8rt_sched12g_getTlsFuncE"
        "CJ_GPageSize=_CN8rt_sched10g_pageSizeE"
        "CJ_GScheduleManager=_CN8rt_sched17g_schedManagerAbiE"
        "CJ_LogInfoWritable=_CN8rt_sched24schedLiveLogInfoWritableHv"
        "CJ_LogWrite=_CN8rt_sched17schedLiveLogWriteHijmtm"
        "CJ_MCC_AddSignalHandler=_CN8rt_sched28schedLiveMccAddSignalHandlerHim"
        "CJ_MCC_RemoveSignalHandler=_CN8rt_sched31schedLiveMccRemoveSignalHandlerHim"
        "CJ_MCC_ArrayCopyGeneric=_CN12rt_zgc_cycle20zMccArrayCopyGenericHmmmmmm"
        "CJ_MCC_ArrayCopyRef=_CN12rt_zgc_cycle16zMccArrayCopyRefHmmmmmm"
        "CJ_MCC_ArrayCopyStruct=_CN12rt_zgc_cycle19zMccArrayCopyStructHmmmmmm"
        "CJ_MCC_AssignGeneric=_CN12rt_zgc_cycle17zMccAssignGenericHmmm"
        "CJ_MCC_AssignLocalGeneric=_CN12rt_zgc_cycle22zMccAssignLocalGenericHmmm"
        "CJ_MCC_AtomicCompareAndSwapReference=_CN12rt_zgc_cycle30zMccAtomicCompareSwapReferenceHmmmmii"
        "CJ_MCC_AtomicReadReference=_CN12rt_zgc_cycle23zMccAtomicReadReferenceHmmi"
        "CJ_MCC_AtomicSwapReference=_CN12rt_zgc_cycle23zMccAtomicSwapReferenceHmmmi"
        "CJ_MCC_AtomicWriteReference=_CN12rt_zgc_cycle24zMccAtomicWriteReferenceHmmmi"
        "CJ_MCC_CheckMethodActualArgs=_CN9rt_loader27loaderCheckMethodActualArgsHmmm"
        "CJ_MCC_CheckThreadLocalDataOffset=_CN8rt_sched35schedLiveCheckThreadLocalDataOffsetHv"
        "CJ_MCC_CreateExportHandle=_CN12rt_zgc_cycle22zMccCreateExportHandleHm"
        "CJ_MCC_CrossAccessBarrier=_CN12rt_zgc_cycle22zMccCrossAccessBarrierHm"
        "CJ_MCC_GetActualParameterInfo=_CN9rt_loader28loaderGetActualParameterInfoHmj"
        "CJ_MCC_GetAllocatedHeapSize=_CN12rt_zgc_cycle24zMccGetAllocatedHeapSizeHv"
        "CJ_MCC_GetAllocatedLocalObjectSize=_CN12rt_zgc_cycle31zMccGetAllocatedLocalObjectSizeHv"
        "CJ_MCC_GetBlockingCJThreadNumber=_CN8rt_sched37schedLiveMccGetBlockingCJThreadNumberHv"
        "CJ_MCC_GetCJThreadNumber=_CN8rt_sched29schedLiveMccGetCJThreadNumberHv"
        "CJ_MCC_GetCurrentCJThreadObject=_CN8rt_sched36schedLiveMccGetCurrentCJThreadObjectHv"
        "CJ_MCC_GetEnumConstructorInfoFromAny=_CN9rt_loader35loaderGetEnumConstructorInfoFromAnyHm"
        "CJ_MCC_GetExceptionWrapper=_CN5rt_eh24ehMccGetExceptionWrapperHv"
        "CJ_MCC_GetExportedRef=_CN12rt_zgc_cycle18zMccGetExportedRefHm"
        "CJ_MCC_GetFieldTypes=_CN9rt_loader19loaderGetFieldTypesHm"
        "CJ_MCC_GetGCCount=_CN12rt_zgc_cycle14zMccGetGCCountHv"
        "CJ_MCC_GetGCFreedSize=_CN12rt_zgc_cycle18zMccGetGCFreedSizeHv"
        "CJ_MCC_GetGCTimeUs=_CN12rt_zgc_cycle15zMccGetGCTimeUsHv"
        "CJ_MCC_GetInterface=_CN9rt_loader18loaderGetInterfaceHmj"
        "CJ_MCC_GetMTable=_CN9rt_loader15loaderGetMTableHmm"
        "CJ_MCC_GetMTableAndOuterTI=_CN9rt_loader25loaderGetMTableAndOuterTIHmmmm"
        "CJ_MCC_GetMaxHeapSize=_CN12rt_zgc_cycle18zMccGetMaxHeapSizeHv"
        "CJ_MCC_GetMethodOuterTI=_CN9rt_loader22loaderGetMethodOuterTIHmmm"
        "CJ_MCC_GetMethodReturnType=_CN9rt_loader25loaderGetMethodReturnTypeHm"
        "CJ_MCC_GetNativeThreadNumber=_CN8rt_sched33schedLiveMccGetNativeThreadNumberHv"
        "CJ_MCC_GetNumOfFieldTypes=_CN9rt_loader24loaderGetNumOfFieldTypesHm"
        "CJ_MCC_GetNumOfInterface=_CN9rt_loader23loaderGetNumOfInterfaceHm"
        "CJ_MCC_GetOrCreateTypeInfo=_CN9rt_loader25loaderGetOrCreateTypeInfoHmjm"
        "CJ_MCC_GetOrCreateTypeInfoForReflect=_CN9rt_loader35loaderGetOrCreateTypeInfoForReflectHmm"
        "CJ_MCC_GetPackageByQualifiedName=_CN9rt_loader31loaderGetPackageByQualifiedNameHm"
        "CJ_MCC_GetPackageGlobalFieldInfo=_CN9rt_loader31loaderGetPackageGlobalFieldInfoHmj"
        "CJ_MCC_GetPackageGlobalMethodInfo=_CN9rt_loader32loaderGetPackageGlobalMethodInfoHmj"
        "CJ_MCC_GetPackageName=_CN9rt_loader20loaderGetPackageNameHm"
        "CJ_MCC_GetPackageNumOfGlobalFieldInfos=_CN9rt_loader37loaderGetPackageNumOfGlobalFieldInfosHm"
        "CJ_MCC_GetPackageNumOfGlobalMethodInfos=_CN9rt_loader38loaderGetPackageNumOfGlobalMethodInfosHm"
        "CJ_MCC_GetPackageNumOfTypeInfos=_CN9rt_loader30loaderGetPackageNumOfTypeInfosHm"
        "CJ_MCC_GetPackageTypeInfo=_CN9rt_loader24loaderGetPackageTypeInfoHmj"
        "CJ_MCC_GetPackageVersion=_CN9rt_loader23loaderGetPackageVersionHm"
        "CJ_MCC_GetRealHeapSize=_CN12rt_zgc_cycle19zMccGetRealHeapSizeHv"
        "CJ_MCC_GetRelatedPackageInfo=_CN9rt_loader27loaderGetRelatedPackageInfoHm"
        "CJ_MCC_GetTypeTemplate=_CN9rt_loader21loaderGetTypeTemplateHm"
        "CJ_MCC_IsSubType=_CN9rt_loader15loaderIsSubTypeHmm"
        "CJ_MCC_IsThreadObjectInited=_CN7rt_sync28syncLiveIsThreadObjectInitedHv"
        "CJ_MCC_IsTupleTypeOf=_CN9rt_loader19loaderIsTupleTypeOfHmmm"
        "CJ_MCC_LoadBarrierOnOopFieldPreloaded=cjcj_wrap_MCC_LoadBarrierOnOopFieldPreloaded"
        "CJ_MCC_LoadBarrierOnWeakOopFieldPreloaded=_CN12rt_zgc_cycle38zMccLoadBarrierOnWeakOopFieldPreloadedHmm"
        "CJ_MCC_MaybeLocalWriteGeneric=_CN12rt_zgc_cycle26zMccMaybeLocalWriteGenericHmmmj"
        "CJ_MCC_MaybeLocalWriteRef=_CN12rt_zgc_cycle22zMccMaybeLocalWriteRefHmmm"
        "CJ_MCC_MaybeLocalWriteStruct=_CN12rt_zgc_cycle25zMccMaybeLocalWriteStructHmmmmmm"
        "CJ_MCC_PostThrowException=_CN5rt_eh23ehMccPostThrowExceptionHm"
        "CJ_MCC_ReadGeneric=_CN12rt_zgc_cycle15zMccReadGenericHmmmm"
        "CJ_MCC_ReadGenericPayload=_CN12rt_zgc_cycle22zMccReadGenericPayloadHmmm"
        "CJ_MCC_ReadRefField=cjcj_wrap_MCC_ReadRefField"
        "CJ_MCC_ReadStaticRef=cjcj_wrap_MCC_ReadStaticRef"
        "CJ_MCC_ReadStaticStruct=_CN12rt_zgc_cycle20zMccReadStaticStructHmmmmm"
        "CJ_MCC_ReadStructField=_CN12rt_zgc_cycle19zMccReadStructFieldHmmmmm"
        "CJ_MCC_ReadWeakRef=_CN12rt_zgc_cycle15zMccReadWeakRefHmm"
        "CJ_MCC_ReferenceNanoTime=_CN8rt_sched29schedLiveMccReferenceNanoTimeHv"
        "CJ_MCC_RegisterImplicitExceptionRaisers=_CN5rt_eh37ehMccRegisterImplicitExceptionRaisersHm"
        "CJ_MCC_ReleaseRawData=_CN9rt_loader20loaderReleaseRawDataHmm"
        "CJ_MCC_RemoveExportedRef=_CN12rt_zgc_cycle21zMccRemoveExportedRefHm"
        "CJ_MCC_SetCurrentCJThreadObject=_CN8rt_sched36schedLiveMccSetCurrentCJThreadObjectHm"
        "CJ_MCC_SetGCThreshold=_CN6rt_api23rtApiLiveSetGCThresholdHm"
        "CJ_MCC_SetInstanceFieldValue=_CN9rt_loader27loaderSetInstanceFieldValueHmmmm"
        "CJ_MCC_SetStaticFieldValue=_CN9rt_loader25loaderSetStaticFieldValueHmm"
        "CJ_MCC_StoreBarrierOnHeapField=cjcj_wrap_MCC_StoreBarrierOnHeapField"
        "CJ_MCC_StoreBarrierOnHeapFieldNoKeepAlive=cjcj_wrap_MCC_StoreBarrierOnHeapFieldNoKeepAlive"
        "CJ_MCC_UpdateVMT=_CN9rt_loader15loaderUpdateVMTHmmm"
        "CJ_MCC_WriteGeneric=_CN12rt_zgc_cycle16zMccWriteGenericHmmmm"
        "CJ_MCC_WriteGenericPayload=_CN12rt_zgc_cycle23zMccWriteGenericPayloadHmmm"
        "CJ_MCC_WriteRefField=cjcj_wrap_MCC_WriteRefField"
        "CJ_MCC_WriteRefField_Strong=cjcj_wrap_MCC_WriteRefField_Strong"
        "CJ_MCC_WriteRefField_Weak=cjcj_wrap_MCC_WriteRefField_Weak"
        "CJ_MCC_WriteStaticRef=cjcj_wrap_MCC_WriteStaticRef"
        "CJ_MCC_WriteStaticStruct=_CN12rt_zgc_cycle21zMccWriteStaticStructHmmmmm"
        "CJ_MCC_WriteStructField=_CN12rt_zgc_cycle20zMccWriteStructFieldHmmmmmm"
        "CJ_MCC_getTypeByQualifiedName=_CN9rt_loader28loaderGetTypeByQualifiedNameHm"
        "CJ_MRT_EnterBlockingSyscall=_CN6rt_api29rtApiLiveEnterBlockingSyscallHv"
        "CJ_MRT_ExitBlockingSyscall=_CN6rt_api28rtApiLiveExitBlockingSyscallHv"
        "CJ_MRT_GetCJThreadId=_CN8rt_sched22schedLiveCJThreadGetIdHm"
        "CJ_MRT_GetCJThreadState=_CN8rt_sched25schedLiveCJThreadGetStateHm"
        "CJ_MRT_GetCurrentCJThread=_CN8rt_sched14tlsGetCJThreadHv"
        "CJ_MRT_SetCJThreadName=_CN8rt_sched24schedLiveCJThreadSetNameHmmm"
        "CJ_ScheduleDumpTrace=_CN8rt_sched18schedLiveDumpTraceHm"
        "CJ_ScheduleGlobalWrite=_CN8rt_sched28schedLiveScheduleGlobalWriteHmj"
        "CJ_ScheduleStartTrace=_CN8rt_sched19schedLiveStartTraceHt"
        "CJ_ScheduleStopTrace=_CN8rt_sched18schedLiveStopTraceHv"
        "CJ_SemaAcquire=_CN8rt_sched20schedLiveSemaAcquireHmb"
        "CJ_SemaDelete=_CN8rt_sched19schedLiveSemaDeleteHm"
        "CJ_SemaNew=_CN8rt_sched16schedLiveSemaNewHmj"
        "CJ_SemaRelease=_CN8rt_sched20schedLiveSemaReleaseHm"
        "CJ_TimerNew=_CN8rt_sched17schedLiveTimerNewHmmmm"
        "CJ_TimerRelease=_CN8rt_sched21schedLiveTimerReleaseHm"
        "CJ_TimerTryStop=_CN8rt_sched21schedLiveTimerTryStopHm"
        "AddHandlerToSignalStack=_CN6rt_api32rtApiLiveAddHandlerToSignalStackHim"
        "AnyTask=_CN6rt_api16rtApiLiveAnyTaskHv"
        "CJThreadGetspecific=_CN6rt_api28rtApiLiveCJThreadGetspecificHj"
        "CJThreadKeyCreate=_CN6rt_api26rtApiLiveCJThreadKeyCreateHmm"
        "CJThreadSetspecific=_CN6rt_api28rtApiLiveCJThreadSetspecificHjm"
        "CJ_GetOptionInt=_CN6rt_net15netGetOptionIntHlii"
        "CJ_MCC_CopyStructField=_CN12rt_zgc_cycle19zMccCopyStructFieldHmmmmmm"
        "CJ_MCC_GetTypeByMangledName=_CN9rt_loader26loaderGetTypeByMangledNameHm"
        "CJ_MCC_ReferenceRuntimeRunning=_CN12rt_zgc_cycle27zMccReferenceRuntimeRunningHv"
        "CJ_NetpollAdd=_CN8rt_sched19schedLiveNetpollAddHmimj"
        "CJ_NetpollCreate=_CN8rt_sched22schedLiveNetpollCreateHv"
        "CJ_NetpollDel=_CN8rt_sched19schedLiveNetpollDelHmi"
        "CJ_NetpollExit=_CN8rt_sched20schedLiveNetpollExitHm"
        "CJ_NetpollWait=_CN8rt_sched20schedLiveNetpollWaitHmmii"
        "CJ_RawAddressCreate=_CN6rt_net19netRawAddressCreateHmj"
        "CJ_RawAddressDestroy=_CN6rt_net20netRawAddressDestroyHm"
        "CJ_RawAddressLenGet=_CN6rt_net19netRawAddressLenGetHm"
        "CJ_SOCKET_BufferClose=_CN6rt_net20netSocketBufferCloseHml"
        "CJ_SOCKET_BufferInit=_CN6rt_net19netSocketBufferInitHlii"
        "CJ_SOCKET_BufferRCopy=_CN6rt_net20netSocketBufferRCopyHmmli"
        "CJ_SOCKET_BufferRead=_CN6rt_net19netSocketBufferReadHmmili"
        "CJ_SOCKET_BufferRecvFrom=_CN6rt_net23netSocketBufferRecvFromHmmilmi"
        "CJ_SOCKET_BufferSendto=_CN6rt_net21netSocketBufferSendtoHmmilmi"
        "CJ_SOCKET_BufferSetHandle=_CN6rt_net24netSocketBufferSetHandleHml"
        "CJ_SOCKET_BufferWCopy=_CN6rt_net20netSocketBufferWCopyHmmli"
        "CJ_SOCKET_BufferWrite=_CN6rt_net20netSocketBufferWriteHmmili"
        "CJ_SOCKET_ClampWindowSize=_CN6rt_net24netSocketClampWindowSizeHmii"
        "CJ_SOCKET_TcpRecvNonBlock=_CN6rt_net18netTcpRecvNonBlockHlmj"
        "CJ_SchdfdDeregister=_CN6rt_net19netSchdfdDeregisterHi"
        "CJ_SchdfdInit=_CN6rt_net13netSchdfdInitHv"
        "CJ_SchdfdLock=_CN6rt_net13netSchdfdLockHii"
        "CJ_SchdfdNetpollAdd=_CN6rt_net19netSchdfdNetpollAddHi"
        "CJ_SchdfdPdPut=_CN6rt_net14netSchdfdPdPutHim"
        "CJ_SchdfdPdRemove=_CN6rt_net17netSchdfdPdRemoveHi"
        "CJ_SchdfdRegister=_CN6rt_net17netSchdfdRegisterHi"
        "CJ_SchdfdRegisterAndNetpollAdd=_CN6rt_net30netSchdfdRegisterAndNetpollAddHi"
        "CJ_SchdfdUnlock=_CN6rt_net15netSchdfdUnlockHii"
        "CJ_SchdfdWait=_CN6rt_net13netSchdfdWaitHii"
        "CJ_SchdfdWaitInlock=_CN6rt_net19netSchdfdWaitInlockHii"
        "CJ_SchdfdWaitInlockTimeout=_CN6rt_net26netSchdfdWaitInlockTimeoutHiim"
        "CJ_SchdfdWaitTimeout=_CN6rt_net20netSchdfdWaitTimeoutHiim"
        "CJ_SchdfdWakeAll=_CN6rt_net16netSchdfdWakeAllHi"
        "CJ_SchdpollAcquire=_CN8rt_sched24schedLiveSchdpollAcquireHmmji"
        "CJ_SchdpollInit=_CN8rt_sched21schedLiveSchdpollInitHv"
        "CJ_SchdpollNotifyAdd=_CN8rt_sched26schedLiveSchdpollNotifyAddHiimm"
        "CJ_SchdpollNotifyDel=_CN8rt_sched26schedLiveSchdpollNotifyDelHim"
        "CJ_ScheduleNetpollInit=_CN8rt_sched28schedLiveScheduleNetpollInitHv"
        "CJ_SchedulePreemptCheck=_CN8rt_sched23schedLivePreemptReschedHv"
        "CJ_SetOptionInt=_CN6rt_net15netSetOptionIntHliii"
        "CJ_MRT_DomainsockInit=_CN6rt_net17netDomainsockInitHv"
        "CJ_MRT_RawsockInit=_CN6rt_net14netRawsockInitHv"
        "CJ_MRT_SockAccept=_CN6rt_net13netSockAcceptHlm"
        "CJ_MRT_SockAcceptTimeout=_CN6rt_net20netSockAcceptTimeoutHlmm"
        "CJ_MRT_SockBind=_CN6rt_net11netSockBindHlmi"
        "CJ_MRT_SockClose=_CN6rt_net12netSockCloseHl"
        "CJ_MRT_SockConnect=_CN6rt_net14netSockConnectHlmm"
        "CJ_MRT_SockConnectTimeout=_CN6rt_net21netSockConnectTimeoutHlmmm"
        "CJ_MRT_SockCreate=_CN6rt_net13netSockCreateHiiim"
        "CJ_MRT_SockDisconnect=_CN6rt_net17netSockDisconnectHlb"
        "CJ_MRT_SockListen=_CN6rt_net13netSockListenHli"
        "CJ_MRT_SockLocalAddrGet=_CN6rt_net19netSockLocalAddrGetHlm"
        "CJ_MRT_SockPeerAddrGet=_CN6rt_net18netSockPeerAddrGetHlm"
        "CJ_MRT_SockRecv=_CN6rt_net11netSockRecvHlmji"
        "CJ_MRT_SockRecvNonBlock=_CN6rt_net19netSockRecvNonBlockHlmji"
        "CJ_MRT_SockRecvTimeout=_CN6rt_net18netSockRecvTimeoutHlmjim"
        "CJ_MRT_SockRecvfromNonBlock=_CN6rt_net23netSockRecvfromNonBlockHlmjim"
        "CJ_MRT_SockRecvfromTimeout=_CN6rt_net22netSockRecvfromTimeoutHlmjimm"
        "CJ_MRT_SockSend=_CN6rt_net11netSockSendHlmji"
        "CJ_MRT_SockSendNonBlock=_CN6rt_net19netSockSendNonBlockHlmji"
        "CJ_MRT_SockSendTimeout=_CN6rt_net18netSockSendTimeoutHlmjim"
        "CJ_MRT_SockSendto=_CN6rt_net13netSockSendtoHlmjim"
        "CJ_MRT_SockSendtoNonBlock=_CN6rt_net21netSockSendtoNonBlockHlmjim"
        "CJ_MRT_SockShutdown=_CN6rt_net15netSockShutdownHl"
        "CJ_MRT_SockWaitRecv=_CN6rt_net15netSockWaitRecvHl"
        "CJ_MRT_SockWaitRecvTimeout=_CN6rt_net22netSockWaitRecvTimeoutHlm"
        "CJ_MRT_SockWaitSend=_CN6rt_net15netSockWaitSendHl"
        "CJ_MRT_SockWaitSendTimeout=_CN6rt_net22netSockWaitSendTimeoutHlm"
        "CJ_MRT_TcpsockInit=_CN6rt_net14netTcpsockInitHv"
        "CJ_MRT_UdpsockInit=_CN6rt_net14netUdpsockInitHv"
        "CJ_SockAccept=_CN6rt_net13netSockAcceptHlm"
        "CJ_SockAcceptTimeout=_CN6rt_net20netSockAcceptTimeoutHlmm"
        "CJ_SockBind=_CN6rt_net11netSockBindHlmi"
        "CJ_SockClose=_CN6rt_net12netSockCloseHl"
        "CJ_SockConnect=_CN6rt_net14netSockConnectHlmm"
        "CJ_SockConnectTimeout=_CN6rt_net21netSockConnectTimeoutHlmmm"
        "CJ_SockCreate=_CN6rt_net13netSockCreateHiiim"
        "CJ_SockDisconnect=_CN6rt_net17netSockDisconnectHlb"
        "CJ_SockErrnoGet=_CN6rt_net15netSockErrnoGetHv"
        "CJ_SockErrnoSet=_CN6rt_net15netSockErrnoSetHi"
        "CJ_SockFdGet=_CN6rt_net12netSockFdGetHl"
        "CJ_SockHandleMake=_CN6rt_net17netSockHandleMakeHjjj"
        "CJ_SockHandleParse=_CN6rt_net18netSockHandleParseHlimm"
        "CJ_SockHandleTypeGet=_CN6rt_net20netSockHandleTypeGetHl"
        "CJ_SockKeepAliveSet=_CN6rt_net19netSockKeepAliveSetHlm"
        "CJ_SockListen=_CN6rt_net13netSockListenHli"
        "CJ_SockLocalAddrGet=_CN6rt_net19netSockLocalAddrGetHlm"
        "CJ_SockNetTypeGet=_CN6rt_net17netSockNetTypeGetHl"
        "CJ_SockOptionGet=_CN6rt_net16netSockOptionGetHliimm"
        "CJ_SockOptionSet=_CN6rt_net16netSockOptionSetHliimi"
        "CJ_SockPeerAddrGet=_CN6rt_net18netSockPeerAddrGetHlm"
        "CJ_SockRecv=_CN6rt_net11netSockRecvHlmji"
        "CJ_SockRecvNonBlock=_CN6rt_net19netSockRecvNonBlockHlmji"
        "CJ_SockRecvTimeout=_CN6rt_net18netSockRecvTimeoutHlmjim"
        "CJ_SockRecvfrom=_CN6rt_net15netSockRecvfromHlmjim"
        "CJ_SockRecvfromNonBlock=_CN6rt_net23netSockRecvfromNonBlockHlmjim"
        "CJ_SockRecvfromTimeout=_CN6rt_net22netSockRecvfromTimeoutHlmjimm"
        "CJ_SockSend=_CN6rt_net11netSockSendHlmji"
        "CJ_SockSendNonBlock=_CN6rt_net19netSockSendNonBlockHlmji"
        "CJ_SockSendTimeout=_CN6rt_net18netSockSendTimeoutHlmjim"
        "CJ_SockSendto=_CN6rt_net13netSockSendtoHlmjim"
        "CJ_SockSendtoNonBlock=_CN6rt_net21netSockSendtoNonBlockHlmjim"
        "CJ_SockSendtoTimeout=_CN6rt_net20netSockSendtoTimeoutHlmjimm"
        "CJ_SockShutdown=_CN6rt_net15netSockShutdownHl"
        "CJ_SockStrToNetType=_CN6rt_net19netSockStrToNetTypeHm"
        "CJ_SockWaitRecv=_CN6rt_net15netSockWaitRecvHl"
        "CJ_SockWaitRecvTimeout=_CN6rt_net22netSockWaitRecvTimeoutHlm"
        "CJ_SockWaitSend=_CN6rt_net15netSockWaitSendHl"
        "CJ_SockWaitSendTimeout=_CN6rt_net22netSockWaitSendTimeoutHlm"
        "CJ_SockWinInit=_CN6rt_net14netSockWinInitHv"
        "CreateCJThread=_CN6rt_api23rtApiLiveCreateCJThreadHmmmi"
        "DestoryCJThread=_CN6rt_api24rtApiLiveDestoryCJThreadHm"
        "FindCJSymbol=_CN6rt_api21rtApiLiveFindCJSymbolHmm"
        "GetCJThreadResult=_CN6rt_api26rtApiLiveGetCJThreadResultHm"
        "GetCJThreadState=_CN6rt_api25rtApiLiveGetCJThreadStateHm"
        "GetTaskRet=_CN6rt_api19rtApiLiveGetTaskRetHmm"
        "GetTaskRetWithTimeout=_CN6rt_api30rtApiLiveGetTaskRetWithTimeoutHmml"
        "InitCJInterpreter=_CN6rt_api26rtApiLiveInitCJInterpreterHm"
        "InitCJLibrary=_CN6rt_api22rtApiLiveInitCJLibraryHm"
        "InitUIScheduler=_CN6rt_api24rtApiLiveInitUISchedulerHv"
        "LoadCJLibrary=_CN6rt_api22rtApiLiveLoadCJLibraryHm"
        "LoadCJLibraryWithInit=_CN6rt_api30rtApiLiveLoadCJLibraryWithInitHm"
        "MRT_LibraryOnLoadRetainedV1=_CN9rt_loader29loaderLibraryOnLoadRetainedV1Hmjm"
        "MRT_SetStackGrow=_CN8rt_sched21schedLiveSetStackGrowHb"
        "NetPollNotifyAdd=_CN6rt_api25rtApiLiveNetPollNotifyAddHiimm"
        "NetPollNotifyDel=_CN6rt_api25rtApiLiveNetPollNotifyDelHim"
        "RegisterArkVMInRuntime=_CN6rt_api31rtApiLiveRegisterArkVMInRuntimeHm"
        "RegisterEventHandlerCallbacks=_CN8rt_sched29schedLiveRegisterEventHandlerHmm"
        "RegisterStackInfoCallbacks=_CN6rt_api35rtApiLiveRegisterStackInfoCallbacksHm"
        "ReleaseHandle=_CN6rt_api22rtApiLiveReleaseHandleHm"
        "RemoveHandlerFromSignalStack=_CN6rt_api37rtApiLiveRemoveHandlerFromSignalStackHim"
        "ResumeCJThread=_CN6rt_api23rtApiLiveResumeCJThreadHm"
        "ResumeSchedule=_CN6rt_api23rtApiLiveResumeScheduleHv"
        "RunUIScheduler=_CN6rt_api23rtApiLiveRunUISchedulerHm"
        "SuspendCJThread=_CN6rt_api24rtApiLiveSuspendCJThreadHv"
        "SuspendSchedule=_CN6rt_api24rtApiLiveSuspendScheduleHv"
        "UnloadCJLibrary=_CN6rt_api24rtApiLiveUnloadCJLibraryHm"
        "g_cjHeapEnd=_CN6rt_zgc11g_cjHeapEndE"
        "g_cjHeapStart=_CN6rt_zgc13g_cjHeapStartE"
        "g_cjLoadBadMask=_CN6rt_zgc15g_cjLoadBadMaskE"
        "g_cjLoadGoodMask=_CN6rt_zgc16g_cjLoadGoodMaskE"
        "g_cjLoadShift=_CN6rt_zgc13g_cjLoadShiftE"
        "g_cjMarkBadMask=_CN6rt_zgc15g_cjMarkBadMaskE"
        "g_cjMarkGoodMask=_CN6rt_zgc16g_cjMarkGoodMaskE"
        "g_cjStoreBadMask=_CN6rt_zgc16g_cjStoreBadMaskE"
        "g_cjStoreBarrierBufferBufferOffset=_CN6rt_zgc34g_cjStoreBarrierBufferBufferOffsetE"
        "g_cjStoreBarrierBufferCurrentOffset=_CN6rt_zgc35g_cjStoreBarrierBufferCurrentOffsetE"
        "g_cjStoreBarrierEntryPOffset=_CN6rt_zgc28g_cjStoreBarrierEntryPOffsetE"
        "g_cjStoreBarrierEntryPrevOffset=_CN6rt_zgc31g_cjStoreBarrierEntryPrevOffsetE"
        "g_cjStoreBarrierEntrySize=_CN6rt_zgc25g_cjStoreBarrierEntrySizeE"
        "g_cjStoreGoodMask=_CN6rt_zgc17g_cjStoreGoodMaskE"
        "CJ_MCC_DemodeWriteRef=_CN12rt_zgc_cycle18zMccDemodeWriteRefHmmm"
        "CJ_MCC_GetExceptionTypeID=_CN5rt_eh23ehMccGetExceptionTypeIdHv"
        "CJ_MCC_InvokeGCImpl=_CN12rt_zgc_cycle12zMccInvokeGCHb"
        "CJ_MCC_IsGCRunning=_CN12rt_zgc_cycle15zMccIsGCRunningHv"
        "CJ_MCC_ReleaseFreeHeap=_CN6rt_api24rtApiLiveReleaseFreeHeapHm"
        "CJ_MCC_SignalKill=_CN6rt_api19rtApiLiveSignalKillHii"
        "CJ_MCC_SignalProcMask=_CN6rt_api23rtApiLiveSignalProcMaskHimm"
        "CJ_MCC_SignalRaise=_CN6rt_api20rtApiLiveSignalRaiseHi"
        "CJ_MCC_SignalRegister=_CN6rt_api23rtApiLiveSignalRegisterHim"
        "CJ_MRT_DemangleHandle=_CN6rt_api23rtApiLiveDemangleHandleHm"
        "CJ_MRT_DumpHeapSnapshot=_CN6rt_api25rtApiLiveDumpHeapSnapshotHi"
        "CJ_MRT_LibraryOnLoad=_CN9rt_loader19loaderLibraryOnLoadHmj"
        "CJ_MRT_LibraryOnLoadRetainedV1=_CN9rt_loader29loaderLibraryOnLoadRetainedV1Hmjm"
        "CJ_MRT_LibraryUnLoad=_CN9rt_loader19loaderLibraryUnLoadHm"
        "CJ_MRT_RuntimeNewSubScheduler=_CN8rt_sched31schedLiveRuntimeNewSubSchedulerHv"
        "CJ_MRT_StopSubScheduler=_CN8rt_sched25schedLiveStopSubSchedulerHm"
        "MRT_LibraryOnLoad=_CN9rt_loader19loaderLibraryOnLoadHmj"
        "MRT_LibraryUnLoad=_CN9rt_loader19loaderLibraryUnLoadHm"
        "_CN9rt_loader31loaderRunPendingInitializersAbiHmmm=loaderRunPendingInitializersAbi"
        "g_cjFixedLoadShift16=_CN6rt_zgc20g_cjFixedLoadShift16E"
        "g_cjHeapRangeCount=_CN6rt_zgc18g_cjHeapRangeCountE"
        "g_cjHeapRangeEnd=_CN6rt_zgc16g_cjHeapRangeEndE"
        "g_cjHeapRangeStart=_CN6rt_zgc18g_cjHeapRangeStartE")

    include(cmake/NativeRuntime.cmake)

endif()

if (CJCJ_BUILD_WASM)
    set(_rt_wasm_srcs)
    file(GLOB _rt_wasm_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_wasm/*.cj")
    list(FILTER _rt_wasm_srcs EXCLUDE REGEX "_test\\.cj$")
    _cjcj_add_package(rt_wasm SOURCES ${_rt_wasm_srcs})
    set(_wasm_runtime_a "${_lib_out}/libcangjie-runtime.a")
    set(_wasm_input "${CJCJ_PKG_rt_wasm_A}")
    if (CJW_THREADS)
        set(_worker "${_out}/wasm_worker.o")
        set(_worker_src "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_wasm/wasm_worker.S")
        if (_platform STREQUAL "wasm32-js")
            set(_worker_flags -DCJW_JS)
        endif()
        add_custom_command(OUTPUT "${_worker}"
            COMMAND "${_cjcj_clang}" --target=wasm32-wasip1 -matomics -mbulk-memory
                ${_worker_flags} -c "${_worker_src}" -o "${_worker}"
            DEPENDS "${_worker_src}" VERBATIM)
        set(_wasm_input "${_out}/threaded.a")
        add_custom_command(OUTPUT "${_wasm_input}"
            COMMAND "${CMAKE_COMMAND}" -E copy "${CJCJ_PKG_rt_wasm_A}" "${_wasm_input}"
            COMMAND "${_cjcj_ar}" rcs "${_wasm_input}" "${_worker}"
            DEPENDS "${CJCJ_PKG_rt_wasm_A}" "${_worker}" VERBATIM)
    endif()
    add_custom_command(
        OUTPUT "${_wasm_runtime_a}" "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}/libcangjie-runtime.a"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${_wasm_input}" "${_wasm_runtime_a}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${_wasm_input}" "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}/libcangjie-runtime.a"
        DEPENDS "${_wasm_input}"
        VERBATIM)
    add_custom_target(cjcj-runtime-wasm ALL DEPENDS "${_wasm_runtime_a}" "${CJCJ_PKG_rt_wasm_MODULE}" "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}/libcangjie-runtime.a")
    install(FILES "${_wasm_runtime_a}" DESTINATION "lib/${_tuple}")
    install(FILES "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}/libcangjie-runtime.a" DESTINATION "runtime/lib/${_tuple}")
    install(FILES "${CJCJ_PKG_rt_wasm_MODULE}" DESTINATION "modules/${_tuple}")
endif()

message(STATUS "cjcj-runtime target=${_platform} triple=${_target_triple} tuple=${_tuple} native=${CJCJ_BUILD_NATIVE} wasm=${CJCJ_BUILD_WASM} threads=${CJW_THREADS} compile_only=${CJCJ_COMPILE_ONLY}")
