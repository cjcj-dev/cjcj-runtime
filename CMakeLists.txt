# Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
# This source file is part of the Cangjie project, licensed under Apache-2.0
# with Runtime Library Exception.
#
# See https://cangjie-lang.cn/pages/LICENSE for license information.
#
# Standalone top-level CMake build for the independent `cjcj-runtime` repository
# (https://github.com/cjcj-dev/cjcj-runtime).
#
# Builds cleanly using ONLY standard `CANGJIE_HOME` (v0.0.8+ `--freestanding` cjc)
# with ZERO C++ source files and ZERO legacy `CJW_*`/`CJCJ_SELFHOST_CJC` variables:
#   1. All 12 native freestanding packages (`rt_asm..rt_diag`) ->
#      `libcjcj-runtime-selfhost.a` + `modules/rt_*.cjo`
#   2. Pure-Cangjie Wasm32 runtime package (`rt_wasm`) ->
#      `librt_wasm.a` + `modules/wasm32/rt_wasm.cjo`
#   3. Standalone pure-Cangjie `libcangjie-runtime.{so,a}` linking all 12 pure-Cangjie
#      packages + thin `.S` asm (`rt_asm/{x86_64,aarch64}.S` + `src/cjcj_abi_bridge.S`)
#      + `src/local_export.map` (zero C++ files, ready for full pure-Cangjie cutover).

cmake_minimum_required(VERSION 3.16)
project(cjcj_runtime LANGUAGES C ASM)

option(CJCJ_BUILD_NATIVE "Build all 12 native freestanding packages + standalone libcangjie-runtime.{so,a}" ON)
option(CJCJ_BUILD_WASM "Build pure-Cangjie Wasm32 rt_wasm archive (librt_wasm.a)" ON)
set(CJCJ_WASM_TARGET "wasm32-wasi" CACHE STRING "Target triple for rt_wasm (e.g. wasm32-wasi or wasm32-js)")
set(CJCJ_TARGET_ARCH "" CACHE STRING "Optional native target architecture override (x86_64 or aarch64)")
set(CJCJ_LD "" CACHE FILEPATH "Optional linker override for partial/shared linking")
set(CJCJ_OBJCOPY "" CACHE FILEPATH "Optional objcopy override for symbol localization")
set(CJCJ_AR "" CACHE FILEPATH "Optional archiver override")

# Resolve standard CANGJIE_HOME (fail-closed: never fall back to legacy env vars).
if (NOT CANGJIE_HOME AND DEFINED ENV{CANGJIE_HOME} AND NOT "$ENV{CANGJIE_HOME}" STREQUAL "")
    set(CANGJIE_HOME "$ENV{CANGJIE_HOME}" CACHE PATH "Cangjie SDK (v0.0.8+) providing bin/cjc" FORCE)
endif()
if (NOT CANGJIE_HOME)
    message(FATAL_ERROR "CANGJIE_HOME is not set. Pass -DCANGJIE_HOME=<sdk> or export CANGJIE_HOME=<sdk> "
        "(Cangjie SDK v0.0.8+ with --freestanding support).")
endif()
get_filename_component(CANGJIE_HOME "${CANGJIE_HOME}" ABSOLUTE)
set(CJCJ_CJC "${CANGJIE_HOME}/bin/cjc")
if (NOT EXISTS "${CJCJ_CJC}")
    message(FATAL_ERROR "CANGJIE_HOME='${CANGJIE_HOME}' has no bin/cjc.")
endif()

macro(_cjcj_normalize_arch raw_arch out_var)
    string(TOLOWER "${raw_arch}" _cjcj_arch_lc)
    if (_cjcj_arch_lc MATCHES "^(x86_64|amd64)$")
        set(${out_var} "x86_64")
    elseif (_cjcj_arch_lc MATCHES "^(aarch64|arm64)$")
        set(${out_var} "aarch64")
    else()
        set(${out_var} "")
    endif()
endmacro()

_cjcj_normalize_arch("${CMAKE_HOST_SYSTEM_PROCESSOR}" _cjcj_host_arch)
if ("${_cjcj_host_arch}" STREQUAL "")
    message(FATAL_ERROR "Unsupported host architecture '${CMAKE_HOST_SYSTEM_PROCESSOR}' (expected x86_64 or aarch64)")
endif()

string(TOLOWER "${CMAKE_HOST_SYSTEM_NAME}" _cjcj_host_os)
set(_cjcj_library_path "${CANGJIE_HOME}/runtime/lib/${_cjcj_host_os}_${_cjcj_host_arch}_cjnative:${CANGJIE_HOME}/tools/lib:${CANGJIE_HOME}/third_party/llvm/lib")
if (DEFINED ENV{LD_LIBRARY_PATH} AND NOT "$ENV{LD_LIBRARY_PATH}" STREQUAL "")
    string(APPEND _cjcj_library_path ":$ENV{LD_LIBRARY_PATH}")
endif()
set(_cjc_base ${CMAKE_COMMAND} -E env "CANGJIE_HOME=${CANGJIE_HOME}" "LD_LIBRARY_PATH=${_cjcj_library_path}"
    "${CJCJ_CJC}" --freestanding -O2)

set(_llvm_bin_hints)
if (EXISTS "${CANGJIE_HOME}/third_party/llvm/bin")
    list(APPEND _llvm_bin_hints "${CANGJIE_HOME}/third_party/llvm/bin")
endif()

# ---------------------------------------------------------------------------
# 1. Native 12-package freestanding build + standalone libcangjie-runtime.{so,a}
# ---------------------------------------------------------------------------
if (CJCJ_BUILD_NATIVE)
    if (NOT CMAKE_SYSTEM_NAME STREQUAL "Linux")
        message(FATAL_ERROR "CJCJ_BUILD_NATIVE currently supports Linux x86_64 and aarch64 ELF targets (got '${CMAKE_SYSTEM_NAME}').")
    endif()

    set(_raw_target_arch "${CJCJ_TARGET_ARCH}")
    if ("${_raw_target_arch}" STREQUAL "")
        set(_raw_target_arch "${CMAKE_SYSTEM_PROCESSOR}")
    endif()
    _cjcj_normalize_arch("${_raw_target_arch}" _cjcj_target_arch)
    if ("${_cjcj_target_arch}" STREQUAL "x86_64")
        set(_cjcj_target_triple "x86_64-unknown-linux-gnu")
        set(_cjcj_tuple "linux_x86_64_cjnative")
        set(_cjcj_rt_asm_s "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/x86_64.S")
        set(_cjcj_cpu_gate_s "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/cpu_gate_x86_64.S")
    elseif ("${_cjcj_target_arch}" STREQUAL "aarch64")
        set(_cjcj_target_triple "aarch64-unknown-linux-gnu")
        set(_cjcj_tuple "linux_aarch64_cjnative")
        set(_cjcj_rt_asm_s "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/aarch64.S")
        set(_cjcj_cpu_gate_s "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/cpu_gate_aarch64.S")
    else()
        message(FATAL_ERROR "Unsupported native target architecture '${_raw_target_arch}' (expected x86_64 or aarch64)")
    endif()

    foreach(_pkg rt_asm rt_sys rt_mem rt_obj rt_loader rt_zgc rt_sched rt_zgc_cycle rt_sync rt_eh rt_api rt_diag)
        if (NOT IS_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/packages/${_pkg}")
            message(FATAL_ERROR "Missing required package directory: packages/${_pkg}")
        endif()
    endforeach()

    # Enforce zero C++ files across all 12 native pure-Cangjie packages.
    file(GLOB_RECURSE _unexpected_cpp
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sys/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sys/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_mem/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_mem/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_obj/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_obj/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_loader/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_loader/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc_cycle/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc_cycle/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sync/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sync/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_eh/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_eh/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_api/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_api/*.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_diag/*.c" "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_diag/*.cpp")
    if (_unexpected_cpp)
        message(FATAL_ERROR "Native pure-Cangjie packages must contain 0 .c/.cpp files, found: ${_unexpected_cpp}")
    endif()

    set(_cjcj_ld "${CJCJ_LD}")
    if (NOT _cjcj_ld)
        if ("${_cjcj_host_arch}" STREQUAL "${_cjcj_target_arch}")
            find_program(_cjcj_ld_found NAMES ld ld.lld "${_cjcj_target_arch}-linux-gnu-ld" HINTS ${_llvm_bin_hints} REQUIRED)
        else()
            find_program(_cjcj_ld_found NAMES "${_cjcj_target_arch}-linux-gnu-ld" ld.lld HINTS ${_llvm_bin_hints} REQUIRED)
        endif()
        set(_cjcj_ld "${_cjcj_ld_found}")
    endif()

    set(_cjcj_objcopy "${CJCJ_OBJCOPY}")
    if (NOT _cjcj_objcopy)
        if ("${_cjcj_host_arch}" STREQUAL "${_cjcj_target_arch}")
            find_program(_cjcj_objcopy_found NAMES objcopy llvm-objcopy "${_cjcj_target_arch}-linux-gnu-objcopy" HINTS ${_llvm_bin_hints} REQUIRED)
        else()
            find_program(_cjcj_objcopy_found NAMES "${_cjcj_target_arch}-linux-gnu-objcopy" llvm-objcopy HINTS ${_llvm_bin_hints} REQUIRED)
        endif()
        set(_cjcj_objcopy "${_cjcj_objcopy_found}")
    endif()

    set(_cjcj_ar "${CJCJ_AR}")
    if (NOT _cjcj_ar)
        find_program(_cjcj_ar_found NAMES llvm-ar ar "${_cjcj_target_arch}-linux-gnu-ar" HINTS ${_llvm_bin_hints} REQUIRED)
        set(_cjcj_ar "${_cjcj_ar_found}")
    endif()

    set(_cjcj_cc "${CMAKE_C_COMPILER}")
    set(_cjcj_asm_flags)
    if (CMAKE_C_COMPILER_ID MATCHES "Clang")
        list(APPEND _cjcj_asm_flags "--target=${_cjcj_target_triple}")
    elseif (NOT "${_cjcj_host_arch}" STREQUAL "${_cjcj_target_arch}")
        find_program(_cjcj_clang_found NAMES clang HINTS ${_llvm_bin_hints} REQUIRED)
        set(_cjcj_cc "${_cjcj_clang_found}")
        list(APPEND _cjcj_asm_flags "--target=${_cjcj_target_triple}")
    endif()

    set(_cjc ${_cjc_base} "--target=${_cjcj_target_triple}")
    set(_out "${CMAKE_BINARY_DIR}/native")
    set(_mod_out "${CMAKE_BINARY_DIR}/modules")
    set(_lib_out "${CMAKE_BINARY_DIR}/lib")
    file(MAKE_DIRECTORY "${_out}" "${_mod_out}" "${_lib_out}")

    # Canonical Pure-Cangjie ABI export tables (kept in sync with CjcjSelfhost.cmake).
    set(CJCJ_RT_OBJ_ALIAS_EXPORTS
        "CJ_MCC_GetObjClass:_CN6rt_obj16rtObjGetObjClassHPu"
        "CJ_MCC_GetTypeForAny:_CN6rt_obj18rtObjGetTypeForAnyHPu"
        "CJ_MCC_GetTypeName:_CN6rt_obj16rtObjGetTypeNameHPu"
        "CJ_MCC_IsInterface:_CN6rt_obj16rtObjIsInterfaceHPu"
        "CJ_MCC_IsClass:_CN6rt_obj12rtObjIsClassHPu"
        "CJ_MCC_IsStruct:_CN6rt_obj13rtObjIsStructHPu"
        "CJ_MCC_IsPrimitive:_CN6rt_obj16rtObjIsPrimitiveHPu"
        "CJ_MCC_IsGeneric:_CN6rt_obj14rtObjIsGenericHPu"
        "CJ_MCC_IsEnum:_CN6rt_obj11rtObjIsEnumHPu"
        "CJ_MCC_IsFunction:_CN6rt_obj15rtObjIsFunctionHPu"
        "CJ_MCC_IsTuple:_CN6rt_obj12rtObjIsTupleHPu"
        "CJ_MCC_IsReflectUnsupportedType:_CN6rt_obj29rtObjIsReflectUnsupportedTypeHPu"
        "CJ_MCC_GetTypeArgs:_CN6rt_obj16rtObjGetTypeArgsHPu"
        "CJ_MCC_GetSuperTypeInfo:_CN6rt_obj21rtObjGetSuperTypeInfoHPu"
        "CJ_MCC_IsWrapperClassForAutoEnv:_CN6rt_obj29rtObjIsWrapperClassForAutoEnvHPu"
        "CJ_MCC_GetNumOfFunctionSignatureTypes:_CN6rt_obj35rtObjGetNumOfFunctionSignatureTypesHPu"
        "CJ_MCC_GetFunctionSignatureTypes:_CN6rt_obj30rtObjGetFunctionSignatureTypesHPu")

    set(CJCJ_RT_LOADER_ALIAS_EXPORTS
        "CJ_MCC_GetTypeInfoModifier:_CN9rt_loader25loaderGetTypeInfoModifierHPu"
        "CJ_MCC_IsBox:_CN9rt_loader11loaderIsBoxHPu"
        "CJ_MCC_GetQualifiedNameLength:_CN9rt_loader28loaderGetQualifiedNameLengthHPu"
        "CJ_MCC_GetQualifiedName:_CN9rt_loader22loaderGetQualifiedNameHPuPh"
        "CJ_MCC_GetNumOfInstanceMethodInfos:_CN9rt_loader33loaderGetNumOfInstanceMethodInfosHPu"
        "CJ_MCC_GetInstanceMethodInfo:_CN9rt_loader27loaderGetInstanceMethodInfoHPuj"
        "CJ_MCC_GetNumOfStaticMethodInfos:_CN9rt_loader31loaderGetNumOfStaticMethodInfosHPu"
        "CJ_MCC_GetStaticMethodInfo:_CN9rt_loader25loaderGetStaticMethodInfoHPuj"
        "CJ_MCC_GetMethodName:_CN9rt_loader19loaderGetMethodNameHPu"
        "CJ_MCC_GetMethodModifier:_CN9rt_loader23loaderGetMethodModifierHPu"
        "CJ_MCC_MethodEntryPointIsNull:_CN9rt_loader28loaderMethodEntryPointIsNullHPu"
        "CJ_MCC_GetNumOfActualParameters:_CN9rt_loader30loaderGetNumOfActualParametersHPu"
        "CJ_MCC_GetNumOfGenericParameters:_CN9rt_loader31loaderGetNumOfGenericParametersHPu"
        "CJ_MCC_GetGenericParameterInfo:_CN9rt_loader29loaderGetGenericParameterInfoHPuj"
        "CJ_MCC_GetNumOfInstanceFieldInfos:_CN9rt_loader32loaderGetNumOfInstanceFieldInfosHPu"
        "CJ_MCC_GetInstanceFieldInfo:_CN9rt_loader26loaderGetInstanceFieldInfoHPuj"
        "CJ_MCC_GetNumOfStaticFieldInfos:_CN9rt_loader30loaderGetNumOfStaticFieldInfosHPu"
        "CJ_MCC_GetStaticFieldInfo:_CN9rt_loader24loaderGetStaticFieldInfoHPuj"
        "CJ_MCC_GetInstanceFieldModifier:_CN9rt_loader30loaderGetInstanceFieldModifierHPu"
        "CJ_MCC_GetInstanceFieldName:_CN9rt_loader26loaderGetInstanceFieldNameHPuPu"
        "CJ_MCC_GetInstanceFieldType:_CN9rt_loader26loaderGetInstanceFieldTypeHPuPu"
        "CJ_MCC_GetStaticFieldModifier:_CN9rt_loader28loaderGetStaticFieldModifierHPu"
        "CJ_MCC_GetStaticFieldName:_CN9rt_loader24loaderGetStaticFieldNameHPu"
        "CJ_MCC_GetStaticFieldType:_CN9rt_loader24loaderGetStaticFieldTypeHPu"
        "CJ_MCC_GetParameterName:_CN9rt_loader22loaderGetParameterNameHPu"
        "CJ_MCC_GetParameterIndex:_CN9rt_loader23loaderGetParameterIndexHPu"
        "CJ_MCC_GetParameterType:_CN9rt_loader22loaderGetParameterTypeHPu"
        "CJ_MCC_GetNumOfEnumConstructorInfos:_CN9rt_loader34loaderGetNumOfEnumConstructorInfosHPu"
        "CJ_MCC_GetEnumConstructorInfo:_CN9rt_loader28loaderGetEnumConstructorInfoHPuj"
        "CJ_MCC_GetEnumConstructorName:_CN9rt_loader28loaderGetEnumConstructorNameHPu")

    set(CJCJ_RT_EH_ALIAS_EXPORTS
        "CJ_MCC_EndCatch:_CN5rt_eh10ehEndCatchHv"
        "__ccc_personality_v0:_CN5rt_eh15ehPersonalityV0Hv")

    set(CJCJ_RT_SYNC_LIVE_BINDINGS
        "MCC_FutureInit:_CN7rt_sync18syncLiveFutureInitHm"
        "CJ_MCC_FutureInit:_CN7rt_sync18syncLiveFutureInitHm"
        "MCC_FutureIsComplete:_CN7rt_sync24syncLiveFutureIsCompleteHm"
        "CJ_MCC_FutureIsComplete:_CN7rt_sync24syncLiveFutureIsCompleteHm"
        "MRT_FutureWait:_CN7rt_sync18syncLiveFutureWaitHml"
        "MCC_FutureNotifyAll:_CN7rt_sync23syncLiveFutureNotifyAllHm"
        "CJ_MCC_FutureNotifyAll:_CN7rt_sync23syncLiveFutureNotifyAllHm"
        "MCC_MutexInit:_CN7rt_sync17syncLiveMutexInitHm"
        "CJ_MCC_MutexInit:_CN7rt_sync17syncLiveMutexInitHm"
        "MCC_MutexLock:_CN7rt_sync17syncLiveMutexLockHm"
        "MCC_MutexLockSlowPath:_CN7rt_sync25syncLiveMutexLockSlowPathHm"
        "MCC_MutexTryLock:_CN7rt_sync20syncLiveMutexTryLockHm"
        "CJ_MCC_MutexTryLock:_CN7rt_sync20syncLiveMutexTryLockHm"
        "MCC_MutexCheckStatus:_CN7rt_sync24syncLiveMutexCheckStatusHm"
        "CJ_MCC_MutexCheckStatus:_CN7rt_sync24syncLiveMutexCheckStatusHm"
        "MCC_MutexUnlock:_CN7rt_sync19syncLiveMutexUnlockHm"
        "CJ_MCC_MutexUnlock:_CN7rt_sync19syncLiveMutexUnlockHm"
        "MCC_WaitQueueInit:_CN7rt_sync21syncLiveWaitQueueInitHm"
        "CJ_MCC_WaitQueueInit:_CN7rt_sync21syncLiveWaitQueueInitHm"
        "MCC_WaitQueueForMonitorInit:_CN7rt_sync31syncLiveWaitQueueForMonitorInitHm"
        "CJ_MCC_WaitQueueForMonitorInit:_CN7rt_sync31syncLiveWaitQueueForMonitorInitHm"
        "MonitorWait:_CN7rt_sync19syncLiveMonitorParkHmml"
        "MCC_MonitorWait:_CN7rt_sync19syncLiveMonitorWaitHml"
        "MCC_MonitorNotify:_CN7rt_sync21syncLiveMonitorNotifyHm"
        "CJ_MCC_MonitorNotify:_CN7rt_sync21syncLiveMonitorNotifyHm"
        "MCC_MonitorNotifyAll:_CN7rt_sync24syncLiveMonitorNotifyAllHm"
        "CJ_MCC_MonitorNotifyAll:_CN7rt_sync24syncLiveMonitorNotifyAllHm"
        "MCC_MultiConditionMonitorWait:_CN7rt_sync24syncLiveMultiMonitorWaitHmml"
        "MCC_MultiConditionMonitorNotify:_CN7rt_sync26syncLiveMultiMonitorNotifyHmm"
        "CJ_MCC_MultiConditionMonitorNotify:_CN7rt_sync26syncLiveMultiMonitorNotifyHmm"
        "MCC_MultiConditionMonitorNotifyAll:_CN7rt_sync29syncLiveMultiMonitorNotifyAllHmm"
        "CJ_MCC_MultiConditionMonitorNotifyAll:_CN7rt_sync29syncLiveMultiMonitorNotifyAllHmm"
        "MRT_Sleep:_CN7rt_sync13syncLiveSleepHl"
        "CJCJ_SyncFutureNodeIsComplete:_CN7rt_sync28syncLiveFutureNodeIsCompleteHm"
        "CJCJ_SyncMutexFullyUnlock:_CN7rt_sync24syncLiveMutexFullyUnlockHm"
        "CJCJ_SyncSetSaferegionHooks:_CN7rt_sync22syncSetSaferegionHooksHFCmmmEY2_m"
        "CJCJ_SyncSetRefResolveHook:_CN7rt_sync21syncSetRefResolveHookHFCmmmEm")

    set(CJCJ_DIRECT_EXPORTS
        "_CGP_cjcj_cpu_gate"
        # rt_obj leaf helpers + stackmap/EH table decoders
        "_CN6rt_obj25stateWordBitsTypeInfoAddrHm"
        "_CN6rt_obj19typeKindIsInterfaceHa"
        "_CN6rt_obj15typeKindIsClassHa"
        "_CN6rt_obj16typeKindIsStructHa"
        "_CN6rt_obj23typeKindIsPrimitiveTypeHa"
        "_CN6rt_obj17typeKindIsGenericHa"
        "_CN6rt_obj14typeKindIsEnumHa"
        "_CN6rt_obj18typeKindIsTempEnumHa"
        "_CN6rt_obj14typeKindIsFuncHa"
        "_CN6rt_obj15typeKindIsTupleHa"
        "_CN6rt_obj32typeKindIsReflectUnsupportedTypeHa"
        "_CN6rt_obj24rtStackMapDecodePrologueHPhPjPjj"
        "_CN6rt_obj23rtStackMapDecodeLineNumHPhrrb"
        "_CN6rt_obj11scanEhTableHPhrrPRNY_11TypeInfoRawE"
        # rt_sync direct exports
        "_CN7rt_sync14syncFutureInitHm"
        "_CN7rt_sync20syncFutureIsCompleteHm"
        "_CN7rt_sync14syncFutureWaitHml"
        "_CN7rt_sync19syncFutureNotifyAllHm"
        "_CN7rt_sync13syncMutexInitHm"
        "_CN7rt_sync13syncMutexLockHm"
        "_CN7rt_sync18syncMutexLockCountHmm"
        "_CN7rt_sync21syncMutexLockSlowPathHm"
        "_CN7rt_sync16syncMutexTryLockHm"
        "_CN7rt_sync20syncMutexCheckStatusHm"
        "_CN7rt_sync15syncMutexUnlockHm"
        "_CN7rt_sync20syncMutexUnlockCountHmm"
        "_CN7rt_sync27syncWaitQueueForMonitorInitHm"
        "_CN7rt_sync17syncWaitQueueInitHm"
        "_CN7rt_sync15syncMonitorWaitHml"
        "_CN7rt_sync17syncMonitorNotifyHm"
        "_CN7rt_sync20syncMonitorNotifyAllHm"
        "_CN7rt_sync29syncMultiConditionMonitorWaitHmml"
        "_CN7rt_sync31syncMultiConditionMonitorNotifyHmm"
        "_CN7rt_sync34syncMultiConditionMonitorNotifyAllHmm"
        "_CN7rt_sync14syncSleepNanosHl"
        "_CN7rt_sync18syncMonotonicNanosHv"
        "cj_sync_set_hooks"
        # rt_loader direct exports
        "_CN9rt_loader19loaderRegisterImageHm"
        "_CN9rt_loader21loaderUnregisterImageHm"
        "_CN9rt_loader18loaderFindFuncDescHm"
        "_CN9rt_loader19loaderFindFuncStartHm"
        "_CN9rt_loader20loaderLiveImageCountHv"
        "_CN9rt_loader22loaderIsStaticTypeInfoHm"
        "_CN9rt_loader27elfLocateMainMetadataHeaderHm"
        "_CN9rt_loader15cjHeaderIsValidHm"
        "_CN9rt_loader18cjHeaderTableBeginHml"
        "_CN9rt_loader17cjHeaderTableSizeHml"
        "_CN9rt_loader25cjHeaderReadGcFlagsPackedHm"
        "_CN9rt_loader23cjHeaderValidateGcFlagsHm"
        "_CN9rt_loader22cjHeaderSdkVersionCStrHm"
        "_CN9rt_loader22funcDescDecodeAtOffsetHmjPhl"
        "_CN9rt_loader13strPoolDecodeHmmPhl"
        # rt_eh direct exports
        "_CN5rt_eh18ehGetThreadWrapperHv"
        "_CN5rt_eh13ehRecordThrowHm"
        "_CN5rt_eh14ehClearWrapperHm"
        "_CN5rt_eh16unwindCapturePcsHmmlb"
        "_CN5rt_eh14unwindDecodePcHmPhlPhl"
        "_CN5rt_eh18ehLookupLandingPadHmm"
        "_CN5rt_eh10ehScanLsdaHPhmmmPmPm"
        "_CN5rt_eh17safepointPageInitHv"
        "_CN5rt_eh16safepointPageArmHv"
        "_CN5rt_eh19safepointPageDisarmHv"
        "_CN5rt_eh20safepointPageIsArmedHv"
        "_CN5rt_eh16g_safepointArmedE"
        "_CN5rt_eh20safepointPageDestroyHv"
        "_CN5rt_eh17classifySegvFaultHmimm"
        # rt_zgc direct exports
        "_CN6rt_zgc11zIsPowerOf2Hm"
        "_CN6rt_zgc8zAlignUpHmm"
        "_CN6rt_zgc10zAlignDownHmm"
        "_CN6rt_zgc11zHashUInt32Hj"
        "_CN6rt_zgc19zForwardingNEntriesHm"
        "_CN6rt_zgc15zPageAgeIsYoungHh"
        "_CN6rt_zgc18zPageAgeGenerationHh"
        "_CN6rt_zgc12zPageAgeNextHhh"
        "_CN6rt_zgc25zStoreBarrierBufferCreateHm"
        "_CN6rt_zgc26zStoreBarrierBufferDestroyHPRNY_19ZStoreBarrierBufferE"
        "_CN6rt_zgc26zStoreBarrierBufferCurrentHPRNY_19ZStoreBarrierBufferE"
        "_CN6rt_zgc26zStoreBarrierBufferPendingHPRNY_19ZStoreBarrierBufferE"
        "_CN6rt_zgc24zStoreBarrierBufferClearHPRNY_19ZStoreBarrierBufferE"
        "_CN6rt_zgc16zMarkStackCreateHb"
        "_CN6rt_zgc17zMarkStackDestroyHPRNY_16ZMarkStripeStackE"
        "_CN6rt_zgc17zMarkStackIsEmptyHPRNY_16ZMarkStripeStackE"
        "_CN6rt_zgc16zMarkStackIsFullHPRNY_16ZMarkStripeStackE"
        "_CN6rt_zgc14zMarkStackSizeHPRNY_16ZMarkStripeStackE"
        "_CN6rt_zgc18zMarkStackCapacityHPRNY_16ZMarkStripeStackE"
        "_CN6rt_zgc20zMarkStripeSetCreateHm"
        "_CN6rt_zgc21zMarkStripeSetDestroyHPRNY_14ZMarkStripeSetE"
        "_CN6rt_zgc21zMarkStripeSetIsEmptyHPRNY_14ZMarkStripeSetE"
        "_CN6rt_zgc24zMarkStripeSetPopulationHPRNY_14ZMarkStripeSetE"
        "_CN6rt_zgc35zMarkStripeSetStripeIndexForAddressHPRNY_14ZMarkStripeSetEm"
        "_CN6rt_zgc14zMarkTlsCreateHm"
        "_CN6rt_zgc15zMarkTlsDestroyHPRNY_22ZMarkThreadLocalStacksE"
        "_CN6rt_zgc15zMarkTlsIsEmptyHPRNY_22ZMarkThreadLocalStacksE"
        "_CN6rt_zgc12zU64ToU64PtrHm"
        "_CN6rt_zgc13zU64ToBytePtrHm"
        "_CN6rt_zgc15zRawCallocBytesHmm"
        "_CN6rt_zgc13zRawFreeBytesHPh"
        "_CN6rt_zgc19zMarkStripeSetStealHPRNY_14ZMarkStripeSetEm"
        "_CN6rt_zgc17Z_PAGE_SIZE_SMALLE"
        "_CN6rt_zgc25Z_OBJECT_SIZE_LIMIT_SMALLE"
        "_CN6rt_zgc28Z_STORE_BARRIER_BUFFER_BYTESE"
        "_CN6rt_zgc19Z_MARK_STRIPE_SHIFTE"
        # rt_zgc_cycle direct exports
        "_CN12rt_zgc_cycle11zHeapCreateHmmm"
        "_CN12rt_zgc_cycle12zHeapDestroyHm"
        "_CN12rt_zgc_cycle14zMutatorCreateHmm"
        "_CN12rt_zgc_cycle14zMutatorResumeHm"
        "_CN12rt_zgc_cycle12zMutatorParkHm"
        "_CN12rt_zgc_cycle12zMutatorPollHm"
        "_CN12rt_zgc_cycle13zMutatorAllocHmmm"
        "_CN12rt_zgc_cycle9zRootSlotHmm"
        "_CN12rt_zgc_cycle8zRootSetHmmm"
        "_CN12rt_zgc_cycle8zRootGetHmm"
        "_CN12rt_zgc_cycle10zFieldLoadHmm"
        "_CN12rt_zgc_cycle11zFieldStoreHmmm"
        "_CN12rt_zgc_cycle11zTypeInfoOfHm"
        "_CN12rt_zgc_cycle11zObjectSizeHm"
        "_CN12rt_zgc_cycle10zAllocPageHmhmh"
        "_CN12rt_zgc_cycle9zFreePageHmm"
        "_CN12rt_zgc_cycle9zUncommitHmm"
        "_CN12rt_zgc_cycle12zPageTypeForHm"
        "_CN12rt_zgc_cycle12zPageSizeForHhm"
        "_CN12rt_zgc_cycle12zLoadBarrierHmm"
        "_CN12rt_zgc_cycle9zRememberHmm"
        "_CN12rt_zgc_cycle9zOffsetOfHmm"
        "_CN12rt_zgc_cycle10zAddressOfHmm"
        "_CN12rt_zgc_cycle7zPageOfHmm"
        "_CN12rt_zgc_cycle10zIsOldPageHm"
        "_CN12rt_zgc_cycle12zIsYoungPageHm"
        "_CN12rt_zgc_cycle19zDriverCollectMinorHm"
        "_CN12rt_zgc_cycle19zDriverCollectMajorHm"
        "_CN12rt_zgc_cycle11zDriverStatHmm"
        "_CN12rt_zgc_cycle13ZH_STAT_MINORE"
        "_CN12rt_zgc_cycle13ZH_STAT_MAJORE"
        "_CN12rt_zgc_cycle16ZH_STAT_BAD_REFSE"
        "_CN12rt_zgc_cycle14ZH_STAT_MARKEDE"
        "_CN12rt_zgc_cycle13zCollectYoungHmb"
        "_CN12rt_zgc_cycle11zCollectOldHm"
        "_CN12rt_zgc_cycle4zAddHmm"
        "_CN12rt_zgc_cycle6zLdAcqHm"
        # rt_sched direct exports
        "_CN8rt_sched17dequeIsPowerOfTwoHm"
        "_CN8rt_sched9dequeInitHPRNY_14WorkStealDequeEPmm"
        "_CN8rt_sched13dequeCapacityHPRNY_14WorkStealDequeE"
        "_CN8rt_sched14dequeApproxLenHPRNY_14WorkStealDequeE"
        "_CN8rt_sched12dequeIsEmptyHPRNY_14WorkStealDequeE"
        "_CN8rt_sched10pushBottomHPRNY_14WorkStealDequeEm"
        "_CN8rt_sched9popBottomHPRNY_14WorkStealDequeE"
        "_CN8rt_sched8stealTopHPRNY_14WorkStealDequeE"
        "_CN8rt_sched14stealHalfBatchHPRNY_14WorkStealDequeEPmm"
        "_CN8rt_sched12alignDownU64Hmm"
        "_CN8rt_sched10alignUpU64Hmm"
        "_CN8rt_sched23stableStackRetainTargetHmm"
        "_CN8rt_sched17reservedLatchInitHPRNY_17ReservedSizeLatchEm"
        "_CN8rt_sched19reservedLatchTrySetHPRNY_17ReservedSizeLatchEm"
        "_CN8rt_sched19reservedLatchFreezeHPRNY_17ReservedSizeLatchE"
        "_CN8rt_sched19schedMonotonicNanosHv"
        "_CN8rt_sched15schedSleepNanosHl"
        "_CN8rt_sched16schedThreadYieldHv"
        "_CN8rt_sched15rawMutexTryLockHPRNY_12RawSpinMutexE"
        "_CN8rt_sched12rawMutexLockHPRNY_12RawSpinMutexE"
        "_CN8rt_sched14rawMutexUnlockHPRNY_12RawSpinMutexE"
        "_CN8rt_sched26handshakeComputeSpinTimeNsHj"
        "_CN8rt_sched18handshakeEnterSafeHPRNY_14HandshakeStateE"
        "_CN8rt_sched18handshakeLeaveSafeHPRNY_14HandshakeStateE"
        "_CN8rt_sched21handshakeObservedSafeHPRNY_14HandshakeStateE"
        "_CN8rt_sched21handshakeHasOperationHPRNY_14HandshakeStateE"
        "_CN8rt_sched18handshakeStateInitHPRNY_14HandshakeStateEPRNY_22HandshakeTargetMutatorEPRNY_18HandshakeQueueNodeEm"
        "_CN8rt_sched17targetMutatorInitHPRNY_22HandshakeTargetMutatorEmmPm"
        "_CN8rt_sched21processorRunQueueInitHPRNY_17ProcessorRunQueueEPmm"
        "_CN8rt_sched21processorEnqueueLocalHPRNY_17ProcessorRunQueueEmb"
        "_CN8rt_sched17processorPopLocalHPRNY_17ProcessorRunQueueE"
        "_CN8rt_sched13prunqDequePtrHPRNY_17ProcessorRunQueueE"
        "_CN8rt_sched19DEQUE_STEAL_SUCCESSE"
        "_CN8rt_sched13atomicLoadI64HPli"
        "_CN8rt_sched13atomicLoadU64HPmi"
        "_CN8rt_sched14atomicStoreI32HPiii"
        "_CN8rt_sched14atomicStoreU64HPmmi"
        "_CN8rt_sched15atomicCasValU64HPmmm"
        "_CN8rt_sched18schedAtomicLoadPtrHPPui"
        # rt_api direct exports
        "_CN6rt_api18rtApiIsInitializedHv"
        "_CN6rt_api9rtApiInitHv"
        "_CN6rt_api13rtApiShutdownHv"
        "_CN6rt_api13rtApiHeapBaseHv"
        "_CN6rt_api13rtApiHeapSizeHv"
        "_CN6rt_api12rtApiBootPidHv"
        "_CN6rt_api12rtApiBootTidHv"
        "_CN6rt_api16rtApiBootTlsBaseHv"
        "_CN6rt_api16rtApiUptimeNanosHv"
        "_CN6rt_api14rtApiNewObjectHPRN6rt_obj11TypeInfoRawEj"
        "_CN6rt_api13rtApiNewArrayHPRN6rt_obj11TypeInfoRawElj"
        "_CN6rt_api16rtApiGetObjClassHm"
        "_CN6rt_api14rtApiIsSubTypeHPRN6rt_obj11TypeInfoRawEY2_"
        "_CN6rt_api17rtApiReadRefFieldHm"
        "_CN6rt_api25rtApiLoadBarrierPreloadedHmm"
        "_CN6rt_api28rtApiFlushStoreBarrierBufferHv"
        "_CN6rt_api20rtApiIsSlotStoreGoodHm"
        "_CN6rt_api28rtApiStoreBarrierOnHeapFieldHm"
        "_CN6rt_api18rtApiWriteRefFieldHmm"
        "_CN6rt_api23rtApiRelocateEdenObjectHmm"
        "_CN6rt_api14rtApiEnterSafeHm"
        "_CN6rt_api14rtApiLeaveSafeHm"
        "_CN6rt_api22rtApiRequestMinorCycleHv"
        "_CN6rt_api14rtApiSpawnTaskHmb"
        "_CN6rt_api17rtApiPopLocalTaskHv"
        "_CN6rt_api14rtApiStealTaskHv"
        "_CN6rt_api25rtApiGetAllocatedHeapSizeHv"
        "_CN6rt_api15rtApiGetGCCountHv"
        "_CN6rt_api27rtApiGetHandshakesCompletedHv"
        "_CN6rt_api27rtApiGetStoreBarrierFlushesHv"
        "_CN6rt_api23rtApiGetActiveTaskCountHv"
        "_CN6rt_api23rtApiGetTlabZeroedBytesHv"
        "_CN6rt_api22zRuntimeCallbacksResetHPRNY_17ZRuntimeCallbacksE"
        "_CN6rt_api25zRuntimeCallbacksRegisterHPRNY_17ZRuntimeCallbacksEmmmmm"
        "_CN6rt_api24zRuntimeCallbacksIsWiredHPRNY_17ZRuntimeCallbacksE"
        "_CN6rt_api27zRuntimeCallbacksRecordCallHPRNY_17ZRuntimeCallbacksE"
        "_CN6rt_api28zRuntimeCallbacksInvocationsHPRNY_17ZRuntimeCallbacksE"
        "_CN6rt_api25RT_API_DEFAULT_HEAP_BYTESE"
        "_CN6rt_api14rtApiStateInitHv"
        "_CN6rt_api18rtApiStateShutdownHv"
        "_CN6rt_api19rtApiDecActiveTasksHv"
        "_CN6rt_api14g_ctrlSlabAddrE"
        "_CN6rt_api14g_heapBaseAddrE"
        "_CN6rt_api11g_heapBytesE"
        # Freestanding package lifecycle stubs (_CGP*)
        "_CGP6rt_objiiHv" "_CGP6rt_objilHv" "_CGP6rt_objifHv"
        "_CGP6rt_asmiiHv" "_CGP6rt_asmilHv" "_CGP6rt_asmifHv"
        "_CGP6rt_sysiiHv" "_CGP6rt_sysilHv" "_CGP6rt_sysifHv"
        "_CGP6rt_memiiHv" "_CGP6rt_memilHv" "_CGP6rt_memifHv"
        "_CGP9rt_loaderiiHv" "_CGP9rt_loaderilHv" "_CGP9rt_loaderifHv"
        "_CGP6rt_zgciiHv" "_CGP6rt_zgcilHv" "_CGP6rt_zgcifHv"
        "_CGP8rt_schediiHv" "_CGP8rt_schedilHv" "_CGP8rt_schedifHv"
        "_CGP12rt_zgc_cycleiiHv" "_CGP12rt_zgc_cycleilHv" "_CGP12rt_zgc_cycleifHv"
        "_CGP7rt_synciiHv" "_CGP7rt_syncilHv" "_CGP7rt_syncifHv"
        "_CGP5rt_ehiiHv" "_CGP5rt_ehilHv" "_CGP5rt_ehifHv"
        "_CGP6rt_apiiiHv" "_CGP6rt_apiilHv" "_CGP6rt_apiifHv")

    set(_keep_file "${_out}/keep_symbols.txt")
    set(_ld_flags)
    set(_keep_lines "")
    foreach(_entry IN LISTS CJCJ_RT_OBJ_ALIAS_EXPORTS CJCJ_RT_LOADER_ALIAS_EXPORTS
                            CJCJ_RT_EH_ALIAS_EXPORTS CJCJ_RT_SYNC_LIVE_BINDINGS)
        string(REGEX REPLACE ":.*$" "" _legacy "${_entry}")
        string(REGEX REPLACE "^[^:]+:" "" _cj_sym "${_entry}")
        list(APPEND _ld_flags -u "${_cj_sym}" --defsym "${_legacy}=${_cj_sym}")
        string(APPEND _keep_lines "${_cj_sym}\n${_legacy}\n")
    endforeach()
    foreach(_sym IN LISTS CJCJ_DIRECT_EXPORTS)
        list(APPEND _ld_flags -u "${_sym}")
        string(APPEND _keep_lines "${_sym}\n")
    endforeach()
    file(WRITE "${_keep_file}" "${_keep_lines}")

    set(_bridge_src "${CMAKE_CURRENT_SOURCE_DIR}/src/cjcj_abi_bridge.S")
    set(_export_map "${CMAKE_CURRENT_SOURCE_DIR}/src/local_export.map")
    set(_rt_asm_o "${_out}/rt_asm_${_cjcj_target_arch}.o")
    set(_cpu_gate_o "${_out}/cpu_gate_${_cjcj_target_arch}.o")
    set(_bridge_o "${_out}/cjcj_abi_bridge.o")

    add_custom_command(
        OUTPUT "${_bridge_o}"
        COMMAND "${_cjcj_cc}" ${_cjcj_asm_flags} -fPIC -c "${_bridge_src}" -o "${_bridge_o}"
        WORKING_DIRECTORY "${_out}"
        DEPENDS "${_bridge_src}"
        COMMENT "Assembling freestanding package lifecycle stubs (${_cjcj_target_arch}: cjcj_abi_bridge.S)"
        VERBATIM)

    add_custom_command(
        OUTPUT "${_rt_asm_o}"
        COMMAND "${_cjcj_cc}" ${_cjcj_asm_flags} -fPIC -c "${_cjcj_rt_asm_s}" -o "${_rt_asm_o}"
        WORKING_DIRECTORY "${_out}"
        DEPENDS "${_cjcj_rt_asm_s}"
        COMMENT "Assembling cjcj-runtime rt_asm (${_cjcj_target_arch})"
        VERBATIM)

    add_custom_command(
        OUTPUT "${_cpu_gate_o}"
        COMMAND "${_cjcj_cc}" ${_cjcj_asm_flags} -fPIC -c "${_cjcj_cpu_gate_s}" -o "${_cpu_gate_o}"
        WORKING_DIRECTORY "${_out}"
        DEPENDS "${_cjcj_cpu_gate_s}"
        COMMENT "Assembling cjcj-runtime CPU gate (${_cjcj_target_arch})"
        VERBATIM)

    file(GLOB _rt_asm_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src/*.cj")
    file(GLOB _rt_sys_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sys/src/*.cj")
    file(GLOB _rt_mem_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_mem/src/*.cj")
    file(GLOB _rt_loader_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_loader/src/*.cj")
    file(GLOB _rt_zgc_cycle_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc_cycle/src/*.cj")
    file(GLOB _rt_sync_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sync/src/*.cj")
    file(GLOB _rt_eh_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_eh/src/*.cj")
    file(GLOB _rt_api_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_api/src/*.cj")
    file(GLOB _rt_diag_srcs "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_diag/src/*.cj")
    set(_rt_obj_srcs
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_obj/object_header.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_obj/stackmap.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_obj/eh_lsda.cj")
    set(_rt_zgc_srcs
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/src/z_address.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/src/z_granule_map.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/src/z_page.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/src/z_page_table.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/src/z_forwarding.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/src/z_barrier.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc/src/z_mark_stack.cj")
    set(_rt_sched_srcs
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/atomic_prim.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/work_deque.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/handshake.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/cjthread.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/sched_live.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/netpoll_live.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/timer_live.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sched/signal_live.cj")

    add_custom_command(
        OUTPUT "${_out}/librt_asm.a" "${_out}/rt_asm.cjo" "${_mod_out}/rt_asm.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_asm/src" --output-type=staticlib -o "${_out}/librt_asm.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_asm.cjo" "${_mod_out}/rt_asm.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_asm_srcs} "${CJCJ_CJC}"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_asm" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_sys.a" "${_out}/rt_sys.cjo" "${_mod_out}/rt_sys.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sys/src" --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_sys.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_sys.cjo" "${_mod_out}/rt_sys.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_sys_srcs} "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_sys" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_mem.a" "${_out}/rt_mem.cjo" "${_mod_out}/rt_mem.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_mem/src" --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_mem.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_mem.cjo" "${_mod_out}/rt_mem.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_mem_srcs} "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_mem" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_obj.a" "${_out}/rt_obj.cjo" "${_mod_out}/rt_obj.cjo"
        COMMAND ${_cjc} ${_rt_obj_srcs} --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_obj.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_obj.cjo" "${_mod_out}/rt_obj.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_obj_srcs} "${CJCJ_CJC}"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_obj" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_loader.a" "${_out}/rt_loader.cjo" "${_mod_out}/rt_loader.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_loader/src" --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_loader.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_loader.cjo" "${_mod_out}/rt_loader.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_loader_srcs} "${_out}/rt_mem.cjo" "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_loader" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_zgc.a" "${_out}/rt_zgc.cjo" "${_mod_out}/rt_zgc.cjo"
        COMMAND ${_cjc} ${_rt_zgc_srcs} --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_zgc.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_zgc.cjo" "${_mod_out}/rt_zgc.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_zgc_srcs} "${_out}/rt_mem.cjo" "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_zgc" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_sched.a" "${_out}/rt_sched.cjo" "${_mod_out}/rt_sched.cjo"
        COMMAND ${_cjc} ${_rt_sched_srcs} --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_sched.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_sched.cjo" "${_mod_out}/rt_sched.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_sched_srcs} "${_out}/rt_mem.cjo" "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_sched" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_zgc_cycle.a" "${_out}/rt_zgc_cycle.cjo" "${_mod_out}/rt_zgc_cycle.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_zgc_cycle/src" --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_zgc_cycle.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_zgc_cycle.cjo" "${_mod_out}/rt_zgc_cycle.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_zgc_cycle_srcs} "${_out}/rt_zgc.cjo" "${_out}/rt_sched.cjo" "${_out}/rt_obj.cjo" "${_out}/rt_mem.cjo" "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_zgc_cycle" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_sync.a" "${_out}/rt_sync.cjo" "${_mod_out}/rt_sync.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_sync/src" --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_sync.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_sync.cjo" "${_mod_out}/rt_sync.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_sync_srcs} "${_out}/rt_sched.cjo" "${_out}/rt_mem.cjo" "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_sync" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_eh.a" "${_out}/rt_eh.cjo" "${_mod_out}/rt_eh.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_eh/src" --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_eh.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_eh.cjo" "${_mod_out}/rt_eh.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_eh_srcs} "${_out}/rt_loader.cjo" "${_out}/rt_obj.cjo" "${_out}/rt_mem.cjo" "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_eh" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_api.a" "${_out}/rt_api.cjo" "${_mod_out}/rt_api.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_api/src" --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_api.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_api.cjo" "${_mod_out}/rt_api.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_api_srcs} "${_out}/rt_sched.cjo" "${_out}/rt_zgc.cjo" "${_out}/rt_obj.cjo" "${_out}/rt_mem.cjo" "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_api" VERBATIM)

    add_custom_command(
        OUTPUT "${_out}/librt_diag.a" "${_out}/rt_diag.cjo" "${_mod_out}/rt_diag.cjo"
        COMMAND ${_cjc} -p "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_diag/src" --import-path "${_out}" --output-type=staticlib -o "${_out}/librt_diag.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_out}/rt_diag.cjo" "${_mod_out}/rt_diag.cjo"
        WORKING_DIRECTORY "${_out}" DEPENDS ${_rt_diag_srcs} "${_out}/rt_mem.cjo" "${_out}/rt_sys.cjo" "${_out}/rt_asm.cjo"
        COMMENT "cjc --freestanding --target=${_cjcj_target_triple} -O2: rt_diag" VERBATIM)

    set(_all_native_cjos
        "${_mod_out}/rt_asm.cjo" "${_mod_out}/rt_sys.cjo" "${_mod_out}/rt_mem.cjo"
        "${_mod_out}/rt_obj.cjo" "${_mod_out}/rt_loader.cjo" "${_mod_out}/rt_zgc.cjo"
        "${_mod_out}/rt_sched.cjo" "${_mod_out}/rt_zgc_cycle.cjo" "${_mod_out}/rt_sync.cjo"
        "${_mod_out}/rt_eh.cjo" "${_mod_out}/rt_api.cjo" "${_mod_out}/rt_diag.cjo")

    set(_merged_o "${_out}/cjcj_selfhost_merged.o")
    add_custom_command(
        OUTPUT "${_merged_o}"
        COMMAND "${_cjcj_ld}" -r --gc-sections ${_ld_flags}
            --start-group
            "${_out}/librt_api.a" "${_out}/librt_eh.a" "${_out}/librt_sync.a"
            "${_out}/librt_zgc_cycle.a" "${_out}/librt_sched.a" "${_out}/librt_zgc.a"
            "${_out}/librt_loader.a" "${_out}/librt_obj.a" "${_out}/librt_mem.a"
            "${_out}/librt_sys.a" "${_out}/librt_asm.a" "${_out}/librt_diag.a"
            --end-group
            "${_rt_asm_o}" "${_cpu_gate_o}" "${_bridge_o}"
            -o "${_merged_o}"
        COMMAND "${_cjcj_objcopy}" --strip-unneeded "--keep-global-symbols=${_keep_file}" "${_merged_o}"
        WORKING_DIRECTORY "${_out}"
        DEPENDS "${_out}/librt_api.a" "${_out}/librt_eh.a" "${_out}/librt_sync.a"
                "${_out}/librt_zgc_cycle.a" "${_out}/librt_sched.a" "${_out}/librt_zgc.a"
                "${_out}/librt_loader.a" "${_out}/librt_obj.a" "${_out}/librt_mem.a"
                "${_out}/librt_sys.a" "${_out}/librt_asm.a" "${_out}/librt_diag.a"
                "${_rt_asm_o}" "${_cpu_gate_o}" "${_bridge_o}" "${_keep_file}" ${_all_native_cjos}
        COMMENT "Linking 12-package pure-Cangjie runtime object (${_cjcj_target_arch}: cjcj_selfhost_merged.o)"
        VERBATIM)

    # (a) Selfhost archive (`libcjcj-runtime-selfhost.a`) + `modules/rt_*.cjo`
    set(_selfhost_a "${_lib_out}/libcjcj-runtime-selfhost.a")
    add_custom_command(
        OUTPUT "${_selfhost_a}"
        COMMAND ${CMAKE_COMMAND} -E rm -f "${_selfhost_a}"
        COMMAND "${_cjcj_ar}" rcs "${_selfhost_a}" "${_merged_o}"
        DEPENDS "${_merged_o}" ${_all_native_cjos}
        COMMENT "Archiving libcjcj-runtime-selfhost.a (${_cjcj_target_arch})"
        VERBATIM)
    add_custom_target(cjcj-runtime-selfhost ALL DEPENDS "${_selfhost_a}" ${_all_native_cjos})

    # (c) Standalone pure-Cangjie `libcangjie-runtime.a` and `libcangjie-runtime.so`
    #     (zero C++ files, linking pure-Cangjie merged object + thin .S asm + local_export.map).
    set(_standalone_a "${_lib_out}/libcangjie-runtime.a")
    add_custom_command(
        OUTPUT "${_standalone_a}"
        COMMAND ${CMAKE_COMMAND} -E rm -f "${_standalone_a}"
        COMMAND "${_cjcj_ar}" rcs "${_standalone_a}" "${_merged_o}"
        DEPENDS "${_merged_o}" ${_all_native_cjos}
        COMMENT "Archiving standalone pure-Cangjie libcangjie-runtime.a (${_cjcj_target_arch})"
        VERBATIM)
    add_custom_target(cjcj-runtime-standalone-static ALL DEPENDS "${_standalone_a}")

    set(_standalone_so "${_lib_out}/libcangjie-runtime.so")
    add_custom_command(
        OUTPUT "${_standalone_so}"
        COMMAND "${_cjcj_ld}" -shared -z relro -z now -z noexecstack --gc-sections -Bsymbolic
            "--version-script=${_export_map}"
            -soname libcangjie-runtime.so
            "${_merged_o}"
            -o "${_standalone_so}"
        DEPENDS "${_merged_o}" "${_export_map}"
        COMMENT "Linking standalone pure-Cangjie libcangjie-runtime.so (${_cjcj_target_arch}, 0 C++ files)"
        VERBATIM)
    add_custom_target(cjcj-runtime-standalone-shared ALL DEPENDS "${_standalone_so}")

    install(FILES "${_selfhost_a}" DESTINATION "lib")
    install(FILES "${_standalone_a}" DESTINATION "lib/${_cjcj_tuple}")
    install(FILES "${_standalone_so}" DESTINATION "runtime/lib/${_cjcj_tuple}")
    install(FILES ${_all_native_cjos} DESTINATION "modules/${_cjcj_tuple}")
endif()

# ---------------------------------------------------------------------------
# 2. Pure-Cangjie Wasm32 `rt_wasm` archive (`librt_wasm.a`)
# ---------------------------------------------------------------------------
if (CJCJ_BUILD_WASM)
    set(_wasm_out "${CMAKE_BINARY_DIR}/wasm")
    set(_wasm_mod_out "${CMAKE_BINARY_DIR}/modules/wasm32")
    set(_lib_out "${CMAKE_BINARY_DIR}/lib")
    file(MAKE_DIRECTORY "${_wasm_out}" "${_wasm_mod_out}" "${_lib_out}")

    set(_rt_wasm_srcs
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_wasm/wasm_heap.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_wasm/wasm_roots.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_wasm/wasm_gc.cj"
        "${CMAKE_CURRENT_SOURCE_DIR}/packages/rt_wasm/wasm_runtime.cj")
    foreach(_src IN LISTS _rt_wasm_srcs)
        if (NOT EXISTS "${_src}")
            message(FATAL_ERROR "Missing rt_wasm source: ${_src}")
        endif()
    endforeach()

    set(_wasm_a "${_lib_out}/librt_wasm.a")
    add_custom_command(
        OUTPUT "${_wasm_a}" "${_wasm_out}/librt_wasm.a" "${_wasm_out}/rt_wasm.cjo" "${_wasm_mod_out}/rt_wasm.cjo"
        COMMAND ${_cjc_base} "--target=${CJCJ_WASM_TARGET}" --output-type=staticlib
            ${_rt_wasm_srcs} -o "${_wasm_out}/librt_wasm.a"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_wasm_out}/librt_wasm.a" "${_wasm_a}"
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_wasm_out}/rt_wasm.cjo" "${_wasm_mod_out}/rt_wasm.cjo"
        WORKING_DIRECTORY "${_wasm_out}"
        DEPENDS ${_rt_wasm_srcs} "${CJCJ_CJC}"
        COMMENT "cjc --freestanding --target=${CJCJ_WASM_TARGET} -O2: rt_wasm (librt_wasm.a)"
        VERBATIM)
    add_custom_target(cjcj-runtime-wasm ALL DEPENDS "${_wasm_a}" "${_wasm_mod_out}/rt_wasm.cjo")

    install(FILES "${_wasm_a}" DESTINATION "lib/wasm32")
    install(FILES "${_wasm_mod_out}/rt_wasm.cjo" DESTINATION "modules/wasm32")
endif()

message(STATUS "cjcj-runtime standalone: CANGJIE_HOME=${CANGJIE_HOME} native=${CJCJ_BUILD_NATIVE} wasm=${CJCJ_BUILD_WASM} wasm_target=${CJCJ_WASM_TARGET}")
