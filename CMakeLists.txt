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

if (NOT "${CJCJ_TARGET_TRIPLE}" STREQUAL "")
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

# The test harness under packages/*/tests is intentionally C, but production
# package and runtime source trees are fail-closed against C/C++ contamination.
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
list(FILTER _cxx_sources EXCLUDE REGEX "/tests/")
if (_cxx_sources)
    message(FATAL_ERROR "Zero-C/C++ hygiene violation in packages/ or src/: ${_cxx_sources}")
endif()

set(_llvm_bin "${CANGJIE_HOME}/third_party/llvm/bin")
find_program(_cjcj_clang NAMES clang clang-23 HINTS "${_llvm_bin}" REQUIRED)
if (CJCJ_LD)
    set(_cjcj_ld "${CJCJ_LD}")
else()
    find_program(_cjcj_ld NAMES ld.lld ld HINTS "${_llvm_bin}" REQUIRED)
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

string(REPLACE ":" ";" _host_path "$ENV{LD_LIBRARY_PATH}")
set(_cjcj_library_path "${CANGJIE_HOME}/runtime/lib/linux_${_host_arch}_cjnative:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/third_party/llvm/lib")
if (NOT "${_host_path}" STREQUAL "")
    string(APPEND _cjcj_library_path ":$ENV{LD_LIBRARY_PATH}")
endif()
set(_cjc_cmd
    "${CMAKE_COMMAND}" -E env "CANGJIE_HOME=${CANGJIE_HOME}" "LD_LIBRARY_PATH=${_cjcj_library_path}"
    "${CJCJ_CJC}" --freestanding "--target=${_target_triple}" -O2 -Woff unused)
if (_is_wasm AND CJW_THREADS)
    list(APPEND _cjc_cmd --wasm-threads)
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
    set(_archive "${_out}/lib${pkg}.a")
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
    _cjcj_add_package(rt_zgc_cycle SOURCES ${_rt_zgc_cycle_srcs} DEPS "${CJCJ_PKG_rt_sys_CJO}" "${CJCJ_PKG_rt_mem_CJO}" "${CJCJ_PKG_rt_zgc_CJO}" "${CJCJ_PKG_rt_sched_CJO}")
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

    set(_asm_objects)
    set(_asm_outputs)
    foreach(_asm_input IN ITEMS "${_asm_source}" "${_cpu_gate_source}" "${_bridge_source}")
        if (NOT "${_asm_input}" STREQUAL "")
            get_filename_component(_asm_name "${_asm_input}" NAME_WE)
            set(_asm_output "${_out}/${_asm_name}.o")
            add_custom_command(
                OUTPUT "${_asm_output}"
                COMMAND "${_cjcj_clang}" "--target=${_target_triple}" -fPIC -c "${_asm_input}" -o "${_asm_output}"
                DEPENDS "${_asm_input}"
                COMMENT "Assembling ${_asm_name} (${_target_triple})"
                VERBATIM)
            list(APPEND _asm_objects "${_asm_output}")
            list(APPEND _asm_outputs "${_asm_output}")
        endif()
    endforeach()
    add_custom_target(cjcj-runtime-objects ALL DEPENDS ${_all_pkg_archives} ${_all_pkg_cjos} ${_asm_outputs})
    add_custom_target(cjcj-runtime-asm DEPENDS ${_asm_outputs})

    if (NOT CJCJ_COMPILE_ONLY)
        set(_merged_o "${_out}/cjcj-runtime-merged.o")
        add_custom_command(
            OUTPUT "${_merged_o}"
            COMMAND "${_cjcj_ld}" -r --start-group ${_all_pkg_archives} --end-group ${_asm_objects} -o "${_merged_o}"
            DEPENDS ${_all_pkg_archives} ${_asm_objects}
            COMMENT "Merging pure-Cangjie runtime objects (${_target_triple})"
            VERBATIM)
        add_custom_target(cjcj-runtime-merged DEPENDS "${_merged_o}")

        set(_runtime_a "${_lib_out}/libcangjie-runtime.a")
        add_custom_command(
            OUTPUT "${_runtime_a}"
            COMMAND "${CMAKE_COMMAND}" -E rm -f "${_runtime_a}"
            COMMAND "${_cjcj_ar}" rcs "${_runtime_a}" "${_merged_o}"
            DEPENDS cjcj-runtime-merged
            COMMENT "Archiving libcangjie-runtime.a (${_tuple})"
            VERBATIM)

        set(_thread_o "${_out}/cangjie-thread.o")
        add_custom_command(
            OUTPUT "${_thread_o}"
            COMMAND "${_cjcj_ld}" -r --start-group
                "${CJCJ_PKG_rt_sched_A}" "${CJCJ_PKG_rt_sync_A}" "${CJCJ_PKG_rt_mem_A}" "${CJCJ_PKG_rt_sys_A}" "${CJCJ_PKG_rt_asm_A}"
                --end-group ${_asm_objects} -o "${_thread_o}"
            DEPENDS ${_all_pkg_archives} ${_asm_objects}
            COMMENT "Linking pure-Cangjie libcangjie-thread.a input"
            VERBATIM)
        set(_thread_a "${_lib_out}/libcangjie-thread.a")
        add_custom_command(
            OUTPUT "${_thread_a}"
            COMMAND "${CMAKE_COMMAND}" -E rm -f "${_thread_a}"
            COMMAND "${_cjcj_ar}" rcs "${_thread_a}" "${_thread_o}"
            DEPENDS "${_thread_o}"
            VERBATIM)

        set(_aio_o "${_out}/cangjie-aio.o")
        if (_have_rt_net)
            set(_aio_inputs "${CJCJ_PKG_rt_net_A}" "${CJCJ_PKG_rt_sched_A}" "${CJCJ_PKG_rt_sys_A}" "${CJCJ_PKG_rt_mem_A}" "${CJCJ_PKG_rt_asm_A}")
        else()
            set(_aio_inputs "${CJCJ_PKG_rt_sched_A}" "${CJCJ_PKG_rt_sys_A}" "${CJCJ_PKG_rt_mem_A}" "${CJCJ_PKG_rt_asm_A}")
        endif()
        add_custom_command(
            OUTPUT "${_aio_o}"
            COMMAND "${_cjcj_ld}" -r --start-group ${_aio_inputs} --end-group ${_asm_objects} -o "${_aio_o}"
            DEPENDS ${_aio_inputs} ${_asm_objects}
            COMMENT "Linking pure-Cangjie libcangjie-aio.a input"
            VERBATIM)
        set(_aio_a "${_lib_out}/libcangjie-aio.a")
        add_custom_command(
            OUTPUT "${_aio_a}"
            COMMAND "${CMAKE_COMMAND}" -E rm -f "${_aio_a}"
            COMMAND "${_cjcj_ar}" rcs "${_aio_a}" "${_aio_o}"
            DEPENDS "${_aio_o}"
            VERBATIM)

        set(_shared "${_lib_out}/libcangjie-runtime${_runtime_suffix}")
        if ("${_target_kind}" STREQUAL "elf")
            add_custom_command(
                OUTPUT "${_shared}"
                COMMAND "${_cjcj_clang}" "--target=${_target_triple}" -fuse-ld=lld -shared -nostdlib
                    "-Wl,--undefined-version" "-Wl,--version-script=${CMAKE_CURRENT_SOURCE_DIR}/src/local_export.map"
                    "-Wl,-soname,libcangjie-runtime.so" "${_merged_o}" -o "${_shared}"
                DEPENDS "${_merged_o}" "${CMAKE_CURRENT_SOURCE_DIR}/src/local_export.map"
                COMMENT "Linking libcangjie-runtime.so (${_tuple})"
                VERBATIM)
        elseif ("${_target_kind}" STREQUAL "darwin")
            add_custom_command(
                OUTPUT "${_shared}"
                COMMAND "${_cjcj_clang}" "--target=${_target_triple}" -fuse-ld=lld -dynamiclib -nostdlib
                    "-Wl,-undefined,dynamic_lookup"
                    "-Wl,-install_name,@rpath/libcangjie-runtime.dylib" "${_merged_o}" -o "${_shared}"
                DEPENDS "${_merged_o}"
                COMMENT "Linking libcangjie-runtime.dylib (${_tuple})"
                VERBATIM)
        elseif ("${_target_kind}" STREQUAL "windows")
            set(_import "${_lib_out}/libcangjie-runtime.dll.a")
            if (EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/src/windows_x86_64_exports.def")
                add_custom_command(
                    OUTPUT "${_shared}" "${_import}"
                    COMMAND "${_cjcj_clang}" "--target=${_target_triple}" -fuse-ld=lld -shared -nostdlib
                        "-Wl,--out-implib=${_import}" "-Wl,${CMAKE_CURRENT_SOURCE_DIR}/src/windows_x86_64_exports.def"
                        "${_merged_o}" -o "${_shared}"
                    DEPENDS "${_merged_o}" "${CMAKE_CURRENT_SOURCE_DIR}/src/windows_x86_64_exports.def"
                    COMMENT "Linking libcangjie-runtime.dll (${_tuple})"
                    VERBATIM)
            else()
                message(STATUS "windows_x86_64_exports.def is absent; Windows shared link is deferred to the Windows export lane.")
                set(_shared "")
            endif()
        endif()

        set(_runtime_outputs "${_runtime_a}" "${_thread_a}" "${_aio_a}")
        if (NOT "${_shared}" STREQUAL "")
            list(APPEND _runtime_outputs "${_shared}")
        endif()
        add_custom_target(cjcj-runtime-artifacts ALL DEPENDS ${_runtime_outputs})
        install(FILES "${_runtime_a}" "${_thread_a}" "${_aio_a}" DESTINATION "lib/${_tuple}")
        install(FILES ${_all_pkg_cjos} DESTINATION "modules/${_tuple}")
        if (NOT "${_shared}" STREQUAL "")
            install(FILES "${_shared}" DESTINATION "runtime/lib/${_tuple}")
            if ("${_target_kind}" STREQUAL "windows")
                install(FILES "${_lib_out}/libcangjie-runtime.dll.a" DESTINATION "runtime/lib/${_tuple}")
            endif()
        endif()

        set(_guard "${CMAKE_BINARY_DIR}/runtime_symbol_guard.cmake")
        set(_guard_text [=[
set(_nm "@NM@")
set(_artifacts "@ARTIFACTS@")
foreach(_artifact IN LISTS _artifacts)
    execute_process(COMMAND "${_nm}" --defined-only -g "${_artifact}"
        RESULT_VARIABLE _rc OUTPUT_VARIABLE _symbols ERROR_VARIABLE _err)
    if (NOT _rc EQUAL 0)
        message(FATAL_ERROR "symbol guard could not inspect ${_artifact}: ${_err}")
    endif()
    string(REGEX MATCH "(^|[ \t\n])_Z[^ \t\n]*" _cpp "${_symbols}")
    string(REGEX MATCH "(^|[ \t\n])MCC_[^ \t\n]*" _legacy "${_symbols}")
    if (_cpp OR _legacy)
        message(FATAL_ERROR "forbidden runtime symbol in ${_artifact}: C++='${_cpp}' legacy='${_legacy}'")
    endif()
endforeach()
]=])
        string(REPLACE "@NM@" "${_cjcj_nm}" _guard_text "${_guard_text}")
        set(_guard_artifacts "${_runtime_a};${_thread_a};${_aio_a}")
        if (NOT "${_shared}" STREQUAL "")
            string(APPEND _guard_artifacts ";${_shared}")
        endif()
        string(REPLACE "@ARTIFACTS@" "${_guard_artifacts}" _guard_text "${_guard_text}")
        file(WRITE "${_guard}" "${_guard_text}")
        set(_guard_stamp "${CMAKE_BINARY_DIR}/runtime_symbol_guard.stamp")
        add_custom_command(
            OUTPUT "${_guard_stamp}"
            COMMAND "${CMAKE_COMMAND}" -P "${_guard}"
            COMMAND "${CMAKE_COMMAND}" -E touch "${_guard_stamp}"
            DEPENDS ${_runtime_outputs} "${_guard}"
            COMMENT "Checking runtime symbols (0 _Z*, 0 MCC_*)"
            VERBATIM)
        add_custom_target(cjcj-runtime-symbol-guard ALL DEPENDS "${_guard_stamp}")
    endif()
endif()

if (CJCJ_BUILD_WASM)
    set(_rt_wasm_srcs)
    file(GLOB _rt_wasm_srcs CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_wasm/*.cj")
    list(FILTER _rt_wasm_srcs EXCLUDE REGEX "_test\\.cj$")
    _cjcj_add_package(rt_wasm SOURCES ${_rt_wasm_srcs})
    set(_wasm_runtime_a "${_lib_out}/libcangjie-runtime.a")
    add_custom_command(
        OUTPUT "${_wasm_runtime_a}" "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}/libcangjie-runtime.a"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${CJCJ_PKG_rt_wasm_A}" "${_wasm_runtime_a}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${CJCJ_PKG_rt_wasm_A}" "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}/libcangjie-runtime.a"
        DEPENDS "${CJCJ_PKG_rt_wasm_A}"
        VERBATIM)
    add_custom_target(cjcj-runtime-wasm ALL DEPENDS "${_wasm_runtime_a}" "${CJCJ_PKG_rt_wasm_MODULE}" "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}/libcangjie-runtime.a")
    install(FILES "${_wasm_runtime_a}" DESTINATION "lib/${_tuple}")
    install(FILES "${CMAKE_BINARY_DIR}/runtime/lib/${_tuple}/libcangjie-runtime.a" DESTINATION "runtime/lib/${_tuple}")
    install(FILES "${CJCJ_PKG_rt_wasm_MODULE}" DESTINATION "modules/${_tuple}")
endif()

message(STATUS "cjcj-runtime target=${_platform} triple=${_target_triple} tuple=${_tuple} native=${CJCJ_BUILD_NATIVE} wasm=${CJCJ_BUILD_WASM} threads=${CJW_THREADS} compile_only=${CJCJ_COMPILE_ONLY}")
