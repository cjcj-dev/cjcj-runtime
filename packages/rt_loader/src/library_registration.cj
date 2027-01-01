// Image load and unload callbacks, deferred initializers and host symbol registration.

package rt_loader

import rt_asm.{asmCallFn3, asmCallFn3WithTls}
import rt_sys.{sysSchedYield}
import rt_mem.{
    atomicLoadAcquireU32, atomicStoreReleaseU32, FutexMutex, futexMutexLock, futexMutexUnlock, rawReadU8,
    rawReadU64, rawWriteU64, rawMemZero
}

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
        if (idx == DYN_MAX_LIBS) { idx = cnt }
        if (idx >= DYN_MAX_LIBS) { // BOUNDED_CACHE_OK: fail-closed; callers check 0u64 return and fail library load
            futexMutexUnlock(lock)
            return 0u64
        }
        // A NULL base name marks a free slot, so own both names before touching the table.
        let baseCopy = dynDupCStr(bn)
        let pathCopy = dynDupCStr(libName)
        if (baseCopy == 0u64 || pathCopy == 0u64) {
            futexMutexUnlock(lock)
            return 0u64
        }
        if (idx == cnt) { rawWriteU64(cat + DYN_HDR_LIB_COUNT, cnt + 1u64) }
        entry = libs + idx * DYN_LIB_BYTES
        rawMemZero(entry, DYN_LIB_BYTES)
        rawWriteU64(entry + DYN_L_BASE_NAME, baseCopy)
        rawWriteU64(entry + DYN_L_FULL_PATH, pathCopy)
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
