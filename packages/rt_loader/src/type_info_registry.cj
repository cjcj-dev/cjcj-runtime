// Image metadata indexing, outer extension publication and purge.

package rt_loader

import rt_sys.{sysSchedYield, sysMunmap}
import rt_mem.{
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32,
    atomicStoreReleaseU64,
    atomicFetchAddU64,
    rawReadU32,
    rawReadU64,
    rawWriteU32,
    rawWriteU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timAllocOuterSlab(cap: UInt64): UInt64 {
    if (cap < 4096u64 || (cap & 4095u64) != 0u64) {
        return 0u64
    }
    let bucketBytes = ((cap >> 12u64) + (cap >> 6u64)) * 8u64
    let entriesBytes = cap * OEXT_BYTES
    if (entriesBytes / OEXT_BYTES != cap) {
        return 0u64
    }
    let totalBytes = OEXT_SLAB_HDR_BYTES + entriesBytes + (OEXT_FALLBACK + 1u64) * bucketBytes
    if (totalBytes < entriesBytes) {
        return 0u64
    }
    let slab = anonMap(totalBytes)
    if (slab == 0u64) {
        return 0u64
    }
    rawWriteU64(slab, cap)
    rawWriteU64(slab + 8u64, totalBytes)
    rawWriteU64(slab + 16u64, 0u64)
    return slab + OEXT_SLAB_HDR_BYTES
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timOuterBucket(list: UInt64, cap: UInt64, uuid: UInt32, template: Bool): UInt64 {
    let base = if (template) { OEXT_BUCKETS } else { 0u64 }
    let key = if (uuid == 0u32) { OEXT_FALLBACK } else { base + (UInt64(uuid) & (OEXT_BUCKETS - 1u64)) }
    let bucketBytes = ((cap >> 12u64) + (cap >> 6u64)) * 8u64
    return list + cap * OEXT_BYTES + key * bucketBytes
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timTemplateUuid(tt: UInt64): UInt32 {
    if (tt == 0u64) { return 0u32 }
    return atomicLoadAcquireU32(timU32Ptr(tt + TT_OFF_TYPE_ARGS_NUM)) >> 16u32
}

// Writers hold the manager lock. Readers may observe a stale bit, but
// always acquire the catalog slot and recheck its target before use.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timOuterBit(bucket: UInt64, cap: UInt64, idx: UInt64, add: Bool): Unit {
    let sumWords = cap >> 12u64
    let group = idx >> 6u64
    let sumIdx = group >> 6u64
    let sumBit = 1u64 << (group & 63u64)
    let word = bucket + (sumWords + group) * 8u64
    let bit = 1u64 << (idx & 63u64)
    let bits = timAcquire(word)
    let updated = if (add) { bits | bit } else { bits & !bit }
    atomicStoreReleaseU64(timU64Ptr(word), updated)
    let sumAddr = bucket + sumIdx * 8u64
    let groups = timAcquire(sumAddr)
    atomicStoreReleaseU64(timU64Ptr(sumAddr), if (updated == 0u64) { groups & !sumBit } else { groups | sumBit })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timPublishOuter(list: UInt64, cap: UInt64, idx: UInt64, hdr: UInt64, ed: UInt64): Unit {
    if (ed == 0u64) { return }
    let target = rawReadU64(ed + ED_OFF_TARGET)
    let template = rawReadU32(ed + ED_OFF_ARG_NUM) != 0u32
    let uuid = if (template) { timTemplateUuid(target) }
        else if (target != 0u64) { timTiUuid(target) } else { 0u32 }
    let bucket = timOuterBucket(list, cap, uuid, template)
    let dst = list + idx * OEXT_BYTES
    rawWriteU64(dst + OEXT_OFF_HDR, hdr)
    rawWriteU64(dst + OEXT_OFF_BUCKET, bucket)
    atomicStoreReleaseU64(timU64Ptr(dst + OEXT_OFF_ED), ed)
    timOuterBit(bucket, cap, idx, true)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timGrowOuterLocked(mgr: UInt64, retiredHead: CPointer<UInt64>): UInt64 {
    let oldList = rawReadU64(mgr + TIM_OFF_EXT_LIST)
    if (oldList == 0u64) { return 0u64 }
    let oldSlab = oldList - OEXT_SLAB_HDR_BYTES
    let oldCap = rawReadU64(oldSlab)
    let newCap = oldCap * 2u64
    if (oldCap == 0u64 || newCap <= oldCap) { return 0u64 }
    let newList = timAllocOuterSlab(newCap)
    if (newList == 0u64) { return 0u64 }
    let count = rawReadU64(mgr + TIM_OFF_EXT_COUNT)
    var i = 0u64
    while (i < count) {
        let e = oldList + i * OEXT_BYTES
        let ed = rawReadU64(e + OEXT_OFF_ED)
        if (ed != 0u64) {
            timPublishOuter(newList, newCap, i, rawReadU64(e + OEXT_OFF_HDR), ed)
        }
        i += 1u64
    }
    atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_EXT_LIST), newList)
    rawWriteU64(oldSlab + 16u64, unsafe { retiredHead.read() })
    unsafe { retiredHead.write(oldSlab) }
    return newList
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timReleaseRetiredOuterSlabs(mgr: UInt64, retiredHead: UInt64): Unit {
    if (retiredHead == 0u64) { return }
    if (atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 0u64) != 0u64) {
        while (timAcquire(mgr + TIM_OFF_READERS) != 0u64) {
            let (safeIn, safeTok) = loaderEnterSafe()
            sysSchedYield()
            loaderLeaveSafe(safeIn, safeTok)
        }
    }
    var slab = retiredHead
    while (slab != 0u64) {
        let next = rawReadU64(slab + 16u64)
        let bytes = rawReadU64(slab + 8u64)
        let _ = sysMunmap(slab, pageRound(bytes))
        slab = next
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timRecordOuterLocked(mgr: UInt64, hdr: UInt64, ed: UInt64, retiredHead: CPointer<UInt64>): UInt64 {
    if (ed == 0u64) {
        return 0u64
    }
    var list = rawReadU64(mgr + TIM_OFF_EXT_LIST)
    if (list == 0u64) {
        return 0u64
    }
    var cap = rawReadU64(list - OEXT_SLAB_HDR_BYTES)
    let count = rawReadU64(mgr + TIM_OFF_EXT_COUNT)
    var i = 0u64
    var freeIdx = cap
    while (i < count) {
        let e = list + i * OEXT_BYTES
        let cur = rawReadU64(e + OEXT_OFF_ED)
        if (cur == ed) {
            return 1u64
        }
        if (cur == 0u64 && freeIdx == cap) {
            freeIdx = i
        }
        i = i + 1u64
    }
    var idx = freeIdx
    if (idx == cap) {
        if (count >= cap) {
            let grown = timGrowOuterLocked(mgr, retiredHead)
            if (grown == 0u64) {
                return 0u64
            }
            list = grown
            cap = rawReadU64(list - OEXT_SLAB_HDR_BYTES)
        }
        idx = count
    }
    timPublishOuter(list, cap, idx, hdr, ed)
    if (idx == count) { atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_EXT_COUNT), count + 1u64) }
    return 2u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderTimRegisterOuterExtension(hdr: UInt64, ed: UInt64): UInt64 {
    if (ed == 0u64) {
        return 0u64
    }
    let mgr = timManager()
    if (mgr == 0u64) {
        return 0u64
    }
    var retiredHead = 0u64
    let lock = timLockPtr(mgr)
    futexMutexLock(lock)
    let status = timRecordOuterLocked(mgr, hdr, ed, unsafe { CPointer<UInt64>(inout retiredHead) })
    if (status == 2u64) {
        timInvalidate()
    }
    futexMutexUnlock(lock)
    timReleaseRetiredOuterSlabs(mgr, retiredHead)
    return if (status != 0u64) { 1u64 } else { 0u64 }
}

// Indexes all static TypeInfos, TypeTemplates, and OuterTypeExtensions from a loaded image.
// Static parent enum constructors are parsed lazily on first reflection access via
// `xmEnumInfoParsed(ti)` so image startup never eagerly materializes unused generic ctors.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderIndexImageMetadata(hdr: UInt64): UInt64 {
    if (!cjHeaderIsValid(hdr)) {
        return 0u64
    }
    let mgr = timManager()
    if (mgr == 0u64) {
        return 0u64
    }
    var retiredHead = 0u64
    let lock = timLockPtr(mgr)
    futexMutexLock(lock)
    let nTt = cjImageRecordCount(hdr, LOADER_KIND_TYPE_TEMPLATE)
    var i = 0u64
    while (i < nTt) {
        timRecordTtLocked(mgr, hdr, cjImageRecordAt(hdr, LOADER_KIND_TYPE_TEMPLATE, i))
        i = i + 1u64
    }
    let nTi = cjImageRecordCount(hdr, LOADER_KIND_TYPE_INFO)
    i = 0u64
    while (i < nTi) {
        timRecordTiLocked(mgr, hdr, cjImageRecordAt(hdr, LOADER_KIND_TYPE_INFO, i))
        i = i + 1u64
    }
    let outerRange = cjHeaderTable(hdr, CJ_TABLE_OUTER_TYPE_EXTENSIONS)
    let outerCnt = outerRange.size() >> 2u64
    i = 0u64
    while (i < outerCnt) {
        let slot = outerRange.begin + (i << 2u64)
        let rel = rawReadU32(slot)
        if (rel != 0u32) {
            let ed = extRelativeRef(slot)
            let _ = timRecordOuterLocked(mgr, hdr, ed, unsafe { CPointer<UInt64>(inout retiredHead) })
        }
        i = i + 1u64
    }
    timInvalidate()
    futexMutexUnlock(lock)
    timReleaseRetiredOuterSlabs(mgr, retiredHead)
    return nTi + nTt
}

// Only the writer uses GTDs. The fast map stores the finished TI, so the
// descriptor array can be compacted without moving reader-visible storage.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timMarkDependents(mgr: UInt64, removed: UInt64, template: Bool): Unit {
    if (removed == 0u64) { return }
    let descs = rawReadU64(mgr + TIM_OFF_DESCS)
    let count = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
    var i = 0u64
    while (i < count) {
        let d = descs + i * GTD_BYTES
        i += 1u64
        if (rawReadU32(d + GTD_OFF_STATUS) != 2u32) { continue }
        let ti = rawReadU64(d + GTD_OFF_TYPE_INFO)
        if (template) {
            if (rawReadU64(d + GTD_OFF_TT) != removed) { continue }
        } else if (rawReadU64(ti + TI_OFF_SUPER) != removed) {
            let args = rawReadU64(d + GTD_OFF_ARGS)
            let n = UInt64(rawReadU32(d + GTD_OFF_ARG_SIZE))
            var k = 0u64
            while (k < n && rawReadU64(args + k * 8u64) != removed) { k += 1u64 }
            if (k == n) {
                let fields = rawReadU64(ti + TI_OFF_FIELDS)
                let size = UInt64(readU16LE(ti + TI_OFF_FIELD_NUM))
                k = 0u64
                while (fields != 0u64 && k < size && rawReadU64(fields + k * 8u64) != removed) { k += 1u64 }
                if (fields == 0u64 || k == size) { continue }
            }
        }
        rawWriteU32(d + GTD_OFF_STATUS, 3u32)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timRetireGenerics(mgr: UInt64): Unit {
    let descs = rawReadU64(mgr + TIM_OFF_DESCS)
    let count = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
    let list = rawReadU64(mgr + TIM_OFF_TI_LIST)
    let n = rawReadU64(mgr + TIM_OFF_TI_COUNT)
    // A nested instantiation can precede or follow its dependency.
    var changed = true
    while (changed) {
        changed = false
        var i = 0u64
        while (i < count) {
            let d = descs + i * GTD_BYTES
            i += 1u64
            if (rawReadU32(d + GTD_OFF_STATUS) != 3u32) { continue }
            changed = true
            rawWriteU32(d + GTD_OFF_STATUS, 0u32)
            let ti = rawReadU64(d + GTD_OFF_TYPE_INFO)
            timMarkDependents(mgr, ti, false)
            var j = 0u64
            while (j < n) {
                let ptr = list + j * CAT_BYTES + CAT_OFF_PTR
                if (rawReadU64(ptr) == ti) {
                    atomicStoreReleaseU64(timU64Ptr(ptr), 0u64)
                    break
                }
                j += 1u64
            }
        }
    }
    var kept = 0u64
    var i = 0u64
    while (i < count) {
        let d = descs + i * GTD_BYTES
        if (rawReadU32(d + GTD_OFF_STATUS) == 2u32) {
            if (i != kept) { timCopyBytes(descs + kept * GTD_BYTES, d, GTD_BYTES) }
            kept += 1u64
        }
        i += 1u64
    }
    rawWriteU64(mgr + TIM_OFF_DESC_COUNT, kept)
}

// Purges cached metadata entries belonging to `hdr` and invalidates the generic fast map.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPurgeImageMetadata(hdr: UInt64): UInt64 {
    let mgr = timManagerPeek()
    if (mgr == 0u64 || hdr == 0u64) {
        return 0u64
    }
    let lock = timLockPtr(mgr)
    futexMutexLock(lock)
    // A recursive builder keeps GTD pointers while it runs callbacks.
    while (timAcquire(mgr + TIM_OFF_BUILD_OWNER) != 0u64) {
        futexMutexUnlock(lock)
        let (safeIn, safeTok) = loaderEnterSafe()
        sysSchedYield()
        loaderLeaveSafe(safeIn, safeTok)
        futexMutexLock(lock)
    }
    let tiList = rawReadU64(mgr + TIM_OFF_TI_LIST)
    let tiCnt = rawReadU64(mgr + TIM_OFF_TI_COUNT)
    var i = 0u64
    while (i < tiCnt) {
        let e = tiList + i * CAT_BYTES
        if (rawReadU64(e + CAT_OFF_HDR) == hdr) {
            let ti = rawReadU64(e + CAT_OFF_PTR)
            timMarkDependents(mgr, ti, false)
            if (rawReadU64(mgr + TIM_OFF_ANY_TI) == ti) { rawWriteU64(mgr + TIM_OFF_ANY_TI, 0u64) }
            if (rawReadU64(mgr + TIM_OFF_OBJ_TI) == ti) { rawWriteU64(mgr + TIM_OFF_OBJ_TI, 0u64) }
            rawWriteU64(e + CAT_OFF_HDR, 0u64)
            atomicStoreReleaseU64(timU64Ptr(e + CAT_OFF_PTR), 0u64)
        }
        i = i + 1u64
    }
    let ttList = rawReadU64(mgr + TIM_OFF_TT_LIST)
    let ttCnt = rawReadU64(mgr + TIM_OFF_TT_COUNT)
    i = 0u64
    while (i < ttCnt) {
        let e = ttList + i * CAT_BYTES
        if (rawReadU64(e + CAT_OFF_HDR) == hdr) {
            timMarkDependents(mgr, rawReadU64(e + CAT_OFF_PTR), true)
            rawWriteU64(e + CAT_OFF_HDR, 0u64)
            atomicStoreReleaseU64(timU64Ptr(e + CAT_OFF_PTR), 0u64)
        }
        i = i + 1u64
    }
    timRetireGenerics(mgr)
    let extList = rawReadU64(mgr + TIM_OFF_EXT_LIST)
    let extCap = if (extList != 0u64) { rawReadU64(extList - OEXT_SLAB_HDR_BYTES) } else { 0u64 }
    let extCnt = rawReadU64(mgr + TIM_OFF_EXT_COUNT)
    i = 0u64
    while (i < extCnt && extList != 0u64) {
        let e = extList + i * OEXT_BYTES
        if (rawReadU64(e + OEXT_OFF_HDR) == hdr) {
            rawWriteU64(e + OEXT_OFF_HDR, 0u64)
            atomicStoreReleaseU64(timU64Ptr(e + OEXT_OFF_ED), 0u64)
            timOuterBit(rawReadU64(e + OEXT_OFF_BUCKET), extCap, i, false)
        }
        i = i + 1u64
    }
    // Invalidate fast map slots & bump generation.
    let tableAddr = mgr + TIM_OFF_FAST_TABLE
    let slots = rawReadU64(tableAddr + TFM_TABLE_OFF_SLOTS)
    let cap = rawReadU64(tableAddr + TFM_TABLE_OFF_CAPACITY)
    i = 0u64
    while (i < cap) {
        atomicStoreReleaseU64(timU64Ptr(slots + i * 8u64), 0u64)
        i += 1u64
    }
    rawWriteU64(tableAddr + TFM_TABLE_OFF_SIZE, 0u64)
    let _ = atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_FAST_MAP + TFM_MAP_OFF_GENERATION), 1u64)
    timInvalidate()
    futexMutexUnlock(lock)
    // Readers that followed an image pointer before detachment must finish
    // before dlclose. Never wait with the manager lock held across callbacks.
    // The RMW orders detachment before every later reader increment.
    if (atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 0u64) != 0u64) {
        while (timAcquire(mgr + TIM_OFF_READERS) != 0u64) {
            let (safeIn, safeTok) = loaderEnterSafe()
            sysSchedYield()
            loaderLeaveSafe(safeIn, safeTok)
        }
    }
    return 1u64
}
