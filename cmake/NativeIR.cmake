# Select the native ABI from one LLVM source. As in LLVM split-file tests,
# ;--- separates parts that belong to different link products.
set(_ir_source "${CMAKE_CURRENT_LIST_DIR}/../packages/rt_asm/src/ir/atomics_and_hooks.ll")
file(READ "${_ir_source}" _ir)
string(FIND "${_ir}" ";--- darwin" _darwin)
string(FIND "${_ir}" ";--- bounds" _bounds)
if (_darwin LESS 1 OR _bounds LESS_EQUAL _darwin)
    message(FATAL_ERROR "Missing native IR partitions in ${_ir_source}")
endif()
string(SUBSTRING "${_ir}" ${_bounds} -1 _bounds_ir)
if (_target_kind STREQUAL "darwin")
    string(SUBSTRING "${_ir}" 0 ${_bounds} _native_ir)
    # Only Mach-O exports the storage. Pin its original __bss section since
    # LLVM otherwise puts externally visible zero-filled globals in __common.
    string(REGEX REPLACE "(@cj_rt_root_slots_bss = )internal (global [^\n]+)"
        "\\1\\2, section \"__DATA,__bss\"" _native_ir "${_native_ir}")
else()
    string(SUBSTRING "${_ir}" 0 ${_darwin} _native_ir)
endif()
