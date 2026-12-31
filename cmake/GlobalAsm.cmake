# The SDK's freestanding frontend accepts globalAsm but drops it during
# package emission. Lower assembly-only files with the host frontend instead.
# Cross SDKs need no hosted target std.core. Only LLVM module asm crosses the
# boundary, never host IR, package initializers, metadata or the host triple.
cmake_minimum_required(VERSION 3.16)
if (NOT WORK)
    get_filename_component(WORK "${OUTPUT}.asm" ABSOLUTE)
endif()
file(MAKE_DIRECTORY "${WORK}")
file(REMOVE "${WORK}/input.bc")
get_filename_component(SOURCE "${SOURCE}" ABSOLUTE)
set(llvm "$ENV{CANGJIE_HOME}/third_party/llvm/bin")
if (NOT FRONTEND)
    set(FRONTEND "$ENV{CANGJIE_HOME}/bin/cjc-frontend")
endif()
if (NOT DIS)
    set(DIS "${llvm}/llvm-dis")
endif()
if (NOT CLANG)
    set(CLANG "${llvm}/clang")
endif()
set(packages "${CMAKE_CURRENT_LIST_DIR}/../packages")
if (LAYOUT)
    # cjc emits files in lexical order. Register offsets must precede the
    # instructions that use them, in particular AArch64 address operands.
    set(context "${packages}/rt_asm/src/asm/00_context.cj")
endif()
set(x86_64_vocabulary OFF)
file(STRINGS "${SOURCE}" rt_asm_package REGEX "^package rt_asm$")
if (ARCH STREQUAL "x86_64" AND rt_asm_package)
    # Shared macros; the file emits no code of its own.
    set(x86_64_vocabulary ON)
    list(APPEND context "${packages}/rt_asm/src/asm/00_x86_64.cj")
endif()
if (SDK_ENV)
    set(_run_sdk "${CMAKE_COMMAND}" -E env ${SDK_ENV})
else()
    set(_run_sdk "")
endif()
execute_process(
    COMMAND ${_run_sdk} "${FRONTEND}" "--cfg=asm_arch=${ARCH},asm_os=${OS}${CFG}"
        --output-type=staticlib ${context} "${SOURCE}" -o input.bc
    WORKING_DIRECTORY "${WORK}" RESULT_VARIABLE result)
if (NOT result EQUAL 0 OR NOT EXISTS "${WORK}/input.bc")
    message(FATAL_ERROR "Cannot lower ${SOURCE}")
endif()
execute_process(COMMAND ${_run_sdk} "${DIS}" "${WORK}/input.bc" -o -
    OUTPUT_VARIABLE ir RESULT_VARIABLE result)
string(FIND "${ir}" "\nmodule asm" start)
if (NOT result EQUAL 0 OR start LESS 0)
    message(FATAL_ERROR "Missing module asm for ${SOURCE} (${ARCH}, ${OS})")
endif()
# llvm-dis prints all assembly as one block of quoted lines. Preserve LLVM's
# own escaping (including macro backslashes, quotes and literal dollar signs).
string(SUBSTRING "${ir}" ${start} -1 ir)
string(FIND "${ir}" "\n\n" end)
if (end LESS 0)
    message(FATAL_ERROR "Unterminated assembly block in ${SOURCE}")
endif()
string(SUBSTRING "${ir}" 0 ${end} body)
# Reject output format changes and empty target selections. An offset-only
# block would otherwise produce a valid object with no runtime entry points.
string(REGEX REPLACE "\n +\"[^\n]*\"" "" header "${body}")
set(unit "${body}")
if (x86_64_vocabulary)
    # The shared macros mention .globl; look only at what follows them.
    string(FIND "${body}" ".equ .Lx86_64_vocabulary" vocabulary_end)
    string(SUBSTRING "${body}" ${vocabulary_end} -1 unit)
endif()
if (NOT header STREQUAL "\nmodule asm" OR NOT unit MATCHES "[.](globl|global|section) |\"[ ]*(Func|Leaf|LeafOp|FnOp|Fn|Proc) ")
    message(FATAL_ERROR "Unexpected module asm for ${SOURCE} (${ARCH}, ${OS})")
endif()
# Convert LLVM 20+ multi-line `module asm\n  "..."` blocks to classic per-line
# `module asm "..."` syntax accepted by older cross-target clangs (e.g. clang-19, NDK).
string(REGEX REPLACE "^\nmodule asm\n" "" body "${body}")
string(REGEX REPLACE "(^|\n) +\"" "\\1module asm \"" body "${body}")
if (x86_64_vocabulary AND OS STREQUAL "darwin")
    # The x86_64 sources use ELF spelling. Mach-O private labels start with L,
    # external C symbols with an underscore, and calls need no PLT suffix. The
    # .LMCC_* names are ELF link-time bindings; Mach-O calls the public symbol.
    string(REGEX REPLACE "[.]LMCC_" "MCC_" body "${body}")
    string(REGEX REPLACE "[.]L([A-Za-z0-9_\\\\])" "L\\1" body "${body}")
    string(REGEX REPLACE "([A-Za-z0-9_\\\\]+)@PLT" "_\\1" body "${body}")
elseif (ARCH STREQUAL "aarch64" AND OS STREQUAL "darwin")
    # Shared AArch64 sources use ELF assembler temporaries. Mach-O spells them L*.
    string(REPLACE ".L" "L" body "${body}")
endif()
set(preamble "")
if (LAYOUT)
    # This frontend accepts literal const operands but rejects named UInt64
    # constants. Give the assembler the scheduler's values without duplicating them.
    file(STRINGS "${packages}/rt_sched/sched_layout.cj" offsets REGEX "// asm: ")
    foreach(offset IN LISTS offsets)
        if (NOT offset MATCHES "^([a-z ]*)const [A-Z0-9_]+: UInt64 = (CJT_OFF_CONTEXT [+] )?(0x[0-9A-Fa-f]+|[0-9]+)u64 // asm: ([A-Z0-9_]+)$")
            message(FATAL_ERROR "Invalid context offset: ${offset}")
        endif()
        string(APPEND preamble "module asm \".equ L${CMAKE_MATCH_4}, ${CMAKE_MATCH_3}\"\n")
    endforeach()
endif()
if (BINDINGS)
    file(READ "${BINDINGS}" bindings)
    string(APPEND preamble "${bindings}")
endif()
# Keep the platform object self-contained for package-level consumers. Under
# Linux LTO the combined module gets the exact package layout before llvm-link.
if (RUNTIME_IR)
    file(READ "${RUNTIME_IR}" _native_ir)
elseif (PACKAGE_IR)
    # Hosted package harnesses supply their own lifecycle and TypeInfo symbols.
    set(_target_kind "${OS}")
    include("${CMAKE_CURRENT_LIST_DIR}/NativeIR.cmake")
endif()
if (_native_ir)
    string(APPEND body "\n${_native_ir}")
    list(APPEND FLAGS -O2)
    if (ARCH MATCHES "^(aarch64|arm64)$")
        # Freestanding builds cannot call compiler-rt's outlined atomics.
        list(APPEND FLAGS -mno-outline-atomics)
    endif()
endif()
if (LTO_MODULE)
    # llvm-link accepts textual IR. Use the freestanding package's exact target
    # metadata, since clang and cjc spell the AArch64 triple and layout differently.
    execute_process(COMMAND ${_run_sdk} "${DIS}" "${LTO_MODULE}" -o -
        OUTPUT_VARIABLE package RESULT_VARIABLE result)
    string(REGEX MATCH "target datalayout = [^\n]+\ntarget triple = [^\n]+" target "${package}")
    if (NOT result EQUAL 0 OR NOT target)
        message(FATAL_ERROR "Cannot read target from ${LTO_MODULE}")
    endif()
    file(WRITE "${OUTPUT}" "${target}\n${preamble}${body}\n")
    return()
endif()
file(WRITE "${WORK}/asm.ll" "${preamble}${body}\n")
execute_process(COMMAND "${CLANG}" "--target=${TRIPLE}" ${FLAGS}
    -Wno-override-module -fno-addrsig -x ir -c "${WORK}/asm.ll" -o "${OUTPUT}"
    RESULT_VARIABLE result)
if (NOT result EQUAL 0)
    message(FATAL_ERROR "Cannot assemble ${SOURCE} for ${TRIPLE}")
endif()
