// rt_zgc_cycle - ZRememberedSet: double-buffered field bitmap for old pages.
//
// Every 8-byte old-generation field owns two bits. Store barriers set the `current` bit;
// each young mark start flips the buffers and scans `previous` as young-marking roots.
//
// HotSpot anchors (jdk/src/hotspot/share/gc/z):
//   ZRememberedSet::flip                       zRememberedSet.cpp:36
//   ZRememberedSet::clear_previous             zRememberedSet.cpp:65
//   ZRememberedSet::set_current / at_current   zRememberedSet.inline.hpp:31-99
//   ZRemembered::remember                      zRemembered.inline.hpp:34
//   ZRemembered::scan_page_and_clear_remset    zRemembered.cpp:127
//   ZRemembered::scan_field                    zRemembered.cpp:578

package rt_zgc_cycle

import rt_mem.{atomicFetchOrU64, atomicFetchAndU64, atomicLoadU64, MEMORY_ORDER_ACQUIRE}
import rt_zgc.{zU64ToU64Ptr}

// Scalar bitmap ABI used by the native ZRememberedSet. The C++ object owns the
// allocation and dirty flags; Cangjie owns the atomic bit operations and scans.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveTest(map: CPointer<UInt64>, bits: UInt64, index: UInt64): Bool {
    if (map.isNull() || index >= bits) { return false }
    return (atomicLoadU64(unsafe { map + Int64(index >> 6u64) }, MEMORY_ORDER_ACQUIRE) &
        (1u64 << (index & 63u64))) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveSet(map: CPointer<UInt64>, bits: UInt64, index: UInt64): Bool {
    if (map.isNull() || index >= bits) { return false }
    let mask = 1u64 << (index & 63u64)
    let old = atomicFetchOrU64(unsafe { map + Int64(index >> 6u64) }, mask)
    return (old & mask) == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveClear(map: CPointer<UInt64>, bits: UInt64, index: UInt64): Bool {
    if (!map.isNull() && index < bits) {
        let mask = 1u64 << (index & 63u64)
        let _ = atomicFetchAndU64(unsafe { map + Int64(index >> 6u64) }, !mask)
        return true
    }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveClearRange(map: CPointer<UInt64>, bits: UInt64,
    first: UInt64, last: UInt64): Bool {
    if (map.isNull() || first >= bits) { return false }
    let end = if (last < bits) { last } else { bits }
    var index = first
    while (index < end) {
        let _ = zRememberedSetLiveClear(map, bits, index)
        index = index + 1u64
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveNext(map: CPointer<UInt64>, bits: UInt64, from: UInt64): UInt64 {
    if (map.isNull() || from >= bits) { return bits }
    var index = from
    while (index < bits) {
        if (zRememberedSetLiveTest(map, bits, index)) { return index }
        index = index + 1u64
    }
    return bits
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRememberedSetLiveCopyAndClear(current: CPointer<UInt64>, previous: CPointer<UInt64>,
    bits: UInt64): Bool {
    if (current.isNull() || previous.isNull()) { return false }
    var index = zRememberedSetLiveNext(current, bits, 0u64)
    while (index < bits) {
        let _ = zRememberedSetLiveSet(previous, bits, index)
        index = zRememberedSetLiveNext(current, bits, index + 1u64)
    }
    let _ = zRememberedSetLiveClearRange(current, bits, 0u64, bits)
    return true
}

// Sets bit (off / 8) of a side bitmap; true if this call set it.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBitSet(map: UInt64, off: UInt64): Bool {
    let bit = 1u64 << ((off >> 3u64) & 63u64)
    let old = atomicFetchOrU64(zU64ToU64Ptr(map + ((off >> 9u64) << 3u64)), bit)
    return (old & bit) == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBitClear(map: UInt64, off: UInt64): Unit {
    let bit = 1u64 << ((off >> 3u64) & 63u64)
    let _ = atomicFetchAndU64(zU64ToU64Ptr(map + ((off >> 9u64) << 3u64)), !bit)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBitTest(map: UInt64, off: UInt64): Bool {
    return (zLdAcq(map + ((off >> 9u64) << 3u64)) & (1u64 << ((off >> 3u64) & 63u64))) != 0u64
}

// First set bit in [off, end) as a heap offset, or `end`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBitNext(map: UInt64, off: UInt64, end: UInt64): UInt64 {
    var o = off
    while (o < end) {
        var word = zLdAcq(map + ((o >> 9u64) << 3u64)) >> ((o >> 3u64) & 63u64)
        if (word == 0u64) {
            o = ((o >> 9u64) + 1u64) << 9u64
        } else {
            while ((word & 1u64) == 0u64) {
                word = word >> 1u64
                o = o + 8u64
            }
            return if (o < end) { o } else { end }
        }
    }
    return end
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetCurrentMap(h: UInt64): UInt64 {
    return zLd(h + ZH_REMSET_0 + (zLdAcq(h + ZH_REMSET_CURRENT) << 3u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetPreviousMap(h: UInt64): UInt64 {
    return zLd(h + ZH_REMSET_0 + ((1u64 - zLdAcq(h + ZH_REMSET_CURRENT)) << 3u64))
}

// Records a field of an old page; fields of young pages need no tracking.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRemember(h: UInt64, slot: UInt64): Unit {
    if (zIsOldPage(zPageOf(h, slot))) {
        zRememberUnchecked(h, slot)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRememberUnchecked(h: UInt64, slot: UInt64): Unit {
    if (zBitSet(zRemsetCurrentMap(h), zOffsetOf(h, slot))) {
        zAdd(h + ZH_STAT_REMEMBERED, 1u64)
    }
}

// Swaps current and previous. Mark Start pause only.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetFlip(h: UInt64): Unit {
    zStRel(h + ZH_REMSET_CURRENT, 1u64 - zLd(h + ZH_REMSET_CURRENT))
}

// Scans and clears the previous bits of every old page, marking young targets.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetScan(h: UInt64): Unit {
    let previous = zRemsetPreviousMap(h)
    var index: UInt64 = 0u64
    while (index < zGranulesInUse(h)) {
        let d = zPageStartingAt(h, index)
        if (zIsOldPage(d)) {
            zRemsetScanPage(h, d, previous)
        }
        index = index + 1u64
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetScanPage(h: UInt64, d: UInt64, previous: UInt64): Unit {
    let end = zLd(d + ZP_START) + zLd(d + ZP_SIZE)
    var off = zBitNext(previous, zLd(d + ZP_START), end)
    while (off < end) {
        zBitClear(previous, off)
        zAdd(h + ZH_STAT_REMSET_SCANNED, 1u64)
        zScanRememberedField(h, zAddressOf(h, off))
        off = zBitNext(previous, off + 8u64, end)
    }
}

// Marks through one remembered field and keeps it remembered while its target is young.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zScanRememberedField(h: UInt64, slot: UInt64): Unit {
    let target = zMarkField(h, slot, h + ZH_DRIVER_TLS)
    if (target != 0u64 && zIsYoungPage(zPageOf(h, target))) {
        zRememberUnchecked(h, slot)
    }
}

// Moves the current bits of a relocated old object; `to` may overlap below `from`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemsetMoveObject(h: UInt64, from: UInt64, to: UInt64, bytes: UInt64): Unit {
    let map = zRemsetCurrentMap(h)
    let src = zOffsetOf(h, from)
    let dst = zOffsetOf(h, to)
    var i: UInt64 = 0u64
    while (i < bytes) {
        if (zBitTest(map, src + i)) {
            zBitClear(map, src + i)
            let _ = zBitSet(map, dst + i)
        } else {
            zBitClear(map, dst + i) // stale bit of a dead object compacted over
        }
        i = i + 8u64
    }
}

public struct ZRememberedSet {
    public let h: UInt64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public init(heap: UInt64) {
        h = heap
    }

    // `oldObj` selects the page check; `fieldAddr` is the recorded field.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func remember(oldObj: UInt64, fieldAddr: UInt64): Bool {
        if (!zIsOldPage(zPageOf(h, oldObj))) {
            return false
        }
        zRememberUnchecked(h, fieldAddr)
        return true
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isRemembered(fieldAddr: UInt64): Bool {
        return zBitTest(zRemsetCurrentMap(h), zOffsetOf(h, fieldAddr))
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isRememberedPrevious(fieldAddr: UInt64): Bool {
        return zBitTest(zRemsetPreviousMap(h), zOffsetOf(h, fieldAddr))
    }
}
