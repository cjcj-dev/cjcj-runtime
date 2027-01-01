// Runtime API for loading, initializing, searching and unloading Cangjie libraries.

package rt_loader

import rt_asm.{asmCallFn3}
import rt_sys.{osAddrWait32, osAddrWakeAll32, sysSchedYield}
import rt_mem.{
    atomicLoadAcquireU32, atomicStoreReleaseU32, atomicFetchAddU32, atomicFetchSubU32, futexMutexLock,
    futexMutexUnlock, rawReadU8, rawReadU64, rawWriteU64, rawMemZero
}

// Windows cjstart registers the .header section from its CRT constructor.
// __CJMetadataStart is a pointer cell for generated code, not an exported
// header. Resolve the requested module after LoadLibraryA has returned.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dynMetadataHeader(handle: UInt64): UInt64 {
    var scratch = VArray<UInt64, $4>(repeat: 0u64)
    let addr = UInt64(unsafe { CPointer<UInt64>(inout scratch).toUIntNative() })
    return peLocateMetadataHeader(peImageFromHModule(handle), addr)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func dynResolveMetadataHeaderSymbol(sym: UInt64): UInt64 {
    if (sym == 0u64) { return 0u64 }
    if (cjHeaderIsValid(sym)) { return sym }
    if ((sym & 7u64) != 0u64) { return 0u64 }
    let target = rawReadU64(sym)
    return if (target != 0u64 && cjHeaderIsValid(target)) { target } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dynMetadataHeader(handle: UInt64): UInt64 {
    // Darwin cjstart exports _CJMetadataStart (Mach-O __CJMetadataStart) as a
    // pointer cell holding L_CJMetadataHeader, which __CJ_Init_Start registers
    // with loaderLibraryOnLoad. Dereference the cell before validating.
    var symbol: VArray<UInt8, $17> = [95, 67, 74, 77, 101, 116, 97, 100, 97, 116, 97, 83, 116, 97, 114, 116, 0]
    let name = UInt64(unsafe { CPointer<UInt8>(inout symbol).toUIntNative() })
    return dynResolveMetadataHeaderSymbol(loaderCallHook3(LOADER_HOOK_DLSYM, handle, name, 0u64))
}

@When[os != "Windows" && os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dynMetadataHeader(handle: UInt64): UInt64 {
    // cjstart exports _CJMetadataStart at the address it registered.
    var symbol: VArray<UInt8, $17> = [95, 67, 74, 77, 101, 116, 97, 100, 97, 116, 97, 83, 116, 97, 114, 116, 0]
    let name = UInt64(unsafe { CPointer<UInt8>(inout symbol).toUIntNative() })
    return loaderCallHook3(LOADER_HOOK_DLSYM, handle, name, 0u64)
}

// `LoadCJLibrary(libName)` (`CangjieRuntimeApi.cpp:766-778`, `CjFileLoader.cpp:794-836`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLoadCJLibrary(libName: UInt64): Int32 {
    if (libName == 0u64 || rawReadU8(libName) == 0u8) {
        return LOADER_E_ARGS
    }
    let cat = dynCatalog()
    if (cat == 0u64) {
        return LOADER_E_ARGS
    }
    let bn = dynBaseName(libName)
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let existing = dynFindLibByBaseNameLocked(cat, bn)
    if (existing != 0u64) {
        let flags = rawReadU64(existing + DYN_L_FLAGS)
        if ((flags & DYN_LIB_FLAG_CLOSING) != 0u64 || (flags & DYN_LIB_FLAG_FAILED) != 0u64) {
            futexMutexUnlock(lock)
            return LOADER_E_ARGS
        }
        if (rawReadU64(existing + DYN_L_HANDLE) != 0u64 || rawReadU64(existing + DYN_L_IMAGE_HDR) != 0u64) {
            futexMutexUnlock(lock)
            return LOADER_E_OK
        }
    }
    futexMutexUnlock(lock)

    let dlopenHook = loaderGetRuntimeHook(LOADER_HOOK_DLOPEN)
    if (dlopenHook == 0u64) {
        return LOADER_E_ARGS
    }
    let handle = asmCallFn3(dlopenHook, libName, 0u64, 0u64)
    if (handle == 0u64) {
        return LOADER_E_ARGS
    }
    let meta = dynMetadataHeader(handle)
    if (meta != 0u64 && loaderImageSlot(meta) == 0u64) {
        if (loaderLibraryOnLoad(meta, 1u32) == 0u64) {
            let dlcloseHook = loaderGetRuntimeHook(LOADER_HOOK_DLCLOSE)
            if (dlcloseHook != 0u64) {
                let _ = asmCallFn3(dlcloseHook, handle, 0u64, 0u64)
            }
            return LOADER_E_ARGS
        }
    }
    let hdr = meta
    let entry = loaderBindLibraryImage(libName, handle, hdr)
    if (entry == 0u64) {
        let dlcloseHook = loaderGetRuntimeHook(LOADER_HOOK_DLCLOSE)
        if (dlcloseHook != 0u64) {
            let _ = asmCallFn3(dlcloseHook, handle, 0u64, 0u64)
        }
        return LOADER_E_ARGS
    }
    futexMutexLock(lock)
    let boundEntry = dynFindLibByBaseNameLocked(cat, bn)
    let failed = (boundEntry != 0u64 && (rawReadU64(boundEntry + DYN_L_FLAGS) & DYN_LIB_FLAG_FAILED) != 0u64)
    futexMutexUnlock(lock)
    if (failed) {
        return LOADER_E_ARGS
    }
    return LOADER_E_OK
}

// `InitCJLibrary(libName)` (`CangjieRuntimeApi.cpp:842-872`, `CjFileLoader.cpp:762-778, 1110-1155`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderInitCJLibrary(libName: UInt64): Int32 {
    if (libName == 0u64 || rawReadU8(libName) == 0u8) {
        return LOADER_E_ARGS
    }
    let cat = dynCatalogPeek()
    if (cat == 0u64) {
        return LOADER_E_ARGS
    }
    let bn = dynBaseName(libName)
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let entry = dynFindLibByBaseNameLocked(cat, bn)
    if (entry == 0u64) {
        futexMutexUnlock(lock)
        return LOADER_E_ARGS
    }
    let owner = piCurrentThreadId()
    let busy = piU32Ptr(entry + DYN_L_INIT_BUSY)
    while (atomicLoadAcquireU32(busy) != 0u32) {
        if (rawReadU64(entry + DYN_L_INIT_OWNER) == owner) {
            futexMutexUnlock(lock)
            return LOADER_E_ARGS
        }
        futexMutexUnlock(lock)
        let (safeIn, safeTok) = loaderEnterSafe()
        let _ = osAddrWait32(busy, 1u32, 0u64)
        loaderLeaveSafe(safeIn, safeTok)
        futexMutexLock(lock)
        if (dynFindLibByBaseNameLocked(cat, bn) != entry) {
            futexMutexUnlock(lock)
            return LOADER_E_ARGS
        }
    }
    let flags = rawReadU64(entry + DYN_L_FLAGS)
    if ((flags & (DYN_LIB_FLAG_FAILED | DYN_LIB_FLAG_CLOSING)) != 0u64) {
        futexMutexUnlock(lock)
        return LOADER_E_ARGS
    }
    if ((flags & DYN_LIB_FLAG_INITIALIZED) != 0u64) {
        futexMutexUnlock(lock)
        return LOADER_E_OK
    }
    let hdr = rawReadU64(entry + DYN_L_IMAGE_HDR)
    rawWriteU64(entry + DYN_L_INIT_OWNER, owner)
    atomicStoreReleaseU32(busy, 1u32)
    futexMutexUnlock(lock)

    let ok = dynRunInitializers(hdr)
    if (hdr != 0u64) {
        let status = if (ok) { SLOT_FLAG_INITIALIZED } else { SLOT_FLAG_LOAD_FAILED }
        let _ = loaderSlotUpdateFlags(hdr, status, 0u64)
        if (!ok) {
            let _ = dynRemovePackagesForImage(hdr)
            let _ = loaderPurgeImageMetadata(hdr)
        }
    }
    futexMutexLock(lock)
    let status = if (ok) { DYN_LIB_FLAG_INITIALIZED } else { DYN_LIB_FLAG_FAILED }
    rawWriteU64(entry + DYN_L_FLAGS, rawReadU64(entry + DYN_L_FLAGS) | status)
    rawWriteU64(entry + DYN_L_INIT_OWNER, 0u64)
    atomicStoreReleaseU32(busy, 0u32)
    futexMutexUnlock(lock)
    let _ = osAddrWakeAll32(busy)
    return if (ok) { LOADER_E_OK } else { LOADER_E_ARGS }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dynRunInitializers(hdr: UInt64): Bool {
    if (hdr == 0u64) { return true }
    if (!cjHeaderIsValid(hdr)) { return false }
    let count = cjImageGlobalInitCount(hdr)
    let execHook = loaderGetRuntimeHook(LOADER_HOOK_EXEC_INIT_FUNC)
    var i = 0u64
    while (i < count) {
        let fnAddr = cjImageGlobalInitFunc(hdr, i)
        if (fnAddr != 0u64) {
            let err = if (execHook != 0u64) {
                asmCallFn3(execHook, fnAddr, hdr, i)
            } else {
                asmCallFn3(fnAddr, 0u64, 0u64, 0u64)
            }
            if (err != 0u64) { return false }
        }
        i = i + 1u64
    }
    return true
}

// `LoadCJLibraryWithInit(libName)` (`CangjieRuntimeApi.cpp:827-840`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLoadCJLibraryWithInit(libName: UInt64): Int32 {
    if (loaderLoadCJLibrary(libName) != LOADER_E_OK) {
        return LOADER_E_ARGS
    }
    if (loaderInitCJLibrary(libName) != LOADER_E_OK) {
        let _ = loaderUnloadCJLibrary(libName)
        return LOADER_E_ARGS
    }
    return LOADER_E_OK
}

// `FindCJSymbol(libName, symbolName)` (`CangjieRuntimeApi.cpp:874-882`, `CjFileLoader.cpp:1049-1068`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderFindCJSymbol(libName: UInt64, symbolName: UInt64): UInt64 {
    if (libName == 0u64 || symbolName == 0u64 || rawReadU8(libName) == 0u8 || rawReadU8(symbolName) == 0u8) {
        return 0u64
    }
    let cat = dynCatalogPeek()
    if (cat == 0u64) {
        return 0u64
    }
    let bn = dynBaseName(libName)
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let entry = dynFindLibByBaseNameLocked(cat, bn)
    if (entry == 0u64) {
        futexMutexUnlock(lock)
        return 0u64
    }
    let flags = rawReadU64(entry + DYN_L_FLAGS)
    if ((flags & DYN_LIB_FLAG_CLOSING) != 0u64 || (flags & DYN_LIB_FLAG_FAILED) != 0u64) {
        futexMutexUnlock(lock)
        return 0u64
    }
    let handle = rawReadU64(entry + DYN_L_HANDLE)
    // Check registered pure-Cangjie symbol table first.
    let syms = rawReadU64(cat + DYN_HDR_SYMS)
    let symCnt = rawReadU64(cat + DYN_HDR_SYM_COUNT)
    var i = 0u64
    while (i < symCnt) {
        let s = syms + i * DYN_SYM_BYTES
        if (rawReadU64(s + DYN_S_HANDLE) == handle && omCStrEquals(rawReadU64(s + DYN_S_NAME), symbolName)) {
            let addr = rawReadU64(s + DYN_S_ADDR)
            futexMutexUnlock(lock)
            return addr
        }
        i = i + 1u64
    }
    let dlsymHook = loaderGetRuntimeHook(LOADER_HOOK_DLSYM)
    if (dlsymHook == 0u64 || handle == 0u64) {
        futexMutexUnlock(lock)
        return 0u64
    }
    // Pin this library entry while invoking dlsym so UnloadCJLibrary cannot dlclose concurrently.
    let readersPtr = piU32Ptr(entry + DYN_L_SYM_READERS)
    let _ = atomicFetchAddU32(readersPtr, 1u32)
    futexMutexUnlock(lock)

    let sym = asmCallFn3(dlsymHook, handle, symbolName, 0u64)
    let _ = atomicFetchSubU32(readersPtr, 1u32)
    return sym
}

// `UnloadCJLibrary(libName)` (`CangjieRuntimeApi.cpp:884-894`, `CjFileLoader.cpp:849-930`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderUnloadCJLibrary(libName: UInt64): Int32 {
    if (libName == 0u64 || rawReadU8(libName) == 0u8) {
        return LOADER_E_ARGS
    }
    let cat = dynCatalogPeek()
    if (cat == 0u64) {
        return LOADER_E_ARGS
    }
    let bn = dynBaseName(libName)
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let entry = dynFindLibByBaseNameLocked(cat, bn)
    if (entry == 0u64) {
        futexMutexUnlock(lock)
        return LOADER_E_ARGS
    }
    let flags = rawReadU64(entry + DYN_L_FLAGS)
    if ((flags & DYN_LIB_FLAG_CLOSING) != 0u64 || rawReadU64(entry + DYN_L_INIT_OWNER) != 0u64) {
        futexMutexUnlock(lock)
        return LOADER_E_ARGS
    }
    if ((flags & DYN_LIB_FLAG_RETAINED) != 0u64) {
        // Logical close succeeds while retaining image bytes & metadata (`CjFileLoader.cpp:855`).
        futexMutexUnlock(lock)
        return LOADER_E_OK
    }
    if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_processExiting) }) != 0u32) {
        futexMutexUnlock(lock)
        return LOADER_E_OK
    }
    let handle = rawReadU64(entry + DYN_L_HANDLE)
    let hdr = rawReadU64(entry + DYN_L_IMAGE_HDR)
    var sharedHdr = false
    if (hdr != 0u64) {
        let libs = rawReadU64(cat + DYN_HDR_LIBS)
        let libCnt = rawReadU64(cat + DYN_HDR_LIB_COUNT)
        var k = 0u64
        while (k < libCnt) {
            let other = libs + k * DYN_LIB_BYTES
            if (other != entry &&
                rawReadU64(other + DYN_L_BASE_NAME) != 0u64 &&
                rawReadU64(other + DYN_L_IMAGE_HDR) == hdr &&
                (rawReadU64(other + DYN_L_FLAGS) & DYN_LIB_FLAG_CLOSING) == 0u64) {
                sharedHdr = true
                break
            }
            k = k + 1u64
        }
    }
    rawWriteU64(entry + DYN_L_FLAGS, flags | DYN_LIB_FLAG_CLOSING)
    futexMutexUnlock(lock)

    // Drain any in-flight dlsym / buildPackageSnapshot readers before unloading or dlclose.
    let readersPtr = piU32Ptr(entry + DYN_L_SYM_READERS)
    while (atomicLoadAcquireU32(readersPtr) != 0u32) {
        let (safeIn, safeTok) = loaderEnterSafe()
        sysSchedYield()
        loaderLeaveSafe(safeIn, safeTok)
    }
    // During process exit, keep both metadata and mappings alive for other threads.
    if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_processExiting) }) != 0u32) {
        return LOADER_E_OK
    }
    var unloaded = 0u64
    if (hdr != 0u64 && !sharedHdr) {
        unloaded = loaderLibraryUnLoad(hdr)
    }
    let dlcloseHook = loaderGetRuntimeHook(LOADER_HOOK_DLCLOSE)
    var closeRc = 0u64
    if (dlcloseHook != 0u64 && handle != 0u64) {
        closeRc = asmCallFn3(dlcloseHook, handle, 0u64, 0u64)
    }
    futexMutexLock(lock)
    if (handle != 0u64) {
        let syms = rawReadU64(cat + DYN_HDR_SYMS)
        let symCnt = rawReadU64(cat + DYN_HDR_SYM_COUNT)
        var sIdx = 0u64
        while (sIdx < symCnt) {
            let s = syms + sIdx * DYN_SYM_BYTES
            if (rawReadU64(s + DYN_S_HANDLE) == handle) {
                rawMemZero(s, DYN_SYM_BYTES)
            }
            sIdx = sIdx + 1u64
        }
    }
    rawMemZero(entry, DYN_LIB_BYTES)
    futexMutexUnlock(lock)
    if ((unloaded | closeRc) == 0xFFFF_FFFF_FFFF_FFFFu64) {
        return LOADER_E_ARGS
    }
    return LOADER_E_OK
}

// ---------------------------------------------------------------------------
// PackageInfo Snapshots & `CJ_MCC_LoadPackage` / `CJ_MCC_GetPackage*`
// ---------------------------------------------------------------------------
