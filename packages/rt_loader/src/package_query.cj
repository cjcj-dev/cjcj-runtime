// Package reflection queries: names, versions, types, globals and subpackages.

package rt_loader

import rt_asm.{asmCallFn3}
import rt_sys.{sysMunmap}
import rt_mem.{
    atomicFetchAddU32, atomicFetchSubU32, futexMutexLock, futexMutexUnlock, rawReadU8, rawReadU32,
    rawReadU64, rawWriteU64
}

// `CJ_MCC_GetPackageByQualifiedName(packageName) -> PackageInfo*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageByQualifiedName(packageName: UInt64): UInt64 {
    if (packageName == 0u64 || rawReadU8(packageName) == 0u8) {
        return 0u64
    }
    let cat = dynCatalogPeek()
    if (cat == 0u64) {
        return 0u64
    }
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let found = dynFindPkgByNameLocked(cat, packageName)
    futexMutexUnlock(lock)
    return found
}

// `CJ_MCC_GetPackageName(packageInfo) -> const char*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageName(pkg: UInt64): UInt64 {
    if (pkg == 0u64) {
        return 0u64
    }
    if (isPackageSnapshot(pkg)) {
        return rawReadU64(pkg + PKG_SNAP_OFF_NAME)
    }
    return dataRefOffset64(pkg + OM_PKG_OFF_PACKAGE_NAME)
}

// `CJ_MCC_GetPackageVersion(packageInfo) -> const char*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageVersion(pkg: UInt64): UInt64 {
    if (pkg == 0u64) {
        return 0u64
    }
    if (isPackageSnapshot(pkg)) {
        return rawReadU64(pkg + PKG_SNAP_OFF_VERSION)
    }
    return dataRefOffset64(pkg + OM_PKG_OFF_VERSION)
}

// `CJ_MCC_GetRelatedPackageInfo(packageInfo) -> PackageInfo*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetRelatedPackageInfo(pkg: UInt64): UInt64 {
    if (pkg == 0u64) {
        return 0u64
    }
    if (isPackageSnapshot(pkg)) {
        return rawReadU64(pkg + PKG_SNAP_OFF_RELATED)
    }
    return rawReadU64(pkg + OM_PKG_OFF_RELATED)
}

// `CJ_MCC_GetPackageNumOfTypeInfos` / `CJ_MCC_GetNumOfTypeInfos`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageNumOfTypeInfos(pkg: UInt64): UInt32 {
    if (pkg == 0u64) {
        return 0u32
    }
    if (isPackageSnapshot(pkg)) {
        return rawReadU32(pkg + PKG_SNAP_OFF_TI_CNT)
    }
    return rawReadU32(pkg + OM_PKG_OFF_TYPE_INFO_CNT)
}

// `CJ_MCC_GetPackageTypeInfo(packageInfo, index) -> TypeInfo*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageTypeInfo(pkg: UInt64, index: UInt32): UInt64 {
    if (pkg == 0u64) {
        return 0u64
    }
    if (isPackageSnapshot(pkg)) {
        if (index >= rawReadU32(pkg + PKG_SNAP_OFF_TI_CNT)) {
            return 0u64
        }
        let arr = rawReadU64(pkg + PKG_SNAP_OFF_TIS)
        return if (arr != 0u64) { rawReadU64(arr + UInt64(index) * 8u64) } else { 0u64 }
    }
    if (index >= rawReadU32(pkg + OM_PKG_OFF_TYPE_INFO_CNT)) {
        return 0u64
    }
    return omPackageGetTypeInfo(pkg, index)
}

// `CJ_MCC_GetPackageNumOfGlobalMethodInfos(packageInfo) -> U32`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageNumOfGlobalMethodInfos(pkg: UInt64): UInt32 {
    if (pkg == 0u64) {
        return 0u32
    }
    if (isPackageSnapshot(pkg)) {
        return rawReadU32(pkg + PKG_SNAP_OFF_GM_CNT)
    }
    return rawReadU32(pkg + OM_PKG_OFF_GLOBAL_METHOD_CNT)
}

// `CJ_MCC_GetPackageGlobalMethodInfo(packageInfo, index) -> MethodInfo*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageGlobalMethodInfo(pkg: UInt64, index: UInt32): UInt64 {
    if (pkg == 0u64) {
        return 0u64
    }
    if (isPackageSnapshot(pkg)) {
        if (index >= rawReadU32(pkg + PKG_SNAP_OFF_GM_CNT)) {
            return 0u64
        }
        let arr = rawReadU64(pkg + PKG_SNAP_OFF_GMS)
        return if (arr != 0u64) { rawReadU64(arr + UInt64(index) * 8u64) } else { 0u64 }
    }
    if (index >= rawReadU32(pkg + OM_PKG_OFF_GLOBAL_METHOD_CNT)) {
        return 0u64
    }
    return omPackageGetGlobalMethodInfo(pkg, index)
}

// `CJ_MCC_GetPackageNumOfGlobalFieldInfos(packageInfo) -> U32`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageNumOfGlobalFieldInfos(pkg: UInt64): UInt32 {
    if (pkg == 0u64) {
        return 0u32
    }
    if (isPackageSnapshot(pkg)) {
        return rawReadU32(pkg + PKG_SNAP_OFF_GF_CNT)
    }
    return rawReadU32(pkg + OM_PKG_OFF_GLOBAL_VAR_CNT)
}

// `CJ_MCC_GetPackageGlobalFieldInfo(packageInfo, index) -> StaticFieldInfo*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetPackageGlobalFieldInfo(pkg: UInt64, index: UInt32): UInt64 {
    if (pkg == 0u64) {
        return 0u64
    }
    if (isPackageSnapshot(pkg)) {
        if (index >= rawReadU32(pkg + PKG_SNAP_OFF_GF_CNT)) {
            return 0u64
        }
        let arr = rawReadU64(pkg + PKG_SNAP_OFF_GFS)
        return if (arr != 0u64) { rawReadU64(arr + UInt64(index) * 8u64) } else { 0u64 }
    }
    if (index >= rawReadU32(pkg + OM_PKG_OFF_GLOBAL_VAR_CNT)) {
        return 0u64
    }
    return omPackageGetGlobalFieldInfo(pkg, index)
}

// Zero-alloc helper: collects sub-packages of `pkg` into `outBuf[0..cap)` while
// atomically pinning every distinct non-closing owning library (`DYN_L_SYM_READERS += 1`)
// under the same `dynLockPtr(cat)` acquisition. Closing libraries are skipped.
// `pinState` is a 3-word buffer:
//   [0] = pinBuf (in: stack buf, out: stack or anonMap overflow buf)
//   [1] = pinCap (in: stack cap, out: pinCnt)
//   [2] = pinMappedBytes (out: 0 if stack buf, else sysMunmap byte length)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderCollectSubPackagesPinned(
    pkg: UInt64, outBuf: UInt64, cap: UInt64, pinState: UInt64
): UInt64 {
    var pinBuf = rawReadU64(pinState)
    var pinCap = rawReadU64(pinState + 8u64)
    var pinCnt = 0u64
    var pinMappedBytes = 0u64
    rawWriteU64(pinState + 8u64, 0u64)
    rawWriteU64(pinState + 16u64, 0u64)
    if (pkg == 0u64 || outBuf == 0u64 || cap == 0u64) {
        return 0u64
    }
    if (isPackageSnapshot(pkg)) {
        let subCnt = UInt64(rawReadU32(pkg + PKG_SNAP_OFF_SUB_CNT))
        let arr = rawReadU64(pkg + PKG_SNAP_OFF_SUBS)
        var n = 0u64
        while (n < subCnt && n < cap && arr != 0u64) {
            rawWriteU64(outBuf + n * 8u64, rawReadU64(arr + n * 8u64))
            n = n + 1u64
        }
        return n
    }
    let parentName = loaderGetPackageName(pkg)
    if (parentName == 0u64 || rawReadU8(parentName) == 0u8) {
        return 0u64
    }
    let cat = dynCatalogPeek()
    if (cat == 0u64) {
        return 0u64
    }
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let pkgs = rawReadU64(cat + DYN_HDR_PKGS)
    let cnt = rawReadU64(cat + DYN_HDR_PKG_COUNT)
    var written = 0u64
    var i = 0u64
    while (i < cnt && written < cap) {
        let e = pkgs + i * DYN_PKG_BYTES
        let child = rawReadU64(e + DYN_P_PKG_PTR)
        if (child != 0u64 && child != pkg) {
            let libEntry = dynFindLibForPkgLocked(cat, rawReadU64(e + DYN_P_HDR), rawReadU64(e + DYN_P_LIB_BASE))
            if (libEntry == 0u64 || (rawReadU64(libEntry + DYN_L_FLAGS) & DYN_LIB_FLAG_CLOSING) == 0u64) {
                let childName = dataRefOffset64(child + OM_PKG_OFF_PACKAGE_NAME)
                if (childName != 0u64 && pkgIsSubPackage(parentName, childName) != 0u32) {
                    var okToRecord = true
                    if (libEntry != 0u64) {
                        var seen = false
                        var k = 0u64
                        while (k < pinCnt) {
                            if (rawReadU64(pinBuf + k * 8u64) == libEntry) {
                                seen = true
                                break
                            }
                            k = k + 1u64
                        }
                        if (!seen) {
                            if (pinCnt >= pinCap) {
                                let newCap = if (pinCap > 0u64) { pinCap * 2u64 } else { 32u64 }
                                let newBytes = newCap * 8u64
                                let newBuf = anonMap(newBytes)
                                if (newBuf == 0u64) {
                                    okToRecord = false
                                } else {
                                    var c = 0u64
                                    while (c < pinCnt) {
                                        rawWriteU64(newBuf + c * 8u64, rawReadU64(pinBuf + c * 8u64))
                                        c = c + 1u64
                                    }
                                    if (pinMappedBytes != 0u64) {
                                        let _ = sysMunmap(pinBuf, pinMappedBytes)
                                    }
                                    pinBuf = newBuf
                                    pinCap = newCap
                                    pinMappedBytes = pageRound(newBytes)
                                }
                            }
                            if (okToRecord) {
                                let _ = atomicFetchAddU32(piU32Ptr(libEntry + DYN_L_SYM_READERS), 1u32)
                                rawWriteU64(pinBuf + pinCnt * 8u64, libEntry)
                                pinCnt = pinCnt + 1u64
                            }
                        }
                    }
                    if (okToRecord) {
                        rawWriteU64(outBuf + written * 8u64, child)
                        written = written + 1u64
                    }
                }
            }
        }
        i = i + 1u64
    }
    futexMutexUnlock(lock)
    rawWriteU64(pinState, pinBuf)
    rawWriteU64(pinState + 8u64, pinCnt)
    rawWriteU64(pinState + 16u64, pinMappedBytes)
    return written
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderReleasePinnedLibs(pinState: UInt64): Unit {
    let pinBuf = rawReadU64(pinState)
    let pinCnt = rawReadU64(pinState + 8u64)
    let pinMappedBytes = rawReadU64(pinState + 16u64)
    var i = 0u64
    while (i < pinCnt) {
        let libEntry = rawReadU64(pinBuf + i * 8u64)
        if (libEntry != 0u64) {
            let _ = atomicFetchSubU32(piU32Ptr(libEntry + DYN_L_SYM_READERS), 1u32)
        }
        i = i + 1u64
    }
    if (pinMappedBytes != 0u64 && pinBuf != 0u64) {
        let _ = sysMunmap(pinBuf, pinMappedBytes)
    }
}

// Zero-alloc helper: collects direct/descendant sub-packages of `pkg` into `outBuf[0..cap)`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderCollectSubPackages(pkg: UInt64, outBuf: UInt64, cap: UInt64): UInt64 {
    if (pkg == 0u64) {
        return 0u64
    }
    if (isPackageSnapshot(pkg)) {
        let subCnt = UInt64(rawReadU32(pkg + PKG_SNAP_OFF_SUB_CNT))
        let arr = rawReadU64(pkg + PKG_SNAP_OFF_SUBS)
        var n = 0u64
        while (n < subCnt && n < cap && outBuf != 0u64 && arr != 0u64) {
            rawWriteU64(outBuf + n * 8u64, rawReadU64(arr + n * 8u64))
            n = n + 1u64
        }
        return subCnt
    }
    let parentName = loaderGetPackageName(pkg)
    if (parentName == 0u64 || rawReadU8(parentName) == 0u8) {
        return 0u64
    }
    let cat = dynCatalogPeek()
    if (cat == 0u64) {
        return 0u64
    }
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let pkgs = rawReadU64(cat + DYN_HDR_PKGS)
    let cnt = rawReadU64(cat + DYN_HDR_PKG_COUNT)
    var found = 0u64
    var i = 0u64
    while (i < cnt) {
        let e = pkgs + i * DYN_PKG_BYTES
        let child = rawReadU64(e + DYN_P_PKG_PTR)
        if (child != 0u64 && child != pkg) {
            let libEntry = dynFindLibForPkgLocked(cat, rawReadU64(e + DYN_P_HDR), rawReadU64(e + DYN_P_LIB_BASE))
            if (libEntry == 0u64 || (rawReadU64(libEntry + DYN_L_FLAGS) & DYN_LIB_FLAG_CLOSING) == 0u64) {
                let childName = dataRefOffset64(child + OM_PKG_OFF_PACKAGE_NAME)
                if (childName != 0u64 && pkgIsSubPackage(parentName, childName) != 0u32) {
                    if (outBuf != 0u64 && found < cap) {
                        rawWriteU64(outBuf + found * 8u64, child)
                    }
                    found = found + 1u64
                }
            }
        }
        i = i + 1u64
    }
    futexMutexUnlock(lock)
    return found
}

// `CJ_MCC_GetSubPackages(packageInfo, arrayTi) -> ObjectPtr` (`CompilerCalls.cpp:1496-1521`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetSubPackages(pkg: UInt64, arrayTi: UInt64): UInt64 {
    if (pkg == 0u64 || arrayTi == 0u64) {
        return 0u64
    }
    var tmpArr = VArray<UInt64, $128>(repeat: 0u64)
    let stackBuf = UInt64(unsafe { CPointer<UInt64>(inout tmpArr).toUIntNative() })
    let subCnt = loaderCollectSubPackages(pkg, stackBuf, 128u64)
    var tmpBuf = stackBuf
    var copyCnt = subCnt
    var mappedBytes = 0u64
    if (subCnt > 128u64) {
        if (subCnt > 0x1FFF_FFFFu64) {
            return 0u64
        }
        let reqBytes = subCnt * 8u64
        let dynBuf = anonMap(reqBytes)
        if (dynBuf == 0u64) {
            return 0u64
        }
        let written = loaderCollectSubPackages(pkg, dynBuf, subCnt)
        copyCnt = if (written < subCnt) { written } else { subCnt }
        tmpBuf = dynBuf
        mappedBytes = pageRound(reqBytes)
    }

    let rawArrayTi = tlFieldType(arrayTi, 0u32)
    let rawArr = loaderCallHook3(LOADER_HOOK_ALLOC_ARRAY, rawArrayTi, copyCnt, 8u64)
    if (rawArr == 0u64) {
        if (mappedBytes != 0u64) {
            let _ = sysMunmap(tmpBuf, mappedBytes)
        }
        return 0u64
    }
    var idx = 0u64
    while (idx < copyCnt && tmpBuf != 0u64) {
        rawWriteU64(rawArr + 16u64 + idx * 8u64, rawReadU64(tmpBuf + idx * 8u64))
        idx = idx + 1u64
    }
    if (mappedBytes != 0u64) {
        let _ = sysMunmap(tmpBuf, mappedBytes)
    }
    let objSize = UInt64(fiBoxSize(arrayTi))
    let obj = loaderCallHook3(LOADER_HOOK_ALLOC_OBJECT, arrayTi, objSize, 0u64)
    if (obj == 0u64) {
        return 0u64
    }
    let oopStoreHook = loaderGetRuntimeHook(LOADER_HOOK_OOP_STORE)
    if (oopStoreHook != 0u64) {
        let _ = asmCallFn3(oopStoreHook, obj, obj + 8u64, rawArr)
    } else {
        rawWriteU64(obj + 8u64, rawArr)
    }
    rawWriteU64(obj + 16u64, 0u64)       // CJArray.start = 0
    rawWriteU64(obj + 24u64, copyCnt)    // CJArray.length = copyCnt
    return obj
}
