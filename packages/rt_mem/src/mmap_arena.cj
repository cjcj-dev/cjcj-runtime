// Layer 1a (`rt_mem`) — Zero-Libc Off-Heap `MmapBumpArena` & `MmapSlabAllocator`
//
// Replaces `Common/PageAllocator.h` (`std::mutex allocLock` + `StdContainerAllocator` +
// `std::list`) and C++ `new`/`delete` for internal runtime metadata (`ZPage`, `Mutator`,
// `CJThread`, `IntrusiveList` nodes) using direct `rt_sys.vmemCommitAnon` / `vmemRelease`
// and 4-byte `FutexMutex`.
//
// Field-Level Access Invariant:
//   - `MmapBumpArena` reads immutable `baseAddr` (`+0`) and `capacity` (`+8`) via field
//     pointers and mutates `cursor` (`+16`) strictly via atomic CAS (never whole-struct
//     `arenaPtr.read()`).
//   - `MmapSlabAllocator` reads `slotStride` (`+36`) and mutates `mappedPages` (`+40`)
//     strictly via 4-byte field pointers — NEVER whole-struct `slabPtr.read()/write()`,
//     which would clobber concurrent `lock.state = FUTEX_MUTEX_CONTENDED (2)` transitions!

package rt_mem

import rt_sys.*

// =============================================================================
// 1. Thread-Safe Lock-Free `MmapBumpArena`
// =============================================================================

@C
public struct MmapBumpArena {
    public var baseAddr: UInt64 = 0u64  // +0
    public var capacity: UInt64 = 0u64  // +8
    public var cursor: UInt64 = 0u64    // +16
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func mmapBumpArenaInit(arenaPtr: CPointer<MmapBumpArena>, capacityBytes: UInt64): Bool {
    if (capacityBytes == 0u64 || capacityBytes > (0xFFFF_FFFF_FFFF_FFFFu64 - (SYS_DEFAULT_PAGE_SIZE - 1u64))) {
        return false
    }
    let alignedCap = RawAddr.make(capacityBytes).alignUp(SYS_DEFAULT_PAGE_SIZE).raw
    if (alignedCap == 0u64) {
        return false
    }
    let mem = vmemCommitAnon(alignedCap)
    if (mem == 0u64) {
        return false
    }
    let arenaAddr = UInt64(arenaPtr.toUIntNative())
    rawWriteU64(arenaAddr + 0u64, mem)
    rawWriteU64(arenaAddr + 8u64, alignedCap)
    atomicStoreReleaseU64(RawAddr.make(arenaAddr + 16u64).toU64Ptr(), 0u64)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func mmapBumpArenaDestroy(arenaPtr: CPointer<MmapBumpArena>): Unit {
    let arenaAddr = UInt64(arenaPtr.toUIntNative())
    let base = rawReadU64(arenaAddr + 0u64)
    let cap = rawReadU64(arenaAddr + 8u64)
    if (base != 0u64 && cap != 0u64) {
        if (!vmemRelease(base, cap)) {
            return
        }
    }
    rawWriteU64(arenaAddr + 0u64, 0u64)
    rawWriteU64(arenaAddr + 8u64, 0u64)
    atomicStoreReleaseU64(RawAddr.make(arenaAddr + 16u64).toU64Ptr(), 0u64)
}

// Lock-free CAS bump allocation with power-of-two alignment & pre-addition wraparound guards
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func mmapBumpArenaAlloc(
    arenaPtr: CPointer<MmapBumpArena>,
    sizeBytes: UInt64,
    alignBytes: UInt64
): UInt64 {
    if (sizeBytes == 0u64) {
        return 0u64
    }
    let arenaAddr = UInt64(arenaPtr.toUIntNative())
    let base = rawReadU64(arenaAddr + 0u64)
    let cap = rawReadU64(arenaAddr + 8u64)
    if (base == 0u64 || sizeBytes > cap) {
        return 0u64
    }
    let align = if (alignBytes < 8u64) { 8u64 } else { alignBytes }
    // Require power-of-two alignment
    if ((align & (align - 1u64)) != 0u64) {
        return 0u64
    }
    let mask = align - 1u64
    let cursorPtr = RawAddr.make(arenaAddr + 16u64).toU64Ptr()
    while (true) {
        let cur = atomicLoadU64(cursorPtr, MEMORY_ORDER_RELAXED)
        if (cur > cap || base > (0xFFFF_FFFF_FFFF_FFFFu64 - cur)) {
            return 0u64
        }
        let rawPos = base + cur
        if (rawPos > (0xFFFF_FFFF_FFFF_FFFFu64 - mask)) {
            return 0u64
        }
        let absAligned = (rawPos + mask) & (!mask)
        let usedAfterAlign = absAligned - base
        if (usedAfterAlign > cap || sizeBytes > (cap - usedAfterAlign)) {
            return 0u64
        }
        let nextCursor = usedAfterAlign + sizeBytes
        if (atomicCasBoolU64(cursorPtr, cur, nextCursor)) {
            return absAligned
        }
        cpuPause()
    }
    return 0u64
}

// =============================================================================
// 2. Fixed-Slot `MmapSlabAllocator` (Replaces `Common/PageAllocator.h`)
// =============================================================================

// `MmapSlabPageHeader` exact field offsets (32 bytes total):
//   +0..+15 : `node: IntrusiveNode`
//   +16..+23: `freeHead: UInt64`
//   +24..+25: `freeCount: UInt16`
//   +26..+27: `totalSlots: UInt16`
//   +28..+31: `_pad: UInt32`
@C
public struct MmapSlabPageHeader {
    public var node: IntrusiveNode = IntrusiveNode()
    public var freeHead: UInt64 = 0u64
    public var freeCount: UInt16 = 0u16
    public var totalSlots: UInt16 = 0u16
    public var _pad: UInt32 = 0u32
}

// `MmapSlabAllocator` exact field offsets (80 bytes total):
//   +0..+31 : `nonFullPages: IntrusiveList` (32 B)
//   +32..+35: `lock: FutexMutex` (4 B)
//   +36..+39: `slotStride: UInt32` (4 B)
//   +40..+43: `mappedPages: UInt32` (4 B)
//   +44..+47: `_pad: UInt32` (4 B)
//   +48..+79: `fullPages: IntrusiveList` (32 B)
@C
public struct MmapSlabAllocator {
    public var nonFullPages: IntrusiveList = IntrusiveList()
    public var lock: FutexMutex = FutexMutex()
    public var slotStride: UInt32 = 0u32
    public var mappedPages: UInt32 = 0u32
    public var _pad: UInt32 = 0u32
    public var fullPages: IntrusiveList = IntrusiveList()
}

const SLAB_OFF_LOCK: UInt64 = 32u64
const SLAB_OFF_STRIDE: UInt64 = 36u64
const SLAB_OFF_MAPPED_PAGES: UInt64 = 40u64
const SLAB_OFF_FULL_PAGES: UInt64 = 48u64

const PAGE_HDR_OFF_FREE_HEAD: UInt64 = 16u64
const PAGE_HDR_OFF_COUNTS_PACKED: UInt64 = 24u64 // low 16b = freeCount, high 16b = totalSlots

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func packPageCounts(freeCount: UInt16, totalSlots: UInt16): UInt32 {
    return UInt32(freeCount) | (UInt32(totalSlots) << 16u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func unpackFreeCount(packed: UInt32): UInt16 {
    return UInt16(packed & 0xFFFFu32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func unpackTotalSlots(packed: UInt32): UInt16 {
    return UInt16(packed >> 16u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func mmapSlabInit(slabPtr: CPointer<MmapSlabAllocator>, slotSize: UInt32): Bool {
    if (slotSize == 0u32 || UInt64(slotSize) > (SYS_DEFAULT_PAGE_SIZE - 32u64)) {
        return false
    }
    let stride = RawAddr.make(UInt64(slotSize)).alignUp(8u64).raw
    if (stride == 0u64 || stride > (SYS_DEFAULT_PAGE_SIZE - 32u64)) {
        return false
    }
    let slabAddr = UInt64(slabPtr.toUIntNative())
    intrusiveListInit(CPointer<IntrusiveList>(slabPtr), 0u64)
    intrusiveListInit(slabFullListPtr(slabPtr), 0u64)
    futexMutexInit(CPointer<FutexMutex>(RawAddr.make(slabAddr + SLAB_OFF_LOCK).toBytePtr()))
    rawWriteU32(slabAddr + SLAB_OFF_STRIDE, UInt32(stride))
    rawWriteU32(slabAddr + SLAB_OFF_MAPPED_PAGES, 0u32)
    rawWriteU32(slabAddr + 44u64, 0u32)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func slabLockPtr(slabPtr: CPointer<MmapSlabAllocator>): CPointer<FutexMutex> {
    let slabAddr = UInt64(slabPtr.toUIntNative())
    return CPointer<FutexMutex>(RawAddr.make(slabAddr + SLAB_OFF_LOCK).toBytePtr())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func slabFullListPtr(slabPtr: CPointer<MmapSlabAllocator>): CPointer<IntrusiveList> {
    let slabAddr = UInt64(slabPtr.toUIntNative())
    return CPointer<IntrusiveList>(RawAddr.make(slabAddr + SLAB_OFF_FULL_PAGES).toBytePtr())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func mmapSlabMappedPages(slabPtr: CPointer<MmapSlabAllocator>): UInt32 {
    let slabAddr = UInt64(slabPtr.toUIntNative())
    return atomicLoadAcquireU32(RawAddr.make(slabAddr + SLAB_OFF_MAPPED_PAGES).toU32Ptr())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func mmapSlabAlloc(slabPtr: CPointer<MmapSlabAllocator>): UInt64 {
    let slabAddr = UInt64(slabPtr.toUIntNative())
    let stride = UInt64(rawReadU32(slabAddr + SLAB_OFF_STRIDE))
    if (stride == 0u64) {
        return 0u64
    }
    let mtx = slabLockPtr(slabPtr)
    futexMutexLock(mtx)

    let listPtr = CPointer<IntrusiveList>(slabPtr)
    var pageAddr = intrusiveListFirst(listPtr)
    if (pageAddr == 0u64) {
        let curPages = rawReadU32(slabAddr + SLAB_OFF_MAPPED_PAGES)
        if (curPages == 0xFFFF_FFFFu32) {
            futexMutexUnlock(mtx)
            return 0u64
        }
        pageAddr = vmemCommitAnon(SYS_DEFAULT_PAGE_SIZE)
        if (pageAddr == 0u64) {
            futexMutexUnlock(mtx)
            return 0u64
        }
        let headerBytes: UInt64 = 32u64
        var total: UInt16 = 0u16
        var remBytes: UInt64 = SYS_DEFAULT_PAGE_SIZE - headerBytes
        while (remBytes >= stride) {
            remBytes = remBytes - stride
            total = total + 1u16
        }

        intrusiveNodeInit(CPointer<IntrusiveNode>(RawAddr.make(pageAddr).toBytePtr()))
        rawWriteU64(pageAddr + PAGE_HDR_OFF_FREE_HEAD, pageAddr + headerBytes)
        rawWriteU32(pageAddr + PAGE_HDR_OFF_COUNTS_PACKED, packPageCounts(total, total))
        rawWriteU32(pageAddr + 28u64, 0u32)

        var idx: UInt16 = 0u16
        while (idx < total) {
            let slotAddr = pageAddr + headerBytes + UInt64(idx) * stride
            let nextAddr = if (idx + 1u16 < total) { slotAddr + stride } else { 0u64 }
            rawWriteU64(slotAddr, nextAddr)
            idx = idx + 1u16
        }

        let _ = intrusiveListInsertFirst(listPtr, pageAddr)
        // Update ONLY `mappedPages` (+40) — NEVER touch `lock` (+32)!
        atomicStoreReleaseU32(RawAddr.make(slabAddr + SLAB_OFF_MAPPED_PAGES).toU32Ptr(), curPages + 1u32)
    }

    let slot = rawReadU64(pageAddr + PAGE_HDR_OFF_FREE_HEAD)
    let nextFree = rawReadU64(slot)
    rawWriteU64(pageAddr + PAGE_HDR_OFF_FREE_HEAD, nextFree)

    let packed = rawReadU32(pageAddr + PAGE_HDR_OFF_COUNTS_PACKED)
    let newFreeCount = unpackFreeCount(packed) - 1u16
    let totalSlots = unpackTotalSlots(packed)
    rawWriteU32(pageAddr + PAGE_HDR_OFF_COUNTS_PACKED, packPageCounts(newFreeCount, totalSlots))

    if (newFreeCount == 0u16) {
        let _ = intrusiveListRemove(listPtr, pageAddr)
        let _ = intrusiveListInsertFirst(slabFullListPtr(slabPtr), pageAddr)
    }

    futexMutexUnlock(mtx)
    rawMemZero(slot, stride)
    return slot
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func mmapSlabFree(slabPtr: CPointer<MmapSlabAllocator>, slotAddr: UInt64): Unit {
    if (slotAddr == 0u64) {
        return
    }
    let slabAddr = UInt64(slabPtr.toUIntNative())
    let pageAddr = RawAddr.make(slotAddr).alignDown(SYS_DEFAULT_PAGE_SIZE).raw
    let mtx = slabLockPtr(slabPtr)
    futexMutexLock(mtx)

    let listPtr = CPointer<IntrusiveList>(slabPtr)
    let packed = rawReadU32(pageAddr + PAGE_HDR_OFF_COUNTS_PACKED)
    let oldFreeCount = unpackFreeCount(packed)
    let totalSlots = unpackTotalSlots(packed)
    let wasFull = oldFreeCount == 0u16

    let oldHead = rawReadU64(pageAddr + PAGE_HDR_OFF_FREE_HEAD)
    rawWriteU64(slotAddr, oldHead)
    rawWriteU64(pageAddr + PAGE_HDR_OFF_FREE_HEAD, slotAddr)

    let newFreeCount = oldFreeCount + 1u16
    rawWriteU32(pageAddr + PAGE_HDR_OFF_COUNTS_PACKED, packPageCounts(newFreeCount, totalSlots))

    if (wasFull) {
        let _ = intrusiveListRemove(slabFullListPtr(slabPtr), pageAddr)
        let _ = intrusiveListInsertFirst(listPtr, pageAddr)
    }
    if (newFreeCount == totalSlots) {
        let _ = intrusiveListRemove(listPtr, pageAddr)
        if (vmemRelease(pageAddr, SYS_DEFAULT_PAGE_SIZE)) {
            // Update ONLY `mappedPages` (+40) — NEVER touch `lock` (+32)!
            let curPages = rawReadU32(slabAddr + SLAB_OFF_MAPPED_PAGES)
            if (curPages > 0u32) {
                atomicStoreReleaseU32(RawAddr.make(slabAddr + SLAB_OFF_MAPPED_PAGES).toU32Ptr(), curPages - 1u32)
            }
        } else {
            let _ = intrusiveListInsertFirst(listPtr, pageAddr)
        }
    }
    futexMutexUnlock(mtx)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func mmapSlabDestroy(slabPtr: CPointer<MmapSlabAllocator>): Unit {
    let slabAddr = UInt64(slabPtr.toUIntNative())
    let mtx = slabLockPtr(slabPtr)
    futexMutexLock(mtx)
    var kept: UInt32 = 0u32
    let listPtr = CPointer<IntrusiveList>(slabPtr)
    var cur = intrusiveListFirst(listPtr)
    while (cur != 0u64) {
        let nxt = intrusiveListNext(listPtr, cur)
        let _ = intrusiveListRemove(listPtr, cur)
        if (!vmemRelease(cur, SYS_DEFAULT_PAGE_SIZE)) {
            let _ = intrusiveListInsertFirst(listPtr, cur)
            if (kept < 0xFFFF_FFFFu32) { kept = kept + 1u32 }
        }
        cur = nxt
    }
    let fullPtr = slabFullListPtr(slabPtr)
    cur = intrusiveListFirst(fullPtr)
    while (cur != 0u64) {
        let nxt = intrusiveListNext(fullPtr, cur)
        let _ = intrusiveListRemove(fullPtr, cur)
        if (!vmemRelease(cur, SYS_DEFAULT_PAGE_SIZE)) {
            let _ = intrusiveListInsertFirst(fullPtr, cur)
            if (kept < 0xFFFF_FFFFu32) { kept = kept + 1u32 }
        }
        cur = nxt
    }
    atomicStoreReleaseU32(RawAddr.make(slabAddr + SLAB_OFF_MAPPED_PAGES).toU32Ptr(), kept)
    futexMutexUnlock(mtx)
}
