// Process-wide ZGC heap state: layout, locks, binding, mutator attachment and shutdown.
// 
// Entries bound to C `void` symbols return `UInt64` (0u64). A `Unit` return would add
// a hidden sret pointer and shift the C arguments.

package rt_zgc_cycle

import rt_sched.{schedLiveReleaseFallbackTlsSlot}
import rt_asm.{cjTrap}
import rt_sys.{
    vmemCommitAnon, vmemRelease, sysGetTid, sysCarrierTls, sysInstallCarrierTlsGetter, TLD_OFFSET_MUTATOR,
    osAddrWakeAll32
}
import rt_mem.{
    SpinLock, spinLockInit, spinLockAcquire, spinLockRelease, atomicLoadAcquireU32, atomicStoreReleaseU32,
    atomicCasValU64, zxLoadU64, FutexMutex, futexMutexInit, futexMutexLock, futexMutexUnlock
}
import rt_zgc.{
    zU64ToBytePtr, Z_GRANULE_SIZE, zGlobalsPublishMasks, zGlobalsPublishHeapRange, zGlobalsClearHeapRanges,
    g_cjHeapRangeCount, g_cjHeapStart, g_cjHeapEnd
}

// Default standalone ZGC heap sizing when lazily initialized on first allocation.
const ZRT_DEFAULT_MAX_CAPACITY: UInt64 = 256u64 * 1024u64 * 1024u64
public const ZRT_DEFAULT_TENURING: UInt64 = 2u64

// Offsets inside the global runtime state slab:
const ZRS_INIT_LOCK: UInt64 = 0u64            // FutexMutex
const ZRS_EXPORT_LOCK: UInt64 = 64u64         // SpinLock
const ZRS_REF_LOCK: UInt64 = 128u64           // SpinLock
const ZRS_STATIC_LOCK: UInt64 = 192u64        // SpinLock
const ZRS_DEDUP_LOCK: UInt64 = 256u64         // SpinLock
const ZRS_HEAP: UInt64 = 320u64               // bound ZGC heap handle h
const ZRS_HEAP_OWNED: UInt64 = 328u64         // 1 if created lazily by zRuntimeHeapInit
const ZRS_DEFAULT_MUTATOR: UInt64 = 336u64    // fallback mutator
const ZRS_RUNNING: UInt64 = 344u64            // UInt32: 1 while runtime running

// ReferenceProcessor callbacks & futex wakeup state
const ZRS_REF_REG_FN: UInt64 = 352u64
const ZRS_REF_HANDLER_FN: UInt64 = 360u64
const ZRS_REF_FINALIZER_FN: UInt64 = 368u64
const ZRS_REF_HANDLER_STATE: UInt64 = 376u64  // 0=WAITING, 1=BOUND, 2=UNAVAILABLE
const ZRS_PENDING_FUTEX: UInt64 = 384u64      // UInt32 futex epoch for pending queue

// Off-heap table base pointers
const ZRS_EXPORT_TABLE: UInt64 = 400u64       // ExportHandleEntry
const ZRS_EXPORT_FREE: UInt64 = 408u64        // head index + 1 (0 = empty)
const ZRS_EXPORT_COUNT: UInt64 = 416u64       // high-water mark
const ZRS_FINALIZER_TABLE: UInt64 = 424u64    // UInt64 colored slots
const ZRS_FINALIZER_COUNT: UInt64 = 432u64
const ZRS_PENDING_QUEUE: UInt64 = 440u64      // UInt64 colored slots
const ZRS_PENDING_HEAD: UInt64 = 448u64
const ZRS_PENDING_TAIL: UInt64 = 456u64
const ZRS_WEAKREF_TABLE: UInt64 = 464u64      // UInt64 weakref object slots
const ZRS_WEAKREF_COUNT: UInt64 = 472u64
const ZRS_STATIC_TABLE: UInt64 = 480u64       // UInt64 slot addresses
const ZRS_STATIC_COUNT: UInt64 = 488u64
const ZRS_DEDUP_TABLE: UInt64 = 496u64        // DedupEntry[ZRT_DEDUP_CAP]

// Per-TID -> Mutator mapping table inside state slab (ZRT_TID_SLOTS x 16 bytes @ 1024)
const ZRS_TID_MAP: UInt64 = 1024u64
const ZRT_TID_SLOTS: UInt64 = Z_MAX_MUTATORS - 1u64
const ZRT_STATE_BYTES: UInt64 = (ZRS_TID_MAP + ZRT_TID_SLOTS * 16u64 + 4095u64) & (!4095u64)

// Capacities (all powers of two)
const ZRT_EXPORT_ENTRY_BYTES: UInt64 = 32u64
const ZRS_STATIC_CAP: UInt64 = 504u64
const ZRS_EXPORT_CAP: UInt64 = 512u64
const ZRS_FINALIZER_CAP: UInt64 = 520u64
const ZRS_WEAKREF_CAP: UInt64 = 528u64
const ZRS_PENDING_CAP: UInt64 = 536u64
const ZRS_CONFIGURED_MAX: UInt64 = 544u64
const ZRS_ROOT_RANGES: UInt64 = 552u64        // intrusive list of temporary off-heap root ranges
const ZRT_INITIAL_CAP: UInt64 = 1024u64
const ZRT_DEDUP_CAP: UInt64 = 4096u64
const ZRT_DEDUP_MASK: UInt64 = ZRT_DEDUP_CAP - 1u64
const ZRT_DEDUP_ENTRY_BYTES: UInt64 = 16u64 // { hash: UInt64, coloredRef: UInt64 }

// ExportHandleEntry layout (32 bytes):
//   +0 : coloredRef (UInt64, ZGC colored pointer)
//   +8 : generation (UInt32) | occupied (UInt8 @ +12) | active (UInt8 @ +13)
//   +16: nextFree (UInt64, 1-based index or 0)
const ZEXP_REF: UInt64 = 0u64
const ZEXP_GEN: UInt64 = 8u64
const ZEXP_OCCUPIED: UInt64 = 12u64
const ZEXP_ACTIVE: UInt64 = 13u64
const ZEXP_NEXT_FREE: UInt64 = 16u64
public const Z_INVALID_EXPORT_HANDLE: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

// TypeTemplate finalizer offset (`object_model.cj:28`)
const Z_TT_FINALIZER_OFFSET: UInt64 = 32u64

// Global pointer to off-heap runtime state slab (zero-initialized BSS).
var g_zRuntimeState: UInt64 = 0u64

// Opt-in GC stress & slab fill controls (zero overhead when 0).
public var g_zGcStress: UInt64 = 0u64
public var g_zPoisonSlab: UInt64 = 0u64
var g_zGcStressRefills: UInt64 = 0u64
public var g_zPoisonPageBytesTotal: UInt64 = 0u64
public var g_zPoisonPageEvents: UInt64 = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeSetGcStress(level: UInt64): Unit {
    g_zGcStress = level
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeSetPoisonSlab(enabled: UInt64): Unit {
    g_zPoisonSlab = enabled
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRtStatePeek(): UInt64 {
    return zxLoadU64(unsafe { CPointer<UInt64>(inout g_zRuntimeState) })
}

// Registration can wait for an entire collection. Never wait here while running.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRegistryLock(s: UInt64): CPointer<FutexMutex> {
    return CPointer<FutexMutex>(zU64ToBytePtr(s + ZRS_INIT_LOCK))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRtLock(s: UInt64, off: UInt64): Unit {
    spinLockAcquire(CPointer<SpinLock>(zU64ToBytePtr(s + off)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRtUnlock(s: UInt64, off: UInt64): Unit {
    spinLockRelease(CPointer<SpinLock>(zU64ToBytePtr(s + off)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRtState(): UInt64 {
    let existing = zRtStatePeek()
    if (existing != 0u64) {
        return existing
    }
    let s = vmemCommitAnon(ZRT_STATE_BYTES)
    if (s == 0u64) {
        return 0u64
    }
    futexMutexInit(zRegistryLock(s))
    spinLockInit(CPointer<SpinLock>(zU64ToBytePtr(s + ZRS_EXPORT_LOCK)))
    spinLockInit(CPointer<SpinLock>(zU64ToBytePtr(s + ZRS_REF_LOCK)))
    spinLockInit(CPointer<SpinLock>(zU64ToBytePtr(s + ZRS_STATIC_LOCK)))
    spinLockInit(CPointer<SpinLock>(zU64ToBytePtr(s + ZRS_DEDUP_LOCK)))
    zSt32(s + ZRS_RUNNING, 1u64)
    let winner = atomicCasValU64(unsafe { CPointer<UInt64>(inout g_zRuntimeState) }, 0u64, s)
    if (winner != 0u64) {
        let _ = vmemRelease(s, ZRT_STATE_BYTES)
        return winner
    }
    return s
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zRuntimeBoundHeap(): UInt64 {
    let s = zRtStatePeek()
    if (s == 0u64) {
        return 0u64
    }
    return zLdAcq(s + ZRS_HEAP)
}

// Binds an externally created ZGC heap `h` and optional bootstrap mutator `m`
// as the live runtime heap for all `zMcc*` calls. Pass `h == 0` to unbind.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRuntimeHeapBind(h: UInt64, m: UInt64): UInt64 {
    let s = zRtState()
    if (s == 0u64) {
        return 0u64
    }
    futexMutexLock(zRegistryLock(s))
    zSt(s + ZRS_HEAP_OWNED, 0u64)
    zStRel(s + ZRS_DEFAULT_MUTATOR, m)
    // Reset per-TID cache entries to bind current thread cleanly.
    var i: UInt64 = 0u64
    while (i < ZRT_TID_SLOTS) {
        let entry = s + ZRS_TID_MAP + i * 16u64
        zSt(entry, 0u64)
        zSt(entry + 8u64, 0u64)
        i = i + 1u64
    }
    if (h != 0u64) {
        let base = zLd(h + ZH_HEAP_BASE)
        let vsize = zLd(h + ZH_VIRTUAL_SIZE)
        if (!zGlobalsPublishHeapRange(base, base + vsize)) { cjTrap() }
        zGlobalsPublishMasks(zColor(h))
        if (m != 0u64) {
            let tid = UInt64(Int64(sysGetTid()))
            zSt(s + ZRS_TID_MAP, tid)
            zSt(s + ZRS_TID_MAP + 8u64, m)
        }
        zSt32(s + ZRS_RUNNING, 1u64)
    } else {
        zGlobalsClearHeapRanges()
    }
    zStRel(s + ZRS_HEAP, h)
    futexMutexUnlock(zRegistryLock(s))
    return h
}

// Explicitly initializes a standalone live ZGC heap and bootstrap mutator.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRuntimeHeapInit(maxCapacity: UInt64, virtualSize: UInt64, tenuringThreshold: UInt64): UInt64 {
    let s = zRtState()
    if (s == 0u64) {
        return 0u64
    }
    let cur = zLdAcq(s + ZRS_HEAP)
    if (cur != 0u64) {
        return cur
    }
    futexMutexLock(zRegistryLock(s))
    let again = zLdAcq(s + ZRS_HEAP)
    if (again != 0u64) {
        futexMutexUnlock(zRegistryLock(s))
        return again
    }
    let shift = if (maxCapacity <= 512u64 * 1024u64 * 1024u64) { 16u64 } else { 18u64 }
    let h = zCreateWithGranules(maxCapacity, virtualSize, tenuringThreshold, shift)
    if (h == 0u64) {
        futexMutexUnlock(zRegistryLock(s))
        return 0u64
    }
    let m = zMutatorCreate(h, 64u64)
    if (m == 0u64) {
        zHeapDestroy(h)
        futexMutexUnlock(zRegistryLock(s))
        return 0u64
    }
    zMutatorResume(m)
    let base = zLd(h + ZH_HEAP_BASE)
    let vsize = zLd(h + ZH_VIRTUAL_SIZE)
    // Generated load/store barriers check range zero inline and call a
    // helper for ranges 1..n. The bootstrap arena can be registered before
    // the live heap. Preserve it, but put the mutator heap first while
    // still under the initialization lock, before publishing ZRS_HEAP.
    if (g_cjHeapRangeCount == 1u64 && g_cjHeapStart != base) {
        let start = g_cjHeapStart
        let end = g_cjHeapEnd
        zGlobalsClearHeapRanges()
        if (!zGlobalsPublishHeapRange(base, base + vsize)) { cjTrap() }
        if (!zGlobalsPublishHeapRange(start, end)) { cjTrap() }
    } else {
        if (!zGlobalsPublishHeapRange(base, base + vsize)) { cjTrap() }
    }
    zGlobalsPublishMasks(zColor(h))
    let tid = UInt64(Int64(sysGetTid()))
    zSt(s + ZRS_TID_MAP, tid)
    zSt(s + ZRS_TID_MAP + 8u64, m)
    zSt(s + ZRS_HEAP_OWNED, 1u64)
    zStRel(s + ZRS_DEFAULT_MUTATOR, m)
    zSt32(s + ZRS_RUNNING, 1u64)
    zStRel(s + ZRS_HEAP, h)
    futexMutexUnlock(zRegistryLock(s))
    return h
}

// Resolve sizing before publishing runtime initialization. Keep binding
// lazy so the first mutator belongs to the thread entering managed code.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeConfigureHeap(bytes: UInt64): Bool {
    let s = zRtState()
    if (s == 0u64) { return false }
    let max = if (bytes == 0u64) { ZRT_DEFAULT_MAX_CAPACITY } else { zAlign(bytes, Z_GRANULE_SIZE) }
    // Image initialization needs separate pinned and eden pages. A
    // collection can retire eden while initializers still need a fresh
    // page, before they can handle allocation failure.
    let minimum = 3u64 * Z_GRANULE_SIZE
    zStRel(s + ZRS_CONFIGURED_MAX, if (max < minimum) { minimum } else { max })
    return true
}

// Ensures a live ZGC heap exists, lazily initializing one on first call.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zRuntimeEnsureHeap(): UInt64 {
    let existing = zRuntimeBoundHeap()
    if (existing != 0u64) {
        return existing
    }
    let configured = zMccGetMaxHeapSize()
    let max = if (configured != 0u64) { configured } else { ZRT_DEFAULT_MAX_CAPACITY }
    return zRuntimeHeapInit(max, max * 2u64, ZRT_DEFAULT_TENURING)
}

// Retired carriers remain in the heap handshake registry in the safe
// state. Reuse their private mutator only after the old owner has parked.
const ZRT_RETIRED_TID: UInt64 = 0xffff_ffff_ffff_ffffu64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeDetach(m: UInt64): Unit {
    if (m == 0u64) { return }
    let s = zRtState()
    // Leave the stack, TLS and buffer intact until the driver finishes.
    // A native callback may already be parked with a published snapshot.
    if (!zMutatorIsParked(m)) { zMutatorPark(m) }
    futexMutexLock(zRegistryLock(s))
    zMutatorFlush(m)
    // A stats reader may be sampling the carrier-owned buffer. Once
    // detached the carrier can immediately unmap its TLS.
    let h = zLd(m + ZM_HEAP)
    zLock(h, ZH_ALLOC_LOCK)
    zRetireTLAB(m, false)
    zSt(m + ZM_TLAB, 0u64)
    zUnlock(h, ZH_ALLOC_LOCK)
    zLocalDetach()
    schedLiveReleaseFallbackTlsSlot()
    zSt(m + ZM_TASK, 0u64)
    zSt(m + ZM_THREAD_SLOT, 0u64)
    zSt(m + ZM_STACK_BASE, 0u64)
    zSt(m + ZM_STACK_LOW, 0u64)
    zStRel(m + ZM_CARRIER_POLL, 0u64)
    zZero(m + ZM_PARK_FRAME, ZM_ROOTS - ZM_PARK_FRAME + zLd(m + ZM_ROOT_COUNT) * 8u64)
    // A private eden is transferable under the registry lock. Mark start
    // retires all edens, including those belonging to parked carriers.
    var i = 0u64
    while (i < ZRT_TID_SLOTS) {
        let e = s + ZRS_TID_MAP + i * 16u64
        if (zLd(e + 8u64) == m) {
            zStRel(e, ZRT_RETIRED_TID)
            break
        }
        i += 1u64
    }
    futexMutexUnlock(zRegistryLock(s))
}

// Supplied by rt_api after pthread key creation. Standalone users keep
// the TID map and do not need to link the image loader or pthreads.
var g_zImageRoots = 0u64
var g_zFinalizerStarter = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeSetFinalizerStarter(starter: UInt64): Unit {
    // A retained heap can be reused after explicit FiniCJRuntime.
    if (starter != 0u64) {
        let s = zRtStatePeek()
        if (s != 0u64) { atomicStoreReleaseU32(zU32Ptr(s + ZRS_RUNNING), 1u32) }
    }
    g_zFinalizerStarter = starter
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeSignalReferenceStop(): Unit {
    let s = zRtStatePeek()
    if (s == 0u64) { return }
    zRtLock(s, ZRS_REF_LOCK)
    let futexPtr = CPointer<UInt32>(zU64ToBytePtr(s + ZRS_PENDING_FUTEX))
    let cur = atomicLoadAcquireU32(futexPtr)
    atomicStoreReleaseU32(futexPtr, cur + 1u32)
    // An acquire load observing shutdown must also see the new wait epoch.
    atomicStoreReleaseU32(CPointer<UInt32>(zU64ToBytePtr(s + ZRS_RUNNING)), 0u32)
    zRtUnlock(s, ZRS_REF_LOCK)
    let _ = osAddrWakeAll32(futexPtr)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeInstallHooks(tlsGetter: UInt64, imageRoots: UInt64): Unit {
    if (tlsGetter == 0u64) {
        zStopDriver(zRuntimeBoundHeap())
        if (g_frameLookup != 0u64) { zInstallFrameLookup(0u64) }
    }
    sysInstallCarrierTlsGetter(tlsGetter)
    g_zImageRoots = imageRoots
}

// Returns the ZGC mutator handle for the current OS thread, creating one if needed.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zRuntimeCurrentMutator(h: UInt64): UInt64 {
    let tls = sysCarrierTls()
    if (tls != 0u64 && h != 0u64) {
        let m = zLd(tls + TLD_OFFSET_MUTATOR)
        if (m != 0u64 && zLd(m + ZM_HEAP) == h) { return m }
    }
    return zRuntimeAttach(h, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeAttach(h: UInt64, base: UInt64, threadSlot: UInt64, poll: UInt64): UInt64 {
    let s = zRtState()
    if (s == 0u64 || h == 0u64) {
        return 0u64
    }
    let tid = UInt64(Int64(sysGetTid()))
    var i: UInt64 = 0u64
    while (i < ZRT_TID_SLOTS) {
        let entry = s + ZRS_TID_MAP + i * 16u64
        let etid = zLdAcq(entry)
        if (etid == tid) {
            let m = zLdAcq(entry + 8u64)
            if (base == 0u64) { return m }
            // The bootstrap thread can own a mutator before carrier setup.
            if (!zMutatorIsParked(m)) { zMutatorPark(m) }
            break
        }
        if (etid == 0u64) {
            break
        }
        i = i + 1u64
    }
    futexMutexLock(zRegistryLock(s))
    // A retired entry can precede a still-bound bootstrap owner.
    if (i == ZRT_TID_SLOTS || zLd(s + ZRS_TID_MAP + i * 16u64) != tid) { i = 0u64 }
    while (i < ZRT_TID_SLOTS) {
        let entry = s + ZRS_TID_MAP + i * 16u64
        let etid = zLd(entry)
        if (etid == tid) {
            let m = zLd(entry + 8u64)
            if (base != 0u64) {
                zBindCarrierStack(m, base, threadSlot, poll)
                zMutatorResume(m)
            }
            futexMutexUnlock(zRegistryLock(s))
            return m
        }
        if (etid == 0u64 || etid == ZRT_RETIRED_TID) {
            let m = if (etid == 0u64) { zMutatorCreate(h, 64u64) } else { zLd(entry + 8u64) }
            if (m != 0u64) {
                zBindCarrierStack(m, base, threadSlot, poll)
                zMutatorResume(m)
                zStRel(entry + 8u64, m)
                zStRel(entry, tid)
                futexMutexUnlock(zRegistryLock(s))
                return m
            }
            break
        }
        i = i + 1u64
    }
    futexMutexUnlock(zRegistryLock(s))
    return 0u64
}

// Cleanly tears down runtime tables and destroys owned heap (for tests & shutdown).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRuntimeHeapShutdown(): UInt64 {
    let s = zRtStatePeek()
    if (s == 0u64) {
        return 0u64
    }
    zRuntimeSignalReferenceStop()
    let heap = zLdAcq(s + ZRS_HEAP)
    if (heap != 0u64 && zLdAcq(heap + ZH_DRIVER) != 0u64) {
        let m = zRuntimeCurrentMutator(heap)
        if (m != 0u64 && !zMutatorIsParked(m)) { zMutatorPark(m) }
        zStopDriver(heap)
    }
    zLocalAllocatorShutdown()

    let expTbl = zLd(s + ZRS_EXPORT_TABLE)
    if (expTbl != 0u64) {
        let _ = vmemRelease(expTbl, zLd(s + ZRS_EXPORT_CAP) * ZRT_EXPORT_ENTRY_BYTES)
        zSt(s + ZRS_EXPORT_TABLE, 0u64)
    }
    let finTbl = zLd(s + ZRS_FINALIZER_TABLE)
    if (finTbl != 0u64) {
        let _ = vmemRelease(finTbl, zLd(s + ZRS_FINALIZER_CAP) * 8u64)
        zSt(s + ZRS_FINALIZER_TABLE, 0u64)
    }
    let pendQ = zLd(s + ZRS_PENDING_QUEUE)
    if (pendQ != 0u64) {
        let _ = vmemRelease(pendQ, zLd(s + ZRS_PENDING_CAP) * 8u64)
        zSt(s + ZRS_PENDING_QUEUE, 0u64)
    }
    let weakTbl = zLd(s + ZRS_WEAKREF_TABLE)
    if (weakTbl != 0u64) {
        let _ = vmemRelease(weakTbl, zLd(s + ZRS_WEAKREF_CAP) * 8u64)
        zSt(s + ZRS_WEAKREF_TABLE, 0u64)
    }
    let staticTbl = zLd(s + ZRS_STATIC_TABLE)
    if (staticTbl != 0u64) {
        let _ = vmemRelease(staticTbl, zLd(s + ZRS_STATIC_CAP) * 8u64)
        zSt(s + ZRS_STATIC_TABLE, 0u64)
    }
    let dedupTbl = zLd(s + ZRS_DEDUP_TABLE)
    if (dedupTbl != 0u64) {
        let _ = vmemRelease(dedupTbl, ZRT_DEDUP_CAP * ZRT_DEDUP_ENTRY_BYTES)
        zSt(s + ZRS_DEDUP_TABLE, 0u64)
    }
    let h = zLd(s + ZRS_HEAP)
    let owned = zLd(s + ZRS_HEAP_OWNED)
    zStRel(s + ZRS_HEAP, 0u64)
    zStRel(s + ZRS_DEFAULT_MUTATOR, 0u64)
    zGlobalsClearHeapRanges()
    g_zRuntimeState = 0u64
    let _ = vmemRelease(s, ZRT_STATE_BYTES)
    if (h != 0u64 && owned != 0u64) {
        zHeapDestroy(h)
    }
    return 0u64
}
