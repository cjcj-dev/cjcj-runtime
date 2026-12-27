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
// Object copies are serialized by ZH_RELOC_LOCK; lookups of finished copies are lock-free.

package rt_zgc_cycle

import rt_mem.{atomicCasValU64}

import rt_sys.{vmemCommitAnon, vmemRelease, sysSchedYield}
import rt_mem.{cpuPause, rawMemCopy, rawMemMove}
import rt_zgc.{
    ZColorState, ZPointer, ZAddress, ZAddressUnsafe, ZOffset, ZForwarding, zForwardingNEntries,
    zForwardingSetInPlaceAtomic, zForwardingMarkDoneAtomic, zU64ToForwardingPtr, zU64ToU64Ptr,
    zU64ToPagePtr, zPageAgeNext, zBarrierSelfHealLoadGood,
    Z_PAGE_TYPE_LARGE, Z_PAGE_TYPE_MEDIUM, Z_GRANULE_SIZE_SHIFT, Z_PAGE_AGE_OLD
}

const Z_FRAGMENTATION_LIMIT: UInt64 = 5u64
const Z_YOUNG_COMPACTION_LIMIT: UInt64 = 25u64
const Z_FWD_HEADER_BYTES: UInt64 = 128u64   // ZForwarding, entries follow
const Z_FWD_DONE: UInt64 = 64u64            // ZForwarding.done
const Z_SELECT_NONE: UInt64 = 0u64
const Z_SELECT_FLIP: UInt64 = 1u64
const Z_SELECT_RELOCATE: UInt64 = 2u64

// --- remapping ----------------------------------------------------------------

// Resolves a colored pointer to its current address, relocating the object if its page is
// being evacuated. A pointer stale in both generations always refers to an old object:
// the old Relocate Start pause remaps every field that can hold a young reference.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMakeLoadGood(h: UInt64, raw: UInt64, cfg: ZColorState): UInt64 {
    let ptr = ZPointer.make(raw)
    let addr = cfg.uncolorUnsafe(ptr).raw
    if (addr == 0u64 || (raw & cfg.loadBadMask) == 0u64) {
        return addr
    }
    let which = if ((raw & cfg.remappedOldMask) == 0u64) { ZH_OLD_FWD } else { ZH_YOUNG_FWD }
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
    return zLdAcq(zLd(h + which) + ((off >> Z_GRANULE_SIZE_SHIFT) << 3u64))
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
        let found = f.findAddress(ZAddressUnsafe.make(addr), cfg)[0].raw
        if (found != 0u64) {
            return found
        }
        if (zLdAcq(fwd + Z_FWD_DONE) != 0u64) {
            // Every live object is forwarded; this address belongs to a dead object.
            let last = f.findAddress(ZAddressUnsafe.make(addr), cfg)[0].raw
            return if (last != 0u64) { last } else { addr }
        }
        let moved = zRelocateObject(h, fwd, f, addr, cfg, driver)
        if (moved != 0u64 || driver) {
            return moved
        }
        // No target memory: wait for the driver to compact this page in place.
        cpuPause()
        let _ = sysSchedYield()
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
    let current = zLd(slot)
    if (current != 0u64) {
        // ZH_RELOC_LOCK gives the same exclusive bump as a private eden.
        let addr = zBumpPage(current, UInt8(pageType), bytes, base)
        if (addr != 0u64) {
            return addr
        }
    }
    let kind = UInt8(pageType)
    let d = zAllocPage(h, kind, zPageSizeFor(kind, bytes), UInt8(age))
    if (d == 0u64) {
        return 0u64
    }
    zSt(slot, d)
    return zBumpPage(d, kind, bytes, base)
}

// Copies one object out of its page. Returns 0 if no target memory is available.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRelocateObject(h: UInt64, fwd: UInt64, f: ZForwarding, addr: UInt64, cfg: ZColorState, driver: Bool): UInt64 {
    zLock(h, ZH_RELOC_LOCK)
    let hit = f.findAddress(ZAddressUnsafe.make(addr), cfg)
    if (hit[0].raw != 0u64) {
        zUnlock(h, ZH_RELOC_LOCK)
        return hit[0].raw
    }
    // A miss may have raced the last copy and page retirement. Never
    // interpret a recycled source page as an object from this forwarding.
    if (!driver && zLdAcq(fwd + Z_FWD_DONE) != 0u64) {
        zUnlock(h, ZH_RELOC_LOCK)
        return addr
    }
    let from = zPageOf(h, addr)
    let bytes = zObjectSize(addr)
    let to = zAllocTarget(h, zLd8(from + ZP_TYPE), UInt64(f.toAge), bytes)
    if (to != 0u64) {
        zCopyUp(addr, to, bytes)
        zFinishCopy(h, f, addr, to, bytes, hit[1], cfg)
        if (!driver) {
            zAdd(h + ZH_STAT_MUTATOR_RELOCATED, 1u64)
        }
    }
    zUnlock(h, ZH_RELOC_LOCK)
    return to
}

// Remembered-set upkeep, then publication of the forwarding entry.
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
    let _ = zBitSet(zLd(h + ZH_OBJECT_STARTS), zOffsetOf(h, to))
    zAdd(h + ZH_STAT_RELOCATED, 1u64)
    let _ = f.insertAddress(ZAddress.make(from), ZAddress.make(to), cursor, cfg)
}

// Remembers fields of a newly old object that may refer to young objects. Targets in the
// young relocation set count as young because they may not have moved yet.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRememberPromotedFields(h: UInt64, obj: UInt64, cfg: ZColorState): Unit {
    var it = ZSlotIter.of(obj)
    var slot = it.next()
    while (slot != 0u64) {
        let target = cfg.uncolorUnsafe(ZPointer.make(zLdAcq(slot))).raw
        if (target != 0u64 &&
            (zForwardingOf(h, ZH_YOUNG_FWD, target) != 0u64 || zIsYoungPage(zPageOf(h, target)))) {
            zRememberUnchecked(h, slot)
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
    // Retained pages contain holes. Preserve only starts that survived this
    // mark, otherwise later conservative scans could resurrect dead objects.
    let start = zLd(d + ZP_START) >> 6u64
    let size = zUsedBitmapBytes(d)
    let starts = zLd(h + ZH_OBJECT_STARTS) + start
    let live = zLd(h + ZH_LIVE_MAP) + start
    var i = 0u64
    while (i < size) {
        zSt(starts + i, zLd(starts + i) & zLd(live + i))
        zSt(live + i, 0u64)
        i += 8u64
    }
    zSt(d + ZP_LIVE_OBJECTS, 0u64)
    zSt(d + ZP_LIVE_BYTES, 0u64)
}

// Frees empty pages, then installs a forwarding for each sparse page. Dense and large
// young pages are aged in place; dense old pages stay as they are.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zSelectRelocationSet(h: UInt64, young: Bool): Bool {
    let limit = if (young) { Z_YOUNG_COMPACTION_LIMIT } else { Z_FRAGMENTATION_LIMIT }
    var bytes: UInt64 = 0u64
    var index: UInt64 = 0u64
    while (index < zGranulesInUse(h)) {
        let d = zPageStartingAt(h, index)
        index = index + 1u64
        if (d == 0u64 || zIsYoungPage(d) != young || zIsAllocatingPage(h, d)) {
            continue
        }
        if (young && zToAge(h, d) == UInt64(Z_PAGE_AGE_OLD)) {
            zPreparePromotion(h, d, zColor(h))
        }
        let stackPin = zLd(d + ZP_STACK_PIN) != 0u64
        zSt(d + ZP_STACK_PIN, 0u64)
        let live = zLd(d + ZP_LIVE_BYTES)
        let size = zLd(d + ZP_SIZE)
        // A native array borrow can outlive the last managed stack reference.
        let pins = zLdAcq(d + ZP_PINNED)
        if (live == 0u64 && pins < 2u64) {
            if (pins != 0u64 && d == zLd(h + ZH_PINNED_PAGE)) {
                zSt(h + ZH_PINNED_PAGE, 0u64)
            }
            zFreePage(h, d)
            zAdd(h + ZH_STAT_FREED_PAGES, 1u64)
            zAdd(h + ZH_STAT_GC_FREED_BYTES, size)
        } else if (stackPin || pins != 0u64 || zLd8(d + ZP_TYPE) == UInt64(Z_PAGE_TYPE_LARGE) || (size - live) * 100u64 <= size * limit) {
            if (young) {
                zSt(d + ZP_FLIP_PENDING, Z_SELECT_FLIP)
            } else {
                zClearLive(h, d)
            }
        } else {
            zSt(d + ZP_FLIP_PENDING, Z_SELECT_RELOCATE)
            bytes = bytes + Z_FWD_HEADER_BYTES + zForwardingNEntries(zLd(d + ZP_LIVE_OBJECTS)) * 8u64
        }
    }
    if (bytes == 0u64) {
        return true
    }
    let total = zAlign(bytes, 4096u64)
    let block = vmemCommitAnon(total)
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
        if (d == 0u64 || zLd(d + ZP_FLIP_PENDING) != Z_SELECT_RELOCATE) {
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

// Drops a generation's forwardings. Only inside a pause after that generation's marking
// has healed every live pointer into them.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zResetRelocationSet(h: UInt64, young: Bool): Unit {
    let blockWord = h + (if (young) { ZH_YOUNG_FWD_BLOCK } else { ZH_OLD_FWD_BLOCK })
    let bytesWord = h + (if (young) { ZH_YOUNG_FWD_BYTES } else { ZH_OLD_FWD_BYTES })
    let block = zLd(blockWord)
    if (block == 0u64) {
        return
    }
    zZero(zLd(h + (if (young) { ZH_YOUNG_FWD } else { ZH_OLD_FWD })), zLd(h + ZH_SLOTS) * 8u64)
    let _ = vmemRelease(block, zLd(bytesWord))
    zSt(blockWord, 0u64)
    zSt(bytesWord, 0u64)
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
        if (d != 0u64 && zLd(d + ZP_FLIP_PENDING) == Z_SELECT_FLIP) {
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
                zAdd(h + ZH_STAT_PROMOTED, 1u64)
                off = zBitNext(live, off + 8u64, end)
            }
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
    let cfg = zColor(h)
    zLock(h, ZH_RELOC_LOCK)
    zZero(h + ZH_TARGET_SMALL, 256u64)
    zUnlock(h, ZH_RELOC_LOCK)
    var pos = zLd(h + (if (young) { ZH_YOUNG_FWD_BLOCK } else { ZH_OLD_FWD_BLOCK }))
    let end = pos + zLd(h + (if (young) { ZH_YOUNG_FWD_BYTES } else { ZH_OLD_FWD_BYTES }))
    while (pos + Z_FWD_HEADER_BYTES <= end) {
        let f = unsafe { zU64ToForwardingPtr(pos).read() }
        if (f.capacity == 0u64) {
            break
        }
        zRelocatePage(h, pos, f, cfg)
        pos = pos + Z_FWD_HEADER_BYTES + f.capacity * 8u64
    }
    if (young) {
        zFinishFlippedPages(h, cfg)
    }
    zLock(h, ZH_RELOC_LOCK)
    zZero(h + ZH_TARGET_SMALL, 256u64)
    zUnlock(h, ZH_RELOC_LOCK)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRelocatePage(h: UInt64, fwd: UInt64, f: ZForwarding, cfg: ZColorState): Unit {
    let live = zLd(h + ZH_LIVE_MAP)
    let end = zLdAcq(zPageOf(h, zAddressOf(h, f.startOffset)) + ZP_TOP)
    var off = zBitNext(live, f.startOffset, end)
    while (off < end) {
        if (zRelocateObject(h, fwd, f, zAddressOf(h, off), cfg, true) == 0u64) {
            zCompactInPlace(h, fwd, f, cfg)
            return
        }
        off = zBitNext(live, off + 8u64, end)
    }
    zLock(h, ZH_RELOC_LOCK)
    zForwardingMarkDoneAtomic(zU64ToForwardingPtr(fwd))
    zUnlock(h, ZH_RELOC_LOCK)
    zFreePage(h, zPageOf(h, zAddressOf(h, f.startOffset)))
    zAdd(h + ZH_STAT_GC_FREED_BYTES, f.regionSize)
}

// Slides the objects not yet copied out to the start of their own page, which then serves
// as the next relocation target. Holding the lock keeps mutators out of half-moved memory.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCompactInPlace(h: UInt64, fwd: UInt64, f: ZForwarding, cfg: ZColorState): Unit {
    zLock(h, ZH_RELOC_LOCK)
    zForwardingSetInPlaceAtomic(zU64ToForwardingPtr(fwd))
    let d = zPageOf(h, zAddressOf(h, f.startOffset))
    let live = zLd(h + ZH_LIVE_MAP)
    let align = zPageAlign(d)
    let end = zLdAcq(d + ZP_TOP)
    let bitmapBytes = zUsedBitmapBytes(d)
    zZero(zLd(h + ZH_OBJECT_STARTS) + (f.startOffset >> 6u64), bitmapBytes)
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
            top = top + zAlign(bytes, align)
        }
    }
    zRemsetClearRange(h, top, end)
    // The start bitmap was rebuilt at the destination addresses above.
    zZero(live + (f.startOffset >> 6u64), bitmapBytes)
    zSt(d + ZP_LIVE_OBJECTS, 0u64)
    zSt(d + ZP_LIVE_BYTES, 0u64)
    zStRel(d + ZP_TOP, top)
    zForwardingMarkDoneAtomic(zU64ToForwardingPtr(fwd))
    zSt(zTargetSlot(h, zLd8(d + ZP_TYPE), UInt64(f.toAge)), d)
    zAdd(h + ZH_STAT_IN_PLACE, 1u64)
    if (f.fromAge == Z_PAGE_AGE_OLD) {
        zAdd(h + ZH_STAT_IN_PLACE_OLD, 1u64)
    }
    zUnlock(h, ZH_RELOC_LOCK)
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
            let _ = atomicCasValU64(zU64ToU64Ptr(slot), raw, good.raw)
            slot = it.next()
        }
        off = zBitNext(live, off + 8u64, end)
    }
}
