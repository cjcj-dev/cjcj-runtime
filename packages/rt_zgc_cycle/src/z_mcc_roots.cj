// Runtime root sets: static slots, registered address ranges, exception tables and
// fallback TLS slots.

package rt_zgc_cycle

import rt_sched.{
    g_fallbackTlsSlab, FALLBACK_TLS_MAX, FALLBACK_TLS_SLOT_BYTES, FALLBACK_TLS_OFF_TID,
    FALLBACK_TLS_OFF_OBJ
}
import rt_asm.{cjTrap, asmCallFn3, asmRtRootSlot, RT_ROOT_SLOT_EH_TABLE}
import rt_sys.{vmemCommitAnon, vmemRelease}
import rt_mem.{rawMemCopy, atomicLoadAcquireU64}
import rt_zgc.{zU64ToBytePtr}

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
public func zVisitStaticTableAddr(): UInt64 {
    let visit: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = zVisitStaticTable
    return UInt64(CPointer<Unit>(visit).toUIntNative())
}
