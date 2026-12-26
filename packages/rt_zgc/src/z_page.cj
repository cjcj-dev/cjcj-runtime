// Pure-Cangjie ZGC Page Descriptor, Page States & TLAB Progressive-Zeroing Allocator
//
// HotSpot ZGC anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zPageType.hpp:29-33
//   - reference/jdk/src/hotspot/share/gc/z/zPageAge.hpp:30-55
//   - reference/jdk/src/hotspot/share/gc/z/zPage.hpp:40-180
//   - reference/jdk/src/hotspot/share/gc/z/zPage.inline.hpp:57-295, 428-479
//   - reference/jdk/src/hotspot/share/gc/shared/threadLocalAllocBuffer.hpp:40-145
//   - reference/jdk/src/hotspot/share/gc/shared/threadLocalAllocBuffer.cpp:62-205
//   - reference/jdk/src/hotspot/share/gc/shared/memAllocator.cpp:257-313
//
// Cangjie C++ ZGC runtime anchors:
//   - wt_007_rt_int/runtime/src/Heap/z/zPageType.hpp:15-19
//   - wt_007_rt_int/runtime/src/Heap/z/zPageAge.hpp:15-36
//   - wt_007_rt_int/runtime/src/Heap/z/zPage.hpp:57-348
//   - wt_007_rt_int/runtime/src/Heap/z/zPage.inline.hpp:36-258
//   - wt_007_rt_int/runtime/src/Heap/z/zThreadLocalAllocBuffer.hpp:130-207
//   - wt_007_rt_int/runtime/src/Heap/z/zThreadLocalAllocBuffer.cpp:123-310

package rt_zgc

import rt_mem.*

// -----------------------------------------------------------------------------
// Package-local atomics. On x86_64 each one is a single inline instruction, so the
// hot paths below stay leaf functions; other targets call the rt_mem primitives.
// asm! without `nomem` is a compiler barrier: on x86_64 a plain load is an acquire
// load and a plain store is a release store.
// -----------------------------------------------------------------------------
@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLoadU64(ptr: CPointer<UInt64>): UInt64 {
    var out = 0u64
    unsafe { asm!("mov {out}, [{ptr}]", out = out("reg") out, ptr = in("reg") ptr, options(nostack)) }
    return out
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLoadU64(ptr: CPointer<UInt64>): UInt64 {
    return atomicLoadAcquireU64(ptr)
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    var old = expected
    unsafe { asm!("lock cmpxchg [{ptr}], {desired}", old = inout("rax") old, desired = in("reg") desired, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    return atomicCasValU64(ptr, expected, desired)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
// Sets `mask` and returns the previous word. No locked access when it is already set.
func zxSetBits(ptr: CPointer<UInt64>, mask: UInt64): UInt64 {
    var old = zxLoadU64(ptr)
    while ((old & mask) != mask) {
        let seen = zxCasU64(ptr, old, old | mask)
        if (seen == old) { return old }
        old = seen
    }
    return old
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLoadU32(ptr: CPointer<UInt32>): UInt32 {
    var out = 0u32
    unsafe { asm!("mov {out:e}, [{ptr}]", out = out("reg") out, ptr = in("reg") ptr, options(nostack)) }
    return out
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLoadU32(ptr: CPointer<UInt32>): UInt32 {
    return atomicLoadAcquireU32(ptr)
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxStoreU64(ptr: CPointer<UInt64>, value: UInt64): UInt64 {
    unsafe { asm!("mov [{ptr}], {value}", ptr = in("reg") ptr, value = in("reg") value, options(nostack)) }
    return value
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxStoreU64(ptr: CPointer<UInt64>, value: UInt64): UInt64 {
    atomicStoreReleaseU64(ptr, value)
    return value
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxAddU64(ptr: CPointer<UInt64>, value: UInt64): UInt64 {
    unsafe { asm!("lock add [{ptr}], {value}", ptr = in("reg") ptr, value = in("reg") value, options(nostack)) }
    return value
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxAddU64(ptr: CPointer<UInt64>, value: UInt64): UInt64 {
    return atomicFetchAddU64(ptr, value)
}

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxAddU32(ptr: CPointer<UInt32>, value: UInt32): UInt32 {
    unsafe { asm!("lock add [{ptr}], {value:e}", ptr = in("reg") ptr, value = in("reg") value, options(nostack)) }
    return value
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxAddU32(ptr: CPointer<UInt32>, value: UInt32): UInt32 {
    return atomicFetchAddU32(ptr, value)
}

// =============================================================================
// Page Types, Ages & Generations (raw UInt8 tags: zero enum boxing/ABI drift)
// =============================================================================

public const Z_PAGE_TYPE_SMALL: UInt8 = 0u8
public const Z_PAGE_TYPE_MEDIUM: UInt8 = 1u8
public const Z_PAGE_TYPE_LARGE: UInt8 = 2u8

public const Z_PAGE_AGE_EDEN: UInt8 = 0u8
public const Z_PAGE_AGE_SURVIVOR_1: UInt8 = 1u8
public const Z_PAGE_AGE_SURVIVOR_14: UInt8 = 14u8
public const Z_PAGE_AGE_OLD: UInt8 = 15u8
public const Z_PAGE_AGE_COUNT: UInt8 = 16u8

public const Z_GEN_YOUNG: UInt8 = 0u8
public const Z_GEN_OLD: UInt8 = 1u8

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageAgeIsYoung(age: UInt8): Bool {
    return age < Z_PAGE_AGE_OLD
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageAgeGeneration(age: UInt8): UInt8 {
    if (age < Z_PAGE_AGE_OLD) {
        return Z_GEN_YOUNG
    }
    return Z_GEN_OLD
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageAgeNext(age: UInt8, tenuringThreshold: UInt8): UInt8 {
    if (age >= Z_PAGE_AGE_OLD || age >= tenuringThreshold) {
        return Z_PAGE_AGE_OLD
    }
    return age + 1u8
}

// =============================================================================
// ZPage: Bare-Metal @C Page Descriptor (zPage.hpp:57-143, zPage.inline.hpp:36-258)
// =============================================================================

@C
public struct ZPage {
    public var pageType: UInt8 = Z_PAGE_TYPE_SMALL
    public var generationId: UInt8 = Z_GEN_YOUNG
    public var age: UInt8 = Z_PAGE_AGE_EDEN
    public var zeroedTail: UInt8 = 0u8
    public var relocatePromoted: UInt8 = 0u8
    public var _pad0: UInt8 = 0u8
    public var _pad1: UInt8 = 0u8
    public var _pad2: UInt8 = 0u8

    public var seqnum: UInt32 = 0u32
    public var seqnumOther: UInt32 = 0u32
    public var partitionId: UInt32 = 0u32
    public var objectAlignShift: UInt32 = UInt32(Z_OBJECT_ALIGNMENT_SMALL_SHIFT)

    public var vmemStart: UInt64 = 0u64 // zoffset
    public var vmemSize: UInt64 = 0u64  // multiple of 2 MiB granule
    public var top: UInt64 = 0u64       // zoffset_end (bump pointer)

    public var liveObjects: UInt32 = 0u32
    public var _pad3: UInt32 = 0u32
    public var liveBytes: UInt64 = 0u64
    // Offset 64: ZGC intrusive page-cache / relocation list node (`rt_mem.IntrusiveNode`, 16B)
    public var listNode: IntrusiveNode = IntrusiveNode()

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func initPage(
        pType: UInt8,
        pAge: UInt8,
        startOffset: ZOffset,
        sizeBytes: UInt64,
        birthSeqnum: UInt32,
        partId: UInt32,
        mediumAlignShift: UInt32
    ): Unit {
        pageType = pType
        age = pAge
        generationId = zPageAgeGeneration(pAge)
        zeroedTail = 0u8
        relocatePromoted = 0u8
        seqnum = birthSeqnum
        seqnumOther = 0u32
        partitionId = partId
        if (pType == Z_PAGE_TYPE_LARGE) {
            objectAlignShift = UInt32(Z_OBJECT_ALIGNMENT_LARGE_SHIFT)
        } else if (pType == Z_PAGE_TYPE_MEDIUM) {
            objectAlignShift = mediumAlignShift
        } else {
            objectAlignShift = UInt32(Z_OBJECT_ALIGNMENT_SMALL_SHIFT)
        }
        vmemStart = startOffset.raw
        vmemSize = sizeBytes
        top = startOffset.raw
        liveObjects = 0u32
        liveBytes = 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func start(): ZOffset {
        return ZOffset.make(vmemStart)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func end(): ZOffsetEnd {
        return ZOffsetEnd.make(vmemStart + vmemSize)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func size(): UInt64 {
        return vmemSize
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func topOffset(): ZOffsetEnd {
        return ZOffsetEnd.make(top)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func used(): UInt64 {
        return top - vmemStart
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func remaining(): UInt64 {
        let e = vmemStart + vmemSize
        if (e > top) {
            return e - top
        }
        return 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isSmall(): Bool { return pageType == Z_PAGE_TYPE_SMALL }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMedium(): Bool { return pageType == Z_PAGE_TYPE_MEDIUM }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isLarge(): Bool { return pageType == Z_PAGE_TYPE_LARGE }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isYoung(): Bool { return generationId == Z_GEN_YOUNG }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isOld(): Bool { return generationId == Z_GEN_OLD }

    // Page state vs generation cycle seqnum (HotSpot zPage.inline.hpp:132-141)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isAllocating(genSeqnum: UInt32): Bool {
        return seqnum == genSeqnum
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isRelocatable(genSeqnum: UInt32): Bool {
        return seqnum < genSeqnum
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func objectAlignmentShift(): UInt64 {
        return UInt64(objectAlignShift)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func objectAlignment(): UInt64 {
        return 1u64 << (UInt64(objectAlignShift) & 63u64)
    }

    // zPage.inline.hpp:93-101
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func objectMaxCount(): UInt32 {
        if (pageType == Z_PAGE_TYPE_LARGE) {
            return 1u32
        }
        let n = UInt32(vmemSize >> (UInt64(objectAlignShift) & 63u64))
        if (n == 0u32) {
            return 1u32
        }
        return n
    }

    // zPage.inline.hpp:115-127: [start, top)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isInOffset(off: ZOffset): Bool {
        return vmemSize != 0u64 && off.raw >= vmemStart && off.raw < top
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isInAddress(addr: ZAddress, cfg: ZColorState): Bool {
        if (vmemSize == 0u64 || addr.isNull()) {
            return false
        }
        let startAddr = cfg.heapBase | vmemStart
        let topAddr = cfg.heapBase + top
        return addr.raw >= startAddr && addr.raw < topAddr
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func localOffset(off: ZOffset): UInt64 {
        return off.raw - vmemStart
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func globalOffset(localOff: UInt64): ZOffset {
        return ZOffset.make(vmemStart + localOff)
    }

    // 2-bit-per-object livemap indexing (zPage.inline.hpp:137-147)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func bitIndex(off: ZOffset): UInt64 {
        return (localOffset(off) >> (UInt64(objectAlignShift) & 63u64)) * 2u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func offsetFromBitIndex(bitIdx: UInt64): ZOffset {
        let localOff = (bitIdx >> 1u64) << (UInt64(objectAlignShift) & 63u64)
        return globalOffset(localOff)
    }

    // ZPage::alloc_object (zPage.inline.hpp:37-46; HotSpot zPage.inline.hpp:428-450)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func allocObject(sizeBytes: UInt64, heapBase: UInt64): UInt64 {
        let limit = vmemStart + vmemSize
        let addrOff = top
        if (addrOff > limit || sizeBytes > limit - addrOff) {
            return 0u64
        }
        let align = objectAlignment()
        let aligned = zAlignUp(sizeBytes, align)
        if (aligned < sizeBytes || aligned > limit - addrOff) {
            return 0u64
        }
        top = addrOff + aligned
        return addrOff | heapBase
    }

    // ZPage::undo_alloc_object (zPage.hpp:138)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func undoAllocObject(allocAddr: UInt64, sizeBytes: UInt64, heapBase: UInt64): Bool {
        let aligned = zAlignUp(sizeBytes, objectAlignment())
        let off = allocAddr & (!heapBase)
        if (off + aligned == top) {
            // Revoke zeroedTail before rewinding top (zPage.hpp:69-71)
            zeroedTail = 0u8
            top = off
            return true
        }
        return false
    }

    // ZPage::reset_top_for_allocation (zPage.hpp:106-110)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func resetTopForAllocation(): Unit {
        zeroedTail = 0u8
        top = vmemStart
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func resetForAge(newAge: UInt8, newSeqnum: UInt32): Unit {
        age = newAge
        generationId = zPageAgeGeneration(newAge)
        seqnum = newSeqnum
        relocatePromoted = 0u8
        liveObjects = 0u32
        liveBytes = 0u64
        resetTopForAllocation()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func incLive(objects: UInt32, bytes: UInt64): Unit {
        liveObjects = liveObjects + objects
        liveBytes = liveBytes + bytes
    }
}

// Fixed byte offsets inside `@C struct ZPage` (verified by unit tests):
//   top      @ 40 (8 x UInt8 + 4 x UInt32 + vmemStart + vmemSize)
//   listNode @ 64 (after top + liveObjects + _pad3 + liveBytes)
public const Z_PAGE_TOP_OFFSET: Int64 = 40
public const Z_PAGE_LIST_NODE_OFFSET: UInt64 = 64u64

// Atomic bump-pointer allocation on a heap/off-heap `CPointer<ZPage>` (zPage.inline.hpp:49-69)
// Backed by hardware `rt_mem.atomicLoadAcquireU64` + `rt_mem.atomicCasValU64`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageAllocObjectAtomic(pagePtr: CPointer<ZPage>, sizeBytes: UInt64, heapBase: UInt64): UInt64 {
    if (pagePtr.isNull()) {
        return 0u64
    }
    let base = CPointer<UInt8>(pagePtr)
    // Read immutable page geometry without whole-struct overwrite
    let alignShift = unsafe { CPointer<UInt32>(base + 20).read() }
    let vmemStart = unsafe { CPointer<UInt64>(base + 24).read() }
    let vmemSize = unsafe { CPointer<UInt64>(base + 32).read() }
    let align = 1u64 << (UInt64(alignShift) & 63u64)
    let aligned = zAlignUp(sizeBytes, align)
    if (aligned < sizeBytes) {
        return 0u64
    }
    let limit = vmemStart + vmemSize
    let topFieldPtr = CPointer<UInt64>(unsafe { base + Z_PAGE_TOP_OFFSET })
    var curTop = atomicLoadAcquireU64(topFieldPtr)
    while (true) {
        if (curTop > limit || aligned > limit - curTop) {
            return 0u64
        }
        let newTop = curTop + aligned
        let prev = atomicCasValU64(topFieldPtr, curTop, newTop)
        if (prev == curTop) {
            return curTop | heapBase
        }
        curTop = prev
    }
    return 0u64
}

// Scalar boundary for the native ZPage layout. The C++ caller supplies the
// already-resolved top field and immutable geometry, so no Cangjie ZPage
// struct is reinterpreted as the native C++ object.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageLiveAllocObjectAtomic(topPtr: CPointer<UInt64>, start: UInt64, end: UInt64,
    sizeBytes: UInt64, alignment: UInt64, heapBase: UInt64): UInt64 {
    if (topPtr.isNull() || alignment == 0u64) { return 0u64 }
    let aligned = zAlignUp(sizeBytes, alignment)
    if (aligned < sizeBytes) { return 0u64 }
    var curTop = zxLoadU64(topPtr)
    while (true) {
        if (curTop < start || curTop > end || aligned > end - curTop) { return 0u64 }
        let newTop = curTop + aligned
        let prev = zxCasU64(topPtr, curTop, newTop)
        if (prev == curTop) { return curTop | heapBase }
        curTop = prev
    }
    return 0u64
}

// =============================================================================
// ZLiveMap scalar boundary and TLAB bookkeeping
// =============================================================================

// `map` is the runtime's C++ ZLiveMap (Heap/z/zLiveMap.hpp), read as 64-bit words. The offsets are
// locked there by ZLiveMapLayoutProbe:
//   word 0: segment size (low 32 bits), segment shift (high 32 bits)
//   byte 8: seqnum (UInt32)
//   word 3: segment live bits
//   word 4: segment claim bits
const Z_LIVEMAP_SEGMENT_LIVE_WORD: Int64 = 3
const Z_LIVEMAP_SEGMENT_CLAIM_WORD: Int64 = 4

// Result bits of zLiveMapLiveSet.
public const Z_LIVEMAP_SET_MARKED: UInt64 = 1u64
public const Z_LIVEMAP_SET_INC_LIVE: UInt64 = 2u64

// Returns 1 if the object is marked, else 0. Not a Bool: cjc leaves the upper bits of a Bool return
// undefined, and C++ tests the whole byte, so a neighbour's mark bit would read as this object's.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zLiveMapLiveGet(map: CPointer<UInt64>, bitmap: CPointer<UInt64>, bitmapBits: UInt64,
    index: UInt64, generationSeq: UInt32): UInt64 {
    if (index >= bitmapBits || bitmap.isNull()) { return 0u64 }
    if (zxLoadU32(CPointer<UInt32>(unsafe { map + 1 })) != generationSeq) { return 0u64 }
    let segment = index >> ((zxLoadU64(map) >> 32u64) & 63u64)
    if (segment >= 64u64) { return 0u64 }
    let segmentWord = zxLoadU64(unsafe { map + Z_LIVEMAP_SEGMENT_LIVE_WORD })
    if (((segmentWord >> (segment & 63u64)) & 1u64) == 0u64) { return 0u64 }
    let word = zxLoadU64(unsafe { bitmap + Int64(index >> 6u64) })
    return (word >> (index & 63u64)) & 1u64
}

// First mark in a segment: the claim winner clears the segment's bits and publishes it as live, every
// other thread waits for that. Makes no calls, so zLiveMapLiveSet stays a leaf without a stack frame.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zLiveMapResetSegment(map: CPointer<UInt64>, bitmap: CPointer<UInt64>, bitmapBits: UInt64,
    segment: UInt64, segmentMask: UInt64): UInt64 {
    let livePtr = unsafe { map + Z_LIVEMAP_SEGMENT_LIVE_WORD }
    let claim = zxSetBits(unsafe { map + Z_LIVEMAP_SEGMENT_CLAIM_WORD }, segmentMask)
    if ((claim & segmentMask) != 0u64) {
        while ((zxLoadU64(livePtr) & segmentMask) == 0u64) { }
        return 0u64
    }
    let segmentSize = zxLoadU64(map) & 0xffffffffu64
    let first = segment * segmentSize
    let last = if (first + segmentSize < bitmapBits) { first + segmentSize } else { bitmapBits }
    var i = first >> 6u64
    let end = (last + 63u64) >> 6u64
    while (i < end) {
        zxStoreU64(unsafe { bitmap + Int64(i) }, 0u64)
        i = i + 1u64
    }
    return zxSetBits(livePtr, segmentMask)
}

// Marks the object at `index`. The caller has already run the first-mark reset (seqnum claim, live
// counters, segment bits, bitmap storage), so the page seqnum is current here. Returns
// Z_LIVEMAP_SET_* bits: the operands fit in registers and nothing is written through a pointer.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zLiveMapLiveSet(map: CPointer<UInt64>, bitmap: CPointer<UInt64>, bitmapBits: UInt64,
    index: UInt64, finalizable: Bool): UInt64 {
    if (index >= bitmapBits) { return 0u64 }
    let segment = index >> ((zxLoadU64(map) >> 32u64) & 63u64)
    if (segment >= 64u64) { return 0u64 }
    let segmentMask = 1u64 << (segment & 63u64)
    if ((zxLoadU64(unsafe { map + Z_LIVEMAP_SEGMENT_LIVE_WORD }) & segmentMask) == 0u64) {
        zLiveMapResetSegment(map, bitmap, bitmapBits, segment, segmentMask)
    }
    let liveMask = 1u64 << (index & 63u64)
    let mask = if (finalizable) { liveMask } else { liveMask | (liveMask << 1u64) }
    let old = zxSetBits(unsafe { bitmap + Int64(index >> 6u64) }, mask)
    if ((old & mask) == mask) { return 0u64 }
    return if ((old & liveMask) == 0u64) { Z_LIVEMAP_SET_MARKED | Z_LIVEMAP_SET_INC_LIVE } else { Z_LIVEMAP_SET_MARKED }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zLiveMapLiveInc(liveObjects: CPointer<UInt32>, liveBytes: CPointer<UInt64>,
    objects: UInt32, bytes: UInt64): UInt64 {
    if (!liveObjects.isNull()) { let _ = zxAddU32(liveObjects, objects) }
    if (!liveBytes.isNull()) { let _ = zxAddU64(liveBytes, bytes) }
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zThreadLocalAllocBufferLiveAllocate(topPtr: CPointer<UInt64>, end: UInt64,
    sizeBytes: UInt64): UInt64 {
    if (topPtr.isNull()) { return 0u64 }
    let top = zxLoadU64(topPtr)
    if (top > end || sizeBytes > end - top) { return 0u64 }
    let _ = zxStoreU64(topPtr, top + sizeBytes)
    return top
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zThreadLocalAllocBufferLiveUsed(top: UInt64, start: UInt64): UInt64 {
    return if (top >= start) { top - start } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zThreadLocalAllocBufferLiveInitialWaste(desired: UInt64, minimum: UInt64): UInt64 {
    let cap = if (desired > minimum) { desired } else { minimum }
    return (cap / 12u64) & (!7u64)
}

// =============================================================================
// ZPageList: ZGC-Aligned Intrusive Page List (`ZList<ZPage>` over `rt_mem.IntrusiveList`)
// Used by ZPageCache & relocation sets with zero heap allocation (zList.hpp:35-125).
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageInitListNode(pagePtr: CPointer<ZPage>): Unit {
    if (pagePtr.isNull()) {
        return
    }
    let nodePtr = CPointer<IntrusiveNode>(unsafe { CPointer<UInt8>(pagePtr) + Int64(Z_PAGE_LIST_NODE_OFFSET) })
    intrusiveNodeInit(nodePtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListInit(listPtr: CPointer<IntrusiveList>): Unit {
    if (!listPtr.isNull()) {
        intrusiveListInit(listPtr, Z_PAGE_LIST_NODE_OFFSET)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListSize(listPtr: CPointer<IntrusiveList>): UInt64 {
    if (listPtr.isNull()) { return 0u64 }
    return intrusiveListSize(listPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListIsEmpty(listPtr: CPointer<IntrusiveList>): Bool {
    if (listPtr.isNull()) { return true }
    return intrusiveListIsEmpty(listPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListInsertFirst(listPtr: CPointer<IntrusiveList>, pagePtr: CPointer<ZPage>): Bool {
    if (listPtr.isNull() || pagePtr.isNull()) { return false }
    return intrusiveListInsertFirst(listPtr, zPagePtrToU64(pagePtr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListInsertLast(listPtr: CPointer<IntrusiveList>, pagePtr: CPointer<ZPage>): Bool {
    if (listPtr.isNull() || pagePtr.isNull()) { return false }
    return intrusiveListInsertLast(listPtr, zPagePtrToU64(pagePtr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListRemove(listPtr: CPointer<IntrusiveList>, pagePtr: CPointer<ZPage>): Bool {
    if (listPtr.isNull() || pagePtr.isNull()) { return false }
    return intrusiveListRemove(listPtr, zPagePtrToU64(pagePtr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListPopFirst(listPtr: CPointer<IntrusiveList>): CPointer<ZPage> {
    if (listPtr.isNull()) { return CPointer<ZPage>() }
    return zU64ToPagePtr(intrusiveListPopFirst(listPtr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListPopLast(listPtr: CPointer<IntrusiveList>): CPointer<ZPage> {
    if (listPtr.isNull()) { return CPointer<ZPage>() }
    return zU64ToPagePtr(intrusiveListPopLast(listPtr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListFirst(listPtr: CPointer<IntrusiveList>): CPointer<ZPage> {
    if (listPtr.isNull()) { return CPointer<ZPage>() }
    return zU64ToPagePtr(intrusiveListFirst(listPtr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListNext(listPtr: CPointer<IntrusiveList>, pagePtr: CPointer<ZPage>): CPointer<ZPage> {
    if (listPtr.isNull() || pagePtr.isNull()) { return CPointer<ZPage>() }
    return zU64ToPagePtr(intrusiveListNext(listPtr, zPagePtrToU64(pagePtr)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageListVerify(listPtr: CPointer<IntrusiveList>): Bool {
    if (listPtr.isNull()) { return false }
    return intrusiveListVerify(listPtr)
}

// =============================================================================
// TLAB Bump-Pointer Allocator + 8 KiB Progressive Zeroing
// (zThreadLocalAllocBuffer.hpp:130-207, zThreadLocalAllocBuffer.cpp:123-310)
// =============================================================================

public const Z_TLAB_ZEROING_STEP: UInt64 = 8u64 * 1024u64 // 8 KiB (zThreadLocalAllocBuffer.hpp:174)
public const Z_TLAB_MIN_SIZE: UInt64 = 2u64 * 1024u64     // 2 KiB (zThreadLocalAllocBuffer.hpp:196)
public const Z_TLAB_REFILL_WASTE_INCREMENT: UInt64 = 4u64 * 8u64 // 32 B (zThreadLocalAllocBuffer.cpp:295)

// Compiler-visible inline TLAB ABI (zThreadLocalAllocBuffer.hpp:185-190, .cpp:123-125)
//   offset  0: top
//   offset  8: end      (cleared frontier; fast path checks top + size <= end)
//   offset 16: start
//   offset 24: hardEnd  (real allocation end; [end, hardEnd) is uncleared when precleared=true)
@C
public struct ZTLABBounds {
    public var top: UInt64 = 0u64
    public var end: UInt64 = 0u64
    public var start: UInt64 = 0u64
    public var hardEnd: UInt64 = 0u64
}

@C
public struct ZTLABStatistics {
    public var allocatedSize: UInt64 = 0u64
    public var refillWaste: UInt64 = 0u64
    public var gcWaste: UInt64 = 0u64
    public var refills: UInt64 = 0u64
    public var slowAllocations: UInt64 = 0u64
    public var allocatingThreads: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func used(): UInt64 {
        return allocatedSize - refillWaste - gcWaste
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func accumulate(other: ZTLABStatistics): Unit {
        allocatedSize = allocatedSize + other.allocatedSize
        refillWaste = refillWaste + other.refillWaste
        gcWaste = gcWaste + other.gcWaste
        refills = refills + other.refills
        slowAllocations = slowAllocations + other.slowAllocations
        allocatingThreads = allocatingThreads + other.allocatingThreads
    }
}

@C
public struct ZAllocBuffer {
    // MUST stay at offset 0 for compiler inline TLAB fast path (zThreadLocalAllocBuffer.cpp:123)
    public var bounds: ZTLABBounds = ZTLABBounds()
    public var precleared: UInt8 = 0u8
    public var initialized: UInt8 = 0u8
    public var initialSliceBytes: UInt16 = 0u16
    public var _pad: UInt32 = 0u32
    public var desiredTLABSize: UInt64 = Z_TLAB_MIN_SIZE
    public var refillWasteLimit: UInt64 = 0u64
    public var zeroedBytesTotal: UInt64 = 0u64
    public var stats: ZTLABStatistics = ZTLABStatistics()

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(): ZAllocBuffer {
        var b = ZAllocBuffer()
        b.initialized = 1u8
        b.desiredTLABSize = Z_TLAB_MIN_SIZE
        b.refillWasteLimit = b.initialRefillWasteLimit()
        return b
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func tlabSize(): UInt64 {
        return bounds.hardEnd - bounds.start
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func tlabFree(): UInt64 {
        return bounds.hardEnd - bounds.top
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func tlabReadySize(): UInt64 {
        return bounds.end - bounds.start
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func tlabUsed(): UInt64 {
        return bounds.top - bounds.start
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isPrecleared(): Bool {
        return precleared != 0u8
    }

    // HotSpot threadLocalAllocBuffer.cpp:62-68, Cangjie zThreadLocalAllocBuffer.cpp:285-290
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func initialRefillWasteLimit(): UInt64 {
        let cap = if (desiredTLABSize > Z_TLAB_MIN_SIZE) { desiredTLABSize } else { Z_TLAB_MIN_SIZE }
        return zAlignDown(cap / 12u64, 8u64)
    }

    // zThreadLocalAllocBuffer.cpp:157-170
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func fill(startAddr: UInt64, totalSize: UInt64, readySize: UInt64, isPreclearedSlice: Bool): Bool {
        if (readySize > totalSize || startAddr + totalSize < startAddr) {
            return false
        }
        if (!isPreclearedSlice && readySize != totalSize) {
            return false
        }
        initialSliceBytes = 0u16
        precleared = if (isPreclearedSlice) { 1u8 } else { 0u8 }
        bounds.start = startAddr
        bounds.top = startAddr
        bounds.end = startAddr + readySize
        bounds.hardEnd = startAddr + totalSize
        stats.allocatedSize = stats.allocatedSize + totalSize
        stats.refills = stats.refills + 1u64
        refillWasteLimit = initialRefillWasteLimit()
        return true
    }

    // Install a precleared TLAB with initial 8 KiB step zeroed immediately.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func fillProgressive(startAddr: UInt64, totalSize: UInt64): Bool {
        let initialReady = if (totalSize <= Z_TLAB_ZEROING_STEP + (Z_TLAB_ZEROING_STEP >> 1u64)) {
            totalSize
        } else {
            Z_TLAB_ZEROING_STEP
        }
        rawMemZero(startAddr, initialReady)
        zeroedBytesTotal = zeroedBytesTotal + initialReady
        return fill(startAddr, totalSize, initialReady, true)
    }

    // Pure bump-pointer fast path (zThreadLocalAllocBuffer.cpp:200-206)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func allocateFast(sizeBytes: UInt64): UInt64 {
        let avail = bounds.end - bounds.top
        if (sizeBytes > avail) {
            return 0u64
        }
        let aligned = zAlignUp(sizeBytes, 8u64)
        if (aligned < sizeBytes || aligned > avail) {
            return 0u64
        }
        let res = bounds.top
        bounds.top = res + aligned
        return res
    }

    // 8 KiB progressive zeroing extension (zThreadLocalAllocBuffer.cpp:175-185)
    // Clears [end, newEnd) in 8 KiB chunks (folding any trailing tail < 12 KiB
    // so we never leave a short final step).
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func extendProgressiveZero(sizeBytes: UInt64): Bool {
        if (precleared == 0u8 || sizeBytes > tlabFree()) {
            return false
        }
        let spare = tlabFree() - sizeBytes
        let ahead = if (spare < Z_TLAB_ZEROING_STEP + (Z_TLAB_ZEROING_STEP >> 1u64)) {
            spare
        } else {
            Z_TLAB_ZEROING_STEP
        }
        let newEnd = bounds.top + sizeBytes + ahead
        if (newEnd <= bounds.end) {
            return true
        }
        let delta = newEnd - bounds.end
        rawMemZero(bounds.end, delta)
        zeroedBytesTotal = zeroedBytesTotal + delta
        bounds.end = newEnd
        return true
    }

    // Combined TLAB allocation: fast bump -> 8 KiB progressive zero -> 0 (needs page refill)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func allocate(sizeBytes: UInt64): UInt64 {
        let freeBytes = tlabFree()
        if (sizeBytes > freeBytes) {
            return 0u64
        }
        let aligned = zAlignUp(sizeBytes, 8u64)
        if (aligned < sizeBytes || aligned > freeBytes) {
            return 0u64
        }
        let fast = allocateFast(aligned)
        if (fast != 0u64) {
            return fast
        }
        if (precleared != 0u8) {
            if (extendProgressiveZero(aligned)) {
                return allocateFast(aligned)
            }
        }
        return 0u64
    }

    // zThreadLocalAllocBuffer.cpp:187-193: hand remaining tail to next carrier buffer
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func passTail(next: CPointer<ZAllocBuffer>): Bool {
        if (next.isNull() || bounds.start == 0u64) {
            return false
        }
        let remTotal = tlabFree()
        let remReady = bounds.end - bounds.top
        let isPre = precleared != 0u8
        var dst = unsafe { next.read() }
        let ok = dst.fill(bounds.top, remTotal, remReady, isPre)
        unsafe { next.write(dst) }
        if (!ok) {
            return false
        }
        bounds.top = bounds.hardEnd
        bounds.end = bounds.hardEnd
        return true
    }

    // zThreadLocalAllocBuffer.cpp:220-237: retire slice and return unused waste bytes
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func retire(isGcWaste: Bool): UInt64 {
        if (bounds.start == 0u64) {
            return 0u64
        }
        var waste: UInt64 = 0u64
        if (bounds.top < bounds.hardEnd) {
            waste = bounds.hardEnd - bounds.top
            if (isGcWaste) {
                stats.gcWaste = stats.gcWaste + waste
            } else {
                stats.refillWaste = stats.refillWaste + waste
            }
        }
        bounds = ZTLABBounds()
        return waste
    }

    // zThreadLocalAllocBuffer.cpp:299-304
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func recordSlowAllocation(): Unit {
        refillWasteLimit = refillWasteLimit + Z_TLAB_REFILL_WASTE_INCREMENT
        stats.slowAllocations = stats.slowAllocations + 1u64
    }
}

// ============================================================================
// Mark prefetch ring
// ============================================================================

// The mark bit of a freshly discovered object is nearly always a cache miss. A mark worker parks the
// object here, prefetches its bitmap word and header, and marks the object parked 16 discoveries ago.
// The ring is worker-local and is C++ MarkLiveCache storage; zMarkCache.hpp locks its size:
//   word 0: byte-free cursor, a word index into the slots (0, 2, .. 30)
//   word 1: page of the object returned last
//   words 2..33: 16 slots of (object address, page); address 0 is an empty slot
const Z_MARK_RING_SLOTS: Int64 = 2
const Z_MARK_RING_CURSOR_MASK: UInt64 = 31u64

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxPrefetch(address: UInt64): UInt64 {
    unsafe { asm!("prefetcht0 [{ptr}]", ptr = in("reg") address, options(nostack)) }
    return address
}

@When[arch != "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxPrefetch(address: UInt64): UInt64 {
    return address
}

// Parks `address` and returns the oldest parked object (0 while the ring fills up); word 1 holds its page.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkPrefetchRingSwap(ring: CPointer<UInt64>, address: UInt64, page: UInt64, bitmapWord: UInt64): UInt64 {
    let _ = zxPrefetch(bitmapWord)
    let _ = zxPrefetch(address)
    unsafe {
        let cursor = ring.read(0) & Z_MARK_RING_CURSOR_MASK
        let slot = ring + (Z_MARK_RING_SLOTS + Int64(cursor))
        let oldest = slot.read(0)
        ring.write(1, slot.read(1))
        slot.write(0, address)
        slot.write(1, page)
        ring.write(0, (cursor + 2u64) & Z_MARK_RING_CURSOR_MASK)
        return oldest
    }
}

// Removes and returns the oldest parked object, 0 when the ring is empty; word 1 holds its page.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkPrefetchRingTake(ring: CPointer<UInt64>): UInt64 {
    unsafe {
        var cursor = ring.read(0) & Z_MARK_RING_CURSOR_MASK
        var left = 16u64
        while (left != 0u64) {
            let slot = ring + (Z_MARK_RING_SLOTS + Int64(cursor))
            let address = slot.read(0)
            cursor = (cursor + 2u64) & Z_MARK_RING_CURSOR_MASK
            if (address != 0u64) {
                ring.write(1, slot.read(1))
                slot.write(0, 0u64)
                ring.write(0, cursor)
                return address
            }
            left = left - 1u64
        }
    }
    return 0u64
}
