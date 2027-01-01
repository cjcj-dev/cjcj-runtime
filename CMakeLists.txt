# Transitional entry point for callers that still configure with CMake, namely
# cjcj's build/build-runtime.mjs. build.cj owns the build. Delete this file once
# that driver runs `cjpm build`.
cmake_minimum_required(VERSION 3.16)
project(cjcj_runtime LANGUAGES NONE)

if (NOT CANGJIE_HOME)
    set(CANGJIE_HOME "$ENV{CANGJIE_HOME}")
endif()
if (NOT CANGJIE_HOME)
    message(FATAL_ERROR "CANGJIE_HOME is not set. Pass -DCANGJIE_HOME=<sdk> or export CANGJIE_HOME=<sdk>.")
endif()
get_filename_component(CANGJIE_HOME "${CANGJIE_HOME}" ABSOLUTE)
if (_cjcj_clang)
    set(CJCJ_CLANG "${_cjcj_clang}")
endif()

set(_env "CANGJIE_HOME=${CANGJIE_HOME}" "CJPM_SDK_ROOT=${CANGJIE_HOME}" "OUT_DIR=${CMAKE_BINARY_DIR}"
    "CJPM_MANIFEST_DIR=${CMAKE_CURRENT_SOURCE_DIR}")
foreach(_name CJCJ_TARGET_PLATFORM CJCJ_TARGET_TRIPLE CJCJ_COMPILE_ONLY CJCJ_RUNTIME_LTO CJCJ_CJC_JOBS CJCJ_SYSROOT
        CJCJ_LINK_OPTIONS CJCJ_CLANG CJCJ_LD CJCJ_AR CJCJ_NM CJCJ_OBJCOPY CJW_THREADS)
    if (DEFINED ${_name})
        string(REPLACE ";" " " _value "${${_name}}")
        list(APPEND _env "${_name}=${_value}")
    endif()
endforeach()
string(TOLOWER "${CMAKE_HOST_SYSTEM_NAME}_${CMAKE_HOST_SYSTEM_PROCESSOR}_cjnative" _host)
set(_lib_path "${CANGJIE_HOME}/runtime/lib/${_host}:${CANGJIE_HOME}/lib/${_host}:${CANGJIE_HOME}/tools/lib")
if (CMAKE_HOST_SYSTEM_NAME STREQUAL "Linux")
    if (NOT "$ENV{LD_LIBRARY_PATH}" STREQUAL "")
        set(_lib_path "${_lib_path}:$ENV{LD_LIBRARY_PATH}")
    endif()
    list(APPEND _env "LD_LIBRARY_PATH=${_lib_path}")
elseif (CMAKE_HOST_APPLE)
    set(_lib_path "${_lib_path}:${CANGJIE_HOME}/third_party/llvm/lib")
    if (NOT "$ENV{DYLD_LIBRARY_PATH}" STREQUAL "")
        set(_lib_path "${_lib_path}:$ENV{DYLD_LIBRARY_PATH}")
    endif()
    list(APPEND _env "DYLD_LIBRARY_PATH=${_lib_path}")
endif()

set(_script "${CMAKE_BINARY_DIR}/build-script${CMAKE_HOST_EXECUTABLE_SUFFIX}")
add_custom_command(OUTPUT "${_script}"
    COMMAND "${CMAKE_COMMAND}" -E env ${_env} "${CANGJIE_HOME}/bin/cjc" "${CMAKE_CURRENT_SOURCE_DIR}/build.cj" -o "${_script}"
    WORKING_DIRECTORY "${CMAKE_BINARY_DIR}" DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/build.cj" VERBATIM)
add_custom_target(cjcj-runtime ALL COMMAND "${CMAKE_COMMAND}" -E env ${_env} "${_script}" DEPENDS "${_script}" VERBATIM)
install(DIRECTORY "${CMAKE_BINARY_DIR}/lib" "${CMAKE_BINARY_DIR}/runtime" "${CMAKE_BINARY_DIR}/modules"
    DESTINATION . OPTIONAL)
