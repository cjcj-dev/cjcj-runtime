// Off-heap catalog of loaded libraries and their packages.

package rt_loader

import rt_mem.{
    FutexMutex, futexMutexInit, futexMutexLock, futexMutexUnlock, atomicLoadAcquireU64, atomicCasValU64,
    rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU64, rawMemZero
}

// `CangjieRuntimeApi.h` error codes
public const LOADER_E_OK: Int32 = 0i32
public const LOADER_E_ARGS: Int32 = -1i32

// `CompilerCalls.cpp:1277-1284` (`enum LoadPackageStatus`)
public const LOAD_PKG_FAIL: UInt64 = 0u64
public const LOAD_PKG_HAS_MULTI_PACKAGE: UInt64 = 1u64
public const LOAD_PKG_PACKAGE_REPEATED: UInt64 = 2u64
public const LOAD_PKG_FILENAME_REPEATED: UInt64 = 3u64

// `PackageInfo` additional field offsets (`ObjectModel/PackageInfo.h:50-72`)
public const OM_PKG_OFF_GLOBAL_VAR_CNT: UInt64 = 20u64
public const OM_PKG_OFF_IS_VALID: UInt64 = 24u64
public const OM_PKG_OFF_MODULE_NAME: UInt64 = 32u64
public const OM_PKG_OFF_PACKAGE_NAME: UInt64 = 40u64
public const OM_PKG_OFF_VERSION: UInt64 = 48u64

// Off-heap dynamic-library & package catalog tables.
const DYN_MAX_LIBS: UInt64 = 1024u64
const DYN_LIB_BYTES: UInt64 = 64u64
const DYN_MAX_PKGS: UInt64 = 8192u64
const DYN_PKG_BYTES: UInt64 = 32u64
const DYN_MAX_SYMS: UInt64 = 4096u64
const DYN_SYM_BYTES: UInt64 = 24u64

// Catalog header offsets (64B).
const DYN_HDR_LOCK: UInt64 = 0u64
const DYN_HDR_LIBS: UInt64 = 8u64
const DYN_HDR_LIB_COUNT: UInt64 = 16u64
const DYN_HDR_PKGS: UInt64 = 24u64
const DYN_HDR_PKG_COUNT: UInt64 = 32u64
const DYN_HDR_SYMS: UInt64 = 40u64
const DYN_HDR_SYM_COUNT: UInt64 = 48u64
const DYN_HDR_BYTES: UInt64 = 64u64

// Per-library handle entry (64B).
const DYN_L_BASE_NAME: UInt64 = 0u64
const DYN_L_FULL_PATH: UInt64 = 8u64
const DYN_L_HANDLE: UInt64 = 16u64
const DYN_L_IMAGE_HDR: UInt64 = 24u64
const DYN_L_FLAGS: UInt64 = 32u64 // bit 0=closing, bit 1=retained, bit 2=initialized, bit 3=failed, bit 4=pkgLoaded
const DYN_L_INIT_OWNER: UInt64 = 40u64
const DYN_L_PKG_CNT: UInt64 = 48u64
const DYN_L_INIT_BUSY: UInt64 = 56u64
const DYN_L_SYM_READERS: UInt64 = 60u64

const DYN_LIB_FLAG_CLOSING: UInt64 = 1u64
const DYN_LIB_FLAG_RETAINED: UInt64 = 2u64
const DYN_LIB_FLAG_INITIALIZED: UInt64 = 4u64
const DYN_LIB_FLAG_FAILED: UInt64 = 8u64
const DYN_LIB_FLAG_PKG_LOADED: UInt64 = 16u64

// Per-package catalog entry (32B).
const DYN_P_HDR: UInt64 = 0u64
const DYN_P_PKG_PTR: UInt64 = 8u64
const DYN_P_LIB_BASE: UInt64 = 16u64
const DYN_P_FLAGS: UInt64 = 24u64

// Per-registered-symbol entry (24B) for host/pure-Cangjie `FindCJSymbol` fallback.
const DYN_S_HANDLE: UInt64 = 0u64
const DYN_S_NAME: UInt64 = 8u64
const DYN_S_ADDR: UInt64 = 16u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dynLockPtr(cat: UInt64): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(cat + DYN_HDR_LOCK)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynCatalogPeek(): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    return atomicLoadAcquireU64(unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(reg + REG_OFF_DYN_LIB)) })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynCatalog(): UInt64 {
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return 0u64
    }
    let slotPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(reg + REG_OFF_DYN_LIB)) }
    let cur = atomicLoadAcquireU64(slotPtr)
    if (cur != 0u64) {
        return cur
    }
    let libsBytes = DYN_MAX_LIBS * DYN_LIB_BYTES
    let pkgsBytes = DYN_MAX_PKGS * DYN_PKG_BYTES
    let symsBytes = DYN_MAX_SYMS * DYN_SYM_BYTES
    let totalBytes = DYN_HDR_BYTES + libsBytes + pkgsBytes + symsBytes
    let mem = anonMap(totalBytes)
    if (mem == 0u64) {
        return 0u64
    }
    futexMutexInit(dynLockPtr(mem))
    let libs = mem + DYN_HDR_BYTES
    let pkgs = libs + libsBytes
    let syms = pkgs + pkgsBytes
    rawWriteU64(mem + DYN_HDR_LIBS, libs)
    rawWriteU64(mem + DYN_HDR_PKGS, pkgs)
    rawWriteU64(mem + DYN_HDR_SYMS, syms)
    let prev = atomicCasValU64(slotPtr, 0u64, mem)
    if (prev == 0u64) {
        return mem
    }
    return prev
}

// Returns pointer to basename substring inside NUL-terminated path (handles '/' and '\').
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynBaseName(path: UInt64): UInt64 {
    if (path == 0u64) {
        return 0u64
    }
    var last = path
    var i = 0u64
    while (i < 4096u64) {
        let c = rawReadU8(path + i)
        if (c == 0u8) {
            break
        }
        if (c == 0x2Fu8 || c == 0x5Cu8) { // '/' or '\\'
            last = path + i + 1u64
        }
        i = i + 1u64
    }
    return last
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynDupCStr(src: UInt64): UInt64 {
    if (src == 0u64) {
        return 0u64
    }
    var len = 0u64
    while (rawReadU8(src + len) != 0u8 && len < 4096u64) {
        len = len + 1u64
    }
    let dst = loaderArenaAlloc(len + 1u64)
    if (dst == 0u64) {
        return 0u64
    }
    var i = 0u64
    while (i < len) {
        rawWriteU8(dst + i, rawReadU8(src + i))
        i = i + 1u64
    }
    rawWriteU8(dst + len, 0u8)
    return dst
}

// `PackageInfo::GetPackageSize()` (`PackageInfo.h:42-51`): 16-byte aligned record stride.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func pkgInfoRecordSize(pkg: UInt64): UInt64 {
    let tiCnt = UInt64(rawReadU32(pkg + OM_PKG_OFF_TYPE_INFO_CNT))
    let ttCnt = UInt64(rawReadU32(pkg + OM_PKG_OFF_TYPE_TEMPLATE_CNT))
    let gmCnt = UInt64(rawReadU32(pkg + OM_PKG_OFF_GLOBAL_METHOD_CNT))
    let gvCnt = UInt64(rawReadU32(pkg + OM_PKG_OFF_GLOBAL_VAR_CNT))
    let sz = OM_PKG_OFF_BASE + (tiCnt + ttCnt + gmCnt + gvCnt) * 8u64
    return (sz + 15u64) & !15u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynFindPkgByNameLocked(cat: UInt64, pkgName: UInt64): UInt64 {
    if (pkgName == 0u64 || rawReadU8(pkgName) == 0u8) {
        return 0u64
    }
    let pkgs = rawReadU64(cat + DYN_HDR_PKGS)
    let cnt = rawReadU64(cat + DYN_HDR_PKG_COUNT)
    var i = 0u64
    while (i < cnt) {
        let p = rawReadU64(pkgs + i * DYN_PKG_BYTES + DYN_P_PKG_PTR)
        if (p != 0u64) {
            let name = dataRefOffset64(p + OM_PKG_OFF_PACKAGE_NAME)
            if (name != 0u64 && omCStrEquals(name, pkgName)) {
                return p
            }
        }
        i = i + 1u64
    }
    return 0u64
}

// Registers every `PackageInfo` record from `hdr`'s `CJ_TABLE_PACKINFO` into the package catalog.
// Returns the number of newly added packages (0 if all repeated or none).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynIndexImagePackages(hdr: UInt64, libBaseName: UInt64): UInt64 {
    let r = cjHeaderTable(hdr, CJ_TABLE_PACKINFO)
    if (r.size() < OM_PKG_OFF_BASE) {
        return 0u64
    }
    let cat = dynCatalog()
    if (cat == 0u64) {
        return 0u64
    }
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    var cur = r.begin
    var rem = r.size()
    var added = 0u64
    while (rem >= OM_PKG_OFF_BASE) {
        let recSize = pkgInfoRecordSize(cur)
        if (recSize < OM_PKG_OFF_BASE || recSize > rem) {
            break
        }
        let name = dataRefOffset64(cur + OM_PKG_OFF_PACKAGE_NAME)
        if (name != 0u64 && rawReadU8(name) != 0u8 && dynFindPkgByNameLocked(cat, name) == 0u64) {
            let pkgs = rawReadU64(cat + DYN_HDR_PKGS)
            let cnt = rawReadU64(cat + DYN_HDR_PKG_COUNT)
            var idx = DYN_MAX_PKGS
            var k = 0u64
            while (k < cnt) {
                if (rawReadU64(pkgs + k * DYN_PKG_BYTES + DYN_P_PKG_PTR) == 0u64) {
                    idx = k
                    break
                }
                k = k + 1u64
            }
            if (idx == DYN_MAX_PKGS && cnt < DYN_MAX_PKGS) { // BOUNDED_CACHE_OK: 8192-slot package catalog index; slots reused on unload
                idx = cnt
                rawWriteU64(cat + DYN_HDR_PKG_COUNT, cnt + 1u64)
            }
            if (idx < DYN_MAX_PKGS) { // BOUNDED_CACHE_OK: 8192-slot package catalog index; slots reused on unload
                let dst = pkgs + idx * DYN_PKG_BYTES
                rawWriteU64(dst + DYN_P_HDR, hdr)
                rawWriteU64(dst + DYN_P_PKG_PTR, cur)
                rawWriteU64(dst + DYN_P_LIB_BASE, libBaseName)
                rawWriteU64(dst + DYN_P_FLAGS, 0u64)
                added = added + 1u64
            }
        }
        cur = cur + recSize
        rem = rem - recSize
    }
    futexMutexUnlock(lock)
    return added
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynRemovePackagesForImage(hdr: UInt64): UInt64 {
    let cat = dynCatalogPeek()
    if (cat == 0u64 || hdr == 0u64) {
        return 0u64
    }
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let pkgs = rawReadU64(cat + DYN_HDR_PKGS)
    let cnt = rawReadU64(cat + DYN_HDR_PKG_COUNT)
    var removed = 0u64
    var i = 0u64
    while (i < cnt) {
        let e = pkgs + i * DYN_PKG_BYTES
        if (rawReadU64(e + DYN_P_HDR) == hdr && rawReadU64(e + DYN_P_PKG_PTR) != 0u64) {
            rawMemZero(e, DYN_PKG_BYTES)
            removed = removed + 1u64
        }
        i = i + 1u64
    }
    futexMutexUnlock(lock)
    return removed
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynFindLibByBaseNameLocked(cat: UInt64, baseName: UInt64): UInt64 {
    if (baseName == 0u64 || rawReadU8(baseName) == 0u8) {
        return 0u64
    }
    let libs = rawReadU64(cat + DYN_HDR_LIBS)
    let cnt = rawReadU64(cat + DYN_HDR_LIB_COUNT)
    var i = 0u64
    while (i < cnt) {
        let e = libs + i * DYN_LIB_BYTES
        let bn = rawReadU64(e + DYN_L_BASE_NAME)
        if (bn != 0u64 && omCStrEquals(bn, baseName)) {
            return e
        }
        i = i + 1u64
    }
    return 0u64
}

// ---------------------------------------------------------------------------
// Dynamic Image Lifecycle (`MRT_LibraryOnLoad*`, `MRT_LibraryUnLoad`)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynFindLibForPkgLocked(cat: UInt64, pkgHdr: UInt64, pkgLibBase: UInt64): UInt64 {
    if (pkgHdr == 0u64 && (pkgLibBase == 0u64 || rawReadU8(pkgLibBase) == 0u8)) {
        return 0u64
    }
    let libs = rawReadU64(cat + DYN_HDR_LIBS)
    let cnt = rawReadU64(cat + DYN_HDR_LIB_COUNT)
    var i = 0u64
    while (i < cnt) {
        let e = libs + i * DYN_LIB_BYTES
        let bn = rawReadU64(e + DYN_L_BASE_NAME)
        if (bn != 0u64) {
            if (pkgHdr != 0u64 && rawReadU64(e + DYN_L_IMAGE_HDR) == pkgHdr) {
                return e
            }
            if (pkgLibBase != 0u64 && omCStrEquals(bn, pkgLibBase)) {
                return e
            }
        }
        i = i + 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func dynAttachPackagesToLib(hdr: UInt64, libBase: UInt64): UInt64 {
    let cat = dynCatalogPeek()
    if (cat == 0u64 || hdr == 0u64) {
        return 0u64
    }
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let pkgs = rawReadU64(cat + DYN_HDR_PKGS)
    let cnt = rawReadU64(cat + DYN_HDR_PKG_COUNT)
    var matched = 0u64
    var i = 0u64
    while (i < cnt) {
        let e = pkgs + i * DYN_PKG_BYTES
        if (rawReadU64(e + DYN_P_HDR) == hdr && rawReadU64(e + DYN_P_PKG_PTR) != 0u64) {
            rawWriteU64(e + DYN_P_LIB_BASE, libBase)
            matched = matched + 1u64
        }
        i = i + 1u64
    }
    futexMutexUnlock(lock)
    return matched
}
