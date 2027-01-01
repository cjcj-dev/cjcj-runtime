// String deduplication table.

package rt_zgc_cycle

import rt_sys.{vmemCommitAnon}
import rt_obj.{ARRAY_HEADER_SIZE, TI64_INSTANCE_SIZE_OFFSET, TYPE_KIND_RAWARRAY}
import rt_zgc.{ZAddress}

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
