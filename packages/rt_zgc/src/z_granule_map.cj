// Pure-Cangjie ZGC 2 MiB Granule Map & Off-Heap Backing Helpers
//
// HotSpot ZGC anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zGlobals.hpp:35-75 (ZGranuleSizeShift=21, ZPageSizeSmall=2 MiB)
//   - reference/jdk/src/hotspot/share/gc/z/zGranuleMap.hpp:32-75
//   - reference/jdk/src/hotspot/share/gc/z/zGranuleMap.inline.hpp:38-119
//
// Cangjie C++ ZGC runtime anchors:
//   - wt_007_rt_int/runtime/src/Heap/z/zGlobals.hpp:26-55
//   - wt_007_rt_int/runtime/src/Heap/z/zGranuleMap.hpp:28-91
//   - wt_007_rt_int/runtime/src/Heap/z/zGranuleMap.inline.hpp:10-107
//
// STAGE-B INTEGRATION:
//   All Stage-0 single-threaded atomic shims have been retired. Every atomic load,
//   store, CAS, fence, and bulk zeroing operation in `rt_zgc` now calls L0/L1
//   `rt_mem` hardware atomics (`rt_asm` `lock cmpxchg`/`lock xadd`/`mfence` on
//   x86_64; `ldar`/`stlr`/`ldaxr`/`stlxr`/`dmb ish` on AArch64) and `rawMemZero`.

package rt_zgc

import rt_mem.*

// =============================================================================
// ZGC Granule, Page & Mark Constants (zGlobals.hpp:26-55)
// =============================================================================

public const Z_GRANULE_SIZE_SHIFT: UInt64 = 21u64
public const Z_GRANULE_SIZE: UInt64 = 1u64 << Z_GRANULE_SIZE_SHIFT // 2 MiB
public const Z_GRANULE_SIZE_MASK: UInt64 = Z_GRANULE_SIZE - 1u64

public const Z_PAGE_SIZE_SMALL_SHIFT: UInt64 = Z_GRANULE_SIZE_SHIFT
public const Z_PAGE_SIZE_SMALL: UInt64 = 1u64 << Z_PAGE_SIZE_SMALL_SHIFT
public const Z_OBJECT_SIZE_LIMIT_SMALL: UInt64 = Z_PAGE_SIZE_SMALL >> 3u64 // 256 KiB (12.5% max waste)

public const Z_OBJECT_ALIGNMENT_SMALL_SHIFT: UInt64 = 3u64
public const Z_OBJECT_ALIGNMENT_SMALL: UInt64 = 1u64 << Z_OBJECT_ALIGNMENT_SMALL_SHIFT // 8 bytes
public const Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT: UInt64 = 10u64 // 1 KiB default medium alignment
public const Z_OBJECT_ALIGNMENT_LARGE_SHIFT: UInt64 = Z_GRANULE_SIZE_SHIFT
public const Z_OBJECT_ALIGNMENT_LARGE: UInt64 = 1u64 << Z_OBJECT_ALIGNMENT_LARGE_SHIFT

public const Z_CACHE_LINE_SIZE: UInt64 = 64u64
public const Z_MARK_STRIPE_SHIFT: UInt64 = Z_GRANULE_SIZE_SHIFT
public const Z_MARK_STRIPES_MAX: UInt64 = 16u64
public const Z_MARK_PARTIAL_ARRAY_MIN_SIZE_SHIFT: UInt64 = 12u64 // 4 KiB
public const Z_MARK_PARTIAL_ARRAY_MIN_SIZE: UInt64 = 1u64 << Z_MARK_PARTIAL_ARRAY_MIN_SIZE_SHIFT
public const Z_MARK_PARTIAL_ARRAY_MIN_LENGTH: UInt64 = Z_MARK_PARTIAL_ARRAY_MIN_SIZE / 8u64

// =============================================================================
// Bare-Metal Off-Heap Memory Primitives (zero GC-heap allocation)
// =============================================================================

@FastNative
foreign func calloc(nmemb: UIntNative, size: UIntNative): CPointer<UInt8>

@FastNative
foreign func free(ptr: CPointer<UInt8>): Unit

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zAlignUp(value: UInt64, align: UInt64): UInt64 {
    let mask = align - 1u64
    return (value + mask) & (!mask)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zAlignDown(value: UInt64, align: UInt64): UInt64 {
    let mask = align - 1u64
    return value & (!mask)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zU64ToBytePtr(addr: UInt64): CPointer<UInt8> {
    return RawAddr.make(addr).toBytePtr()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zU64ToU64Ptr(addr: UInt64): CPointer<UInt64> {
    return RawAddr.make(addr).toU64Ptr()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBytePtrToU64(ptr: CPointer<UInt8>): UInt64 {
    return UInt64(ptr.toUIntNative())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zU64PtrToU64(ptr: CPointer<UInt64>): UInt64 {
    return UInt64(ptr.toUIntNative())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRawCallocBytes(count: UInt64, elemSize: UInt64): CPointer<UInt8> {
    return unsafe { calloc(UIntNative(count), UIntNative(elemSize)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRawFreeBytes(ptr: CPointer<UInt8>): Unit {
    if (!ptr.isNull()) {
        unsafe { free(ptr) }
    }
}

// =============================================================================
// ZGranuleMap: One 64-bit Slot per 2 MiB Heap Granule
// Backed by real `rt_mem` hardware acquire/release/relaxed atomics & fences.
// (zGranuleMap.hpp:30-83, zGranuleMap.inline.hpp:10-107)
// =============================================================================

public struct ZGranuleMap {
    public var mapPtr: CPointer<UInt64> = CPointer<UInt64>()
    public var slotCount: UInt64 = 0u64
    public var ownsMemory: Bool = false
    // Borrowed cycle tables can describe finer-grained pages on tight heaps.
    public var shift: UInt8 = UInt8(Z_GRANULE_SIZE_SHIFT)

    // HotSpot zGranuleMap.inline.hpp:38-43
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(maxOffset: UInt64): ZGranuleMap {
        var m = ZGranuleMap()
        if (maxOffset == 0u64 || (maxOffset & Z_GRANULE_SIZE_MASK) != 0u64) {
            return m
        }
        let count = maxOffset >> Z_GRANULE_SIZE_SHIFT
        let raw = zRawCallocBytes(count, 8u64)
        if (raw.isNull()) {
            return m
        }
        m.mapPtr = CPointer<UInt64>(raw)
        m.slotCount = count
        m.ownsMemory = true
        return m
    }

    // Non-owning view over caller-provided zeroed raw backing buffer
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func fromBuffer(buf: CPointer<UInt64>, count: UInt64): ZGranuleMap {
        var m = ZGranuleMap()
        m.mapPtr = buf
        m.slotCount = count
        m.ownsMemory = false
        return m
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func destroy(): Unit {
        if (ownsMemory && !mapPtr.isNull()) {
            zRawFreeBytes(CPointer<UInt8>(mapPtr))
        }
        mapPtr = CPointer<UInt64>()
        slotCount = 0u64
        ownsMemory = false
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isValid(): Bool {
        return !mapPtr.isNull() && slotCount > 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func size(): UInt64 {
        return slotCount
    }

    // zGranuleMap.inline.hpp:87-92
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func indexForOffset(off: ZOffset): UInt64 {
        return off.raw >> (UInt64(shift) & 63u64)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func slotAddr(off: ZOffset): CPointer<UInt64> {
        let idx = indexForOffset(off)
        if (idx >= slotCount || mapPtr.isNull()) {
            return CPointer<UInt64>()
        }
        return unsafe { mapPtr + Int64(idx) }
    }

    // zGranuleMap.inline.hpp:76-82
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func at(index: UInt64): UInt64 {
        if (index >= slotCount || mapPtr.isNull()) {
            return 0u64
        }
        return atomicLoadU64(unsafe { mapPtr + Int64(index) }, MEMORY_ORDER_RELAXED)
    }

    // zGranuleMap.inline.hpp:11-14
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func get(off: ZOffset): UInt64 {
        return at(indexForOffset(off))
    }

    // zGranuleMap.inline.hpp:41-46
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func getAcquire(off: ZOffset): UInt64 {
        let p = slotAddr(off)
        if (p.isNull()) {
            return 0u64
        }
        return atomicLoadAcquireU64(p)
    }

    // zGranuleMap.inline.hpp:19-22
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func put(off: ZOffset, value: UInt64): Bool {
        let p = slotAddr(off)
        if (p.isNull()) {
            return false
        }
        atomicStoreU64(p, value, MEMORY_ORDER_RELAXED)
        return true
    }

    // zGranuleMap.inline.hpp:27-36
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func putRange(off: ZOffset, byteSize: UInt64, value: UInt64): Bool {
        if ((byteSize & ((1u64 << (UInt64(shift) & 63u64)) - 1u64)) != 0u64 || mapPtr.isNull()) {
            return false
        }
        let start = indexForOffset(off)
        let count = byteSize >> (UInt64(shift) & 63u64)
        if (start > slotCount || count > slotCount - start) {
            return false
        }
        var i: UInt64 = 0u64
        while (i < count) {
            atomicStoreU64(unsafe { mapPtr + Int64(start + i) }, value, MEMORY_ORDER_RELAXED)
            i = i + 1u64
        }
        return true
    }

    // zGranuleMap.inline.hpp:51-54
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func releasePut(off: ZOffset, value: UInt64): Bool {
        let p = slotAddr(off)
        if (p.isNull()) {
            return false
        }
        atomicStoreReleaseU64(p, value)
        return true
    }

    // zGranuleMap.inline.hpp:59-63
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func releasePutRange(off: ZOffset, byteSize: UInt64, value: UInt64): Bool {
        atomicFenceRelease()
        return putRange(off, byteSize, value)
    }
}

// Raw operations used by the live C++ ZGranuleMap/ZPageTable boundary. The
// C++ template keeps ownership and object lifetime; these functions only touch
// its two-word backing state (map pointer plus slot count).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGranuleMapLiveGet(mapPtr: CPointer<UInt64>, slotCount: UInt64, offset: UInt64): UInt64 {
    let index = offset >> Z_GRANULE_SIZE_SHIFT
    if (mapPtr.isNull() || index >= slotCount) { return 0u64 }
    return zxLoadU64(unsafe { mapPtr + Int64(index) })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGranuleMapLiveGetAcquire(mapPtr: CPointer<UInt64>, slotCount: UInt64, offset: UInt64): UInt64 {
    let index = offset >> Z_GRANULE_SIZE_SHIFT
    if (mapPtr.isNull() || index >= slotCount) { return 0u64 }
    return zxLoadU64(unsafe { mapPtr + Int64(index) })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGranuleMapLivePut(mapPtr: CPointer<UInt64>, slotCount: UInt64, offset: UInt64, value: UInt64): UInt64 {
    let index = offset >> Z_GRANULE_SIZE_SHIFT
    if (mapPtr.isNull() || index >= slotCount) { return 0u64 }
    let _ = zxStoreU64(unsafe { mapPtr + Int64(index) }, value)
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGranuleMapLiveReleasePut(mapPtr: CPointer<UInt64>, slotCount: UInt64,
    offset: UInt64, value: UInt64): UInt64 {
    let index = offset >> Z_GRANULE_SIZE_SHIFT
    if (mapPtr.isNull() || index >= slotCount) { return 0u64 }
    let _ = zxStoreU64(unsafe { mapPtr + Int64(index) }, value)
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGranuleMapLivePutRange(mapPtr: CPointer<UInt64>, slotCount: UInt64,
    offset: UInt64, byteSize: UInt64, value: UInt64): UInt64 {
    if (mapPtr.isNull() || (byteSize & Z_GRANULE_SIZE_MASK) != 0u64) { return 0u64 }
    let start = offset >> Z_GRANULE_SIZE_SHIFT
    let count = byteSize >> Z_GRANULE_SIZE_SHIFT
    if (start > slotCount || count > slotCount - start) { return 0u64 }
    var i = 0u64
    while (i < count) {
        let _ = zxStoreU64(unsafe { mapPtr + Int64(start + i) }, value)
        i = i + 1u64
    }
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zGranuleMapLiveReleasePutRange(mapPtr: CPointer<UInt64>, slotCount: UInt64,
    offset: UInt64, byteSize: UInt64, value: UInt64): UInt64 {
    atomicFenceRelease()
    return zGranuleMapLivePutRange(mapPtr, slotCount, offset, byteSize, value)
}

// Zero-allocation sequential iterator over ZGranuleMap (zGranuleMap.inline.hpp:117-119)
public struct ZGranuleMapIterator {
    public var mapPtr: CPointer<UInt64> = CPointer<UInt64>()
    public var slotCount: UInt64 = 0u64
    public var cursor: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(map: ZGranuleMap): ZGranuleMapIterator {
        var it = ZGranuleMapIterator()
        it.mapPtr = map.mapPtr
        it.slotCount = map.slotCount
        it.cursor = 0u64
        return it
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func next(): (Bool, UInt64) {
        if (cursor >= slotCount || mapPtr.isNull()) {
            return (false, 0u64)
        }
        let val = atomicLoadU64(unsafe { mapPtr + Int64(cursor) }, MEMORY_ORDER_RELAXED)
        cursor = cursor + 1u64
        return (true, val)
    }
}
