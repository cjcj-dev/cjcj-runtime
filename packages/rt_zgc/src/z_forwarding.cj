// Pure-Cangjie ZGC Lock-Free Linear-Probing Forwarding Table
//
// HotSpot ZGC anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zHash.inline.hpp:56-81 (uint32_to_uint32)
//   - reference/jdk/src/hotspot/share/gc/z/zForwardingEntry.hpp:49-80 (1/45/18 bitfield layout)
//   - reference/jdk/src/hotspot/share/gc/z/zForwarding.hpp:44-110
//   - reference/jdk/src/hotspot/share/gc/z/zForwarding.inline.hpp:43-289
//   - reference/jdk/src/hotspot/share/gc/z/zForwardingTable.inline.hpp:35-65
//
// Cangjie C++ ZGC runtime anchors:
//   - wt_007_rt_int/runtime/src/Heap/z/zHash.inline.hpp:15-36
//   - wt_007_rt_int/runtime/src/Heap/z/zForwardingEntry.hpp:15-53
//   - wt_007_rt_int/runtime/src/Heap/z/zForwarding.hpp:48-174
//   - wt_007_rt_int/runtime/src/Heap/z/zForwarding.inline.hpp:54-193
//   - wt_007_rt_int/runtime/src/Heap/z/zForwardingTable.inline.hpp

package rt_zgc

import rt_mem.*

// =============================================================================
// ZHash::uint32_to_uint32 (HotSpot zHash.inline.hpp:56-71, C++ zHash.inline.hpp:15-24)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zHashUInt32(k: UInt32): UInt32 {
    var key = k
    key = (!key) + (key << 15)
    key = key ^ (key >> 12)
    key = key + (key << 2)
    key = key ^ (key >> 4)
    key = key * 2057u32
    key = key ^ (key >> 16)
    return key
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zHashOffsetToUInt32(off: ZOffset): UInt32 {
    return zHashUInt32(UInt32(off.raw >> 3u64))
}

// =============================================================================
// ZForwardingEntry: 64-bit Packed Entry (1b populated | 45b to_offset | 18b from_index)
// (HotSpot zForwardingEntry.hpp:36-80, C++ zForwardingEntry.hpp:18-49)
// =============================================================================

public const Z_FWD_POPULATED_BITS: UInt64 = 1u64
public const Z_FWD_TO_OFFSET_BITS: UInt64 = 45u64
public const Z_FWD_FROM_INDEX_BITS: UInt64 = 18u64

public const Z_FWD_TO_OFFSET_SHIFT: UInt64 = 1u64
public const Z_FWD_FROM_INDEX_SHIFT: UInt64 = 46u64

public const Z_FWD_TO_OFFSET_MASK: UInt64 = (1u64 << Z_FWD_TO_OFFSET_BITS) - 1u64
public const Z_FWD_FROM_INDEX_MASK: UInt64 = (1u64 << Z_FWD_FROM_INDEX_BITS) - 1u64

public struct ZForwardingEntry {
    public var entry: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func empty(): ZForwardingEntry {
        return ZForwardingEntry()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func make(fromIndex: UInt64, toOffset: UInt64): ZForwardingEntry {
        var e = ZForwardingEntry()
        e.entry = 1u64 |
            ((toOffset & Z_FWD_TO_OFFSET_MASK) << Z_FWD_TO_OFFSET_SHIFT) |
            ((fromIndex & Z_FWD_FROM_INDEX_MASK) << Z_FWD_FROM_INDEX_SHIFT)
        return e
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func fromRaw(rawVal: UInt64): ZForwardingEntry {
        var e = ZForwardingEntry()
        e.entry = rawVal
        return e
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func populated(): Bool {
        return (entry & 1u64) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func toOffset(): UInt64 {
        return (entry >> Z_FWD_TO_OFFSET_SHIFT) & Z_FWD_TO_OFFSET_MASK
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func fromIndex(): UInt64 {
        return (entry >> Z_FWD_FROM_INDEX_SHIFT) & Z_FWD_FROM_INDEX_MASK
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func raw(): UInt64 {
        return entry
    }
}

// =============================================================================
// ZForwarding: Per-Relocated-Page Lock-Free Linear-Probing Forwarding Table
// (HotSpot zForwarding.inline.hpp:43-289, C++ zForwarding.inline.hpp:54-193)
// =============================================================================

// Power-of-two table capacity keeping load factor <= 50% (zForwarding.inline.hpp:54-64)
// Returns 0 if objectCountUpperBound exceeds 2^61 (prevents 64-bit shift wraparound).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zForwardingNEntries(objectCountUpperBound: UInt64): UInt64 {
    if (objectCountUpperBound > (1u64 << 61u64)) {
        return 0u64
    }
    let required = if (objectCountUpperBound == 0u64) { 2u64 } else { objectCountUpperBound * 2u64 }
    var cap: UInt64 = 2u64
    while (cap < required) {
        cap = cap << 1u64
    }
    return cap
}

// Entries of the runtime's C++ ZForwarding (Heap/z/zForwarding.inline.hpp). `entries` is its
// attached array of `capacity` packed words; `cursor` carries the probe position from a find to
// the insert that follows it. GC workers call these without a Cangjie stack.

// HotSpot zForwarding.inline.hpp:230-245 (find). Returns the packed entry on a hit. A populated entry
// always has bit 0 set, so a miss returns `cursor << 1`: bit 0 is clear and the rest is the probe
// position for the insert that follows.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zForwardingLiveFind(entries: CPointer<UInt64>, capacity: UInt64, fromIndex: UInt64): UInt64 {
    let mask = capacity - 1u64
    var pos = UInt64(zHashUInt32(UInt32(fromIndex & 0xffffffffu64))) & mask
    // The table is at most half full, so the home slot nearly always decides.
    let home = zxLoadU64(unsafe { entries + Int64(pos) })
    if ((home & 1u64) == 0u64) { return pos << 1u64 }
    if ((home >> Z_FWD_FROM_INDEX_SHIFT) == fromIndex) { return home }
    var left = mask
    while (left != 0u64) {
        pos = (pos + 1u64) & mask
        let raw = zxLoadU64(unsafe { entries + Int64(pos) })
        if ((raw & 1u64) == 0u64) { return pos << 1u64 }
        if ((raw >> Z_FWD_FROM_INDEX_SHIFT) == fromIndex) { return raw }
        left = left - 1u64
    }
    return pos << 1u64
}

// HotSpot zForwarding.inline.hpp:267-293 (insert). Returns the winning to-offset, or UInt64.Max
// if every slot holds another object.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zForwardingLiveInsert(entries: CPointer<UInt64>, capacity: UInt64, fromIndex: UInt64,
    toOffset: UInt64, cursor: CPointer<UInt64>): UInt64 {
    let mask = capacity - 1u64
    let install = 1u64 | ((toOffset & Z_FWD_TO_OFFSET_MASK) << Z_FWD_TO_OFFSET_SHIFT) |
        ((fromIndex & Z_FWD_FROM_INDEX_MASK) << Z_FWD_FROM_INDEX_SHIFT)
    var pos = unsafe { cursor.read() }
    var probes: UInt64 = 0u64
    // The object copy must be visible before the entry that publishes it (:271-273).
    atomicFenceRelease()
    while (probes < capacity) {
        let slot = unsafe { entries + Int64(pos) }
        let raw = zxCasU64(slot, 0u64, install)
        if (raw == 0u64) {
            unsafe { cursor.write(pos) }
            return toOffset
        }
        if ((raw >> Z_FWD_FROM_INDEX_SHIFT) == fromIndex) {
            unsafe { cursor.write(pos) }
            return (raw >> Z_FWD_TO_OFFSET_SHIFT) & Z_FWD_TO_OFFSET_MASK
        }
        pos = (pos + 1u64) & mask
        probes = probes + 1u64
    }
    return 0xffffffffffffffffu64
}

@C
public struct ZForwarding {
    public var startOffset: UInt64 = 0u64
    public var regionSize: UInt64 = 0u64
    public var objectAlignShift: UInt64 = Z_OBJECT_ALIGNMENT_SMALL_SHIFT
    public var entriesPtr: CPointer<UInt64> = CPointer<UInt64>()
    public var capacity: UInt64 = 0u64
    public var fromAge: UInt8 = Z_PAGE_AGE_EDEN
    public var toAge: UInt8 = Z_PAGE_AGE_SURVIVOR_1
    public var ownsEntries: UInt8 = 0u8
    public var _pad0: UInt8 = 0u8
    public var _pad1: UInt32 = 0u32
    // Atomic state words (aligned 8B for direct raw-pointer CAS)
    public var claimed: UInt64 = 0u64
    public var inPlace: UInt64 = 0u64
    public var done: UInt64 = 0u64
    public var refCount: UInt64 = 1u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(
        startOff: ZOffset,
        sizeBytes: UInt64,
        alignShift: UInt64,
        objectCountUpperBound: UInt64,
        srcAge: UInt8,
        dstAge: UInt8
    ): ZForwarding {
        var f = ZForwarding()
        let cap = zForwardingNEntries(objectCountUpperBound)
        if (cap == 0u64) {
            return f
        }
        let raw = zRawCallocBytes(cap, 8u64)
        if (raw.isNull()) {
            return f
        }
        f.startOffset = startOff.raw
        f.regionSize = sizeBytes
        f.objectAlignShift = alignShift
        f.entriesPtr = CPointer<UInt64>(raw)
        f.capacity = cap
        f.fromAge = srcAge
        f.toAge = dstAge
        f.ownsEntries = 1u8
        f.claimed = 0u64
        f.inPlace = 0u64
        f.done = 0u64
        f.refCount = 1u64
        return f
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func fromBuffer(
        startOff: ZOffset,
        sizeBytes: UInt64,
        alignShift: UInt64,
        buf: CPointer<UInt64>,
        capPowerOf2: UInt64,
        srcAge: UInt8,
        dstAge: UInt8
    ): ZForwarding {
        var f = ZForwarding()
        f.startOffset = startOff.raw
        f.regionSize = sizeBytes
        f.objectAlignShift = alignShift
        f.entriesPtr = buf
        f.capacity = capPowerOf2
        f.fromAge = srcAge
        f.toAge = dstAge
        f.ownsEntries = 0u8
        f.refCount = 1u64
        return f
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func destroy(): Unit {
        if (ownsEntries != 0u8 && !entriesPtr.isNull()) {
            zRawFreeBytes(CPointer<UInt8>(entriesPtr))
        }
        entriesPtr = CPointer<UInt64>()
        capacity = 0u64
        ownsEntries = 0u8
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isValid(): Bool {
        return !entriesPtr.isNull() && zIsPowerOf2(capacity)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func start(): ZOffset {
        return ZOffset.make(startOffset)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func size(): UInt64 {
        return regionSize
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func length(): UInt64 {
        return capacity
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isPromotion(): Bool {
        return fromAge != Z_PAGE_AGE_OLD && toAge == Z_PAGE_AGE_OLD
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func covers(off: ZOffset): Bool {
        return off.raw >= startOffset && (off.raw - startOffset) < regionSize
    }

    // ZForwarding::index (zForwarding.inline.hpp:86-89)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func indexOf(fromOff: ZOffset): UInt64 {
        return (fromOff.raw - startOffset) >> (objectAlignShift & 63u64)
    }

    // ZForwarding::at (zForwarding.inline.hpp:97-103; HotSpot :207-211 load-acquire)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func at(cursor: UInt64): ZForwardingEntry {
        let slot = unsafe { entriesPtr + Int64(cursor) }
        return ZForwardingEntry.fromRaw(atomicLoadAcquireU64(slot))
    }

    // ZForwarding::first (zForwarding.inline.hpp:107-112; HotSpot :213-218)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func first(fromIndex: UInt64): (ZForwardingEntry, UInt64) {
        let mask = capacity - 1u64
        let cursor = UInt64(zHashUInt32(UInt32(fromIndex))) & mask
        return (at(cursor), cursor)
    }

    // ZForwarding::next (zForwarding.inline.hpp:116-121; HotSpot :220-224)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func next(cursor: UInt64): (ZForwardingEntry, UInt64) {
        let mask = capacity - 1u64
        let nextCursor = (cursor + 1u64) & mask
        return (at(nextCursor), nextCursor)
    }

    // ZForwarding::find_index (zForwarding.inline.hpp:125-135; HotSpot :230-245)
    // Bounded by `capacity` probes so a saturated table never spins indefinitely.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func findIndex(fromIndex: UInt64): (ZForwardingEntry, UInt64) {
        if (!isValid()) {
            return (ZForwardingEntry.empty(), 0u64)
        }
        var (entry, cursor) = first(fromIndex)
        var probes: UInt64 = 0u64
        while (entry.populated() && probes < capacity) {
            if (entry.fromIndex() == fromIndex) {
                return (entry, cursor)
            }
            let (nextEntry, nextCursor) = next(cursor)
            entry = nextEntry
            cursor = nextCursor
            probes = probes + 1u64
        }
        if (probes >= capacity) {
            return (ZForwardingEntry.empty(), cursor)
        }
        return (entry, cursor)
    }

    // Returns (found, toOffset, cursor)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func findOffset(fromOff: ZOffset): (Bool, ZOffset, UInt64) {
        let (entry, cursor) = findIndex(indexOf(fromOff))
        if (entry.populated()) {
            return (true, ZOffset.make(entry.toOffset()), cursor)
        }
        return (false, ZOffset.zero(), cursor)
    }

    // ZForwarding::find(zaddress_unsafe) (zForwarding.inline.hpp:152-161)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func findAddress(fromAddr: ZAddressUnsafe, cfg: ZColorState): (ZAddress, UInt64) {
        let (found, toOff, cursor) = findOffset(cfg.addressUnsafeToOffset(fromAddr))
        if (found) {
            return (cfg.offsetToAddress(toOff), cursor)
        }
        return (ZAddress.nullAddr(), cursor)
    }

    // ZForwarding::insert_index (zForwarding.inline.hpp:165-183; HotSpot :265-289)
    // Hardware lock-free CAS insert via `rt_mem.atomicCasValU64` + `atomicFenceRelease`.
    // Returns the winning `toOffset` (either ours or a concurrent relocator's).
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func insertIndex(fromIndex: UInt64, toOff: ZOffset, startCursor: UInt64): ZOffset {
        let entryToInstall = ZForwardingEntry.make(fromIndex, toOff.raw)
        atomicFenceRelease()
        var cursor = startCursor
        var probes: UInt64 = 0u64
        while (probes < capacity) {
            let slot = unsafe { entriesPtr + Int64(cursor) }
            let prevRaw = atomicCasValU64(slot, 0u64, entryToInstall.raw())
            if (prevRaw == 0u64) {
                return toOff
            }
            // A failed CAS already acquired the immutable winning entry.
            var entry = ZForwardingEntry.fromRaw(prevRaw)
            while (entry.populated() && probes < capacity) {
                if (entry.fromIndex() == fromIndex) {
                    return ZOffset.make(entry.toOffset())
                }
                let (nextEntry, nextCursor) = next(cursor)
                entry = nextEntry
                cursor = nextCursor
                probes = probes + 1u64
            }
        }
        return ZOffset.invalid()
    }

    // ZForwarding::insert(zaddress, zaddress) (zForwarding.inline.hpp:187-192)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func insertAddress(fromAddr: ZAddress, toAddr: ZAddress, startCursor: UInt64, cfg: ZColorState): ZAddress {
        let fromOff = cfg.addressToOffset(fromAddr)
        let toOff = cfg.addressToOffset(toAddr)
        let winner = insertIndex(indexOf(fromOff), toOff, startCursor)
        if (winner.raw == Z_INVALID_OFFSET) {
            return ZAddress.nullAddr()
        }
        return cfg.offsetToAddress(winner)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func claim(): Bool {
        if (claimed != 0u64) {
            return false
        }
        claimed = 1u64
        return true
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func setInPlace(): Unit {
        inPlace = 1u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func markDone(): Unit {
        done = 1u64
    }
}

// Atomic state transitions on a shared `CPointer<ZForwarding>` (field offsets:
// claimed@48, inPlace@56, done@64, refCount@72; zero whole-struct overwrite).
public const Z_FWD_CLAIMED_OFFSET: Int64 = 48
public const Z_FWD_IN_PLACE_OFFSET: Int64 = 56
public const Z_FWD_DONE_OFFSET: Int64 = 64
public const Z_FWD_REF_COUNT_OFFSET: Int64 = 72

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zForwardingClaimAtomic(fwdPtr: CPointer<ZForwarding>): Bool {
    if (fwdPtr.isNull()) { return false }
    let p = CPointer<UInt64>(unsafe { CPointer<UInt8>(fwdPtr) + Z_FWD_CLAIMED_OFFSET })
    return atomicCasBoolU64(p, 0u64, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zForwardingIsClaimedAtomic(fwdPtr: CPointer<ZForwarding>): Bool {
    if (fwdPtr.isNull()) { return false }
    let p = CPointer<UInt64>(unsafe { CPointer<UInt8>(fwdPtr) + Z_FWD_CLAIMED_OFFSET })
    return atomicLoadAcquireU64(p) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zForwardingSetInPlaceAtomic(fwdPtr: CPointer<ZForwarding>): Unit {
    if (fwdPtr.isNull()) { return }
    let p = CPointer<UInt64>(unsafe { CPointer<UInt8>(fwdPtr) + Z_FWD_IN_PLACE_OFFSET })
    atomicStoreReleaseU64(p, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zForwardingMarkDoneAtomic(fwdPtr: CPointer<ZForwarding>): Unit {
    if (fwdPtr.isNull()) { return }
    let p = CPointer<UInt64>(unsafe { CPointer<UInt8>(fwdPtr) + Z_FWD_DONE_OFFSET })
    atomicStoreReleaseU64(p, 1u64)
}

// =============================================================================
// ZForwardingTable: GranuleMap Mapping Relocated Granules -> CPointer<ZForwarding>
// (HotSpot zForwardingTable.inline.hpp:35-65, C++ zForwardingTable.inline.hpp)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zForwardingPtrToU64(fwd: CPointer<ZForwarding>): UInt64 {
    return UInt64(fwd.toUIntNative())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zU64ToForwardingPtr(raw: UInt64): CPointer<ZForwarding> {
    if (raw == 0u64) {
        return CPointer<ZForwarding>()
    }
    return CPointer<ZForwarding>(zU64ToBytePtr(raw))
}

public struct ZForwardingTable {
    public var map: ZGranuleMap = ZGranuleMap()

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(maxOffset: UInt64): ZForwardingTable {
        var ft = ZForwardingTable()
        ft.map = ZGranuleMap.create(maxOffset)
        return ft
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func destroy(): Unit {
        map.destroy()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func insert(fwdPtr: CPointer<ZForwarding>): Bool {
        if (fwdPtr.isNull()) {
            return false
        }
        let f = unsafe { fwdPtr.read() }
        return map.releasePutRange(f.start(), f.size(), zForwardingPtrToU64(fwdPtr))
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func remove(fwdPtr: CPointer<ZForwarding>): Bool {
        if (fwdPtr.isNull()) {
            return false
        }
        let f = unsafe { fwdPtr.read() }
        return map.putRange(f.start(), f.size(), 0u64)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func get(addr: ZAddressUnsafe, cfg: ZColorState): CPointer<ZForwarding> {
        if (addr.isNull() || (addr.raw - cfg.heapBase) >= cfg.offsetMax) {
            return CPointer<ZForwarding>()
        }
        return zU64ToForwardingPtr(map.get(cfg.addressUnsafeToOffset(addr)))
    }
}
