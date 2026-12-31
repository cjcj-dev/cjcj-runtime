// Layer 1c (`rt_loader`) — Pure-Cangjie Dynamic Image & Library Lifecycle, Package Catalog & Snapshots.
//
// Pure-Cangjie replacements for:
//   - `CangjieRuntime.cpp:45-98` (`MRT_LibraryOnLoad`, `MRT_LibraryOnLoadRetainedV1`, `MRT_LibraryUnLoad`)
//   - `CangjieRuntimeApi.cpp:766-895` (`LoadCJLibrary`, `LoadCJLibraryWithInit`, `InitCJLibrary`,
//      `FindCJSymbol`, `UnloadCJLibrary`)
//   - `CompilerCalls.cpp:1277-1595` (`CJ_MCC_LoadPackage`, `CJ_MCC_GetPackageByQualifiedName`,
//      `CJ_MCC_GetPackageName`, `CJ_MCC_GetPackageVersion`, `CJ_MCC_GetPackageNumOfTypeInfos`,
//      `CJ_MCC_GetPackageTypeInfo`, `CJ_MCC_GetPackageNumOfGlobalFieldInfos`,
//      `CJ_MCC_GetPackageGlobalFieldInfo`, `CJ_MCC_GetPackageNumOfGlobalMethodInfos`,
//      `CJ_MCC_GetPackageGlobalMethodInfo`, `CJ_MCC_GetSubPackages`, `CJ_MCC_GetRelatedPackageInfo`)
//   - `Loader/CjFileLoader/CjFileLoader.cpp:175-235, 750-1160`
//
// Zero managed heap allocation (box/array allocation for `CJ_MCC_GetSubPackages` delegates to
// `LOADER_HOOK_ALLOC_ARRAY` / `LOADER_HOOK_ALLOC_OBJECT`), zero libc, zero `CJ_MCC_C2NStub`.

package rt_loader

import rt_asm.{asmCallFn3, asmCallFn3WithTls}
import rt_sys.{osAddrWait32, osAddrWakeAll32, sysSchedYield, sysMunmap}
import rt_mem.{
    atomicLoadAcquireU32, atomicStoreReleaseU32, atomicFetchAddU32, atomicFetchSubU32,
    FutexMutex,
    futexMutexInit,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU64,
    atomicCasValU64,
    rawReadU8,
    rawReadU32,
    rawReadU64,
    rawWriteU8,
    rawWriteU32,
    rawWriteU64,
    rawMemZero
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

// The image constructors run before CJ_MRT_CjRuntimeStart installs the
// bootstrap heap/TLD. Queue every startup DSO header in registration order
// (backed by SLOT_FLAG_INIT_PENDING for >256 DSOs) until runtime boot runs them.
public var g_pendingInitHdr: UInt64 = 0u64
var g_pendingInitHdrs = VArray<UInt64, $256>(repeat: 0u64)
var g_pendingInitCount: UInt64 = 0u64

// Process exit can run .fini_array while other carriers still walk stack
// maps and static roots. Their images stay mapped until the OS reclaims them.
var g_processExiting = 0u32
// Serializes image registration+indexing against unregister+purge so a concurrent
// reload cannot have its freshly indexed TypeInfo wiped by an in-flight unload.
var g_imageLifecycleLock = FutexMutex()

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderBeginProcessExit(): Unit {
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_processExiting) }, 1u32)
}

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

// `MRT_LibraryOnLoad(address, enableGC)` (`CangjieRuntime.cpp:45-55`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLibraryOnLoad(address: UInt64, enableGC: UInt32): UInt64 {
    let _ = enableGC
    if (address == 0u64) {
        return 0u64
    }
    let lifeLock = unsafe { CPointer<FutexMutex>(inout g_imageLifecycleLock) }
    futexMutexLock(lifeLock)
    let idx = loaderRegisterImage(address)
    if (idx < 0) {
        futexMutexUnlock(lifeLock)
        return 0u64
    }
    let _ = loaderIndexImageMetadata(address)
    let pkgCnt = dynIndexImagePackages(address, 0u64)
    // Only startup images belong to rtPrepareMain. dlopen may run
    // several dependency constructors before the requested image.
    let reg = loaderRegistryPeek()
    if (reg != 0u64) {
        let regLock = registryLock(reg)
        futexMutexLock(regLock)
        let sIdx = findSlotLocked(reg, address)
        let slot = if (sIdx >= 0) { loaderSlotAddr(reg, sIdx) } else { 0u64 }
        if (loaderGetRuntimeHook(LOADER_HOOK_DLOPEN) == 0u64) {
            if (slot != 0u64) {
                rawWriteU64(slot + SLOT_OFF_FLAGS, rawReadU64(slot + SLOT_OFF_FLAGS) | SLOT_FLAG_INIT_PENDING)
            }
            var exists = false
            var q = 0u64
            while (q < g_pendingInitCount) {
                if (g_pendingInitHdrs[Int64(q)] == address) {
                    exists = true
                    break
                }
                q += 1u64
            }
            if (!exists && g_pendingInitCount < 256u64) {
                g_pendingInitHdrs[Int64(g_pendingInitCount)] = address
                g_pendingInitCount += 1u64
            }
            g_pendingInitHdr = address
        }
        if (slot != 0u64) {
            rawWriteU64(slot + SLOT_OFF_PKG_COUNT, pkgCnt)
        }
        futexMutexUnlock(regLock)
    }
    futexMutexUnlock(lifeLock)
    return 1u64
}

// Claims a pending image for `self`. An image that was unloaded since it was
// queued has no slot, and a re-registered one is claimed through its new slot.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderClaimPendingInit(reg: UInt64, hdr: UInt64, self: UInt64): Bool {
    let regLock = registryLock(reg)
    futexMutexLock(regLock)
    let idx = findSlotLocked(reg, hdr)
    var claimed = false
    if (idx >= 0) {
        let slot = loaderSlotAddr(reg, idx)
        let flags = rawReadU64(slot + SLOT_OFF_FLAGS)
        if ((flags & SLOT_FLAG_INIT_PENDING) != 0u64 && rawReadU64(slot + SLOT_OFF_INIT_OWNER) == 0u64) {
            rawWriteU64(slot + SLOT_OFF_FLAGS, flags & !SLOT_FLAG_INIT_PENDING)
            rawWriteU64(slot + SLOT_OFF_INIT_OWNER, self)
            claimed = true
        }
    }
    futexMutexUnlock(regLock)
    return claimed
}

// True while `self` still owns the running initializers of `hdr`; `finish` drops the claim.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderOwnsRunningInit(reg: UInt64, hdr: UInt64, self: UInt64, finish: Bool): Bool {
    let regLock = registryLock(reg)
    futexMutexLock(regLock)
    let idx = findSlotLocked(reg, hdr)
    var owned = false
    if (idx >= 0) {
        let slot = loaderSlotAddr(reg, idx)
        owned = rawReadU64(slot + SLOT_OFF_INIT_OWNER) == self
        if (owned && finish) { rawWriteU64(slot + SLOT_OFF_INIT_OWNER, 0u64) }
    }
    futexMutexUnlock(regLock)
    return owned
}

// Runs a claimed image's initializers without holding any loader lock, so they
// may load or unload images. The claim makes other threads' unloads of this image
// wait; the per-step check stops the walk if an initializer unloads its own image.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderRunImageGlobalInits(reg: UInt64, hdr: UInt64, tls: UInt64): Unit {
    if (hdr == 0u64) { return }
    let self = piCurrentThreadId()
    if (!loaderClaimPendingInit(reg, hdr, self)) { return }
    let count = cjImageGlobalInitCount(hdr)
    var i = 0u64
    while (i < count) {
        if (!loaderOwnsRunningInit(reg, hdr, self, false)) { return }
        let fn = cjImageGlobalInitFunc(hdr, i)
        // Global package initializers have a Unit ABI; their return register
        // is unspecified, so only the call itself is meaningful here.
        if (fn != 0u64) {
            let _ = asmCallFn3WithTls(fn, 0u64, 0u64, 0u64, tls)
        }
        i = i + 1u64
    }
    let _ = loaderOwnsRunningInit(reg, hdr, self, true)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderRunPendingInitializers(tls: UInt64): UInt64 {
    var localHdrs = VArray<UInt64, $256>(repeat: 0u64)
    var n = 0u64
    let reg = loaderRegistryPeek()
    if (reg != 0u64) {
        let regLock = registryLock(reg)
        futexMutexLock(regLock)
        n = g_pendingInitCount
        if (n > 256u64) { n = 256u64 }
        var c = 0u64
        while (c < n) {
            localHdrs[Int64(c)] = g_pendingInitHdrs[Int64(c)]
            g_pendingInitHdrs[Int64(c)] = 0u64
            c += 1u64
        }
        g_pendingInitCount = 0u64
        g_pendingInitHdr = 0u64
        futexMutexUnlock(regLock)
    }
    var q = 0u64
    while (q < n) {
        let hdr = localHdrs[Int64(q)]
        if (hdr != 0u64) {
            loaderRunImageGlobalInits(reg, hdr, tls)
        }
        q += 1u64
    }
    if (reg != 0u64) {
        let regLock = registryLock(reg)
        while (true) {
            var nextHdr = 0u64
            futexMutexLock(regLock)
            var i: Int64 = 0
            while (i < LOADER_MAX_IMAGES) {
                let slot = loaderSlotAddr(reg, i)
                let hdr = rawReadU64(slot + SLOT_OFF_HEADER)
                let flags = rawReadU64(slot + SLOT_OFF_FLAGS)
                if (hdr != 0u64 && (flags & SLOT_FLAG_INIT_PENDING) != 0u64 &&
                    rawReadU64(slot + SLOT_OFF_INIT_OWNER) == 0u64) {
                    nextHdr = hdr
                    break
                }
                i += 1
            }
            futexMutexUnlock(regLock)
            if (nextHdr == 0u64) { break }
            loaderRunImageGlobalInits(reg, nextHdr, tls)
        }
    }
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@C
public func loaderRunPendingInitializersAbi(tls: UInt64, _: UInt64, _: UInt64): UInt64 {
    return loaderRunPendingInitializers(tls)
}

// The callback lives in the loading image so dlopen uses its linker namespace.
// Dl_info.dli_fname is a pathname, whereas address points at binary metadata.
@When[env == "android" || env == "ohos"]
@FastNative
foreign func dladdr(address: UInt64, info: CPointer<UInt64>): Int32

@When[env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func retainImage(address: UInt64, retainer: UInt64): Bool {
    var info = VArray<UInt64, $4>(repeat: 0u64)
    if (unsafe { dladdr(address, CPointer<UInt64>(inout info)) } == 0i32 || info[0] == 0u64) {
        return false
    }
    return asmCallFn3(retainer, info[0], 2u64, 0u64) != 0u64 // RTLD_NOW
}

@When[env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func retainImage(address: UInt64, retainer: UInt64): Bool {
    // Non-mobile embedders provide an image notification callback.
    let _ = asmCallFn3(retainer, address, 2u64, 0u64)
    return true
}

// `MRT_LibraryOnLoadRetainedV1(address, enableGC, retainer)` (`CangjieRuntime.cpp:62-71`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLibraryOnLoadRetainedV1(address: UInt64, enableGC: UInt32, retainer: UInt64): UInt64 {
    if (address == 0u64 || retainer == 0u64) {
        return 0u64
    }
    if (!retainImage(address, retainer)) { return 0u64 }
    let ok = loaderLibraryOnLoad(address, enableGC)
    if (ok == 0u64) {
        return 0u64
    }
    let reg = loaderRegistryPeek()
    if (reg != 0u64) {
        let regLock = registryLock(reg)
        futexMutexLock(regLock)
        let sIdx = findSlotLocked(reg, address)
        if (sIdx >= 0) {
            let slot = loaderSlotAddr(reg, sIdx)
            rawWriteU64(slot + SLOT_OFF_RETAINER_FN, retainer)
            rawWriteU64(slot + SLOT_OFF_FLAGS, rawReadU64(slot + SLOT_OFF_FLAGS) | SLOT_FLAG_RETAINED)
        }
        futexMutexUnlock(regLock)
    }
    return 1u64
}

// Windows PE image registration lifecycle (direct Cangjie ABI from cjstart.o / cjstartdllentry.o).
// Returns a non-zero cookie (metadata header address) and stores it into *cookieSlot.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLibraryOnLoadPending(address: UInt64, enableGC: UInt32, cookieSlot: UInt64): UInt64 {
    if (address == 0u64 || cookieSlot == 0u64) {
        return 0u64
    }
    if (loaderLibraryOnLoad(address, enableGC) == 0u64) {
        rawWriteU64(cookieSlot, 0u64)
        return 0u64
    }
    rawWriteU64(cookieSlot, address)
    return address
}

// Completes Windows DLL attach: rolls back registration when DllMain fails (succeeded == 0).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLibraryNativeAttach(cookie: UInt64, succeeded: UInt32): UInt64 {
    if (cookie == 0u64) {
        return 0u64
    }
    if (succeeded == 0u32) {
        let _ = loaderLibraryUnLoad(cookie)
        return 0u64
    }
    return 1u64
}

// Detaches a previously registered Windows native image during CRT fini.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLibraryNativeDetach(cookie: UInt64): UInt64 {
    if (cookie == 0u64) {
        return 0u64
    }
    return loaderLibraryUnLoad(cookie)
}

// `MRT_LibraryUnLoad(address)` (`CangjieRuntime.cpp:91-98`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLibraryUnLoad(address: UInt64): UInt64 {
    if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_processExiting) }) != 0u32) { return 0u64 }
    if (address == 0u64) {
        return 0u64
    }
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    let lifeLock = unsafe { CPointer<FutexMutex>(inout g_imageLifecycleLock) }
    futexMutexLock(lifeLock)
    let regLock = registryLock(reg)
    futexMutexLock(regLock)
    var sIdx = findSlotLocked(reg, address)
    let self = piCurrentThreadId()
    // Another thread is still running this image's initializers: drop both locks,
    // which those initializers may need, and wait for them. An initializer that
    // unloads its own image proceeds; the init walk then stops.
    while (sIdx >= 0) {
        let owner = rawReadU64(loaderSlotAddr(reg, sIdx) + SLOT_OFF_INIT_OWNER)
        if (owner == 0u64 || owner == self) { break }
        futexMutexUnlock(regLock)
        futexMutexUnlock(lifeLock)
        let (safeIn, safeTok) = loaderEnterSafe()
        sysSchedYield()
        loaderLeaveSafe(safeIn, safeTok)
        if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_processExiting) }) != 0u32) { return 0u64 }
        futexMutexLock(lifeLock)
        futexMutexLock(regLock)
        sIdx = findSlotLocked(reg, address)
    }
    if (sIdx < 0) {
        futexMutexUnlock(regLock)
        futexMutexUnlock(lifeLock)
        return 0u64
    }
    let slot = loaderSlotAddr(reg, sIdx)
    let flags = rawReadU64(slot + SLOT_OFF_FLAGS)
    // Retained images keep their published metadata resident until process exit.
    if ((flags & SLOT_FLAG_RETAINED) != 0u64) {
        futexMutexUnlock(regLock)
        futexMutexUnlock(lifeLock)
        return 0u64
    }
    if (g_pendingInitHdr == address) { g_pendingInitHdr = 0u64 }
    var q = 0u64
    while (q < g_pendingInitCount) {
        if (g_pendingInitHdrs[Int64(q)] == address) {
            g_pendingInitHdrs[Int64(q)] = 0u64
        }
        q += 1u64
    }
    rawWriteU64(slot + SLOT_OFF_FLAGS, flags & !SLOT_FLAG_INIT_PENDING)
    futexMutexUnlock(regLock)
    let r1 = dynRemovePackagesForImage(address)
    let ok = loaderUnregisterImage(address)
    let r2 = loaderPurgeImageMetadata(address)
    let r3 = loaderPackageInitPurgeImage(address)
    futexMutexUnlock(lifeLock)
    if (ok) {
        return 1u64 | ((r1 + r2 + r3) & 0u64)
    }
    return (r1 + r2 + r3) & 0u64
}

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

// Binds an already-registered image header to a library name/handle (useful for
// dlopen callbacks, synthetic images, and platform loaders).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderBindLibraryImage(libName: UInt64, handle: UInt64, hdr: UInt64): UInt64 {
    if (libName == 0u64 || rawReadU8(libName) == 0u8) {
        return 0u64
    }
    let cat = dynCatalog()
    if (cat == 0u64) {
        return 0u64
    }
    let bn = dynBaseName(libName)
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    var entry = dynFindLibByBaseNameLocked(cat, bn)
    while (true) {
        // F1 (`BindWaitsForClosing`): never bind onto a CLOSING entry; drop the
        // catalog lock, yield in a GC-safe region, and re-lookup until cleared.
        if (entry != 0u64 && (rawReadU64(entry + DYN_L_FLAGS) & DYN_LIB_FLAG_CLOSING) != 0u64) {
            futexMutexUnlock(lock)
            let (safeIn, safeTok) = loaderEnterSafe()
            sysSchedYield()
            loaderLeaveSafe(safeIn, safeTok)
            futexMutexLock(lock)
            entry = dynFindLibByBaseNameLocked(cat, bn)
            continue
        }
        if (hdr != 0u64 && loaderImageSlot(hdr) == 0u64) {
            futexMutexUnlock(lock)
            if (loaderLibraryOnLoad(hdr, 1u32) == 0u64) {
                return 0u64
            }
            futexMutexLock(lock)
            entry = dynFindLibByBaseNameLocked(cat, bn)
            continue
        }
        break
    }
    if (entry == 0u64) {
        let libs = rawReadU64(cat + DYN_HDR_LIBS)
        let cnt = rawReadU64(cat + DYN_HDR_LIB_COUNT)
        var idx = DYN_MAX_LIBS
        var k = 0u64
        while (k < cnt) {
            if (rawReadU64(libs + k * DYN_LIB_BYTES + DYN_L_BASE_NAME) == 0u64) {
                idx = k
                break
            }
            k = k + 1u64
        }
        if (idx == DYN_MAX_LIBS && cnt < DYN_MAX_LIBS) {
            idx = cnt
            rawWriteU64(cat + DYN_HDR_LIB_COUNT, cnt + 1u64)
        }
        if (idx >= DYN_MAX_LIBS) { // BOUNDED_CACHE_OK: fail-closed; callers check 0u64 return and fail library load
            futexMutexUnlock(lock)
            return 0u64
        }
        entry = libs + idx * DYN_LIB_BYTES
        rawMemZero(entry, DYN_LIB_BYTES)
        rawWriteU64(entry + DYN_L_BASE_NAME, dynDupCStr(bn))
        rawWriteU64(entry + DYN_L_FULL_PATH, dynDupCStr(libName))
    }
    // F3 (`BindDropsDuplicate`): when a concurrent first-load already installed
    // a handle on `entry`, keep the winner's handle and close our duplicate
    // `handle` via `LOADER_HOOK_DLCLOSE` after releasing the catalog lock.
    var dupHandle = 0u64
    if (handle != 0u64) {
        if (rawReadU64(entry + DYN_L_HANDLE) == 0u64) {
            rawWriteU64(entry + DYN_L_HANDLE, handle)
        } else {
            dupHandle = handle
        }
    }
    var needAttach = false
    if (hdr != 0u64 && rawReadU64(entry + DYN_L_IMAGE_HDR) == 0u64) {
        rawWriteU64(entry + DYN_L_IMAGE_HDR, hdr)
        if ((loaderSlotGetFlags(hdr) & SLOT_FLAG_RETAINED) != 0u64) {
            rawWriteU64(entry + DYN_L_FLAGS, rawReadU64(entry + DYN_L_FLAGS) | DYN_LIB_FLAG_RETAINED)
        }
        needAttach = true
    }
    let bnCopy = rawReadU64(entry + DYN_L_BASE_NAME)
    futexMutexUnlock(lock)
    if (dupHandle != 0u64) {
        let dlcloseHook = loaderGetRuntimeHook(LOADER_HOOK_DLCLOSE)
        if (dlcloseHook != 0u64) {
            let _ = asmCallFn3(dlcloseHook, dupHandle, 0u64, 0u64)
        }
    }
    if (needAttach) {
        // Associate image's packages with this library's basename.
        let pkgCnt = dynAttachPackagesToLib(hdr, bnCopy)
        futexMutexLock(lock)
        if (rawReadU64(entry + DYN_L_IMAGE_HDR) == hdr &&
            (rawReadU64(entry + DYN_L_FLAGS) & DYN_LIB_FLAG_CLOSING) == 0u64) {
            rawWriteU64(entry + DYN_L_PKG_CNT, pkgCnt)
        }
        futexMutexUnlock(lock)
    }
    return entry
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

// Registers a named symbol for a library handle (pure-Cangjie fallback for `FindCJSymbol`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderRegisterLibrarySymbol(handle: UInt64, symName: UInt64, symAddr: UInt64): UInt64 {
    if (handle == 0u64 || symName == 0u64 || symAddr == 0u64) {
        return 0u64
    }
    let cat = dynCatalog()
    if (cat == 0u64) {
        return 0u64
    }
    let lock = dynLockPtr(cat)
    futexMutexLock(lock)
    let syms = rawReadU64(cat + DYN_HDR_SYMS)
    let cnt = rawReadU64(cat + DYN_HDR_SYM_COUNT)
    var freeIdx = DYN_MAX_SYMS
    var i = 0u64
    while (i < cnt) {
        let e = syms + i * DYN_SYM_BYTES
        let h = rawReadU64(e + DYN_S_HANDLE)
        if (h == 0u64) {
            if (freeIdx == DYN_MAX_SYMS) { freeIdx = i }
        } else if (h == handle && omCStrEquals(rawReadU64(e + DYN_S_NAME), symName)) {
            rawWriteU64(e + DYN_S_ADDR, symAddr)
            futexMutexUnlock(lock)
            return 1u64
        }
        i = i + 1u64
    }
    if (freeIdx == DYN_MAX_SYMS && cnt >= DYN_MAX_SYMS) { // BOUNDED_CACHE_OK: fail-closed; returns 0u64 status (1u64 on success), slots reused on unload
        futexMutexUnlock(lock)
        return 0u64
    }
    // Own the name before touching the table so a failed copy publishes nothing.
    let nameCopy = dynDupCStr(symName)
    if (nameCopy == 0u64) {
        futexMutexUnlock(lock)
        return 0u64
    }
    var idx = freeIdx
    if (idx == DYN_MAX_SYMS) {
        if (cnt >= DYN_MAX_SYMS) { // BOUNDED_CACHE_OK: fail-closed; returns 0u64 status (1u64 on success), slots reused on unload
            futexMutexUnlock(lock)
            return 0u64
        }
        idx = cnt
        rawWriteU64(cat + DYN_HDR_SYM_COUNT, cnt + 1u64)
    }
    let e = syms + idx * DYN_SYM_BYTES
    rawWriteU64(e + DYN_S_HANDLE, handle)
    rawWriteU64(e + DYN_S_NAME, nameCopy)
    rawWriteU64(e + DYN_S_ADDR, symAddr)
    futexMutexUnlock(lock)
    return 1u64
}

// ---------------------------------------------------------------------------
// Dynamic Library C API (`LoadCJLibrary*`, `InitCJLibrary`, `FindCJSymbol`, `UnloadCJLibrary`)
// ---------------------------------------------------------------------------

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
