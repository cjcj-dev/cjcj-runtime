// rt_zgc_cycle - ZRelocate: relocation set, forwarding, object copy, in-place compaction,
// and the self-healing load barrier that cooperates with it.
//
// HotSpot anchors (jdk/src/hotspot/share/gc/z):
//   ZBarrier::remap_generation             zBarrier.inline.hpp:110
//   ZRelocate::relocate_object             zRelocate.cpp:382
//   ZRelocate::forward_object              zRelocate.cpp:412
//   try_relocate_object_inner              zRelocate.cpp:610
//   update_remset_old_to_old               zRelocate.cpp:652
//   update_remset_promoted                 zRelocate.cpp:797
//   start_in_place_relocation              zRelocate.cpp:862
//   ZRelocate::compute_to_age              zRelocate.cpp:1309
//   ZRelocate::flip_age_pages              zRelocate.cpp:1401
//   ZFragmentationLimit / ZYoungCompactionLimit   z_globals.hpp:40 / :58
//
// Each forwarding owns its source lock. Only target page replacement uses ZH_RELOC_LOCK.

package rt_zgc_cycle

import rt_mem.{
    atomicCasValU64, atomicLoadAcquireU32, atomicFetchAddU32, atomicFetchSubU32,
    atomicFenceSeqCst, zxCasU64, rawMemCopy, rawMemMove
}
import rt_sys.{vmemCommitAnon, vmemRelease, osAddrWait32, osAddrWakeAll32}
import rt_zgc.{
    ZColorState, ZPointer, ZAddress, ZAddressUnsafe, ZOffset, ZForwarding, zForwardingNEntries,
    zForwardingSetInPlaceAtomic, zForwardingMarkDoneAtomic, zU64ToForwardingPtr, zU64ToU64Ptr,
    zU64ToPagePtr, zPageAllocObjectAtomic, zPageAgeNext, zBarrierSelfHealLoadGood,
    Z_PAGE_TYPE_LARGE, Z_PAGE_TYPE_MEDIUM, Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_OLD,
    Z_FWD_DONE_OFFSET, Z_FWD_REF_COUNT_OFFSET, Z_POINTER_REMEMBERED_MASK
}

// Private sets of small relocation targets, indexed by worker and age.
const Z_FRAGMENTATION_LIMIT: UInt64 = 5u64
const Z_YOUNG_COMPACTION_LIMIT: UInt64 = 25u64
const Z_FWD_HEADER_BYTES: UInt64 = 128u64   // ZForwarding (80B), wait state follows
const ZP_REMAP = 4u64 // ZPage.relocatePromoted, closed page for major remap
const Z_FWD_WAIT_EPOCH: UInt64 = 80u64      // UInt32 futex epoch for refCount/done transitions
const Z_FWD_WAITERS: UInt64 = 84u64         // UInt32 waiter count (avoids wake syscall when 0)
const Z_SELECT_NONE: UInt64 = 0u64
const Z_SELECT_FLIP: UInt64 = 1u64
const Z_SELECT_RELOCATE: UInt64 = 2u64
const Z_SELECT_CANDIDATE_SMALL: UInt64 = 3u64
const Z_SELECT_CANDIDATE_MED: UInt64 = 4u64

const ZSEL_CTX_BYTES: UInt64 = 512u64
const ZSEL_PART_BYTES: UInt64 = ZSEL_PARTITIONS * 8u64

// --- forwarding reference counting (HotSpot zForwarding.cpp:85-183) -----------
// refCount > 0: active retainers (starts at 1 for the owning relocation worker).
// refCount < 0: page claimed for in-place compaction or teardown; no new retainers.
// refCount == 0: page detached/released.

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFwdWakeWaiters(fwd: UInt64): Unit {
    let _ = atomicFetchAddU32(zU32Ptr(fwd + Z_FWD_WAIT_EPOCH), 1u32)
    atomicFenceSeqCst()
    if (atomicLoadAcquireU32(zU32Ptr(fwd + Z_FWD_WAITERS)) != 0u32) {
        let _ = osAddrWakeAll32(zU32Ptr(fwd + Z_FWD_WAIT_EPOCH))
    }
}

// Returns 1 if retained, 0 if already released, -1 if claimed.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFwdRetainPage(fwd: UInt64): Int64 {
    let ptr = zU64ToU64Ptr(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))
    var cur = zLdAcq(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))
    while (true) {
        let rc = Int64(cur)
        if (rc == 0) { return 0 }
        if (rc < 0) { return -1 }
        let next = UInt64(rc + 1)
        let prev = atomicCasValU64(ptr, cur, next)
        if (prev == cur) { return 1 }
        cur = prev
    }
    return 0
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFwdReleasePage(fwd: UInt64): Unit {
    let ptr = zU64ToU64Ptr(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))
    var cur = zLdAcq(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))
    while (true) {
        let rc = Int64(cur)
        let next = if (rc > 0) { UInt64(rc - 1) } else { UInt64(rc + 1) }
        let prev = atomicCasValU64(ptr, cur, next)
        if (prev == cur) {
            if ((rc == 1 || rc == -2 || rc == -1) &&
                atomicLoadAcquireU32(zU32Ptr(fwd + Z_FWD_WAITERS)) != 0u32) {
                zFwdWakeWaiters(fwd)
            }
            return
        }
        cur = prev
    }
}

// Inverts positive refCount -> -refCount and waits until all other retainers drain to -1.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFwdClaimPage(fwd: UInt64): Unit {
    let ptr = zU64ToU64Ptr(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))
    var cur = zLdAcq(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))
    while (true) {
        let rc = Int64(cur)
        let neg = UInt64(0 - rc)
        let prev = atomicCasValU64(ptr, cur, neg)
        if (prev == cur) {
            if (rc != 1) {
                while (Int64(zLdAcq(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))) != -1) {
                    let epoch = atomicLoadAcquireU32(zU32Ptr(fwd + Z_FWD_WAIT_EPOCH))
                    let _ = atomicFetchAddU32(zU32Ptr(fwd + Z_FWD_WAITERS), 1u32)
                    atomicFenceSeqCst()
                    if (Int64(zLdAcq(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))) != -1) {
                        let _ = osAddrWait32(zU32Ptr(fwd + Z_FWD_WAIT_EPOCH), epoch, 0u64)
                    }
                    let _ = atomicFetchSubU32(zU32Ptr(fwd + Z_FWD_WAITERS), 1u32)
                }
            }
            return
        }
        cur = prev
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFwdWaitDone(fwd: UInt64): Unit {
    if (zLdAcq(fwd + UInt64(Z_FWD_DONE_OFFSET)) != 0u64) { return }
    let epoch = atomicLoadAcquireU32(zU32Ptr(fwd + Z_FWD_WAIT_EPOCH))
    let _ = atomicFetchAddU32(zU32Ptr(fwd + Z_FWD_WAITERS), 1u32)
    atomicFenceSeqCst()
    if (zLdAcq(fwd + UInt64(Z_FWD_DONE_OFFSET)) == 0u64) {
        let _ = osAddrWait32(zU32Ptr(fwd + Z_FWD_WAIT_EPOCH), epoch, 0u64)
    }
    let _ = atomicFetchSubU32(zU32Ptr(fwd + Z_FWD_WAITERS), 1u32)
}

// --- remapping ----------------------------------------------------------------

// Resolves a colored pointer to its current address, relocating the object if its page is
// being evacuated. A pointer stale in both generations always refers to an old object:
// the old Relocate Start pause remaps every field that can hold a young reference.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zMakeLoadGood(h: UInt64, raw: UInt64, cfg: ZColorState): UInt64 {
    let ptr = ZPointer.make(raw)
    let addr = cfg.uncolorUnsafe(ptr).raw
    if (addr == 0u64 || (raw & cfg.loadBadMask) == 0u64) {
        return addr
    }
    let which = if (cfg.isOldLoadGood(ptr)) { ZH_YOUNG_FWD } else { ZH_OLD_FWD }
    return zForwardObject(h, which, addr, cfg, false)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zForwardingOf(h: UInt64, which: UInt64, addr: UInt64): UInt64 {
    let off = zOffsetOf(h, addr)
    if (off >= zLd(h + ZH_VIRTUAL_SIZE)) {
        return 0u64
    }
    return zLdAcq(zLd(h + which) + ((off >> (zGranuleShift(h) & 63u64)) << 3u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zForwardObject(h: UInt64, which: UInt64, addr: UInt64, cfg: ZColorState, driver: Bool): UInt64 {
    let fwd = zForwardingOf(h, which, addr)
    if (fwd == 0u64) {
        return addr
    }
    let f = unsafe { zU64ToForwardingPtr(fwd).read() }
    while (true) {
        let hit = f.findAddress(ZAddressUnsafe.make(addr), cfg)
        if (hit[0].raw != 0u64) {
            return hit[0].raw
        }
        if (zLdAcq(fwd + UInt64(Z_FWD_DONE_OFFSET)) != 0u64) {
            // Every live object is forwarded; this address belongs to a dead object.
            let last = f.findAddress(ZAddressUnsafe.make(addr), cfg)[0].raw
            return if (last != 0u64) { last } else { addr }
        }
        let moved = zRelocateObject(h, fwd, f, addr, hit[1], 0u64, cfg, driver, 0u64)
        if (moved != 0u64 || driver) {
            return moved
        }
        // Plain local roots are resolved by the stopped driver before
        // workers start. Finish a full page here instead of waiting on self.
        if (zLdAcq(h + ZH_LOCAL_REMAP) != 0u64) {
            zCompactInPlace(h, fwd, f, cfg)
            continue
        }
        // No target memory or page claimed for in-place compaction: wait until done.
        zFwdWaitDone(fwd)
    }
    return addr
}

// The mutator load barrier for one reference slot; heals the slot with a CAS.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zLoadBarrier(h: UInt64, slot: UInt64): UInt64 {
    return zResolveLoad(h, slot, zLdAcq(slot))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zResolveLoad(h: UInt64, slot: UInt64, raw: UInt64): UInt64 {
    if ((raw & zLd(h + ZH_LOAD_BAD)) == 0u64 || (raw >> 16u64) == 0u64) { return raw >> 16u64 }
    return zLoadBarrierSlow(h, slot, raw)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zLoadBarrierSlow(h: UInt64, slot: UInt64, raw: UInt64): UInt64 {
    let cfg = zColor(h)
    let addr = zMakeLoadGood(h, raw, cfg)
    if (addr != 0u64 && (raw & cfg.loadBadMask) != 0u64) {
        let _ = zBarrierSelfHealLoadGood(zU64ToU64Ptr(slot), ZPointer.make(raw),
            cfg.loadGood(ZAddress.make(addr), ZPointer.make(raw)), false, cfg)
    }
    return addr
}

// --- object copy ----------------------------------------------------------------

// In-place compaction can overlap. Move the StateWord verbatim.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCopyUp(from: UInt64, to: UInt64, bytes: UInt64): Unit {
    rawMemMove(to, from, bytes)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zTargetSlot(h: UInt64, pageType: UInt64, age: UInt64): UInt64 {
    let base = if (pageType == UInt64(Z_PAGE_TYPE_MEDIUM)) { ZH_TARGET_MEDIUM } else { ZH_TARGET_SMALL }
    return h + base + (age << 3u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zAllocTarget(h: UInt64, pageType: UInt64, age: UInt64, bytes: UInt64): UInt64 {
    let slot = zTargetSlot(h, pageType, age)
    let base = zLd(h + ZH_HEAP_BASE)
    // Targets remain allocated through the entire job. A racing thread
    // may still reserve the tail of a target after it has been replaced.
    let current = zLdAcq(slot)
    if (current != 0u64) {
        let addr = zPageAllocObjectAtomic(zU64ToPagePtr(current), bytes, base)
        if (addr != 0u64) { return addr }
    }
    zLock(h, ZH_RELOC_LOCK)
    let latest = zLdAcq(slot)
    var addr = 0u64
    if (latest != 0u64) {
        addr = zPageAllocObjectAtomic(zU64ToPagePtr(latest), bytes, base)
    }
    if (addr == 0u64) {
        let kind = UInt8(pageType)
        let d = zAllocRegularPage(h, kind, zCyclePageSize(h, kind, bytes), UInt8(age))
        if (d != 0u64) {
            if (zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK) { zSt8(d + ZP_REMAP, 1u64) }
            addr = zBumpPage(d, kind, bytes, base)
            zStRel(slot, d)
        }
    }
    zUnlock(h, ZH_RELOC_LOCK)
    return addr
}

// No other thread bumps this page. A mutator assisting relocation
// uses the shared target, as do medium objects and small heaps.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zAllocWorkerTarget(h: UInt64, slot: UInt64, kind: UInt8, age: UInt8, bytes: UInt64): UInt64 {
    let current = zLd(slot)
    if (current != 0u64) {
        let addr = zBumpPage(current, kind, bytes, zLd(h + ZH_HEAP_BASE))
        if (addr != 0u64) { return addr }
    }
    // Under pressure reuse a shared tail (including one produced by
    // in-place compaction) before asking the allocator for another page.
    let max = zLd(h + ZH_MAX_CAPACITY)
    if (zLdAcq(h + ZH_USED) >= max - (max >> 4u64)) {
        return zAllocTarget(h, UInt64(kind), UInt64(age), bytes)
    }
    let d = zAllocRegularPage(h, kind, zCyclePageSize(h, kind, bytes), age)
    if (d == 0u64) { return 0u64 }
    if (zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK) { zSt8(d + ZP_REMAP, 1u64) }
    zSt(slot, d)
    return zBumpPage(d, kind, bytes, zLd(h + ZH_HEAP_BASE))
}

// Rewinds a lost relocation target allocation if `top` has not moved past it.
// If another thread already allocated above `to`, the complete copied object
// remains safely parseable by page walks and will be reclaimed on the next cycle.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zUndoAllocTarget(h: UInt64, to: UInt64, bytes: UInt64): Unit {
    let d = zPageOf(h, to)
    if (d == 0u64) { return }
    let off = zOffsetOf(h, to)
    let aligned = zAlign(bytes, zPageAlign(d))
    let _ = atomicCasValU64(zU64ToU64Ptr(d + ZP_TOP), off + aligned, off)
}

// Lock-free copy-then-CAS relocation (HotSpot zRelocate.cpp:360-410, :610-650).
// Retains the source page on mutator paths, allocates target memory, copies
// the object, and atomically inserts the forwarding entry via CAS. On CAS loss,
// undoes the target bump (if still at top) and returns the winning address.
// Returns 0 if no target memory is available or the source page was claimed/released.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRelocateObject(h: UInt64, fwd: UInt64, f: ZForwarding, addr: UInt64, cursor: UInt64,
    fromPage: UInt64, cfg: ZColorState, driver: Bool, targets: UInt64): UInt64 {
    if (!driver) {
        let retained = zFwdRetainPage(fwd)
        if (retained <= 0) {
            return 0u64
        }
        // Dead objects (e.g. SATB pre-store references) must not consume target
        // space or forwarding table slots while evacuation is still in progress.
        if (!zBitTest(zLd(h + ZH_LIVE_MAP), zOffsetOf(h, addr))) {
            zFwdReleasePage(fwd)
            return addr
        }
    }
    let from = if (fromPage != 0u64) { fromPage } else { zPageOf(h, addr) }
    let bytes = zObjectSize(addr)
    let kind = zLd8(from + ZP_TYPE)
    let age = UInt64(f.toAge)
    let to = if (targets != 0u64 && kind != UInt64(Z_PAGE_TYPE_MEDIUM)) {
        zAllocWorkerTarget(h, targets + age * 8u64, UInt8(kind), UInt8(age), bytes)
    } else {
        zAllocTarget(h, kind, age, bytes)
    }
    if (to == 0u64) {
        if (!driver) { zFwdReleasePage(fwd) }
        return 0u64
    }
    rawMemCopy(to, addr, bytes)
    let winner = f.insertAddress(ZAddress.make(addr), ZAddress.make(to), cursor, cfg).raw
    if (winner == to) {
        // Only the CAS winner performs remembered-set upkeep and accounting.
        // Source page remains retained until after remset upkeep finishes.
        if (f.fromAge == Z_PAGE_AGE_OLD) {
            zRemsetCopyObject(h, addr, to, bytes)
        } else if (f.toAge == Z_PAGE_AGE_OLD) {
            zRememberPromotedFields(h, to, cfg)
            zAdd(h + ZH_STAT_PROMOTED, 1u64)
        }
        if (!driver) {
            zAdd(h + ZH_STAT_MUTATOR_RELOCATED, 1u64)
        }
    } else {
        zUndoAllocTarget(h, to, bytes)
    }
    if (!driver) {
        zFwdReleasePage(fwd)
    }
    return winner
}

// Remembered-set upkeep, then publication of the forwarding entry (in-place path;
// caller holds exclusive ownership via zFwdClaimPage).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFinishCopy(h: UInt64, f: ZForwarding, from: UInt64, to: UInt64, bytes: UInt64, cursor: UInt64,
    cfg: ZColorState): Unit {
    if (f.fromAge == Z_PAGE_AGE_OLD) {
        zRemsetMoveObject(h, from, to, bytes)
    } else if (f.toAge == Z_PAGE_AGE_OLD) {
        zRememberPromotedFields(h, to, cfg)
        zAdd(h + ZH_STAT_PROMOTED, 1u64)
    }
    let _ = f.insertAddress(ZAddress.make(from), ZAddress.make(to), cursor, cfg)
}

// Remembers fields of a newly old object that may refer to young objects. Targets in the
// young relocation set count as young because they may not have moved yet.
// For non-young targets (old or null), ensure both remembered bits are set so a
// pre-RelocateStart one-epoch color cannot alias as store-good two young cycles later
// without triggering the store barrier (HotSpot zRelocate.cpp:740-795).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRememberPromotedFields(h: UInt64, obj: UInt64, cfg: ZColorState): Unit {
    var it = ZSlotIter.of(obj)
    var slot = it.next()
    while (slot != 0u64) {
        let raw = zLdAcq(slot)
        let target = cfg.uncolorUnsafe(ZPointer.make(raw)).raw
        if (target != 0u64 &&
            (zForwardingOf(h, ZH_YOUNG_FWD, target) != 0u64 || zIsYoungPage(zPageOf(h, target)))) {
            zRememberUnchecked(h, slot)
        } else if (raw == 0u64) {
            let _ = zxCasU64(zU64ToU64Ptr(slot), 0u64, cfg.colorNull().raw)
        } else if ((raw & Z_POINTER_REMEMBERED_MASK) != Z_POINTER_REMEMBERED_MASK) {
            let _ = zxCasU64(zU64ToU64Ptr(slot), raw, raw | Z_POINTER_REMEMBERED_MASK)
        }
        slot = it.next()
    }
}

// --- relocation set ---------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zToAge(h: UInt64, d: UInt64): UInt64 {
    return UInt64(zPageAgeNext(UInt8(zLd8(d + ZP_AGE)), UInt8(zLd(h + ZH_TENURING) & 0xFFu64)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zClearLive(h: UInt64, d: UInt64): Unit {
    // A retained page is closed to allocation. Keep its exact survivor
    // set for the remap pause and next cycle's ambiguous root validation.
    let start = zLd(d + ZP_START) >> 6u64
    let size = zUsedBitmapBytes(d)
    let live = zLd(h + ZH_LIVE_MAP) + start
    rawMemCopy(zLd(h + ZH_PAGE_INDEX) + start, live, size)
    zSt(d + ZP_RETAINED, 1u64)
    zZero(live, size)
    zSt(d + ZP_LIVE_OBJECTS, 0u64)
    zSt(d + ZP_LIVE_BYTES, 0u64)
    zSt(d + ZP_MARK_OBJECT_BYTES, 0u64)
}

// --- dynamic tenuring (HotSpot zArguments.cpp:162-170, zGeneration.cpp:719-821) ---

// Upper bound on survivor ages whose per-age relocation headroom fits within the
// 25% young overhead budget, computed via zCycleLiveHeurTenuringLimit.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleTenuringLimit(h: UInt64): UInt64 {
    let maxCap = zLd(h + ZH_MAX_CAPACITY)
    let granule = zGranuleSize(h)
    let helpers = zLd(h + ZH_HELPERS)
    let smallWorkers = if (maxCap >= 1073741824u64 && helpers != 0u64) { 1u64 + helpers } else { 1u64 }
    let medSize = zCycleLiveHeurMediumPageSize(maxCap, granule)
    let perAge = smallWorkers * granule + medSize
    let budget = maxCap >> 2u64
    let limit = zCycleLiveHeurTenuringLimit(perAge, budget, 14u64)
    return if (limit == 0u64) { 1u64 } else { limit }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zSetDynamicTenuring(h: UInt64, enabled: Bool): Unit {
    zSt(h + ZH_TENURING_AUTO, if (enabled) { 1u64 } else { 2u64 })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zIsDynamicTenuring(h: UInt64): Bool {
    let mode = zLd(h + ZH_TENURING_AUTO)
    if (mode == 1u64) { return true }
    if (mode == 2u64) { return false }
    return h == zRuntimeBoundHeap()
}

// Updates ZH_TENURING from per-age survival decay and young residency (integer
// division-free port of ZGenerationYoung::compute_tenuring_threshold, capped by
// zCycleLiveHeurTenuringLimit).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zUpdateDynamicTenuring(h: UInt64, liveByAge: VArray<UInt64, $16>,
    totalYoungLive: UInt64, lastPopulatedAge: UInt64): Unit {
    if (g_zGcStress != 0u64) {
        zSt(h + ZH_TENURING, 1u64)
        return
    }
    if (!zIsDynamicTenuring(h)) {
        return
    }
    let maxAges = zCycleTenuringLimit(h)
    if (totalYoungLive == 0u64) {
        let cur = zLd(h + ZH_TENURING)
        if (cur > maxAges) { zSt(h + ZH_TENURING, maxAges) }
        return
    }
    let maxCap = zLd(h + ZH_MAX_CAPACITY)
    // floor(log2(maxCap / totalYoungLive)), clamped to [1, 8].
    var logRes = 0u64
    var probe = totalYoungLive
    let halfCap = maxCap >> 1u64
    while (logRes < 8u64 && probe <= halfCap) {
        probe = probe + probe
        logRes += 1u64
    }
    if (logRes == 0u64) { logRes = 1u64 }
    var prevSum = 0u64
    var currSum = 0u64
    var samples = 0u64
    var a: Int64 = 1
    while (a <= 15) {
        let prev = liveByAge[a - 1]
        let curr = liveByAge[a]
        if (prev != 0u64 && curr != 0u64) {
            prevSum = if (prev >= !0u64 - prevSum) { !0u64 } else { prevSum + prev }
            currSum = if (curr >= !0u64 - currSum) { !0u64 } else { currSum + curr }
            samples += 1u64
        }
        a += 1
    }
    var raw = logRes
    if (samples != 0u64) {
        if ((prevSum >> 2u64) >= currSum) {
            raw = logRes + 3u64
        } else if ((prevSum >> 1u64) >= currSum) {
            raw = logRes + 2u64
        } else if (prevSum > currSum) {
            raw = logRes + 1u64
        } else if ((currSum >> 1u64) >= prevSum) {
            raw = if (logRes > 2u64) { logRes - 2u64 } else { 1u64 }
        } else {
            raw = if (logRes > 1u64) { logRes - 1u64 } else { 1u64 }
        }
    }
    let upper = zCycleMin(lastPopulatedAge + 1u64, maxAges)
    let lower = zCycleMin(1u64, upper)
    let chosen = zCycleMax(lower, zCycleMin(raw, upper))
    zSt(h + ZH_TENURING, chosen)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zEnsureSelBuf(h: UInt64, maxPages: UInt64): UInt64 {
    let needed = ZSEL_CTX_BYTES + ZSEL_PART_BYTES + maxPages * ZSEL_ROW_BYTES * 2u64
    let cur = zLd(h + ZH_SEL_BUF)
    if (cur != 0u64 && zLd(h + ZH_SEL_BUF_BYTES) >= needed) {
        return cur
    }
    let total = zAlign(needed, 65536u64)
    let next = vmemCommitAnon(total)
    if (next == 0u64) {
        return 0u64
    }
    if (cur != 0u64) {
        let _ = vmemRelease(cur, zLd(h + ZH_SEL_BUF_BYTES))
    }
    zSt(h + ZH_SEL_BUF, next)
    zSt(h + ZH_SEL_BUF_BYTES, total)
    return next
}

// Runs HotSpot's ZRelocationSetSelectorGroup::select_inner via zCycleLiveSelect on
// all candidate pages carrying `tag`, marking selected pages Z_SELECT_RELOCATE and
// flipping/clearing rejected dense tail pages. Returns total forwarding bytes added.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRunSelectGroup(h: UInt64, young: Bool, buf: UInt64, tag: UInt64,
    count: UInt64, usable: UInt64, keep: UInt64): UInt64 {
    let ctx = buf
    let partitions = buf + ZSEL_CTX_BYTES
    let rows = partitions + ZSEL_PART_BYTES
    let sorted = rows + count * ZSEL_ROW_BYTES
    zZero(ctx, 320u64)
    zZero(partitions, ZSEL_PART_BYTES)
    var filled = 0u64
    var index = 0u64
    let limit = zGranulesInUse(h)
    while (index < limit && filled < count) {
        let d = zPageStartingAt(h, index)
        index += 1u64
        if (d == 0u64 || zIsYoungPage(d) != young || zLd(d + ZP_FLIP_PENDING) != tag) {
            continue
        }
        let row = rows + filled * ZSEL_ROW_BYTES
        zSt(row, d)
        zSt(row + ZSEL_ROW_LIVE, zLd(d + ZP_LIVE_BYTES))
        zSt(row + ZSEL_ROW_ENTRIES, zForwardingNEntries(zLd(d + ZP_LIVE_OBJECTS)))
        zSt(row + ZSEL_ROW_AGE, zLd8(d + ZP_AGE))
        zSt(row + ZSEL_ROW_SIZE, zLd(d + ZP_SIZE))
        filled += 1u64
    }
    zSt(ctx + ZSEL_CTX_ROWS, rows)
    zSt(ctx + ZSEL_CTX_SORTED, sorted)
    zSt(ctx + ZSEL_CTX_PARTITIONS, partitions)
    zSt(ctx + ZSEL_CTX_NPAGES, filled)
    zSt(ctx + ZSEL_CTX_USABLE, usable)
    zSt(ctx + ZSEL_CTX_KEEP, keep)
    let selected = zCycleLiveSelect(ctx)
    var bytes = 0u64
    var i = 0u64
    while (i < selected) {
        let row = sorted + i * ZSEL_ROW_BYTES
        let d = zLd(row)
        zSt(d + ZP_FLIP_PENDING, Z_SELECT_RELOCATE)
        bytes = bytes + Z_FWD_HEADER_BYTES + zLd(row + ZSEL_ROW_ENTRIES) * 8u64
        i += 1u64
    }
    while (i < filled) {
        let d = zLd(sorted + i * ZSEL_ROW_BYTES)
        if (young) {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_FLIP)
        } else {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_NONE)
            zClearLive(h, d)
        }
        i += 1u64
    }
    return bytes
}

// Frees empty pages, semi-sorts relocatable candidates per page-size group via
// zCycleLiveSelect (HotSpot zRelocationSetSelector.cpp:77,114), updates dynamic
// tenuring for young collections, and installs forwardings for the selected prefix.
// Dense and large young pages are aged in place; dense old pages stay as they are.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zSelectRelocationSet(h: UInt64, young: Bool): Bool {
    // Prefer aging in place when there is ample headroom. Pack more
    // densely near the heap limit and on small heaps.
    let spacious = zLd(h + ZH_MAX_CAPACITY) >= 1024u64 * 1024u64 * 1024u64 &&
        zLdAcq(h + ZH_USED) < zLd(h + ZH_MAX_CAPACITY) - (zLd(h + ZH_MAX_CAPACITY) >> 2u64)
    let limit = if (spacious) {
        if (young) { 25u64 } else { 30u64 }
    } else if (young) { Z_YOUNG_COMPACTION_LIMIT } else { Z_FRAGMENTATION_LIMIT }
    let granule = zGranuleSize(h)
    var bytes: UInt64 = 0u64
    var oldLive = zLd(h + ZH_OLD_LIVE_BYTES)
    var youngLive = 0u64
    var liveByAge = VArray<UInt64, $16>(repeat: 0u64)
    var objectsByAge = VArray<UInt64, $16>(repeat: 0u64)
    var totalYoungLive = 0u64
    var lastPopulatedAge = 0u64
    var nSmall = 0u64
    var singleSmall = 0u64
    var nMed = 0u64
    var singleMed = 0u64
    var maxMedSize = 0u64
    var index: UInt64 = 0u64
    let granules = zGranulesInUse(h)
    while (index < granules) {
        let d = zPageStartingAt(h, index)
        index = index + 1u64
        if (d == 0u64 || zIsYoungPage(d) != young || zIsAllocatingPage(h, d)) {
            continue
        }
        let live = zLd(d + ZP_LIVE_BYTES)
        let pageType = zLd8(d + ZP_TYPE)
        let objects = if (pageType == UInt64(Z_PAGE_TYPE_SMALL)) {
            live
        } else {
            zLd(d + ZP_MARK_OBJECT_BYTES)
        }
        let stackPin = zLd(d + ZP_STACK_PIN) != 0u64
        zSt(d + ZP_STACK_PIN, 0u64)
        zAdd(h + ZH_STAT_MARKED, zLd(d + ZP_LIVE_OBJECTS))
        let size = zLd(d + ZP_SIZE)
        // A native array borrow can outlive the last managed stack reference.
        let pins = zLdAcq(d + ZP_PINNED)
        if (live == 0u64 && pins < 2u64) {
            zFreePage(h, d)
            zAdd(h + ZH_STAT_FREED_PAGES, 1u64)
            continue
        }
        if (young) {
            let age = zLd8(d + ZP_AGE)
            let ageIdx = Int64(age & 15u64)
            liveByAge[ageIdx] = liveByAge[ageIdx] + live
            objectsByAge[ageIdx] = objectsByAge[ageIdx] + objects
            totalYoungLive += live
            if (age > lastPopulatedAge) { lastPopulatedAge = age }
        } else {
            oldLive += objects
        }
        // HotSpot ZRelocationSetSelectorGroup::pre_filter_page (zRelocationSetSelector.inline.hpp:75)
        let denseSkip = g_zGcStress == 0u64 && (size - live) * 100u64 <= size * limit
        if (stackPin || pins != 0u64 || pageType == UInt64(Z_PAGE_TYPE_LARGE) || denseSkip) {
            if (young) {
                zSt(d + ZP_FLIP_PENDING, Z_SELECT_FLIP)
            } else {
                zClearLive(h, d)
            }
        } else if (g_zGcStress != 0u64) {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_RELOCATE)
            bytes = bytes + Z_FWD_HEADER_BYTES + zForwardingNEntries(zLd(d + ZP_LIVE_OBJECTS)) * 8u64
        } else if (pageType == UInt64(Z_PAGE_TYPE_SMALL) && size == granule) {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_CANDIDATE_SMALL)
            nSmall += 1u64
            singleSmall = d
        } else if (pageType == UInt64(Z_PAGE_TYPE_MEDIUM)) {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_CANDIDATE_MED)
            nMed += 1u64
            singleMed = d
            if (size > maxMedSize) { maxMedSize = size }
        } else {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_RELOCATE)
            bytes = bytes + Z_FWD_HEADER_BYTES + zForwardingNEntries(zLd(d + ZP_LIVE_OBJECTS)) * 8u64
        }
    }

    // Run semi-sort + fragmentation-ratio prefix selector per page group.
    let keep = (100u64 - limit) * 1000u64
    let maxGroup = zCycleMax(nSmall, nMed)
    let selBuf = if (maxGroup >= 2u64) { zEnsureSelBuf(h, maxGroup) } else { 0u64 }

    if (nSmall == 1u64) {
        zSt(singleSmall + ZP_FLIP_PENDING, Z_SELECT_RELOCATE)
        bytes = bytes + Z_FWD_HEADER_BYTES + zForwardingNEntries(zLd(singleSmall + ZP_LIVE_OBJECTS)) * 8u64
    } else if (nSmall >= 2u64) {
        if (selBuf != 0u64) {
            let usableSmall = granule - (granule >> 3u64)
            bytes = bytes + zRunSelectGroup(h, young, selBuf, Z_SELECT_CANDIDATE_SMALL, nSmall, usableSmall, keep)
        } else {
            // OOM fallback: promote all pre-filtered candidates directly.
            var k = 0u64
            while (k < granules) {
                let d = zPageStartingAt(h, k)
                k += 1u64
                if (d != 0u64 && zIsYoungPage(d) == young && zLd(d + ZP_FLIP_PENDING) == Z_SELECT_CANDIDATE_SMALL) {
                    zSt(d + ZP_FLIP_PENDING, Z_SELECT_RELOCATE)
                    bytes = bytes + Z_FWD_HEADER_BYTES + zForwardingNEntries(zLd(d + ZP_LIVE_OBJECTS)) * 8u64
                }
            }
        }
    }

    if (nMed == 1u64) {
        zSt(singleMed + ZP_FLIP_PENDING, Z_SELECT_RELOCATE)
        bytes = bytes + Z_FWD_HEADER_BYTES + zForwardingNEntries(zLd(singleMed + ZP_LIVE_OBJECTS)) * 8u64
    } else if (nMed >= 2u64) {
        if (selBuf != 0u64) {
            let usableMed = maxMedSize - (maxMedSize >> 3u64)
            bytes = bytes + zRunSelectGroup(h, young, selBuf, Z_SELECT_CANDIDATE_MED, nMed, usableMed, keep)
        } else {
            var k = 0u64
            while (k < granules) {
                let d = zPageStartingAt(h, k)
                k += 1u64
                if (d != 0u64 && zIsYoungPage(d) == young && zLd(d + ZP_FLIP_PENDING) == Z_SELECT_CANDIDATE_MED) {
                    zSt(d + ZP_FLIP_PENDING, Z_SELECT_RELOCATE)
                    bytes = bytes + Z_FWD_HEADER_BYTES + zForwardingNEntries(zLd(d + ZP_LIVE_OBJECTS)) * 8u64
                }
            }
        }
    }

    // Update dynamic tenuring after liveness & selection, before promotion prep and install.
    if (young) {
        zUpdateDynamicTenuring(h, liveByAge, totalYoungLive, lastPopulatedAge)
        let tenuring = zLd(h + ZH_TENURING) & 0xFFu64
        var promotedLive = 0u64
        var a: Int64 = 0
        while (a <= 15) {
            let objs = objectsByAge[a]
            if (objs != 0u64) {
                if (UInt64(a) >= tenuring) {
                    oldLive += objs
                    promotedLive += liveByAge[a]
                } else {
                    youngLive += objs
                }
            }
            a += 1
        }
        if (promotedLive != 0u64) {
            let cfg = zColor(h)
            var k = 0u64
            while (k < granules) {
                let d = zPageStartingAt(h, k)
                k += 1u64
                if (d == 0u64 || !zIsYoungPage(d) || zIsAllocatingPage(h, d)) {
                    continue
                }
                if (zToAge(h, d) == UInt64(Z_PAGE_AGE_OLD)) {
                    zPreparePromotion(h, d, cfg)
                }
            }
        }
    }

    // Count survivors once, before relocation. Minors carry old bytes
    // forward. During a major, promotions already belong to the new old
    // sequence, so the old pass visits only the pre-existing old pages.
    zSt(h + ZH_OLD_LIVE_BYTES, oldLive)
    let allocated = zLd(h + ZH_MARK_ALLOCATED)
    let remaining = if (allocated > youngLive) { allocated - youngLive } else { 0u64 }
    if (young && zLd(h + ZH_OLD_PHASE) == Z_PHASE_MARK) {
        zSt(h + ZH_MARK_ALLOCATED, remaining)
    } else {
        zStRel(h + ZH_RECLAIMED_BYTES, if (remaining > oldLive) { remaining - oldLive } else { 0u64 })
    }
    if (bytes == 0u64) {
        return true
    }
    var total = zAlign(bytes, 65536u64)
    var block = zLd(h + ZH_SPARE_FWD)
    if (block != 0u64 && zLd(h + ZH_SPARE_FWD_BYTES) >= total) {
        total = zLd(h + ZH_SPARE_FWD_BYTES)
        zSt(h + ZH_SPARE_FWD, 0u64)
        zSt(h + ZH_SPARE_FWD_BYTES, 0u64)
        // Entries, locks and header padding must start clear. Leave the
        // unused tail cold even if the previous relocation set was larger.
        zZero(block, bytes)
    } else {
        block = vmemCommitAnon(total)
    }
    zSt(h + (if (young) { ZH_YOUNG_FWD_BLOCK } else { ZH_OLD_FWD_BLOCK }), block)
    zSt(h + (if (young) { ZH_YOUNG_FWD_BYTES } else { ZH_OLD_FWD_BYTES }), if (block == 0u64) { 0u64 } else { total })
    zInstallForwardings(h, young, block)
    return block != 0u64
}

// Without forwarding memory, selected pages fall back to staying in place.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zInstallForwardings(h: UInt64, young: Bool, block: UInt64): Unit {
    let table = zFwdTableOf(h, if (young) { ZH_YOUNG_FWD } else { ZH_OLD_FWD })
    var pos = block
    var index: UInt64 = 0u64
    while (index < zGranulesInUse(h)) {
        let d = zPageStartingAt(h, index)
        index = index + 1u64
        if (d == 0u64 || zIsYoungPage(d) != young || zLd(d + ZP_FLIP_PENDING) != Z_SELECT_RELOCATE) {
            continue
        }
        if (block == 0u64) {
            zSt(d + ZP_FLIP_PENDING, if (young) { Z_SELECT_FLIP } else { Z_SELECT_NONE })
            if (!young) {
                zClearLive(h, d)
            }
            continue
        }
        let entries = zForwardingNEntries(zLd(d + ZP_LIVE_OBJECTS))
        let toAge = if (young) { zToAge(h, d) } else { UInt64(Z_PAGE_AGE_OLD) }
        let f = ZForwarding.fromBuffer(ZOffset.make(zLd(d + ZP_START)), zLd(d + ZP_SIZE),
            zLd32(d + ZP_ALIGN_SHIFT), zU64ToU64Ptr(pos + Z_FWD_HEADER_BYTES), entries,
            UInt8(zLd8(d + ZP_AGE)), UInt8(toAge))
        unsafe { zU64ToForwardingPtr(pos).write(f) }
        zSt(d + ZP_FLIP_PENDING, Z_SELECT_NONE)
        let _ = table.insert(zU64ToForwardingPtr(pos)) // forwarding-table install
        pos = pos + Z_FWD_HEADER_BYTES + entries * 8u64
    }
}

// The table spans all granules of each selected page. Remove the whole
// range before the flip. Workers enumerate this filtered table by start
// granule, so canceled headers in the backing block are never dispatched.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPruneForwardings(h: UInt64, young: Bool): Unit {
    let which = if (young) { ZH_YOUNG_FWD } else { ZH_OLD_FWD }
    let table = zFwdTableOf(h, which)
    var index = 0u64
    while (index < zGranulesInUse(h)) {
        let d = zPageStartingAt(h, index)
        index += 1u64
        if (d == 0u64 || zIsYoungPage(d) != young) { continue }
        if (young && zLd(h + ZH_OLD_PHASE) == Z_PHASE_MARK) { zSt8(d + ZP_REMAP, 1u64) }
        if (zLd(d + ZP_STACK_PIN) == 0u64 && zLdAcq(d + ZP_PINNED) == 0u64) { continue }
        zSt(d + ZP_STACK_PIN, 0u64)
        let fwd = zForwardingOf(h, which, zAddressOf(h, zLd(d + ZP_START)))
        if (fwd == 0u64) { continue }
        let _ = table.remove(zU64ToForwardingPtr(fwd))
        if (young) {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_FLIP)
        } else {
            zClearLive(h, d)
        }
    }
}

// Drops a generation's forwardings. Only inside a pause after that generation's marking
// has healed every live pointer into them.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zDetachForwardings(h: UInt64, young: Bool): Unit {
    if (zLd(h + (if (young) { ZH_YOUNG_FWD_BLOCK } else { ZH_OLD_FWD_BLOCK })) != 0u64) {
        zZero(zLd(h + (if (young) { ZH_YOUNG_FWD } else { ZH_OLD_FWD })), zLd(h + ZH_SLOTS) * 8u64)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zReleaseForwardings(h: UInt64, young: Bool): Unit {
    let blockWord = h + (if (young) { ZH_YOUNG_FWD_BLOCK } else { ZH_OLD_FWD_BLOCK })
    let bytesWord = h + (if (young) { ZH_YOUNG_FWD_BYTES } else { ZH_OLD_FWD_BYTES })
    let block = zLd(blockWord)
    if (block == 0u64) {
        return
    }
    let bytes = zLd(bytesWord)
    zSt(blockWord, 0u64)
    zSt(bytesWord, 0u64)
    // The driver has detached the table in the preceding pause. Keep
    // one bounded spare across generations, never an active block.
    if (bytes <= 4194304u64 && bytes > zLd(h + ZH_SPARE_FWD_BYTES)) {
        zDropSpareForwarding(h)
        zSt(h + ZH_SPARE_FWD, block)
        zSt(h + ZH_SPARE_FWD_BYTES, bytes)
    } else {
        let _ = vmemRelease(block, bytes)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zDropSpareForwarding(h: UInt64): Unit {
    let block = zLd(h + ZH_SPARE_FWD)
    if (block != 0u64) {
        let _ = vmemRelease(block, zLd(h + ZH_SPARE_FWD_BYTES))
        zSt(h + ZH_SPARE_FWD, 0u64)
        zSt(h + ZH_SPARE_FWD_BYTES, 0u64)
    }
    let sel = zLd(h + ZH_SEL_BUF)
    if (sel != 0u64) {
        let _ = vmemRelease(sel, zLd(h + ZH_SEL_BUF_BYTES))
        zSt(h + ZH_SEL_BUF, 0u64)
        zSt(h + ZH_SEL_BUF_BYTES, 0u64)
    }
}

// Ages dense young pages without copying. Relocate Start pause only.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFlipAgePages(h: UInt64): Unit {
    var index: UInt64 = 0u64
    while (index < zGranulesInUse(h)) {
        let d = zPageStartingAt(h, index)
        index = index + 1u64
        if (d != 0u64 && zIsYoungPage(d) && zLd(d + ZP_FLIP_PENDING) == Z_SELECT_FLIP) {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_NONE)
            zSetPageAge(h, d, zToAge(h, d))
            zSt(d + ZP_FLIP_PROMOTED, 1u64) // livemap cleanup and, if now old, field scan
            zAdd(h + ZH_STAT_FLIP_AGED, 1u64)
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zSetPageAge(h: UInt64, d: UInt64, age: UInt64): Unit {
    let old = age == UInt64(Z_PAGE_AGE_OLD)
    zSt8(d + ZP_AGE, age)
    zSt8(d + ZP_GEN, if (old) { 1u64 } else { 0u64 })
    zSt32(d + ZP_SEQ, zGenSeq(h, d))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFinishFlippedPages(h: UInt64, cfg: ZColorState): Unit {
    let live = zLd(h + ZH_LIVE_MAP)
    var index: UInt64 = 0u64
    while (index < zGranulesInUse(h)) {
        let d = zPageStartingAt(h, index)
        index = index + 1u64
        if (d == 0u64 || zLd(d + ZP_FLIP_PROMOTED) == 0u64) {
            continue
        }
        if (zIsOldPage(d)) {
            let end = zLdAcq(d + ZP_TOP)
            var off = zBitNext(live, zLd(d + ZP_START), end)
            while (off < end) {
                zRememberPromotedFields(h, zAddressOf(h, off), cfg)
                off = zBitNext(live, off + 8u64, end)
            }
            zAdd(h + ZH_STAT_PROMOTED, zLd(d + ZP_LIVE_OBJECTS))
        }
        zSt(d + ZP_FLIP_PROMOTED, 0u64)
        zClearLive(h, d)
    }
}

// --- concurrent relocation -----------------------------------------------------------

// Evacuates or compacts every page of the relocation set. Driver only.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRelocateAll(h: UInt64, young: Bool): Unit {
    let block = if (young) { ZH_YOUNG_FWD_BLOCK } else { ZH_OLD_FWD_BLOCK }
    if (zLd(h + block) != 0u64) {
        zDispatch(h, if (young) { Z_JOB_RELOCATE_YOUNG } else { Z_JOB_RELOCATE_OLD })
    }
    if (young) { zFinishFlippedPages(h, zColor(h)) }
    zZero(h + ZH_TARGET_SMALL, 256u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRelocateWorker(h: UInt64, young: Bool, id: UInt64): Unit {
    let targets = if (zLd(h + ZH_MAX_CAPACITY) >= 1073741824u64 && zLd(h + ZH_HELPERS) != 0u64) {
        h + ZH_WORKER_TARGETS + id * 128u64
    } else { 0u64 }
    let cfg = zColor(h)
    let table = zLd(h + (if (young) { ZH_YOUNG_FWD } else { ZH_OLD_FWD }))
    let limit = zLd(h + ZH_LIMIT)
    let shift = zGranuleShift(h) & 63u64
    while (true) {
        let start = zClaimPageBatch(h)
        if (start >= limit) { break }
        let rem = limit - start
        let stop = start + (if (rem < Z_CLAIM_GRANULE_BATCH) { rem } else { Z_CLAIM_GRANULE_BATCH })
        var index = start
        while (index < stop) {
            let pos = zLdAcq(table + index * 8u64)
            if (pos != 0u64 && zLd(pos) == (index << shift) &&
                zLdAcq(pos + UInt64(Z_FWD_DONE_OFFSET)) == 0u64) {
                zRelocatePage(h, pos, unsafe { zU64ToForwardingPtr(pos).read() }, cfg, targets)
            }
            index += 1u64
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRelocatePage(h: UInt64, fwd: UInt64, f: ZForwarding, cfg: ZColorState, targets: UInt64): Unit {
    let live = zLd(h + ZH_LIVE_MAP)
    let d = zPageOf(h, zAddressOf(h, f.startOffset))
    let end = zLdAcq(d + ZP_TOP)
    var off = zBitNext(live, f.startOffset, end)
    while (off < end) {
        let addr = zAddressOf(h, off)
        let hit = f.findAddress(ZAddressUnsafe.make(addr), cfg)
        if (hit[0].raw == 0u64) {
            if (zRelocateObject(h, fwd, f, addr, hit[1], d, cfg, true, targets) == 0u64) {
                zCompactInPlace(h, fwd, f, cfg)
                return
            }
        }
        off = zBitNext(live, off + 8u64, end)
    }
    zAdd(h + ZH_STAT_RELOCATED, zLd(d + ZP_LIVE_OBJECTS))
    // Publish done before detaching so any miss rechecks the completed table.
    // Wait until all concurrent retainers release the source page before freeing it.
    zForwardingMarkDoneAtomic(zU64ToForwardingPtr(fwd))
    let rcPtr = zU64ToU64Ptr(fwd + UInt64(Z_FWD_REF_COUNT_OFFSET))
    if (atomicCasValU64(rcPtr, 1u64, 0u64) != 1u64) {
        zFwdClaimPage(fwd)
        zFwdReleasePage(fwd)
    } else if (atomicLoadAcquireU32(zU32Ptr(fwd + Z_FWD_WAITERS)) != 0u32) {
        zFwdWakeWaiters(fwd)
    }
    zFreePage(h, d)
}

// Slides the objects not yet copied out to the start of their own page, which then serves
// as the next relocation target. Claiming the page keeps mutators out of half-moved memory.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCompactInPlace(h: UInt64, fwd: UInt64, f: ZForwarding, cfg: ZColorState): Unit {
    zFwdClaimPage(fwd)
    zForwardingSetInPlaceAtomic(zU64ToForwardingPtr(fwd))
    let d = zPageOf(h, zAddressOf(h, f.startOffset))
    let live = zLd(h + ZH_LIVE_MAP)
    let align = zPageAlign(d)
    let end = zLdAcq(d + ZP_TOP)
    let bitmapBytes = zUsedBitmapBytes(d)
    zZero(zLd(h + ZH_PAGE_INDEX) + (f.startOffset >> 6u64), bitmapBytes)
    var top = f.startOffset
    zSetPageAge(h, d, UInt64(f.toAge)) // before any mutator can store into a moved object
    var off = zBitNext(live, f.startOffset, end)
    while (off < end) {
        let from = zAddressOf(h, off)
        let hit = f.findAddress(ZAddressUnsafe.make(from), cfg)
        off = zBitNext(live, off + 8u64, end)
        if (hit[0].raw == 0u64) {
            let bytes = zObjectSize(from)
            let to = zAddressOf(h, top)
            if (to != from) {
                zCopyUp(from, to, bytes)
            }
            zFinishCopy(h, f, from, to, bytes, hit[1], cfg)
            let nextTop = top + zAlign(bytes, align)
            if (f.fromAge == Z_PAGE_AGE_OLD && nextTop > top + bytes) {
                zRemsetClearRange(h, top + bytes, nextTop)
            }
            top = nextTop
        }
    }
    zRemsetClearRange(h, top, end)
    // Sliding compaction produced a dense allocation page.
    zSt(d + ZP_RETAINED, 0u64)
    zSt8(d + ZP_SHARED_EDEN, 0u64)
    zAdd(h + ZH_STAT_RELOCATED, zLd(d + ZP_LIVE_OBJECTS))
    zZero(live + (f.startOffset >> 6u64), bitmapBytes)
    zSt(d + ZP_LIVE_OBJECTS, 0u64)
    zSt(d + ZP_LIVE_BYTES, 0u64)
    zSt(d + ZP_MARK_OBJECT_BYTES, 0u64)
    zStRel(d + ZP_TOP, top)
    zForwardingMarkDoneAtomic(zU64ToForwardingPtr(fwd))
    zLock(h, ZH_RELOC_LOCK)
    zStRel(zTargetSlot(h, zLd8(d + ZP_TYPE), UInt64(f.toAge)), d)
    zUnlock(h, ZH_RELOC_LOCK)
    zAdd(h + ZH_STAT_IN_PLACE, 1u64)
    if (f.fromAge == Z_PAGE_AGE_OLD) {
        zAdd(h + ZH_STAT_IN_PLACE_OLD, 1u64)
    }
    zFwdReleasePage(fwd)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetClearRange(h: UInt64, from: UInt64, end: UInt64): Unit {
    let map = zRemsetCurrentMap(h)
    var off = zBitNext(map, from, end)
    while (off < end) {
        zBitClear(map, off)
        off = zBitNext(map, off + 8u64, end)
    }
}

public struct ZRelocate {
    public let h: UInt64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public init(heap: UInt64) {
        h = heap
    }

    // Address of the forwarding covering `addr` in the given generation, or 0.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func forwarding(young: Bool, addr: UInt64): UInt64 {
        return zForwardingOf(h, if (young) { ZH_YOUNG_FWD } else { ZH_OLD_FWD }, addr)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func load(slot: UInt64): UInt64 {
        return zLoadBarrier(h, slot)
    }
}

// --- live ZRelocate entries of the C++ runtime (CJCJ_SELFHOST_ZGC_CYCLE) -------
// Every parameter and result is one UInt64: a Unit result would take a hidden sret pointer.

// zRelocate.cpp:369 (mutator path) and :635-639 (worker path): copy one object. `conjoint` is non-zero for an
// in-place page whose target may overlap the source.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRelocateLiveCopyObject(from: UInt64, to: UInt64, size: UInt64, conjoint: UInt64): UInt64 {
    if (conjoint != 0u64 && to > from && to < from + size) {
        zCopyDownLive(from, to, size)
        return size
    }
    rawMemCopy(to, from, size)
    return size
}

// Descending copy for a target that overlaps the source from above.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCopyDownLive(from: UInt64, to: UInt64, size: UInt64): Unit {
    var i = size
    while ((i & 7u64) != 0u64) {
        i -= 1u64
        zSt8(to + i, zLd8(from + i))
    }
    while (i != 0u64) {
        i -= 8u64
        zSt(to + i, zLd(from + i))
    }
}

const Z_LIVE_AGE_SURVIVOR14: UInt64 = 14u64
const Z_LIVE_AGE_OLD: UInt64 = 15u64

// zRelocate.cpp:1309-1320 compute_to_age.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRelocateLiveToAge(fromAge: UInt64, tenuringThreshold: UInt64): UInt64 {
    if (fromAge == Z_LIVE_AGE_OLD || fromAge >= tenuringThreshold) {
        return Z_LIVE_AGE_OLD
    }
    return fromAge + 1u64
}

// Age of a page dropped from the relocation set: it ages but is never promoted.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRelocateLiveDroppedAge(fromAge: UInt64): UInt64 {
    return if (fromAge < Z_LIVE_AGE_SURVIVOR14) { fromAge + 1u64 } else { Z_LIVE_AGE_SURVIVOR14 }
}

// ZGeneration::flip_age_pages / promote_barrier_on_young_oop_field.
// Compiled initializers may leave raw nulls. Color every live field before
// the relocate flip so its next store cannot bypass remembered-set insertion.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPreparePromotion(h: UInt64, d: UInt64, cfg: ZColorState): Unit {
    let live = zLd(h + ZH_LIVE_MAP)
    let end = zLdAcq(d + ZP_TOP)
    var off = zBitNext(live, zLd(d + ZP_START), end)
    while (off < end) {
        var it = ZSlotIter.of(zAddressOf(h, off))
        var slot = it.next()
        while (slot != 0u64) {
            let raw = zLdAcq(slot)
            let addr = cfg.uncolorUnsafe(ZPointer.make(raw))
            // A promoted slot has no recorded store in the new epoch.
            // Keep both remembered bits set until its first mutator write.
            let good = cfg.loadGood(ZAddress.make(addr.raw), ZPointer.make(raw))
            if (good.raw != raw) { let _ = atomicCasValU64(zU64ToU64Ptr(slot), raw, good.raw) }
            slot = it.next()
        }
        off = zBitNext(live, off + 8u64, end)
    }
}
