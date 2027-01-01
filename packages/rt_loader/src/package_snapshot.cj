// Immutable package snapshots and package loading by path.

package rt_loader

import rt_sys.{sysMunmap}
import rt_mem.{
    atomicFetchAddU32, atomicFetchSubU32, futexMutexLock, futexMutexUnlock, rawReadU8, rawReadU32,
    rawReadU64, rawWriteU32, rawWriteU64, rawMemZero
}

// Immutable `PackageInfoSnapshot` magic tag (distinct from any real `PackageInfo*` pointer
// whose +0 field is `relatedPackageInfo` — a low-48-bit pointer or 0).
const PKG_SNAP_MAGIC: UInt64 = 0x504B_4753_534E_4150u64 // "PKGSSNAP"
const PKG_SNAP_OFF_MAGIC: UInt64 = 0u64
const PKG_SNAP_OFF_NAME: UInt64 = 8u64
const PKG_SNAP_OFF_VERSION: UInt64 = 16u64
const PKG_SNAP_OFF_RELATED: UInt64 = 24u64
const PKG_SNAP_OFF_TI_CNT: UInt64 = 32u64
const PKG_SNAP_OFF_GM_CNT: UInt64 = 36u64
const PKG_SNAP_OFF_GF_CNT: UInt64 = 40u64
const PKG_SNAP_OFF_SUB_CNT: UInt64 = 44u64
const PKG_SNAP_OFF_TIS: UInt64 = 48u64
const PKG_SNAP_OFF_GMS: UInt64 = 56u64
const PKG_SNAP_OFF_GFS: UInt64 = 64u64
const PKG_SNAP_OFF_SUBS: UInt64 = 72u64
const PKG_SNAP_BYTES: UInt64 = 80u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func isPackageSnapshot(pkg: UInt64): Bool {
    return pkg != 0u64 && rawReadU64(pkg + PKG_SNAP_OFF_MAGIC) == PKG_SNAP_MAGIC
}

// Builds an immutable off-heap snapshot of `source` matching `PackageInfoSnapshotBuilder`
// (`CompilerCalls.cpp:1375-1446`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func buildPackageSnapshot(source: UInt64, depth: UInt32): UInt64 {
    if (source == 0u64 || depth > 16u32) {
        return 0u64
    }
    if (isPackageSnapshot(source)) {
        return source
    }
    let snap = loaderArenaAlloc(PKG_SNAP_BYTES)
    if (snap == 0u64) {
        return 0u64
    }
    rawMemZero(snap, PKG_SNAP_BYTES)
    rawWriteU64(snap + PKG_SNAP_OFF_MAGIC, PKG_SNAP_MAGIC)
    rawWriteU64(snap + PKG_SNAP_OFF_NAME, dynDupCStr(dataRefOffset64(source + OM_PKG_OFF_PACKAGE_NAME)))
    rawWriteU64(snap + PKG_SNAP_OFF_VERSION, dynDupCStr(dataRefOffset64(source + OM_PKG_OFF_VERSION)))

    let tiCnt = rawReadU32(source + OM_PKG_OFF_TYPE_INFO_CNT)
    let gmCnt = rawReadU32(source + OM_PKG_OFF_GLOBAL_METHOD_CNT)
    let gfCnt = rawReadU32(source + OM_PKG_OFF_GLOBAL_VAR_CNT)
    rawWriteU32(snap + PKG_SNAP_OFF_TI_CNT, tiCnt)
    rawWriteU32(snap + PKG_SNAP_OFF_GM_CNT, gmCnt)
    rawWriteU32(snap + PKG_SNAP_OFF_GF_CNT, gfCnt)

    if (tiCnt > 0u32) {
        let arr = loaderArenaAlloc(UInt64(tiCnt) * 8u64)
        if (arr != 0u64) {
            var i = 0u32
            while (i < tiCnt) {
                rawWriteU64(arr + UInt64(i) * 8u64, omPackageGetTypeInfo(source, i))
                i = i + 1u32
            }
            rawWriteU64(snap + PKG_SNAP_OFF_TIS, arr)
        }
    }
    if (gmCnt > 0u32) {
        let arr = loaderArenaAlloc(UInt64(gmCnt) * 8u64)
        if (arr != 0u64) {
            var i = 0u32
            while (i < gmCnt) {
                rawWriteU64(arr + UInt64(i) * 8u64, omPackageGetGlobalMethodInfo(source, i))
                i = i + 1u32
            }
            rawWriteU64(snap + PKG_SNAP_OFF_GMS, arr)
        }
    }
    if (gfCnt > 0u32) {
        let arr = loaderArenaAlloc(UInt64(gfCnt) * 8u64)
        if (arr != 0u64) {
            var i = 0u32
            while (i < gfCnt) {
                rawWriteU64(arr + UInt64(i) * 8u64, omPackageGetGlobalFieldInfo(source, i))
                i = i + 1u32
            }
            rawWriteU64(snap + PKG_SNAP_OFF_GFS, arr)
        }
    }
    let rel = rawReadU64(source + OM_PKG_OFF_RELATED)
    if (rel != 0u64) {
        rawWriteU64(snap + PKG_SNAP_OFF_RELATED, buildPackageSnapshot(rel, depth + 1u32))
    }
    let subCnt = loaderCollectSubPackages(source, 0u64, 0u64)
    if (subCnt > 0u64 && subCnt <= 0x1FFF_FFFFu64) {
        let tmpBytes = subCnt * 8u64
        let tmpSubs = anonMap(tmpBytes)
        if (tmpSubs != 0u64) {
            // F2 (`PinSnapshotChildren`): collect child `PackageInfo*` pointers
            // and pin every distinct owning library (`DYN_L_SYM_READERS += 1`)
            // under a single `dynLockPtr(cat)` acquisition, skipping CLOSING libs.
            var pinnedStack = VArray<UInt64, $32>(repeat: 0u64)
            var pinState = VArray<UInt64, $3>(repeat: 0u64)
            pinState[0] = UInt64(unsafe { CPointer<UInt64>(inout pinnedStack).toUIntNative() })
            pinState[1] = 32u64
            pinState[2] = 0u64
            let pinStatePtr = UInt64(unsafe { CPointer<UInt64>(inout pinState).toUIntNative() })
            let written = loaderCollectSubPackagesPinned(source, tmpSubs, subCnt, pinStatePtr)
            let copyCnt = if (written < subCnt) { written } else { subCnt }
            if (copyCnt > 0u64) {
                let subArr = loaderArenaAlloc(copyCnt * 8u64)
                if (subArr != 0u64) {
                    rawWriteU32(snap + PKG_SNAP_OFF_SUB_CNT, UInt32(copyCnt))
                    var i = 0u64
                    while (i < copyCnt) {
                        let child = rawReadU64(tmpSubs + i * 8u64)
                        rawWriteU64(subArr + i * 8u64, buildPackageSnapshot(child, depth + 1u32))
                        i = i + 1u64
                    }
                    rawWriteU64(snap + PKG_SNAP_OFF_SUBS, subArr)
                }
            }
            loaderReleasePinnedLibs(pinStatePtr)
            let _ = sysMunmap(tmpSubs, pageRound(tmpBytes))
        }
    }
    return snap
}

// `CJ_MCC_LoadPackage(path)` (`CompilerCalls.cpp:1449-1477`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLoadPackage(path: UInt64): UInt64 {
    if (path == 0u64 || rawReadU8(path) == 0u8) {
        return LOAD_PKG_FAIL
    }
    let cat = dynCatalog()
    if (cat == 0u64) {
        return LOAD_PKG_FAIL
    }
    let bn = dynBaseName(path)
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let preExisting = dynFindLibByBaseNameLocked(cat, bn)
    if (preExisting != 0u64 && (rawReadU64(preExisting + DYN_L_FLAGS) & DYN_LIB_FLAG_PKG_LOADED) != 0u64) {
        futexMutexUnlock(lock)
        return LOAD_PKG_FILENAME_REPEATED
    }
    futexMutexUnlock(lock)

    if (loaderLoadCJLibrary(path) != LOADER_E_OK) {
        return LOAD_PKG_FAIL
    }

    futexMutexLock(lock)
    let libEntry = dynFindLibByBaseNameLocked(cat, bn)
    if (libEntry == 0u64) {
        futexMutexUnlock(lock)
        return LOAD_PKG_FAIL
    }
    let hdr = rawReadU64(libEntry + DYN_L_IMAGE_HDR)
    // Count packages belonging to this image/library.
    let pkgs = rawReadU64(cat + DYN_HDR_PKGS)
    let pkgTotal = rawReadU64(cat + DYN_HDR_PKG_COUNT)
    var foundCnt = 0u64
    var firstPkg = 0u64
    var i = 0u64
    while (i < pkgTotal) {
        let e = pkgs + i * DYN_PKG_BYTES
        let p = rawReadU64(e + DYN_P_PKG_PTR)
        if (p != 0u64 && ((hdr != 0u64 && rawReadU64(e + DYN_P_HDR) == hdr) ||
            (rawReadU64(e + DYN_P_LIB_BASE) != 0u64 && omCStrEquals(rawReadU64(e + DYN_P_LIB_BASE), bn)))) {
            if (firstPkg == 0u64) {
                firstPkg = p
            }
            foundCnt = foundCnt + 1u64
        }
        i = i + 1u64
    }
    futexMutexUnlock(lock)

    if (foundCnt == 0u64) {
        return LOAD_PKG_PACKAGE_REPEATED
    }
    if (foundCnt > 1u64) {
        if (hdr != 0u64) {
            let _ = dynRemovePackagesForImage(hdr)
        }
        return LOAD_PKG_HAS_MULTI_PACKAGE
    }
    if (loaderInitCJLibrary(path) != LOADER_E_OK) {
        return LOAD_PKG_FAIL
    }
    futexMutexLock(lock)
    let postEntry = dynFindLibByBaseNameLocked(cat, bn)
    if (postEntry == 0u64 ||
        rawReadU64(postEntry + DYN_L_IMAGE_HDR) != hdr ||
        (rawReadU64(postEntry + DYN_L_FLAGS) & DYN_LIB_FLAG_CLOSING) != 0u64) {
        futexMutexUnlock(lock)
        return LOAD_PKG_FAIL
    }
    rawWriteU64(postEntry + DYN_L_FLAGS, rawReadU64(postEntry + DYN_L_FLAGS) | DYN_LIB_FLAG_PKG_LOADED)
    let readersPtr = piU32Ptr(postEntry + DYN_L_SYM_READERS)
    let _ = atomicFetchAddU32(readersPtr, 1u32)
    futexMutexUnlock(lock)
    let snap = buildPackageSnapshot(firstPkg, 0u32)
    let _ = atomicFetchSubU32(readersPtr, 1u32)
    return if (snap != 0u64) { snap } else { LOAD_PKG_FAIL }
}
