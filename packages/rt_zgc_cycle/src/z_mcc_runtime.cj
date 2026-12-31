// rt_zgc_cycle - Global live ZGC heap binding, GC control, heap telemetry,
// weak/finalizer reference processing, export handles, cross-VM barrier,
// static root registry, string deduplication, and heap dump.
//
// HotSpot ZGC & Cangjie Runtime anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zReferenceProcessor.cpp
//   - reference/jdk/src/hotspot/share/gc/z/zCollectedHeap.cpp
//   - wt_008_int_rt/runtime/src/CompilerCalls.cpp (lines 721-760, 954, 3201-3219)
//   - wt_008_int_rt/runtime/src/Heap/z/zReferenceProcessor.cpp:767-798
//   - wt_008_int_rt/runtime/src/Heap/z/zRootsIterator.hpp:185-245
//   - wt_008_int_rt/runtime/src/Heap/z/zCrossVM.cpp:436-453
//
// ABI rule: every pure-Cangjie entry bound to a C `void` symbol returns `UInt64`
// (0u64) so there is no hidden Unit sret pointer shifting C arguments.

package rt_zgc_cycle

import rt_sched.{
    schedCarrierWait, schedMonotonicNanos,
    g_fallbackTlsSlab, FALLBACK_TLS_MAX, FALLBACK_TLS_SLOT_BYTES,
    FALLBACK_TLS_OFF_TID, FALLBACK_TLS_OFF_OBJ, schedLiveReleaseFallbackTlsSlot
}
import rt_asm.{cjTrap, asmCallFn3, asmCallFn3WithTls, asmRtRootSlot, RT_ROOT_SLOT_EH_TABLE}
import rt_sys.{
    vmemCommitAnon, vmemRelease, sysGetTid, sysCarrierTls, sysInstallCarrierTlsGetter, TLD_OFFSET_MUTATOR, sysWrite,
    KernelTimespec, osAddrWait32, osAddrWaitTimed32, osAddrWakeAll32
}
import rt_mem.{
    rawMemCopy, rawMemMove,
    SpinLock, spinLockInit, spinLockAcquire, spinLockRelease,
    atomicLoadAcquireU32, atomicStoreReleaseU32, atomicLoadAcquireU64, atomicCasValU64,
    FutexMutex, futexMutexInit, futexMutexLock, futexMutexUnlock
}
import rt_obj.{
    OBJECT_HEADER_SIZE, ARRAY_HEADER_SIZE, TI64_TYPE_ARGS_NUM_OFFSET,
    TI64_SOURCE_GENERIC_OFFSET, TI64_INSTANCE_SIZE_OFFSET, TYPE_KIND_RAWARRAY
}
import rt_zgc.{
    ZAddress, zU64ToBytePtr, Z_GRANULE_SIZE,
    zGlobalsPublishMasks, zGlobalsPublishHeapRange, zGlobalsClearHeapRanges,
    zGlobalsIsHeapAddress, g_cjHeapRangeCount, g_cjHeapStart, g_cjHeapEnd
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

// =============================================================================
// Static Root Slot Registry (tracks native/global slots written via WriteStaticRef)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zStaticBucket(tbl: UInt64, mask: UInt64, key: UInt64): UInt64 {
    var hash = key >> 3u64
    hash = (hash ^ (hash >> 16u64)) * 0x9e3779b97f4a7c15u64
    var i = (hash ^ (hash >> 32u64)) & mask
    while (zLd(tbl + i * 8u64) != 0u64 && zLd(tbl + i * 8u64) != key) {
        i = (i + 1u64) & mask
    }
    return tbl + i * 8u64
}

// Marking without a complete work list or root set can free live objects.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zGrowTable(s: UInt64, table: UInt64, capacity: UInt64, stride: UInt64): UInt64 {
    let old = zLd(s + table)
    let cap = zLd(s + capacity)
    let next = if (cap == 0u64) { ZRT_INITIAL_CAP } else { cap << 1u64 }
    let tbl = vmemCommitAnon(next * stride)
    if (tbl == 0u64) { cjTrap() }
    if (old != 0u64) {
        if (table == ZRS_STATIC_TABLE) {
            var i = 0u64
            while (i < cap) {
                let key = zLd(old + i * 8u64)
                if (key != 0u64) { zSt(zStaticBucket(tbl, next - 1u64, key), key) }
                i += 1u64
            }
        } else {
            rawMemCopy(tbl, old, cap * stride)
        }
        let _ = vmemRelease(old, cap * stride)
    }
    zSt(s + table, tbl)
    zSt(s + capacity, next)
    return tbl
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zStaticRootRegister(slotAddr: UInt64): Unit {
    if (slotAddr == 0u64) { return }
    let s = zRtState()
    zRtLock(s, ZRS_STATIC_LOCK)
    var tbl = zLd(s + ZRS_STATIC_TABLE)
    let count = zLd(s + ZRS_STATIC_COUNT)
    if (count * 2u64 >= zLd(s + ZRS_STATIC_CAP)) {
        tbl = zGrowTable(s, ZRS_STATIC_TABLE, ZRS_STATIC_CAP, 8u64)
    }
    let bucket = zStaticBucket(tbl, zLd(s + ZRS_STATIC_CAP) - 1u64, slotAddr)
    if (zLd(bucket) == 0u64) {
        zSt(bucket, slotAddr)
        zSt(s + ZRS_STATIC_COUNT, count + 1u64)
    }
    zRtUnlock(s, ZRS_STATIC_LOCK)
}

// Restore the probe chain after removing a duplicate of an unloaded slot.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRemoveStatic(s: UInt64, key: UInt64): Unit {
    let tbl = zLd(s + ZRS_STATIC_TABLE)
    if (tbl == 0u64) { return }
    let mask = zLd(s + ZRS_STATIC_CAP) - 1u64
    let bucket = zStaticBucket(tbl, mask, key)
    if (zLd(bucket) == 0u64) { return }
    zSt(s + ZRS_STATIC_COUNT, zLd(s + ZRS_STATIC_COUNT) - 1u64)
    zSt(bucket, 0u64)
    var i = (((bucket - tbl) >> 3u64) + 1u64) & mask
    while (zLd(tbl + i * 8u64) != 0u64) {
        let entry = zLd(tbl + i * 8u64)
        zSt(tbl + i * 8u64, 0u64)
        zSt(zStaticBucket(tbl, mask, entry), entry)
        i = (i + 1u64) & mask
    }
}

// A zero context denotes unload. Otherwise bit 0 of the page-aligned
// heap distinguishes marking from remapping. Both tables contain NativeSlot*.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zVisitStaticTable(tbl: UInt64, count: UInt64, context: UInt64): UInt64 {
    let h = context & !1u64
    let mark = context != h
    let s = zRtStatePeek()
    if (s == 0u64 || tbl == 0u64) { return 0u64 }
    zRtLock(s, ZRS_STATIC_LOCK)
    zVisitStaticTableLocked(s, tbl, count, h, mark)
    zRtUnlock(s, ZRS_STATIC_LOCK)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zVisitStaticTableLocked(s: UInt64, tbl: UInt64, count: UInt64, h: UInt64, mark: Bool): Unit {
    var i = 0u64
    while (i < count) {
        let slot = zLd(tbl + i * 8u64)
        i += 1u64
        if (slot == 0u64) { continue }
        if (h == 0u64) {
            zRemoveStatic(s, slot)
            continue
        }
        let raw = zLdAcq(slot)
        if (raw == 0u64) { continue }
        if (zOffsetOf(h, raw) < zLd(h + ZH_VIRTUAL_SIZE)) {
            // A pre-barrier plain heap address cannot be lazily healed.
            if (mark) { zPinRoot(h, raw) }
        } else if (zOffsetOf(h, raw >> 16u64) < zLd(h + ZH_VIRTUAL_SIZE)) {
            if (mark) {
                let _ = zMarkField(h, slot, h + ZH_DRIVER_TLS)
            } else {
                let _ = zLoadBarrier(h, slot)
            }
        }
    }
}

// =============================================================================
// Export Handles & Cross-VM Barrier (zRootsIterator.hpp:185-245, zCrossVM.cpp:441-453)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zEnsureExportTableLocked(s: UInt64): UInt64 {
    if (zLd(s + ZRS_EXPORT_FREE) == 0u64 && zLd(s + ZRS_EXPORT_COUNT) == zLd(s + ZRS_EXPORT_CAP)) {
        return zGrowTable(s, ZRS_EXPORT_TABLE, ZRS_EXPORT_CAP, ZRT_EXPORT_ENTRY_BYTES)
    }
    let tbl = zLd(s + ZRS_EXPORT_TABLE)
    return tbl
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPackExportHandle(index: UInt64, gen: UInt64): UInt64 {
    return ((gen & 0xFFFF_FFFFu64) << 32u64) | (index & 0xFFFF_FFFFu64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zResolveExportIndexLocked(s: UInt64, tbl: UInt64, handle: UInt64): UInt64 {
    if (tbl == 0u64 || handle == Z_INVALID_EXPORT_HANDLE) {
        return Z_INVALID_EXPORT_HANDLE
    }
    let idx = handle & 0xFFFF_FFFFu64
    let gen = handle >> 32u64
    if (idx >= zLd(s + ZRS_EXPORT_COUNT) || gen == 0u64) {
        return Z_INVALID_EXPORT_HANDLE
    }
    let entry = tbl + idx * ZRT_EXPORT_ENTRY_BYTES
    if (zLd8(entry + ZEXP_OCCUPIED) == 0u64 || zLd32(entry + ZEXP_GEN) != gen) {
        return Z_INVALID_EXPORT_HANDLE
    }
    return idx
}

// CJ_MCC_CreateExportHandle(BaseObject* obj) -> U64
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccCreateExportHandle(obj: UInt64): UInt64 {
    if (obj == 0u64 || !zGlobalsIsHeapAddress(obj)) {
        return Z_INVALID_EXPORT_HANDLE
    }
    let h = zRuntimeEnsureHeap()
    let s = zRtState()
    if (h == 0u64 || s == 0u64) {
        return Z_INVALID_EXPORT_HANDLE
    }
    let cfg = zColor(h)
    let colored = cfg.storeGood(ZAddress.make(obj)).raw
    zRtLock(s, ZRS_EXPORT_LOCK)
    let tbl = zEnsureExportTableLocked(s)
    if (tbl == 0u64) {
        zRtUnlock(s, ZRS_EXPORT_LOCK)
        return Z_INVALID_EXPORT_HANDLE
    }
    let freeHead = zLd(s + ZRS_EXPORT_FREE)
    var idx: UInt64 = 0u64
    var gen: UInt64 = 1u64
    if (freeHead != 0u64) {
        idx = freeHead - 1u64
        let entry = tbl + idx * ZRT_EXPORT_ENTRY_BYTES
        zSt(s + ZRS_EXPORT_FREE, zLd(entry + ZEXP_NEXT_FREE))
        zSt(entry + ZEXP_NEXT_FREE, 0u64)
        gen = (zLd32(entry + ZEXP_GEN) + 1u64) & 0xFFFF_FFFFu64
        if (gen == 0u64) {
            gen = 1u64
        }
    } else {
        idx = zLd(s + ZRS_EXPORT_COUNT)
        if (idx > 0xffff_ffffu64) {
            zRtUnlock(s, ZRS_EXPORT_LOCK)
            return Z_INVALID_EXPORT_HANDLE
        }
        zSt(s + ZRS_EXPORT_COUNT, idx + 1u64)
        gen = 1u64
    }
    let entry = tbl + idx * ZRT_EXPORT_ENTRY_BYTES
    zSt32(entry + ZEXP_GEN, gen)
    zSt8(entry + ZEXP_OCCUPIED, 1u64)
    zSt8(entry + ZEXP_ACTIVE, 1u64)
    zStRel(entry + ZEXP_REF, colored)
    zRtUnlock(s, ZRS_EXPORT_LOCK)
    return zPackExportHandle(idx, gen)
}

// CJ_MCC_GetExportedRef(U64 id) -> BaseObject*
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetExportedRef(handle: UInt64): UInt64 {
    let h = zRuntimeBoundHeap()
    let s = zRtStatePeek()
    if (h == 0u64 || s == 0u64) {
        return 0u64
    }
    zRtLock(s, ZRS_EXPORT_LOCK)
    let tbl = zLd(s + ZRS_EXPORT_TABLE)
    let idx = zResolveExportIndexLocked(s, tbl, handle)
    if (idx == Z_INVALID_EXPORT_HANDLE) {
        zRtUnlock(s, ZRS_EXPORT_LOCK)
        return 0u64
    }
    let slot = tbl + idx * ZRT_EXPORT_ENTRY_BYTES + ZEXP_REF
    let addr = zLoadBarrier(h, slot)
    zRtUnlock(s, ZRS_EXPORT_LOCK)
    return addr
}

// CJ_MCC_RemoveExportedRef(U64 id) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccRemoveExportedRef(handle: UInt64): UInt64 {
    let s = zRtStatePeek()
    if (s == 0u64) {
        return 0u64
    }
    zRtLock(s, ZRS_EXPORT_LOCK)
    let tbl = zLd(s + ZRS_EXPORT_TABLE)
    let idx = zResolveExportIndexLocked(s, tbl, handle)
    if (idx != Z_INVALID_EXPORT_HANDLE) {
        let entry = tbl + idx * ZRT_EXPORT_ENTRY_BYTES
        zStRel(entry + ZEXP_REF, 0u64)
        zSt8(entry + ZEXP_OCCUPIED, 0u64)
        zSt8(entry + ZEXP_ACTIVE, 0u64)
        zSt(entry + ZEXP_NEXT_FREE, zLd(s + ZRS_EXPORT_FREE))
        zSt(s + ZRS_EXPORT_FREE, idx + 1u64)
    }
    zRtUnlock(s, ZRS_EXPORT_LOCK)
    return 0u64
}

// CJ_MCC_CrossAccessBarrier(U64 cjExport) -> void (returns 0u64)
// Marks the exported object live if marking is active and refreshes activeState.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccCrossAccessBarrier(handle: UInt64): UInt64 {
    let h = zRuntimeBoundHeap()
    let s = zRtStatePeek()
    if (h == 0u64 || s == 0u64) {
        return 0u64
    }
    zRtLock(s, ZRS_EXPORT_LOCK)
    let tbl = zLd(s + ZRS_EXPORT_TABLE)
    let idx = zResolveExportIndexLocked(s, tbl, handle)
    if (idx == Z_INVALID_EXPORT_HANDLE) {
        zRtUnlock(s, ZRS_EXPORT_LOCK)
        return 0u64
    }
    let entry = tbl + idx * ZRT_EXPORT_ENTRY_BYTES
    let addr = zLoadBarrier(h, entry + ZEXP_REF)
    zSt8(entry + ZEXP_ACTIVE, 1u64)
    zRtUnlock(s, ZRS_EXPORT_LOCK)
    if (addr != 0u64) {
        let marking = zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK || zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK
        if (marking) {
            let m = zRuntimeCurrentMutator(h)
            if (m != 0u64) {
                zMarkObject(h, addr, m + ZM_TLS)
            } else {
                zMarkObjectGlobal(h, addr)
            }
        }
    }
    return 0u64
}

// =============================================================================
// Finalizer & WeakRef Processing (zReferenceProcessor.cpp:767-798)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRegisterWeakRefObject(h: UInt64, obj: UInt64): Unit {
    if (obj == 0u64 || h == 0u64) {
        return
    }
    let s = zRtState()
    if (s == 0u64) {
        return
    }
    let cfg = zColor(h)
    let colored = cfg.storeGood(ZAddress.make(obj)).raw
    zRtLock(s, ZRS_REF_LOCK)
    var tbl = zLd(s + ZRS_WEAKREF_TABLE)
    let count = zLd(s + ZRS_WEAKREF_COUNT)
    if (count == zLd(s + ZRS_WEAKREF_CAP)) {
        tbl = zGrowTable(s, ZRS_WEAKREF_TABLE, ZRS_WEAKREF_CAP, 8u64)
    }
    zStRel(tbl + count * 8u64, colored)
    zSt(s + ZRS_WEAKREF_COUNT, count + 1u64)
    zRtUnlock(s, ZRS_REF_LOCK)
}

// MCC_OnFinalizerCreated(ObjRef ref) -> ObjRef
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccOnFinalizerCreated(ref: UInt64): UInt64 {
    if (ref == 0u64) {
        return 0u64
    }
    let h = zRuntimeEnsureHeap()
    let s = zRtState()
    if (h == 0u64 || s == 0u64) {
        return ref
    }
    let cfg = zColor(h)
    let colored = cfg.storeGood(ZAddress.make(ref)).raw
    zRtLock(s, ZRS_REF_LOCK)
    var tbl = zLd(s + ZRS_FINALIZER_TABLE)
    let count = zLd(s + ZRS_FINALIZER_COUNT)
    if (count == zLd(s + ZRS_FINALIZER_CAP)) {
        tbl = zGrowTable(s, ZRS_FINALIZER_TABLE, ZRS_FINALIZER_CAP, 8u64)
    }
    zStRel(tbl + count * 8u64, colored)
    zSt(s + ZRS_FINALIZER_COUNT, count + 1u64)
    zRtUnlock(s, ZRS_REF_LOCK)
    let starter = g_zFinalizerStarter
    if (starter != 0u64) {
        let _ = asmCallFn3(starter, 0u64, 0u64, 0u64)
    }
    return ref
}

// MCC_SetReferenceMethods(void* registration, void* handler, void* finalizer) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccSetReferenceMethods(registration: UInt64, handler: UInt64, finalizer: UInt64): UInt64 {
    let s = zRtState()
    if (s == 0u64) {
        return 0u64
    }
    zRtLock(s, ZRS_REF_LOCK)
    zStRel(s + ZRS_REF_REG_FN, registration)
    zStRel(s + ZRS_REF_HANDLER_FN, handler)
    zStRel(s + ZRS_REF_FINALIZER_FN, finalizer)
    if (registration != 0u64 || handler != 0u64 || finalizer != 0u64) {
        zStRel(s + ZRS_REF_HANDLER_STATE, 1u64) // BOUND
    }
    let futexPtr = CPointer<UInt32>(zU64ToBytePtr(s + ZRS_PENDING_FUTEX))
    let cur = atomicLoadAcquireU32(futexPtr)
    atomicStoreReleaseU32(futexPtr, cur + 1u32)
    let _ = osAddrWakeAll32(futexPtr)
    zRtUnlock(s, ZRS_REF_LOCK)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPendingPushLocked(s: UInt64, coloredRef: UInt64): Unit {
    var q = zLd(s + ZRS_PENDING_QUEUE)
    let head = zLd(s + ZRS_PENDING_HEAD)
    var tail = zLd(s + ZRS_PENDING_TAIL)
    let cap = zLd(s + ZRS_PENDING_CAP)
    if (cap == 0u64 || ((tail + 1u64) & (cap - 1u64)) == head) {
        q = zGrowTable(s, ZRS_PENDING_QUEUE, ZRS_PENDING_CAP, 8u64)
        if (tail < head) {
            rawMemCopy(q + cap * 8u64, q, tail * 8u64)
            tail += cap
        }
    }
    let nextTail = (tail + 1u64) & (zLd(s + ZRS_PENDING_CAP) - 1u64)
    zStRel(q + tail * 8u64, coloredRef)
    zStRel(s + ZRS_PENDING_TAIL, nextTail)
    let futexPtr = CPointer<UInt32>(zU64ToBytePtr(s + ZRS_PENDING_FUTEX))
    let cur = atomicLoadAcquireU32(futexPtr)
    atomicStoreReleaseU32(futexPtr, cur + 1u32)
    let _ = osAddrWakeAll32(futexPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPendingPopLocked(h: UInt64, s: UInt64): UInt64 {
    let q = zLd(s + ZRS_PENDING_QUEUE)
    if (q == 0u64) {
        return 0u64
    }
    let head = zLd(s + ZRS_PENDING_HEAD)
    let tail = zLd(s + ZRS_PENDING_TAIL)
    if (head == tail) {
        return 0u64
    }
    let slot = q + head * 8u64
    let addr = if (h != 0u64) { zLoadBarrier(h, slot) } else { zLdAcq(slot) }
    zStRel(slot, 0u64)
    zStRel(s + ZRS_PENDING_HEAD, (head + 1u64) & (zLd(s + ZRS_PENDING_CAP) - 1u64))
    return addr
}

// Non-blocking poll helper for tests and finalizer loops.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zReferencePollPending(): UInt64 {
    let s = zRtStatePeek()
    let h = zRuntimeBoundHeap()
    if (s == 0u64) {
        return 0u64
    }
    zRtLock(s, ZRS_REF_LOCK)
    let obj = zPendingPopLocked(h, s)
    zRtUnlock(s, ZRS_REF_LOCK)
    return obj
}

// MCC_ReferenceWaitPending() -> BaseObject*
// Waits until a pending reference/finalizable object is enqueued or runtime stops.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReferenceWaitPending(): UInt64 {
    let s = zRtStatePeek()
    if (s == 0u64) {
        return 0u64
    }
    let futexPtr = CPointer<UInt32>(zU64ToBytePtr(s + ZRS_PENDING_FUTEX))
    let runPtr = CPointer<UInt32>(zU64ToBytePtr(s + ZRS_RUNNING))
    while (true) {
        let h = zRuntimeBoundHeap()
        zRtLock(s, ZRS_REF_LOCK)
        let obj = zPendingPopLocked(h, s)
        let epoch = atomicLoadAcquireU32(futexPtr)
        zRtUnlock(s, ZRS_REF_LOCK)
        if (obj != 0u64) {
            return obj
        }
        if (atomicLoadAcquireU32(runPtr) == 0u32) {
            return 0u64
        }
        let tls = sysCarrierTls()
        let m = if (tls == 0u64) { 0u64 } else { zLd(tls + TLD_OFFSET_MUTATOR) }
        let park = m != 0u64 && !zMutatorIsParked(m)
        if (park) { zMutatorPark(m) }
        schedCarrierWait(true)
        let _ = osAddrWait32(futexPtr, epoch, 0u64)
        schedCarrierWait(false)
        if (park) { zMutatorResume(m) }
    }
    return 0u64
}

// Reads TypeInfo::GetFinalizeMethod() (`object_model.cj:518-523`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zTypeFinalizeMethod(ti: UInt64): UInt64 {
    if (ti == 0u64) {
        return 0u64
    }
    if (zLd8(ti + UInt64(TI64_TYPE_ARGS_NUM_OFFSET)) == 0u64) {
        return zLd(ti + UInt64(TI64_SOURCE_GENERIC_OFFSET))
    }
    let srcGeneric = zLd(ti + UInt64(TI64_SOURCE_GENERIC_OFFSET))
    if (srcGeneric == 0u64) {
        return 0u64
    }
    return zLd(srcGeneric + Z_TT_FINALIZER_OFFSET)
}

// MCC_ReferenceInvokeFinalize(BaseObject* object) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReferenceInvokeFinalize(obj: UInt64): UInt64 {
    if (obj == 0u64) {
        return 0u64
    }
    let ti = zTypeInfoOf(obj)
    let method = zTypeFinalizeMethod(ti)
    if (method != 0u64) {
        let tls = sysCarrierTls()
        if (tls != 0u64) {
            let _ = asmCallFn3WithTls(method, obj, ti, 0u64, tls)
        } else {
            let _ = asmCallFn3(method, obj, ti, 0u64)
        }
    }
    return 0u64
}

// CJ_MCC_ReferenceRuntimeRunning() -> Bool
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReferenceRuntimeRunning(): Bool {
    let s = zRtStatePeek()
    if (s == 0u64) {
        return false
    }
    return atomicLoadAcquireU32(CPointer<UInt32>(zU64ToBytePtr(s + ZRS_RUNNING))) != 0u32
}

// =============================================================================
// String Deduplication (stringDedup.hpp / CompilerCalls.cpp:954)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFnv1aBytes(ptr: UInt64, len: UInt64): UInt64 {
    var hash: UInt64 = 14695981039346656037u64
    var i: UInt64 = 0u64
    while (i < len) {
        hash = hash ^ zLd8(ptr + i)
        hash = hash * 1099511628211u64
        i = i + 1u64
    }
    return if (hash == 0u64) { 1u64 } else { hash }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBytesEqual(a: UInt64, b: UInt64, len: UInt64): Bool {
    var i: UInt64 = 0u64
    while (i + 8u64 <= len) {
        if (zLd(a + i) != zLd(b + i)) {
            return false
        }
        i = i + 8u64
    }
    while (i < len) {
        if (zLd8(a + i) != zLd8(b + i)) {
            return false
        }
        i = i + 1u64
    }
    return true
}

// MCC_StringDedupCanonicalImpl(const TypeInfo* arrayInfo, ArrayRef candidate) -> ArrayRef
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccStringDedupCanonical(arrayInfo: UInt64, candidate: UInt64): UInt64 {
    if (candidate == 0u64) {
        return 0u64
    }
    let ti = if (arrayInfo != 0u64) { arrayInfo } else { zTypeInfoOf(candidate) }
    if (ti == 0u64 || zTypeKind(ti) != TYPE_KIND_RAWARRAY) {
        return candidate
    }
    let elemSize = zLd32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET))
    if (elemSize != 1u64) {
        return candidate
    }
    let len = zLd(candidate + 8u64)
    if (len == 0u64) {
        return candidate
    }
    let h = zRuntimeBoundHeap()
    let s = zRtState()
    if (h == 0u64 || s == 0u64) {
        return candidate
    }
    let dataPtr = candidate + UInt64(ARRAY_HEADER_SIZE)
    let hash = zFnv1aBytes(dataPtr, len)
    let cfg = zColor(h)
    // Resolve mutator before taking ZRS_DEDUP_LOCK to preserve lock order
    // (zRegistryLock -> ZRS_DEDUP_LOCK) and prevent AB-BA deadlock with pauses.
    let m = zRuntimeCurrentMutator(h)
    zRtLock(s, ZRS_DEDUP_LOCK)
    var tbl = zLd(s + ZRS_DEDUP_TABLE)
    if (tbl == 0u64) {
        tbl = vmemCommitAnon(ZRT_DEDUP_CAP * ZRT_DEDUP_ENTRY_BYTES)
        zSt(s + ZRS_DEDUP_TABLE, tbl)
    }
    if (tbl == 0u64) {
        zRtUnlock(s, ZRS_DEDUP_LOCK)
        return candidate
    }
    var probe: UInt64 = 0u64
    var freeSlot: UInt64 = Z_NO_OFFSET
    while (probe < 32u64) {
        let idx = (hash + probe) & ZRT_DEDUP_MASK
        let entry = tbl + idx * ZRT_DEDUP_ENTRY_BYTES
        let eHash = zLd(entry)
        if (eHash == 0u64) {
            if (freeSlot == Z_NO_OFFSET) {
                freeSlot = entry
            }
            break
        }
        let eRef = zLoadBarrier(h, entry + 8u64)
        if (eRef == 0u64) {
            if (freeSlot == Z_NO_OFFSET) {
                freeSlot = entry
            }
        } else if (eHash == hash && zLd(eRef + 8u64) == len &&
                   zBytesEqual(eRef + UInt64(ARRAY_HEADER_SIZE), dataPtr, len)) {
            if (zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK || zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK) {
                if (m != 0u64) {
                    zMarkObject(h, eRef, m + ZM_TLS)
                } else {
                    zMarkObjectGlobal(h, eRef)
                }
            }
            zRtUnlock(s, ZRS_DEDUP_LOCK)
            return eRef
        }
        probe = probe + 1u64
    }
    if (freeSlot != Z_NO_OFFSET) {
        zSt(freeSlot, hash)
        zStRel(freeSlot + 8u64, cfg.storeGood(ZAddress.make(candidate)).raw)
    }
    zRtUnlock(s, ZRS_DEDUP_LOCK)
    return candidate
}

// Registers a caller-owned 32-byte intrusive node `{prev, next, low, high}` so ZGC
// conservatively scans and repins an off-heap uncolored buffer (e.g. >512B sret).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeRegisterRootRange(node: UInt64, low: UInt64, high: UInt64): Unit {
    if (node == 0u64 || low == 0u64 || high <= low) { return }
    let s = zRtState()
    if (s == 0u64) { return }
    zRtLock(s, ZRS_EXPORT_LOCK)
    let head = zLd(s + ZRS_ROOT_RANGES)
    zSt(node, 0u64)
    zSt(node + 8u64, head)
    zSt(node + 16u64, low)
    zSt(node + 24u64, high)
    if (head != 0u64) { zSt(head, node) }
    zSt(s + ZRS_ROOT_RANGES, node)
    zRtUnlock(s, ZRS_EXPORT_LOCK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeUnregisterRootRange(node: UInt64): Unit {
    if (node == 0u64) { return }
    let s = zRtStatePeek()
    if (s == 0u64) { return }
    zRtLock(s, ZRS_EXPORT_LOCK)
    let prev = zLd(node)
    let next = zLd(node + 8u64)
    if (prev != 0u64) {
        zSt(prev + 8u64, next)
    } else if (zLd(s + ZRS_ROOT_RANGES) == node) {
        zSt(s + ZRS_ROOT_RANGES, next)
    }
    if (next != 0u64) { zSt(next, prev) }
    zSt(node, 0u64)
    zSt(node + 8u64, 0u64)
    zSt(node + 16u64, 0u64)
    zSt(node + 24u64, 0u64)
    zRtUnlock(s, ZRS_EXPORT_LOCK)
}

// Off-heap non-M:N carrier EH table layout (`packages/rt_eh/src/exception_state.cj`).
const Z_EH_DEFAULT_MAX_THREADS: UInt64 = 8192u64
const Z_EH_MAX_CAP_GUARD: UInt64 = 65536u64
const Z_EH_TABLE_HDR_BYTES: UInt64 = 64u64
const Z_EH_TABLE_OFF_CAP: UInt64 = 8u64
const Z_EH_SLOT_BYTES: UInt64 = 896u64
const Z_EH_SLOT_OFF_TID: UInt64 = 0u64
const Z_EH_SLOT_OFF_EX_REF: UInt64 = 8u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zVisitEhTableRoots(h: UInt64, mark: Bool, old: UInt64): Unit {
    let tbl = atomicLoadAcquireU64(asmRtRootSlot(RT_ROOT_SLOT_EH_TABLE))
    if (tbl == 0u64) { return }
    let hdrCap = zLdAcq(tbl + Z_EH_TABLE_OFF_CAP)
    let maxSlots = if (hdrCap > 0u64 && hdrCap <= Z_EH_MAX_CAP_GUARD) { hdrCap } else { Z_EH_DEFAULT_MAX_THREADS }
    var i = 0u64
    while (i < maxSlots) {
        let slot = tbl + Z_EH_TABLE_HDR_BYTES + i * Z_EH_SLOT_BYTES
        if (atomicLoadAcquireU64(CPointer<UInt64>(zU64ToBytePtr(slot + Z_EH_SLOT_OFF_TID))) != 0u64) {
            let exSlot = slot + Z_EH_SLOT_OFF_EX_REF
            if (zLd(exSlot) != 0u64) {
                if (mark) {
                    zScanWords(h, exSlot, exSlot + 8u64, h + ZH_DRIVER_TLS, CPointer<ZMarkStats>())
                } else {
                    zRepinWords(h, exSlot, exSlot + 8u64, old)
                }
            }
        }
        i += 1u64
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zVisitFallbackTlsRoots(h: UInt64, mark: Bool, old: UInt64): Unit {
    let slab = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_fallbackTlsSlab) })
    if (slab == 0u64) { return }
    var i = 0u64
    while (i < FALLBACK_TLS_MAX) {
        let slot = slab + i * FALLBACK_TLS_SLOT_BYTES
        if (atomicLoadAcquireU64(CPointer<UInt64>(zU64ToBytePtr(slot + FALLBACK_TLS_OFF_TID))) != 0u64) {
            let objSlot = slot + FALLBACK_TLS_OFF_OBJ
            if (zLdAcq(objSlot) != 0u64) {
                if (mark) {
                    zScanWords(h, objSlot, objSlot + 8u64, h + ZH_DRIVER_TLS, CPointer<ZMarkStats>())
                } else {
                    zRepinWords(h, objSlot, objSlot + 8u64, old)
                }
            }
        }
        i += 1u64
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRepinRuntimeRootRanges(h: UInt64, old: UInt64): Unit {
    let s = zRtStatePeek()
    if (s == 0u64 || zLdAcq(s + ZRS_HEAP) != h) { return }
    zRtLock(s, ZRS_EXPORT_LOCK)
    var rNode = zLd(s + ZRS_ROOT_RANGES)
    while (rNode != 0u64) {
        zRepinWords(h, zLd(rNode + 16u64), zLd(rNode + 24u64), old)
        rNode = zLd(rNode + 8u64)
    }
    zRtUnlock(s, ZRS_EXPORT_LOCK)
    zVisitEhTableRoots(h, false, old)
    zVisitFallbackTlsRoots(h, false, old)
}

// =============================================================================
// GC Driver Hooks: Root Visiting + WeakRef / Finalizer / Dedup Processing
// =============================================================================

// Visited during mark start and the old-generation remap pause.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zVisitRuntimeRoots(h: UInt64, mark: Bool): Unit {
    let s = zRtStatePeek()
    if (s == 0u64 || zLdAcq(s + ZRS_HEAP) != h) {
        return
    }
    // 1. Active local-region object -> heap reference slots
    zVisitLocalRoots(h, mark)

    // 2. Active export handles (strong roots)
    zRtLock(s, ZRS_EXPORT_LOCK)
    let expTbl = zLd(s + ZRS_EXPORT_TABLE)
    if (expTbl != 0u64) {
        let count = zLd(s + ZRS_EXPORT_COUNT)
        var i: UInt64 = 0u64
        while (i < count) {
            let entry = expTbl + i * ZRT_EXPORT_ENTRY_BYTES
            if (zLd8(entry + ZEXP_OCCUPIED) != 0u64) {
                let slot = entry + ZEXP_REF
                if (mark) {
                    let _ = zMarkField(h, slot, h + ZH_DRIVER_TLS)
                } else {
                    let _ = zLoadBarrier(h, slot)
                }
            }
            i = i + 1u64
        }
    }
    if (mark) {
        var rNode = zLd(s + ZRS_ROOT_RANGES)
        while (rNode != 0u64) {
            zScanWords(h, zLd(rNode + 16u64), zLd(rNode + 24u64), h + ZH_DRIVER_TLS, CPointer<ZMarkStats>())
            rNode = zLd(rNode + 8u64)
        }
    }

    zRtUnlock(s, ZRS_EXPORT_LOCK)

    if (mark) {
        zVisitEhTableRoots(h, true, 0u64)
        zVisitFallbackTlsRoots(h, true, 0u64)
    }

    // Never hold the barrier registry lock while entering the loader.
    let flag = if (mark) { 1u64 } else { 0u64 }
    if (g_zImageRoots != 0u64) {
        let visit: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = zVisitStaticTable
        let _ = asmCallFn3(g_zImageRoots, UInt64(CPointer<Unit>(visit).toUIntNative()), h, flag)
    }
    // Snapshot the backing allocation only after excluding resize/unload.
    zRtLock(s, ZRS_STATIC_LOCK)
    zVisitStaticTableLocked(s, zLd(s + ZRS_STATIC_TABLE), zLd(s + ZRS_STATIC_CAP), h, mark)
    zRtUnlock(s, ZRS_STATIC_LOCK)

    zRtLock(s, ZRS_REF_LOCK)
    // Weak tables must be healed while this epoch's forwarding tables
    // still exist. They are deliberately excluded from strong marking.
    if (!mark) {
        zRemapReferenceTable(h, zLd(s + ZRS_FINALIZER_TABLE), zLd(s + ZRS_FINALIZER_COUNT), false)
        zRemapReferenceTable(h, zLd(s + ZRS_WEAKREF_TABLE), zLd(s + ZRS_WEAKREF_COUNT), true)
        zRtLock(s, ZRS_DEDUP_LOCK)
        let dedup = zLd(s + ZRS_DEDUP_TABLE)
        if (dedup != 0u64) {
            var i = 0u64
            while (i < ZRT_DEDUP_CAP) {
                let entry = dedup + i * ZRT_DEDUP_ENTRY_BYTES
                if (zLd(entry) != 0u64) { let _ = zLoadBarrier(h, entry + 8u64) }
                i += 1u64
            }
        }
        zRtUnlock(s, ZRS_DEDUP_LOCK)
    }

    // 4. Pending finalizer queue entries (already resurrected; keep alive until drained)
    let pendQ = zLd(s + ZRS_PENDING_QUEUE)
    if (pendQ != 0u64) {
        var idx = zLd(s + ZRS_PENDING_HEAD)
        let tail = zLd(s + ZRS_PENDING_TAIL)
        while (idx != tail) {
            let slot = pendQ + idx * 8u64
            if (mark) {
                let _ = zMarkField(h, slot, h + ZH_DRIVER_TLS)
            } else {
                let _ = zLoadBarrier(h, slot)
            }
            idx = (idx + 1u64) & (zLd(s + ZRS_PENDING_CAP) - 1u64)
        }
    }
    zRtUnlock(s, ZRS_REF_LOCK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRemapReferenceTable(h: UInt64, table: UInt64, count: UInt64, weak: Bool): Unit {
    var i = 0u64
    while (i < count) {
        let obj = zLoadBarrier(h, table + i * 8u64)
        if (weak && obj != 0u64) { let _ = zLoadBarrier(h, obj + UInt64(OBJECT_HEADER_SIZE)) }
        i += 1u64
    }
}

// Returns true iff `addr` is strongly live in the current generation collection.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zIsStronglyLive(h: UInt64, addr: UInt64, oldGenCycle: Bool): Bool {
    if (addr == 0u64) {
        return false
    }
    let d = zPageOf(h, addr)
    if (d == 0u64) {
        return false
    }
    let isOld = zIsOldPage(d)
    // During a minor cycle, old objects are implicitly live.
    if (!oldGenCycle && isOld) {
        return true
    }
    // During an old cycle, young objects are not collected by old marking.
    if (oldGenCycle && !isOld) {
        return true
    }
    if (zIsAllocatingPage(h, d)) {
        return true
    }
    return zBitTest(zLd(h + ZH_LIVE_MAP), zOffsetOf(h, addr))
}

// A weak write to an old wrapper remembers the slot for healing. The
// general remset scan treats every bit as strong. Remove these bits after
// the flip, while mutators write only the new map. The weak cut heals them.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zExcludeWeakRemset(h: UInt64): Unit {
    let s = zRtStatePeek()
    if (s == 0u64 || zLdAcq(s + ZRS_HEAP) != h) { return }
    zRtLock(s, ZRS_REF_LOCK)
    let count = zLd(s + ZRS_WEAKREF_COUNT)
    if (count != 0u64) {
        let helpers = if (count < 2048u64) { 0u64 } else { zLd(h + ZH_HELPERS) }
        zSt(h + ZH_LIMIT, helpers + 1u64)
        zRunWorkers(h, Z_JOB_WEAK_REMSET, helpers)
    }
    zRtUnlock(s, ZRS_REF_LOCK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zWeakRemsetWorker(h: UInt64, id: UInt64): Unit {
    let s = zRtStatePeek()
    let cfg = zColor(h)
    let table = zLd(s + ZRS_WEAKREF_TABLE)
    let count = zLd(s + ZRS_WEAKREF_COUNT)
    let previous = zRemsetPreviousMap(h)
    var shard = id
    while (shard < Z_STRIPES) {
        var i = (count * shard) >> Z_STRIPE_SHIFT
        let end = (count * (shard + 1u64)) >> Z_STRIPE_SHIFT
        while (i < end) {
            let obj = zMakeLoadGood(h, zLdAcq(table + i * 8u64), cfg)
            if (zIsOldPage(zPageOf(h, obj))) {
                let off = zOffsetOf(h, obj + UInt64(OBJECT_HEADER_SIZE))
                if (zBitTest(previous, off)) { zBitClear(previous, off) }
            }
            i += 1u64
        }
        shard += zLd(h + ZH_LIMIT)
    }
}

// The driver owns both registry locks throughout this job. Each shard
// compacts its own weak slots in place, never writing into a peer's input.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zWeakWorker(h: UInt64, id: UInt64, oldGenCycle: Bool): Unit {
    let s = zRtStatePeek()
    let cfg = zColor(h)
    let table = zLd(s + ZRS_WEAKREF_TABLE)
    let count = zLd(s + ZRS_WEAKREF_COUNT)
    let dedup = zLd(s + ZRS_DEDUP_TABLE)
    let keepWrappers = zLd(h + ZH_KEEP_WEAK_WRAPPERS) != 0u64
    var shard = id
    while (shard < Z_STRIPES) {
        let begin = (count * shard) >> Z_STRIPE_SHIFT
        let end = (count * (shard + 1u64)) >> Z_STRIPE_SHIFT
        var write = begin
        var i = begin
        while (i < end) {
            let obj = zMakeLoadGood(h, zLdAcq(table + i * 8u64), cfg)
            if (obj != 0u64 && (keepWrappers || zIsStronglyLive(h, obj, oldGenCycle))) {
                let slot = obj + UInt64(OBJECT_HEADER_SIZE)
                let ref = zMakeLoadGood(h, zLdAcq(slot), cfg)
                if (zIsStronglyLive(h, ref, oldGenCycle)) {
                    zStRel(slot, cfg.storeGood(ZAddress.make(ref)).raw)
                } else {
                    zStRel(slot, cfg.colorNull().raw)
                }
                zStRel(table + write * 8u64, cfg.storeGood(ZAddress.make(obj)).raw)
                write += 1u64
            }
            i += 1u64
        }
        zSt(h + ZH_WEAK_SURVIVORS + shard * 8u64, write - begin)
        if (dedup != 0u64) {
            i = shard * (ZRT_DEDUP_CAP >> Z_STRIPE_SHIFT)
            let limit = i + (ZRT_DEDUP_CAP >> Z_STRIPE_SHIFT)
            while (i < limit) {
                let slot = dedup + i * ZRT_DEDUP_ENTRY_BYTES + 8u64
                let raw = zLdAcq(slot)
                if (raw != 0u64) {
                    let arr = zMakeLoadGood(h, raw, cfg)
                    // A zero hash ends a probe. Keep a reusable tombstone
                    // so collisions after a dead canonical remain reachable.
                    let healed = if (zIsStronglyLive(h, arr, oldGenCycle)) {
                        cfg.storeGood(ZAddress.make(arr)).raw
                    } else { 0u64 }
                    zStRel(slot, healed)
                }
                i += 1u64
            }
        }
        shard += zLd(h + ZH_LIMIT)
    }
}

// Keep the weak cut after the final SATB flush and before finalizer discovery.
// Both weak reads and dedup hits can retain their targets during MARK.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zClearWeakReferences(h: UInt64, oldGenCycle: Bool, processed: Bool): Bool {
    let s = zRtStatePeek()
    if (s == 0u64 || zLdAcq(s + ZRS_HEAP) != h) { return false }
    zRtLock(s, ZRS_REF_LOCK)
    zRtLock(s, ZRS_DEDUP_LOCK)
    let count = zLd(s + ZRS_WEAKREF_COUNT)
    let dedup = zLd(s + ZRS_DEDUP_TABLE)
    let pending = zLd(s + ZRS_FINALIZER_COUNT) != 0u64
    if (count != 0u64 || dedup != 0u64) {
        let helpers = if (count < 2048u64 && dedup == 0u64) { 0u64 } else { zLd(h + ZH_HELPERS) }
        // A pending finalizer may reach a currently unmarked wrapper.
        // Clear its referent now and defer dropping it until the second cut.
        zSt(h + ZH_KEEP_WEAK_WRAPPERS, if (pending && !processed) { 1u64 } else { 0u64 })
        zSt(h + ZH_LIMIT, helpers + 1u64)
        zRunWorkers(h, if (oldGenCycle) { Z_JOB_WEAK_OLD } else { Z_JOB_WEAK_YOUNG }, helpers)
        // After the join, slide survivor runs left in order. The destination
        // cannot overtake the next unread run. All-live runs need no copy.
        let table = zLd(s + ZRS_WEAKREF_TABLE)
        var kept = 0u64
        var shard = 0u64
        while (shard < Z_STRIPES) {
            let begin = (count * shard) >> Z_STRIPE_SHIFT
            let size = zLd(h + ZH_WEAK_SURVIVORS + shard * 8u64)
            if (kept != begin && size != 0u64) {
                rawMemMove(table + kept * 8u64, table + begin * 8u64, size * 8u64)
            }
            kept += size
            shard += 1u64
        }
        zSt(s + ZRS_WEAKREF_COUNT, kept)
    }
    zRtUnlock(s, ZRS_DEDUP_LOCK)
    zRtUnlock(s, ZRS_REF_LOCK)
    return pending
}

// The weak cut is complete. Keep the SATB barriers active until the next
// mark-end handshake, including while a consumer takes a pending object.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zProcessFinalizers(h: UInt64, oldGenCycle: Bool): Unit {
    let s = zRtStatePeek()
    let cfg = zColor(h)
    zRtLock(s, ZRS_REF_LOCK)
    let finTbl = zLd(s + ZRS_FINALIZER_TABLE)
    if (finTbl != 0u64) {
        let count = zLd(s + ZRS_FINALIZER_COUNT)
        var writeIdx: UInt64 = 0u64
        var i: UInt64 = 0u64
        while (i < count) {
            let slot = finTbl + i * 8u64
            let obj = zMakeLoadGood(h, zLdAcq(slot), cfg)
            if (obj != 0u64) {
                if (zIsStronglyLive(h, obj, oldGenCycle)) {
                    zStRel(finTbl + writeIdx * 8u64, cfg.storeGood(ZAddress.make(obj)).raw)
                    writeIdx = writeIdx + 1u64
                } else {
                    // The driver drains any newly reachable graph concurrently.
                    zMarkObject(h, obj, h + ZH_DRIVER_TLS)
                    zPendingPushLocked(s, cfg.storeGood(ZAddress.make(obj)).raw)
                }
            }
            i = i + 1u64
        }
        zSt(s + ZRS_FINALIZER_COUNT, writeIdx)
    }
    zRtUnlock(s, ZRS_REF_LOCK)
}

// =============================================================================
// GC Control, Heap Telemetry & Heap Dump (CompilerCalls.cpp:721-760)
// =============================================================================

// Division-free exact `ns / 1000` (avoids `CreateArithmeticException` in freestanding code).
// Uses exact unsigned reciprocal multiplication: floor(n / 1000) via 128-bit high-word multiply
// split into 32-bit limbs with magic multiplier ceil(2^73 / 1000) = 0x83126E978D4FDF3Bu64 + 1.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zNanosToMicros(ns: UInt64): UInt64 {
    if (ns < 1000u64) {
        return 0u64
    }
    // Shift-subtract binary long division by 1000 (at most 54 iterations, 0 div instructions).
    var rem = ns
    var quot: UInt64 = 0u64
    var shift: UInt64 = 53u64
    while (true) {
        let d = 1000u64 << shift
        if (rem >= d) {
            rem = rem - d
            quot = quot | (1u64 << shift)
        }
        if (shift == 0u64) {
            break
        }
        shift = shift - 1u64
    }
    return quot
}

// MCC_InvokeGCImpl(bool sync) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccInvokeGC(heavy: Bool): UInt64 {
    let h = zRuntimeEnsureHeap()
    if (h == 0u64) {
        return 0u64
    }
    let m = zRuntimeCurrentMutator(h)
    if (m != 0u64) {
        zMutatorPark(m)
    }
    // Each explicit gc() must complete a distinct collection. Otherwise
    // overlapping calls can merge in the driver's single request word.
    // Serialize only parked callers, leaving allocation stalls coalescible.
    zLock(h, ZH_EXPLICIT_GC_LOCK)
    zRuntimeCollect(h, heavy)
    zUnlock(h, ZH_EXPLICIT_GC_LOCK)
    if (m != 0u64) {
        zMutatorResume(m)
    }
    return 0u64
}

// MCC_GetAllocatedHeapSize() -> size_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetAllocatedHeapSize(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    // Never take the registry lock from a running mutator: the driver
    // holds it while waiting for safepoints. The allocator lock protects
    // buffer lifetime on detach and keeps committed capacity stable.
    zLock(h, ZH_ALLOC_LOCK)
    let reclaimed = zLdAcq(h + ZH_RECLAIMED_BYTES)
    var total = zLdAcq(h + ZH_STAT_ALLOCATED_BYTES) // pinned objects
    let count = zLdAcq(h + ZH_MUTATOR_COUNT)
    var i = 0u64
    while (i < count) {
        total += zMutatorAllocatedBytes(zLd(h + ZH_MUTATORS + i * 8u64))
        i += 1u64
    }
    let capacity = zLd(h + ZH_CAPACITY)
    zUnlock(h, ZH_ALLOC_LOCK)
    let used = if (total > reclaimed) { total - reclaimed } else { 0u64 }
    return if (used < capacity) { used } else { capacity }
}

// MCC_GetMaxHeapSize() -> size_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetMaxHeapSize(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h != 0u64) { return zLdAcq(h + ZH_MAX_CAPACITY) }
    let s = zRtStatePeek()
    return if (s != 0u64) { zLdAcq(s + ZRS_CONFIGURED_MAX) } else { 0u64 }
}

// MCC_GetRealHeapSize() -> ssize_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetRealHeapSize(): Int64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0
    }
    return Int64(zLdAcq(h + ZH_CAPACITY))
}

// MCC_GetGCCount() -> size_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetGCCount(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    return zLdAcq(h + ZH_STAT_MINOR) + zLdAcq(h + ZH_STAT_MAJOR)
}

// MCC_GetGCFreedSize() -> size_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetGCFreedSize(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    return zLdAcq(h + ZH_STAT_GC_FREED_BYTES)
}

// MCC_GetGCTimeUs() -> uint64_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetGCTimeUs(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    return zNanosToMicros(zLdAcq(h + ZH_STAT_GC_TIME_NS))
}

// MCC_IsGCRunning() -> bool
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccIsGCRunning(): Bool {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return false
    }
    return zLdAcq(h + ZH_STAT_GC_RUNNING) != 0u64
}

// MCC_DumpCJHeapData(int fd) -> bool
// Writes a compact binary heap snapshot header + live ZPage summary records to `fd`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccDumpCJHeapData(fd: Int32): Bool {
    if (fd < 0i32) {
        return false
    }
    let h = zRuntimeBoundHeap()
    let buf = vmemCommitAnon(4096u64)
    if (buf == 0u64) {
        return false
    }
    // 64-byte header: magic "CJHD0001", maxCap, capacity, used, gcCount, freedBytes, pageCount, reserved
    zSt(buf + 0u64, 0x3130_3030_4448_4A43u64)
    var pageCount: UInt64 = 0u64
    if (h != 0u64) {
        // Hold ZH_ALLOC_LOCK across the page-table walk so zFreePage/zAllocatePage
        // cannot recycle a descriptor while we read its fields (NoStaleDescriptorRead).
        zLock(h, ZH_ALLOC_LOCK)
        zSt(buf + 8u64, zLdAcq(h + ZH_MAX_CAPACITY))
        zSt(buf + 16u64, zLdAcq(h + ZH_CAPACITY))
        zSt(buf + 24u64, zLdAcq(h + ZH_USED))
        zSt(buf + 32u64, zLdAcq(h + ZH_STAT_MINOR) + zLdAcq(h + ZH_STAT_MAJOR))
        zSt(buf + 40u64, zLdAcq(h + ZH_STAT_GC_FREED_BYTES))
        var idx: UInt64 = 0u64
        let maxPagesInBuf: UInt64 = (4096u64 - 64u64) >> 5u64
        let granules = zGranulesInUse(h)
        while (idx < granules && pageCount < maxPagesInBuf) {
            let d = zPageStartingAt(h, idx)
            idx = idx + 1u64
            if (d != 0u64) {
                let rec = buf + 64u64 + pageCount * 32u64
                let start = zLd(d + ZP_START)
                let top = zLdAcq(d + ZP_TOP)
                zSt(rec + 0u64, zAddressOf(h, start))
                zSt(rec + 8u64, zLd(d + ZP_SIZE))
                zSt(rec + 16u64, if (top >= start) { top - start } else { 0u64 })
                zSt(rec + 24u64, (zLd8(d + ZP_AGE) << 8u64) | zLd8(d + ZP_TYPE))
                pageCount = pageCount + 1u64
            }
        }
        zUnlock(h, ZH_ALLOC_LOCK)
    }
    zSt(buf + 48u64, pageCount)
    zSt(buf + 56u64, zMccGetAllocatedLocalObjectSize())
    let totalBytes = 64u64 + pageCount * 32u64
    let wr = sysWrite(fd, zU64ToBytePtr(buf), totalBytes)
    let _ = vmemRelease(buf, 4096u64)
    return wr.isOk() && wr.valU64() == totalBytes
}


const Z_CACHE_DELAY_NS = 2000000000u64
const Z_WARM_CACHE = 32u64 * 1024u64 * 1024u64

// Use the existing driver mailbox for a single delayed trim. A request or
// shutdown interrupts the wait. A busy nursery keeps its pages even when
// the time between collections happens to exceed the delay.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zWaitForRequest(h: UInt64): Unit {
    let word = h + ZH_REQUEST
    var used = zLdAcq(h + ZH_USED)
    while (zLdAcq(h + ZH_CACHED) >= Z_WARM_CACHE + Z_GRANULE_SIZE) {
        let start = UInt64(schedMonotonicNanos())
        var elapsed = 0u64
        while (elapsed < Z_CACHE_DELAY_NS) {
            if (atomicLoadAcquireU32(zU32Ptr(word)) != 0u32) { return }
            var ts = KernelTimespec.fromNanos(Z_CACHE_DELAY_NS - elapsed)
            let _ = unsafe { osAddrWaitTimed32(zU32Ptr(word), 0u32, CPointer<KernelTimespec>(inout ts)) }
            elapsed = UInt64(schedMonotonicNanos()) - start
        }
        if (atomicLoadAcquireU32(zU32Ptr(word)) != 0u32) { return }
        let now = zLdAcq(h + ZH_USED)
        if (now == used) {
            // Drop the allocator lock between batches and give new
            // requests priority over draining a multi-gigabyte burst.
            while (atomicLoadAcquireU32(zU32Ptr(word)) == 0u32 && zLdAcq(h + ZH_USED) == used) {
                if (zTrimCache(h, Z_WARM_CACHE, Z_WARM_CACHE) < Z_WARM_CACHE) { break }
            }
            zSt(h + ZH_CACHE_EXCESS_SINCE, 0u64)
            break
        }
        used = now
    }
    let _ = zAwaitChange(word, 0u32)
}

// Request, active cycle and completion number are serialized independently of
// registration. A forced collection targets a cycle that starts after its request.
// Allocation stalls can share an already active cycle before retrying allocation.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zDriverMain(h: UInt64): UInt64 {
    while (true) {
        zWaitForRequest(h)
        zLock(h, ZH_REQUEST_LOCK)
        let request = atomicLoadAcquireU32(zU32Ptr(h + ZH_REQUEST))
        if (request == Z_STOP) {
            zUnlock(h, ZH_REQUEST_LOCK)
            break
        }
        atomicStoreReleaseU32(zU32Ptr(h + ZH_REQUEST), 0u32)
        zStRel(h + ZH_ACTIVE, UInt64(request))
        zUnlock(h, ZH_REQUEST_LOCK)
        zRunCollection(h, request == 2u32)
        zLock(h, ZH_REQUEST_LOCK)
        let epoch = zU32Ptr(h + ZH_COMPLETE)
        atomicStoreReleaseU32(epoch, atomicLoadAcquireU32(epoch) + 1u32)
        zStRel(h + ZH_ACTIVE, 0u64)
        zUnlock(h, ZH_REQUEST_LOCK)
        let _ = osAddrWakeAll32(epoch)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRuntimeCollect(h: UInt64, major: Bool): Unit {
    let wantMajor = major || (g_zGcStress != 0u64 && zNeedsMajor(h))
    zLock(h, ZH_REQUEST_LOCK)
    if (zLdAcq(h + ZH_DRIVER) == 0u64) {
        zRunCollection(h, wantMajor)
        zUnlock(h, ZH_REQUEST_LOCK)
        return
    }
    let epoch = h + ZH_COMPLETE
    let before = atomicLoadAcquireU32(zU32Ptr(epoch))
    let busy = zLd(h + ZH_ACTIVE) != 0u64
    if (wantMajor || !busy) {
        let request = if (wantMajor) { 2u32 } else { 1u32 }
        if (atomicLoadAcquireU32(zU32Ptr(h + ZH_REQUEST)) < request) {
            zSignal(h + ZH_REQUEST, request)
        }
    }
    zUnlock(h, ZH_REQUEST_LOCK)
    let after = zAwaitChange(epoch, before)
    if (wantMajor && busy && after == before + 1u32) {
        let _ = zAwaitChange(epoch, after)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeSetGCThreshold(bytes: UInt64): Unit {
    let h = zRuntimeEnsureHeap()
    if (h == 0u64) { return }
    let max = zLd(h + ZH_MAX_CAPACITY)
    let limit = if (bytes < Z_GRANULE_SIZE) { Z_GRANULE_SIZE } else { bytes }
    // Publish one effective threshold for the common refill check.
    zLock(h, ZH_ALLOC_LOCK)
    zSt(h + ZH_USER_THRESHOLD, if (limit < max) { limit } else { max })
    zPublishThreshold(h, 0u64)
    zUnlock(h, ZH_ALLOC_LOCK)
}

// Keep an explicit setting across adaptive updates. Allow at least one
// granule of growth after a cycle when survivors exceed the request.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPublishThreshold(h: UInt64, adaptive: UInt64): Unit {
    let user = zLd(h + ZH_USER_THRESHOLD)
    let floor = zLd(h + ZH_LIVE_FLOOR)
    let limit = if (user > floor) { user } else { floor }
    zStRel(h + ZH_GC_THRESHOLD, if (user == 0u64) { adaptive } else { limit })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zBytesAllocatedSinceCompletedGC(h: UInt64): UInt64 {
    let now = zDriverStat(h, ZH_STAT_ALLOCATED_BYTES)
    let baseline = zLdAcq(h + ZH_ALLOCATED_BASELINE)
    return if (now > baseline) { now - baseline } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zGcAllocationHysteresis(threshold: UInt64, max: UInt64): UInt64 {
    let scaled = threshold >> 4u64
    let hysteresis = if (scaled < 65536u64) { 65536u64 } else { scaled }
    let room = if (max > threshold) { (max - threshold) >> 1u64 } else { 0u64 }
    return if (hysteresis < room) { hysteresis } else { room }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCollectionDue(h: UInt64): Bool {
    if (zLdAcq(h + ZH_ACTIVE) != 0u64 || zLdAcq(h + ZH_STAT_GC_RUNNING) != 0u64) { return false }
    let used = zLdAcq(h + ZH_USED)
    if (g_zGcStress != 0u64) {
        let max = zLd(h + ZH_MAX_CAPACITY)
        let minRes = zGranuleSize(h) << 1u64
        let pctRes = max >> 2u64
        let reserve = if (minRes > pctRes) { minRes } else { pctRes }
        if (used != 0u64 && max > reserve && used + reserve < max) { return true }
    }
    let threshold = zLdAcq(h + ZH_GC_THRESHOLD)
    if (used < threshold) { return false }
    // Explicit thresholds are absolute. Only adaptive refills need to sum
    // mutator counters to filter out page rounding after a completed cycle.
    if (zLdAcq(h + ZH_USER_THRESHOLD) != 0u64) { return true }
    let hysteresis = zGcAllocationHysteresis(threshold, zLd(h + ZH_MAX_CAPACITY))
    return zBytesAllocatedSinceCompletedGC(h) >= hysteresis
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zNeedsMajor(h: UInt64): Bool {
    if (g_zGcStress != 0u64) {
        let cycles = zLdAcq(h + ZH_STAT_MINOR) + zLdAcq(h + ZH_STAT_MAJOR)
        return (cycles & 1u64) == 1u64
    }
    // Young allocation bursts can fill the heap while the driver runs.
    // A major is useful only when there is old space to reclaim.
    return zLdAcq(h + ZH_OLD_USED) >= zLdAcq(h + ZH_MAJOR_THRESHOLD)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPostProactive(h: UInt64): Bool {
    if (zLdAcq(h + ZH_DRIVER) == 0u64) { return false }
    zLock(h, ZH_REQUEST_LOCK)
    if (zCollectionDue(h) && atomicLoadAcquireU32(zU32Ptr(h + ZH_REQUEST)) == 0u32) {
        zSignal(h + ZH_REQUEST, if (zNeedsMajor(h)) { 2u32 } else { 1u32 })
    }
    zUnlock(h, ZH_REQUEST_LOCK)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCollectIfDue(h: UInt64): Unit {
    if (zCollectionDue(h) && !zPostProactive(h)) { zRuntimeCollect(h, zNeedsMajor(h)) }
}

// On large heaps allow another 64 MiB per roughly 512 MB/s allocated,
// capped at 128 MiB. Decay gradually to avoid alternating short and long
// cycles near a rate boundary. Explicit collections with little allocation
// cannot inflate this budget merely by arriving close together.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRateAllowance(h: UInt64, before: UInt64): UInt64 {
    let now = UInt64(schedMonotonicNanos())
    let last = zLd(h + ZH_LAST_GC_NS)
    zSt(h + ZH_LAST_GC_NS, now)
    if (last == 0u64 || now <= last) { return 0u64 }
    let elapsed = now - last
    let after = zLdAcq(h + ZH_ALLOCATED_BASELINE)
    let delta = if (after > before) { after - before } else { 0u64 }
    let step = 64u64 * 1024u64 * 1024u64
    let rate = if (delta >= elapsed) { step * 2u64 } else if (delta >= (elapsed >> 1u64)) {
        step
    } else { 0u64 }
    let previous = zLd(h + ZH_RATE_ALLOWANCE)
    let decay = previous - (previous >> 2u64)
    let extra = if (rate > decay) { rate } else { decay }
    zSt(h + ZH_RATE_ALLOWANCE, extra)
    return extra
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRunCollection(h: UInt64, major: Bool): Unit {
    let before = zLdAcq(h + ZH_ALLOCATED_BASELINE)
    if (major) {
        let _ = zDriverCollectMajor(h)
    } else {
        let _ = zDriverCollectMinor(h)
    }
    let max = zLd(h + ZH_MAX_CAPACITY)
    var old = 0u64
    var survivors = 0u64
    let end = zGranulesInUse(h)
    var i = 0u64
    while (i < end) {
        let d = zPageStartingAt(h, i)
        if (zIsOldPage(d)) {
            old += zLd(d + ZP_SIZE)
        } else if (d != 0u64 && zLd8(d + ZP_AGE) != 0u64) {
            survivors += zLd(d + ZP_SIZE)
        }
        i += 1u64
    }
    zStRel(h + ZH_OLD_USED, old)
    let floor = zLd(h + ZH_MIN_THRESHOLD)
    if (major) {
        // Do not keep collecting a stable old generation. Leave room
        // for promotion, even when the old live set is large.
        let room = (max - old) >> 1u64
        let slack = if ((old >> 2u64) > floor) { old >> 2u64 } else { floor }
        let growth = if (room < slack) { room } else { slack }
        let high = zMajorLimit(max)
        zStRel(h + ZH_MAJOR_THRESHOLD, if (old + growth > high) { old + growth } else { high })
    }
    let live = old + survivors
    // Eden pages allocated during collection consume capacity beyond the
    // retained pages. Reserve that much space for the next cycle.
    let used = zLdAcq(h + ZH_USED)
    let allocated = if (used > live) { used - live } else { 0u64 }
    let previous = zLd(h + ZH_ALLOC_HEADROOM)
    let decay = previous - (previous >> 2u64)
    let demand = if (allocated > decay) { allocated } else { decay }
    zSt(h + ZH_ALLOC_HEADROOM, demand)

    // Charge headroom against free space, never against retained pages.
    // A busy heap can grow its nursery while there is still room for
    // another cycle's allocations plus evacuation targets.
    let free = max - live
    let reserve = demand + (max >> 3u64)
    let room = if (reserve < free) { free - reserve } else { 0u64 }
    // Pace from the retained set and the recent peak of allocations
    // during concurrent GC. The reservation size is only a ceiling.
    let extra = if (max >= 1073741824u64) { zRateAllowance(h, before) } else { 0u64 }
    let budget = floor + (live >> 1u64) + demand + extra
    let growth = if (budget < room) { budget } else { room }
    // Preserve a little progress near exhaustion, even when the
    // evacuation reserve exceeds the remaining space.
    let progress = if (free < 1048576u64) { free >> 1u64 } else { 524288u64 }
    let next = live + (if (growth > progress) { growth } else { progress })
    let floorAfterGC = live + Z_GRANULE_SIZE
    zLock(h, ZH_ALLOC_LOCK)
    zSt(h + ZH_LIVE_FLOOR, if (floorAfterGC < max) { floorAfterGC } else { max })
    zPublishThreshold(h, next)
    let threshold = zLd(h + ZH_GC_THRESHOLD)
    zUnlock(h, ZH_ALLOC_LOCK)

    // A whole nursery plus concurrent refills can be reused immediately.
    // Trim only sustained surplus, with a 32 MiB dead band after a burst.
    let keep = (if (threshold > live) { threshold - live } else { 0u64 }) + demand + Z_WARM_CACHE
    if (zLdAcq(h + ZH_CACHED) <= keep + Z_WARM_CACHE) {
        zSt(h + ZH_CACHE_EXCESS_SINCE, 0u64)
    } else {
        let now = UInt64(schedMonotonicNanos())
        let since = zLd(h + ZH_CACHE_EXCESS_SINCE)
        if (since == 0u64) {
            zSt(h + ZH_CACHE_EXCESS_SINCE, now)
        } else if (now - since >= Z_CACHE_DELAY_NS) {
            let _ = zTrimCache(h, keep, Z_WARM_CACHE)
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCarrierPolls(h: UInt64, word: UInt64): Unit {
    var i = 0u64
    while (i < zLdAcq(h + ZH_MUTATOR_COUNT)) {
        let m = zLd(h + ZH_MUTATORS + i * 8u64)
        zLock(m, ZM_DISPATCH_LOCK)
        let poll = zLdAcq(m + ZM_CARRIER_POLL)
        if (poll != 0u64) { zStRel(poll, word) }
        zUnlock(m, ZM_DISPATCH_LOCK)
        i += 1u64
    }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func MRT_ProcessFinalizers(_: UInt64): UInt64 {
    var obj = zMccReferenceWaitPending()
    while (obj != 0u64) {
        let _ = zMccReferenceInvokeFinalize(obj)
        obj = zMccReferenceWaitPending()
    }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MRT_ForceFullGC(): UInt64 { return zMccInvokeGC(true) }

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MRT_FlushGCInfo(): UInt64 {
    let heap = zRuntimeBoundHeap()
    if (heap != 0u64) {
        let m = zRuntimeCurrentMutator(heap)
        if (m != 0u64) { zMutatorFlush(m) }
    }
    return 0u64
}

// The standalone heap has no external VM graph. Revisit the complete
// managed graph when the host requests cycle resolution.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MRT_RolveCycleRef(): UInt64 { return zMccInvokeGC(true) }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zVisitStaticTableAddr(): UInt64 {
    let visit: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = zVisitStaticTable
    return UInt64(CPointer<Unit>(visit).toUIntNative())
}
