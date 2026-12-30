// Pure-Cangjie Generational ZGC Colored Pointer & Address Representation
//
// HotSpot ZGC anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zAddress.hpp:130-250 (bit layout, metadata masks, newtypes)
//   - reference/jdk/src/hotspot/share/gc/z/zAddress.cpp:78-174 (ZGlobalsPointers mask publication & flips)
//   - reference/jdk/src/hotspot/share/gc/z/zAddress.inline.hpp:295-490 (ZPointer/ZAddress predicates & color helpers)
//   - reference/jdk/src/hotspot/share/gc/z/zAddress_aarch64.inline.hpp:33-35 (fixed 16-bit shift)
//
// Cangjie C++ ZGC runtime anchors:
//   - wt_007_rt_int/runtime/src/Heap/z/zAddress.hpp:31-365 (g_cj* masks, fixed 16-bit shift, kCjHeapRangeCap=100)
//   - wt_007_rt_int/runtime/src/Heap/z/zAddress.cpp:21-196 (set_good_masks, initialize, phase flips)
//   - wt_007_rt_int/runtime/src/Heap/z/zAddress.inline.hpp:27-707 (uncolor/color/is_valid)
//   - wt_007_rt_int/runtime/src/Heap/z/zThreadLocalData.hpp:20-88 (ThreadGCData ABI offsets)

package rt_zgc

// =============================================================================
// Colored Pointer Low-16-Bit Metadata Layout
// =============================================================================
// Bit pattern: RRRR MM mm FF rr 0000 (zAddress.hpp:99-119)
//   bits  0..3  : Reserved (4 bits, always 0)
//   bits  4..5  : Remembered[0, 1] (2 bits)
//   bits  6..7  : Finalizable[0, 1] (2 bits)
//   bits  8..9  : MarkedYoung[0, 1] (2 bits)
//   bits 10..11 : MarkedOld[0, 1] (2 bits)
//   bits 12..15 : Remapped[00, 01, 10, 11] (4 bits)
//   bits 16..63 : Uncolored 48-bit heap address (fixed 16-bit shift on all 64-bit targets)

public const Z_POINTER_RESERVED_SHIFT: UInt64 = 0u64
public const Z_POINTER_RESERVED_BITS: UInt64 = 4u64
public const Z_POINTER_RESERVED_MASK: UInt64 = ((1u64 << Z_POINTER_RESERVED_BITS) - 1u64) << Z_POINTER_RESERVED_SHIFT
public const Z_POINTER_RESERVED_0: UInt64 = 1u64 << 0u64
public const Z_POINTER_RESERVED_1: UInt64 = 1u64 << 1u64
public const Z_POINTER_RESERVED_2: UInt64 = 1u64 << 2u64
public const Z_POINTER_RESERVED_3: UInt64 = 1u64 << 3u64

public const Z_POINTER_REMEMBERED_SHIFT: UInt64 = Z_POINTER_RESERVED_SHIFT + Z_POINTER_RESERVED_BITS
public const Z_POINTER_REMEMBERED_BITS: UInt64 = 2u64
public const Z_POINTER_REMEMBERED_MASK: UInt64 = ((1u64 << Z_POINTER_REMEMBERED_BITS) - 1u64) << Z_POINTER_REMEMBERED_SHIFT
public const Z_POINTER_REMEMBERED_0: UInt64 = 1u64 << (Z_POINTER_REMEMBERED_SHIFT + 0u64)
public const Z_POINTER_REMEMBERED_1: UInt64 = 1u64 << (Z_POINTER_REMEMBERED_SHIFT + 1u64)

public const Z_POINTER_MARKED_SHIFT: UInt64 = Z_POINTER_REMEMBERED_SHIFT + Z_POINTER_REMEMBERED_BITS
public const Z_POINTER_MARKED_BITS: UInt64 = 6u64
public const Z_POINTER_MARKED_MASK: UInt64 = ((1u64 << Z_POINTER_MARKED_BITS) - 1u64) << Z_POINTER_MARKED_SHIFT
public const Z_POINTER_FINALIZABLE_0: UInt64 = 1u64 << (Z_POINTER_MARKED_SHIFT + 0u64)
public const Z_POINTER_FINALIZABLE_1: UInt64 = 1u64 << (Z_POINTER_MARKED_SHIFT + 1u64)
public const Z_POINTER_MARKED_YOUNG_0: UInt64 = 1u64 << (Z_POINTER_MARKED_SHIFT + 2u64)
public const Z_POINTER_MARKED_YOUNG_1: UInt64 = 1u64 << (Z_POINTER_MARKED_SHIFT + 3u64)
public const Z_POINTER_MARKED_OLD_0: UInt64 = 1u64 << (Z_POINTER_MARKED_SHIFT + 4u64)
public const Z_POINTER_MARKED_OLD_1: UInt64 = 1u64 << (Z_POINTER_MARKED_SHIFT + 5u64)

public const Z_POINTER_FINALIZABLE_MASK: UInt64 = Z_POINTER_FINALIZABLE_0 | Z_POINTER_FINALIZABLE_1
public const Z_POINTER_MARKED_YOUNG_MASK: UInt64 = Z_POINTER_MARKED_YOUNG_0 | Z_POINTER_MARKED_YOUNG_1
public const Z_POINTER_MARKED_OLD_MASK: UInt64 = Z_POINTER_MARKED_OLD_0 | Z_POINTER_MARKED_OLD_1

public const Z_POINTER_REMAPPED_SHIFT: UInt64 = Z_POINTER_MARKED_SHIFT + Z_POINTER_MARKED_BITS
public const Z_POINTER_REMAPPED_BITS: UInt64 = 4u64
public const Z_POINTER_REMAPPED_MASK: UInt64 = ((1u64 << Z_POINTER_REMAPPED_BITS) - 1u64) << Z_POINTER_REMAPPED_SHIFT
public const Z_POINTER_REMAPPED_00: UInt64 = 1u64 << (Z_POINTER_REMAPPED_SHIFT + 0u64)
public const Z_POINTER_REMAPPED_01: UInt64 = 1u64 << (Z_POINTER_REMAPPED_SHIFT + 1u64)
public const Z_POINTER_REMAPPED_10: UInt64 = 1u64 << (Z_POINTER_REMAPPED_SHIFT + 2u64)
public const Z_POINTER_REMAPPED_11: UInt64 = 1u64 << (Z_POINTER_REMAPPED_SHIFT + 3u64)

// All 64-bit Cangjie targets use fixed 16-bit shift (zAddress.hpp:224-225, zAddress_aarch64.inline.hpp:33-35)
public const Z_POINTER_FIXED_ADDRESS_SHIFT: UInt64 = 16u64

public const Z_POINTER_LOAD_METADATA_MASK: UInt64 = Z_POINTER_REMAPPED_MASK
public const Z_POINTER_MARK_METADATA_MASK: UInt64 = Z_POINTER_LOAD_METADATA_MASK | Z_POINTER_MARKED_MASK
public const Z_POINTER_STORE_METADATA_MASK: UInt64 = Z_POINTER_MARK_METADATA_MASK | Z_POINTER_REMEMBERED_MASK
public const Z_POINTER_ALL_METADATA_MASK: UInt64 = Z_POINTER_STORE_METADATA_MASK

// P01/P04 compiler ABI: synchronized with ZMaxVirtualReservations (zAddress.hpp:43)
public const Z_MAX_VIRTUAL_RESERVATIONS: Int64 = 100

// Default x86_64 address offset bits bounds (zAddress.cpp:133-134)
public const Z_DEFAULT_OFFSET_BITS_MIN: UInt64 = 42u64
public const Z_DEFAULT_OFFSET_BITS_MAX: UInt64 = 44u64

public const Z_INVALID_OFFSET: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64
public const Z_INVALID_BACKING_INDEX: UInt32 = 0xFFFF_FFFFu32

// =============================================================================
// Zero-Cost Strong-Typed Address Newtypes (zAddress.hpp:265-279)
// =============================================================================

public struct ZOffset {
    public var raw: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func make(value: UInt64): ZOffset {
        var o = ZOffset()
        o.raw = value
        return o
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func zero(): ZOffset {
        return ZOffset.make(0u64)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func invalid(): ZOffset {
        return ZOffset.make(Z_INVALID_OFFSET)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func add(delta: UInt64): ZOffset {
        return ZOffset.make(raw + delta)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func sub(other: ZOffset): UInt64 {
        return raw - other.raw
    }
}

public struct ZOffsetEnd {
    public var raw: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func make(value: UInt64): ZOffsetEnd {
        var o = ZOffsetEnd()
        o.raw = value
        return o
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func invalid(): ZOffsetEnd {
        return ZOffsetEnd.make(Z_INVALID_OFFSET)
    }
}

public struct ZBackingOffset {
    public var raw: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func make(value: UInt64): ZBackingOffset {
        var o = ZBackingOffset()
        o.raw = value
        return o
    }
}

public struct ZBackingIndex {
    public var raw: UInt32 = 0u32

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func make(value: UInt32): ZBackingIndex {
        var idx = ZBackingIndex()
        idx.raw = value
        return idx
    }
}

// Colored heap reference (zpointer, HotSpot zAddress.hpp:247)
public struct ZPointer {
    public var raw: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func make(value: UInt64): ZPointer {
        var p = ZPointer()
        p.raw = value
        return p
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func nullPtr(): ZPointer {
        return ZPointer.make(0u64)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isNull(): Bool {
        return raw == 0u64
    }

    // zAddress.inline.hpp:410-413: null regardless of color metadata bits
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isNullAny(): Bool {
        return (raw & (!Z_POINTER_ALL_METADATA_MASK)) == 0u64
    }
}

// Uncolored safe-to-dereference heap address (zaddress, HotSpot zAddress.hpp:250)
public struct ZAddress {
    public var raw: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func make(value: UInt64): ZAddress {
        var a = ZAddress()
        a.raw = value
        return a
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func nullAddr(): ZAddress {
        return ZAddress.make(0u64)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isNull(): Bool {
        return raw == 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func toUnsafe(): ZAddressUnsafe {
        return ZAddressUnsafe.make(raw)
    }
}

// Uncolored address not yet proven load-good (zaddress_unsafe, zAddress.hpp:279)
public struct ZAddressUnsafe {
    public var raw: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func make(value: UInt64): ZAddressUnsafe {
        var a = ZAddressUnsafe()
        a.raw = value
        return a
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func nullAddr(): ZAddressUnsafe {
        return ZAddressUnsafe.make(0u64)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isNull(): Bool {
        return raw == 0u64
    }
}

// =============================================================================
// Compiler-Visible ThreadGCData Mask Prefix ABI (zThreadLocalData.hpp:20-26, 76-87)
// Offsets: loadGoodMask@0, loadBadMask@8, markBadMask@16,
//          storeGoodMask@24, storeBadMask@32, storeBarrierBuffer@40.
// =============================================================================

@C
public struct ThreadGCDataMasks {
    public var loadGoodMask: UInt64 = 0u64
    public var loadBadMask: UInt64 = 0u64
    public var markBadMask: UInt64 = 0u64
    public var storeGoodMask: UInt64 = 0u64
    public var storeBadMask: UInt64 = 0u64
    public var storeBarrierBuffer: CPointer<UInt8> = CPointer<UInt8>()
}

// =============================================================================
// Bit Helper
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zIsPowerOf2(value: UInt64): Bool {
    return value != 0u64 && (value & (value - 1u64)) == 0u64
}

// =============================================================================
// ZColorState: Pure Value-Type Mirror of ZGlobalsPointers + Heap Range Table
// (zAddress.cpp:38-195, zAddress.inline.hpp:34-706)
// =============================================================================

public struct ZColorState {
    // Virtual heap address domain
    public var offsetBits: UInt64 = Z_DEFAULT_OFFSET_BITS_MIN
    public var offsetMax: UInt64 = 1u64 << Z_DEFAULT_OFFSET_BITS_MIN
    public var offsetMask: UInt64 = (1u64 << Z_DEFAULT_OFFSET_BITS_MIN) - 1u64
    public var heapBaseShift: UInt64 = Z_DEFAULT_OFFSET_BITS_MIN
    public var heapBase: UInt64 = 1u64 << Z_DEFAULT_OFFSET_BITS_MIN

    // AArch64 uses complemented remap bits (3 good / 1 bad, zAddress.inline.hpp:34-40)
    public var aarch64Complement: Bool = false

    // Active expected single bits & generational remap masks
    public var remappedYoungMask: UInt64 = 0u64
    public var remappedOldMask: UInt64 = 0u64
    public var remapped: UInt64 = 0u64
    public var markedYoung: UInt64 = 0u64
    public var markedOld: UInt64 = 0u64
    public var finalizable: UInt64 = 0u64
    public var remembered: UInt64 = 0u64

    // Published barrier good/bad masks (mirror g_cj* symbols)
    public var loadGoodMask: UInt64 = 0u64
    public var loadBadMask: UInt64 = 0u64
    public var markGoodMask: UInt64 = 0u64
    public var markBadMask: UInt64 = 0u64
    public var storeGoodMask: UInt64 = 0u64
    public var storeBadMask: UInt64 = 0u64

    // Compiler-published heap reservation ranges (zAddress.hpp:43-69)
    // Inline single-range fast path (LIKELY(n == 1), zAddress.hpp:60-62) plus
    // optional off-heap arrays for multi-reservation heaps (avoids VArray dynamic
    // bounds-check IndexOutOfBoundsException allocation inside @NoHeapAlloc).
    public var heapRangeCount: UInt64 = 0u64
    public var range0Start: UInt64 = 0u64
    public var range0End: UInt64 = 0u64
    public var heapRangeStartPtr: CPointer<UInt64> = CPointer<UInt64>()
    public var heapRangeEndPtr: CPointer<UInt64> = CPointer<UInt64>()

    // ZGlobalsPointers::initialize (zAddress.cpp:159-173; HotSpot zAddress.cpp:106-123)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(addrOffsetBits: UInt64, aarch64Mode: Bool): ZColorState {
        var s = ZColorState()
        s.initialize(addrOffsetBits, aarch64Mode)
        return s
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func initialize(addrOffsetBits: UInt64, aarch64Mode: Bool): Unit {
        let clampedBits = if (addrOffsetBits >= 64u64) { 63u64 } else { addrOffsetBits }
        let shiftBits = clampedBits & 63u64
        offsetBits = clampedBits
        offsetMax = 1u64 << shiftBits
        offsetMask = offsetMax - 1u64
        heapBaseShift = clampedBits
        heapBase = 1u64 << shiftBits
        aarch64Complement = aarch64Mode

        // Initial epoch (zAddress.cpp:166-171):
        //   RemappedYoung0 = 0101 => Remapped10 | Remapped00
        //   RemappedOld0   = 0011 => Remapped01 | Remapped00
        //   Intersection   = 0001 => Remapped00
        remappedYoungMask = Z_POINTER_REMAPPED_10 | Z_POINTER_REMAPPED_00
        remappedOldMask = Z_POINTER_REMAPPED_01 | Z_POINTER_REMAPPED_00
        markedYoung = Z_POINTER_MARKED_YOUNG_0
        markedOld = Z_POINTER_MARKED_OLD_0
        finalizable = Z_POINTER_FINALIZABLE_0
        remembered = Z_POINTER_REMEMBERED_0
        heapRangeCount = 0u64
        range0Start = 0u64
        range0End = 0u64
        heapRangeStartPtr = CPointer<UInt64>()
        heapRangeEndPtr = CPointer<UInt64>()
        setGoodMasks()
    }

    // ZPointer::remap_bits (zAddress.inline.hpp:34-40)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func remapBits(value: UInt64): UInt64 {
        if (aarch64Complement) {
            return (value ^ Z_POINTER_REMAPPED_MASK) & Z_POINTER_REMAPPED_MASK
        }
        return value & Z_POINTER_REMAPPED_MASK
    }

    // ZGlobalsPointers::set_good_masks (zAddress.cpp:64-76; HotSpot zAddress.cpp:78-94)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func setGoodMasks(): Unit {
        remapped = remappedOldMask & remappedYoungMask
        loadGoodMask = remapBits(remapped)
        markGoodMask = loadGoodMask | markedYoung | markedOld
        storeGoodMask = markGoodMask | remembered
        loadBadMask = loadGoodMask ^ Z_POINTER_LOAD_METADATA_MASK
        markBadMask = markGoodMask ^ Z_POINTER_MARK_METADATA_MASK
        storeBadMask = storeGoodMask ^ Z_POINTER_STORE_METADATA_MASK
    }

    // Phase color flips (zAddress.cpp:174-195; HotSpot zAddress.cpp:125-146)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func flipYoungMarkStart(): Unit {
        markedYoung = markedYoung ^ Z_POINTER_MARKED_YOUNG_MASK
        remembered = remembered ^ Z_POINTER_REMEMBERED_MASK
        setGoodMasks()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func flipYoungRelocateStart(): Unit {
        remappedYoungMask = remappedYoungMask ^ Z_POINTER_REMAPPED_MASK
        setGoodMasks()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func flipOldMarkStart(): Unit {
        markedOld = markedOld ^ Z_POINTER_MARKED_OLD_MASK
        finalizable = finalizable ^ Z_POINTER_FINALIZABLE_MASK
        setGoodMasks()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func flipOldRelocateStart(): Unit {
        remappedOldMask = remappedOldMask ^ Z_POINTER_REMAPPED_MASK
        setGoodMasks()
    }

    // Publish masks to a thread's ThreadGCData prefix (zThreadLocalData.hpp:51-60)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func publishToThreadMasks(dst: CPointer<ThreadGCDataMasks>): Unit {
        if (dst.isNull()) {
            return
        }
        unsafe {
            var m = dst.read()
            m.loadGoodMask = loadGoodMask
            m.loadBadMask = loadBadMask
            m.markBadMask = markBadMask
            m.storeGoodMask = storeGoodMask
            m.storeBadMask = storeBadMask
            dst.write(m)
        }
    }

    // Bind optional off-heap reservation buffers (capacity >= Z_MAX_VIRTUAL_RESERVATIONS)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func bindHeapRangeTables(starts: CPointer<UInt64>, ends: CPointer<UInt64>): Unit {
        heapRangeStartPtr = starts
        heapRangeEndPtr = ends
    }

    // Heap reservation range registration & lookup (zAddress.hpp:57-69)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func addHeapRange(startAddr: UInt64, endAddr: UInt64): Bool {
        if (endAddr <= startAddr || Int64(heapRangeCount) >= Z_MAX_VIRTUAL_RESERVATIONS) {
            return false
        }
        let idx = Int64(heapRangeCount)
        if (idx == 0) {
            range0Start = startAddr
            range0End = endAddr
        }
        if (!heapRangeStartPtr.isNull() && !heapRangeEndPtr.isNull()) {
            unsafe {
                heapRangeStartPtr.write(idx, startAddr)
                heapRangeEndPtr.write(idx, endAddr)
            }
        } else if (idx > 0) {
            return false
        }
        heapRangeCount = heapRangeCount + 1u64
        return true
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isHeapAddress(addr: UInt64): Bool {
        let n = Int64(heapRangeCount)
        if (n == 0) {
            return false
        }
        if (n == 1) {
            return addr >= range0Start && addr < range0End
        }
        if (heapRangeStartPtr.isNull() || heapRangeEndPtr.isNull()) {
            return addr >= range0Start && addr < range0End
        }
        var i: Int64 = 0
        while (i < n) {
            let s = unsafe { heapRangeStartPtr.read(i) }
            let e = unsafe { heapRangeEndPtr.read(i) }
            if (addr >= s && addr < e) {
                return true
            }
            i = i + 1
        }
        return false
    }

    // =========================================================================
    // ZOffset <-> ZAddress Conversions (zAddress.inline.hpp:493-499, 635-641)
    // =========================================================================

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func offsetToAddress(off: ZOffset): ZAddress {
        return ZAddress.make(off.raw | heapBase)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func offsetToAddressUnsafe(off: ZOffset): ZAddressUnsafe {
        return ZAddressUnsafe.make(off.raw | heapBase)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func addressToOffset(addr: ZAddress): ZOffset {
        return ZOffset.make(addr.raw & offsetMask)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func addressUnsafeToOffset(addr: ZAddressUnsafe): ZOffset {
        return ZOffset.make(addr.raw & offsetMask)
    }

    // =========================================================================
    // ZPointer Uncolor & Bad/Good Predicates (zAddress.inline.hpp:503-623)
    // =========================================================================

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func uncolor(ptr: ZPointer): ZAddress {
        return ZAddress.make(ptr.raw >> Z_POINTER_FIXED_ADDRESS_SHIFT)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func uncolorStoreGood(ptr: ZPointer): ZAddress {
        return uncolor(ptr)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func uncolorUnsafe(ptr: ZPointer): ZAddressUnsafe {
        return ZAddressUnsafe.make(ptr.raw >> Z_POINTER_FIXED_ADDRESS_SHIFT)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isLoadBad(ptr: ZPointer): Bool {
        return (ptr.raw & loadBadMask) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isLoadGood(ptr: ZPointer): Bool {
        return !isLoadBad(ptr) && !ptr.isNull()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isLoadGoodOrNull(ptr: ZPointer): Bool {
        return !isLoadBad(ptr)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isYoungLoadGood(ptr: ZPointer): Bool {
        return (remapBits(ptr.raw) & remappedYoungMask) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isOldLoadGood(ptr: ZPointer): Bool {
        return (remapBits(ptr.raw) & remappedOldMask) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMarkBad(ptr: ZPointer): Bool {
        return (ptr.raw & markBadMask) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMarkGood(ptr: ZPointer): Bool {
        return !isMarkBad(ptr) && !ptr.isNull()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMarkGoodOrNull(ptr: ZPointer): Bool {
        return !isMarkBad(ptr)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isStoreBad(ptr: ZPointer): Bool {
        return (ptr.raw & storeBadMask) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isStoreGood(ptr: ZPointer): Bool {
        return !isStoreBad(ptr) && !ptr.isNull()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isStoreGoodOrNull(ptr: ZPointer): Bool {
        return !isStoreBad(ptr)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMarkedFinalizable(ptr: ZPointer): Bool {
        return (ptr.raw & finalizable) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMarkedOld(ptr: ZPointer): Bool {
        return (ptr.raw & markedOld) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMarkedYoung(ptr: ZPointer): Bool {
        return (ptr.raw & markedYoung) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMarkedAnyOld(ptr: ZPointer): Bool {
        return (ptr.raw & (markedOld | finalizable)) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isRemapped(ptr: ZPointer): Bool {
        return (remapBits(ptr.raw) & remapped) != 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isRememberedExact(ptr: ZPointer): Bool {
        return (ptr.raw & remembered) == remembered
    }

    // Structural pointer validation (zAddress.inline.hpp:318-388)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isValidPointer(ptr: ZPointer): Bool {
        let value = ptr.raw
        if (value == 0u64) {
            return false
        }
        if ((value & (!Z_POINTER_STORE_METADATA_MASK)) != 0u64) {
            let uncolored = value >> Z_POINTER_FIXED_ADDRESS_SHIFT
            if (!zIsPowerOf2(value & (heapBase << Z_POINTER_FIXED_ADDRESS_SHIFT))) {
                return false
            }
            if ((uncolored & 7u64) != 0u64) {
                return false
            }
        }
        let loadMeta = remapBits(value)
        if (!zIsPowerOf2(loadMeta)) {
            return false
        }
        let storeMeta = value & (Z_POINTER_STORE_METADATA_MASK ^ Z_POINTER_LOAD_METADATA_MASK)
        let markedYoungMeta = storeMeta & Z_POINTER_MARKED_YOUNG_MASK
        let markedOldMeta = storeMeta & (Z_POINTER_MARKED_OLD_MASK | Z_POINTER_FINALIZABLE_MASK)
        let rememberedMeta = storeMeta & Z_POINTER_REMEMBERED_MASK
        if (!zIsPowerOf2(markedYoungMeta)) {
            return false
        }
        if (!zIsPowerOf2(markedOldMeta)) {
            return false
        }
        if (rememberedMeta == 0u64) {
            return false
        }
        if ((markedYoungMeta | markedOldMeta | rememberedMeta) != storeMeta) {
            return false
        }
        if ((value & Z_POINTER_RESERVED_MASK) != 0u64) {
            return false
        }
        return true
    }

    // Uncolored address validation (zAddress.inline.hpp:428-459)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isValidAddress(addr: ZAddress): Bool {
        if (addr.isNull()) {
            return true
        }
        let value = addr.raw
        if ((value & 7u64) != 0u64) {
            return false
        }
        if ((value & heapBase) == 0u64) {
            return false
        }
        if (value >= (heapBase + offsetMax)) {
            return false
        }
        return true
    }

    // =========================================================================
    // ZAddress Coloring Helpers (zAddress.inline.hpp:627-705)
    // =========================================================================

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func color(addr: ZAddress, colorBits: UInt64): ZPointer {
        return ZPointer.make((addr.raw << Z_POINTER_FIXED_ADDRESS_SHIFT) | colorBits)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func colorUnsafe(addr: ZAddressUnsafe, colorBits: UInt64): ZPointer {
        return ZPointer.make((addr.raw << Z_POINTER_FIXED_ADDRESS_SHIFT) | colorBits)
    }

    // zAddress.inline.hpp:643-645
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func colorNull(): ZPointer {
        return color(ZAddress.nullAddr(), storeGoodMask | Z_POINTER_REMEMBERED_MASK)
    }

    // zAddress.inline.hpp:647-655
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func loadGood(addr: ZAddress, prev: ZPointer): ZPointer {
        if (prev.isNullAny()) {
            return colorNull()
        }
        let nonLoadBitsMask = Z_POINTER_LOAD_METADATA_MASK ^ Z_POINTER_ALL_METADATA_MASK
        let nonLoadPrevBits = prev.raw & nonLoadBitsMask
        return color(addr, loadGoodMask | nonLoadPrevBits | Z_POINTER_REMEMBERED_MASK)
    }

    // zAddress.inline.hpp:657-663
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func finalizableGood(addr: ZAddress, prev: ZPointer): ZPointer {
        if (prev.isNullAny()) {
            return colorNull()
        }
        return color(addr, loadGoodMask | markedYoung | finalizable | Z_POINTER_REMEMBERED_MASK)
    }

    // zAddress.inline.hpp:665-671
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func markGood(addr: ZAddress, prev: ZPointer): ZPointer {
        if (prev.isNullAny()) {
            return colorNull()
        }
        return color(addr, loadGoodMask | markedYoung | markedOld | Z_POINTER_REMEMBERED_MASK)
    }

    // zAddress.inline.hpp:673-684
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func markOldGood(addr: ZAddress, prev: ZPointer): ZPointer {
        if (prev.isNullAny()) {
            return colorNull()
        }
        let youngMarked = prev.raw & Z_POINTER_MARKED_YOUNG_MASK
        return color(addr, loadGoodMask | markedOld | youngMarked | Z_POINTER_REMEMBERED_MASK)
    }

    // zAddress.inline.hpp:686-697
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func markYoungGood(addr: ZAddress, prev: ZPointer): ZPointer {
        if (prev.isNullAny()) {
            return colorNull()
        }
        let oldMarkedMask = Z_POINTER_MARKED_MASK ^ Z_POINTER_MARKED_YOUNG_MASK
        let oldMarked = prev.raw & oldMarkedMask
        return color(addr, loadGoodMask | markedYoung | oldMarked | Z_POINTER_REMEMBERED_MASK)
    }

    // zAddress.inline.hpp:699-705
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func storeGood(addr: ZAddress): ZPointer {
        return color(addr, storeGoodMask)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func storeGoodOrNull(addr: ZAddress): ZPointer {
        if (addr.isNull()) {
            return ZPointer.nullPtr()
        }
        return storeGood(addr)
    }
}

// =============================================================================
// Compiler-Visible ZGC Global Variables (zAddress.cpp:20-34)
// Exact ABI sizes:
//   g_cjHeapRangeStart / g_cjHeapRangeEnd : uintptr_t[100] (800 B each)
//   g_cjHeapRangeCount / g_cjHeapStart / g_cjHeapEnd : uintptr_t (8 B)
//   g_cj{Load,Mark,Store}{Good,Bad}Mask : uintptr_t (8 B)
//   g_cjLoadShift : size_t (8 B, 16)
//   g_cjFixedLoadShift16 : uint32_t (4 B, 16)
// =============================================================================

@C
public struct ZHeapRangeTable100 {
    public var slots: VArray<UInt64, $100> = [
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64
    ]
}

public var g_cjLoadGoodMask: UInt64 = 0u64
public var g_cjLoadBadMask: UInt64 = 0u64
public var g_cjMarkGoodMask: UInt64 = 0u64
public var g_cjMarkBadMask: UInt64 = 0u64
public var g_cjStoreGoodMask: UInt64 = 0u64
public var g_cjStoreBadMask: UInt64 = 0u64
public var g_cjLoadShift: UInt64 = 16u64
public var g_cjFixedLoadShift16: UInt32 = 16u32
public var g_cjHeapStart: UInt64 = 0u64
public var g_cjHeapEnd: UInt64 = 0u64
public var g_cjHeapRangeCount: UInt64 = 0u64
public var g_cjHeapRangeStart: ZHeapRangeTable100 = ZHeapRangeTable100()
public var g_cjHeapRangeEnd: ZHeapRangeTable100 = ZHeapRangeTable100()

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGlobalsPublishMasks(cfg: ZColorState): Unit {
    g_cjLoadGoodMask = cfg.loadGoodMask
    g_cjLoadBadMask = cfg.loadBadMask
    g_cjMarkGoodMask = cfg.markGoodMask
    g_cjMarkBadMask = cfg.markBadMask
    g_cjStoreGoodMask = cfg.storeGoodMask
    g_cjStoreBadMask = cfg.storeBadMask
    g_cjLoadShift = Z_POINTER_FIXED_ADDRESS_SHIFT
    g_cjFixedLoadShift16 = UInt32(Z_POINTER_FIXED_ADDRESS_SHIFT)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGlobalsPublishHeapRange(startAddr: UInt64, endAddr: UInt64): Bool {
    if (endAddr <= startAddr) {
        return false
    }
    let starts = unsafe { CPointer<UInt64>(CPointer<ZHeapRangeTable100>(inout g_cjHeapRangeStart)) }
    let ends = unsafe { CPointer<UInt64>(CPointer<ZHeapRangeTable100>(inout g_cjHeapRangeEnd)) }
    var i: UInt64 = 0u64
    while (i < g_cjHeapRangeCount) {
        if (unsafe { starts.read(Int64(i)) } == startAddr) {
            unsafe { ends.write(Int64(i), endAddr) }
            if (i == 0u64) {
                g_cjHeapStart = startAddr
                g_cjHeapEnd = endAddr
            }
            return true
        }
        i = i + 1u64
    }
    if (g_cjHeapRangeCount >= UInt64(Z_MAX_VIRTUAL_RESERVATIONS)) {
        return false
    }
    unsafe { starts.write(Int64(g_cjHeapRangeCount), startAddr) }
    unsafe { ends.write(Int64(g_cjHeapRangeCount), endAddr) }
    g_cjHeapRangeCount = g_cjHeapRangeCount + 1u64
    if (g_cjHeapRangeCount == 1u64) {
        g_cjHeapStart = startAddr
        g_cjHeapEnd = endAddr
    } else {
        if (startAddr < g_cjHeapStart) { g_cjHeapStart = startAddr }
        if (endAddr > g_cjHeapEnd) { g_cjHeapEnd = endAddr }
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGlobalsClearHeapRanges(): Unit {
    g_cjHeapStart = 0u64
    g_cjHeapEnd = 0u64
    let starts = unsafe { CPointer<UInt64>(CPointer<ZHeapRangeTable100>(inout g_cjHeapRangeStart)) }
    let ends = unsafe { CPointer<UInt64>(CPointer<ZHeapRangeTable100>(inout g_cjHeapRangeEnd)) }
    var i: UInt64 = 0u64
    while (i < 100u64) {
        unsafe { starts.write(Int64(i), 0u64) }
        unsafe { ends.write(Int64(i), 0u64) }
        i = i + 1u64
    }
    g_cjHeapRangeCount = 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zGlobalsIsHeapAddress(addr: UInt64): Bool {
    // The standalone heap has a single range. Indexing the value-type
    // VArray here otherwise copies both 800-byte ABI tables per barrier.
    let n = g_cjHeapRangeCount
    if (n == 1u64) { return addr - g_cjHeapStart < g_cjHeapEnd - g_cjHeapStart }
    if (n == 0u64) {
        return false
    }
    let starts = unsafe { CPointer<UInt64>(CPointer<ZHeapRangeTable100>(inout g_cjHeapRangeStart)) }
    let ends = unsafe { CPointer<UInt64>(CPointer<ZHeapRangeTable100>(inout g_cjHeapRangeEnd)) }
    var i: UInt64 = 0u64
    while (i < n) {
        let base = unsafe { starts.read(Int64(i)) }
        let end = unsafe { ends.read(Int64(i)) }
        if ((addr - base) < (end - base)) {
            return true
        }
        i = i + 1u64
    }
    return false
}
