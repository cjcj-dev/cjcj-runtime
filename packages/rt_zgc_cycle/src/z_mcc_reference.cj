// Weak references and finalizers: registration, the pending queue and GC processing.

package rt_zgc_cycle

import rt_sched.{schedCarrierWait}
import rt_asm.{asmCallFn3, asmCallFn3WithTls}
import rt_sys.{sysCarrierTls, TLD_OFFSET_MUTATOR, osAddrWait32, osAddrWakeAll32}
import rt_mem.{rawMemCopy, rawMemMove, atomicLoadAcquireU32, atomicStoreReleaseU32}
import rt_obj.{OBJECT_HEADER_SIZE, TI64_TYPE_ARGS_NUM_OFFSET, TI64_SOURCE_GENERIC_OFFSET}
import rt_zgc.{ZAddress, zU64ToBytePtr}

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
