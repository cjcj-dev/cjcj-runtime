// Export handles and the cross-VM access barrier.

package rt_zgc_cycle

import rt_zgc.{ZAddress, zGlobalsIsHeapAddress}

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
