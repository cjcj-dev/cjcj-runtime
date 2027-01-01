// rt_zgc_cycle - ZPageAllocator: page allocation, coalescing LRU cache, uncommit.
//
// HotSpot anchors (jdk/src/hotspot/share/gc/z):
//   ZPageAllocator::alloc_page        zPageAllocator.cpp:1401
//   ZPageAllocator::free_page         zPageAllocator.cpp:2253
//   ZPartition::uncommit_physical     zPageAllocator.cpp:826
//   ZMappedCache::insert (coalesce)   zMappedCache.cpp:560
//   ZMappedCache::remove_contiguous   zMappedCache.cpp:621
//   ZUncommitter::uncommit            zUncommitter.cpp:358
//
// Free memory lives in two extent sets: the committed cache (LRU order, most recent first)
// and uncommitted virtual ranges. Both coalesce with their address neighbours through a
// granule map holding the owning descriptor at each extent's first and last granule.

package rt_zgc_cycle

import rt_sys.{vmemCommitReserved, vmemDiscardPages, vmemGuardPages}
@When[os == "macOS" || os == "iOS"]
import rt_sys.vmemUncommitReserved
import rt_mem.{
    rawMemSet, intrusiveListFirst, intrusiveListLast, intrusiveListNext, atomicLoadU64, atomicStoreU64, atomicFetchAddU64,
    atomicFetchSubU64, MEMORY_ORDER_ACQUIRE, MEMORY_ORDER_RELEASE
}
import rt_zgc.{
    ZPage, ZOffset, zU64ToPagePtr, zU64ToU64Ptr, zPageInitListNode, zPageListInsertFirst, zPageListRemove,
    zPageListSize, Z_PAGE_TYPE_SMALL, Z_PAGE_TYPE_MEDIUM, Z_PAGE_TYPE_LARGE, Z_PAGE_SIZE_SMALL,
    Z_OBJECT_SIZE_LIMIT_SMALL, Z_GRANULE_SIZE,
    Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT
}

public const Z_CYCLE_PAGE_SIZE_MEDIUM: UInt64 = 32u64 * 1024u64 * 1024u64
public const Z_CYCLE_OBJECT_LIMIT_MEDIUM: UInt64 = Z_CYCLE_PAGE_SIZE_MEDIUM >> 3u64 // 4 MiB

// --- descriptor pool (caller holds ZH_ALLOC_LOCK) ----------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zDescAlloc(h: UInt64): UInt64 {
    let head = zLd(h + ZH_DESC_FREE)
    if (head != 0u64) {
        zSt(h + ZH_DESC_FREE, zLd(head + ZP_FREE_NEXT))
        zZero(head, Z_DESC_BYTES)
        return head
    }
    let top = zLd(h + ZH_DESC_TOP)
    if (top >= zLd(h + ZH_DESC_MAX)) {
        return 0u64
    }
    zSt(h + ZH_DESC_TOP, top + 1u64)
    return zLd(h + ZH_DESC_POOL) + top * Z_DESC_BYTES
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zDescFree(h: UInt64, d: UInt64): Unit {
    zSt(d + ZP_FREE_NEXT, zLd(h + ZH_DESC_FREE))
    zSt(h + ZH_DESC_FREE, d)
}

// --- segregated size-class extent freelists (caller holds ZH_ALLOC_LOCK) -----
//
// HotSpot anchor: ZMappedCache::remove_contiguous (zMappedCache.cpp:621) uses
// segregated size-class lists for O(1) fit lookup instead of a linear list scan.
//
// Each free extent descriptor (128B, disjoint from live ZPages) stays linked in:
//   1. ZH_CACHE_LIST / ZH_VMEM_LIST via ZPage.listNode (@64..80) for exact LRU
//      uncommit order and extent count.
//   2. One of 32 segregated size-class doubly-linked lists via ZP_EXT_BIN_*
//      (@80..104), indexed by a 64-bit non-empty bitmask in h (@1472..2048).
// Bins 0..7 are exact granule counts 1..8; bins 8..31 are power-of-2 ranges
// [9,15], [16,31], [32,63], ... up to >= 2^26 granules.

const ZP_EXT_BIN_NEXT: UInt64 = 80u64
const ZP_EXT_BIN_PREV: UInt64 = 88u64
const ZP_EXT_BIN_CLASS: UInt64 = 96u64

@When[arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLog2Floor(value: UInt64): UInt64 {
    var out = 0u64
    unsafe { asm("bsr {out}, {value}", out = out("reg") out, value = in("reg") value, options(nostack, nomem, pure)) }
    return out
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLog2Floor(value: UInt64): UInt64 {
    var out = 0u64
    unsafe { asm("clz {out}, {value}", out = out("reg") out, value = in("reg") value, options(nostack, nomem, pure)) }
    return 63u64 - out
}

@When[arch != "x86_64" && arch != "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zxLog2Floor(value: UInt64): UInt64 {
    var v = value
    var r = 0u64
    if ((v >> 32u64) != 0u64) { v = v >> 32u64; r += 32u64 }
    if ((v >> 16u64) != 0u64) { v = v >> 16u64; r += 16u64 }
    if ((v >> 8u64) != 0u64) { v = v >> 8u64; r += 8u64 }
    if ((v >> 4u64) != 0u64) { v = v >> 4u64; r += 4u64 }
    if ((v >> 2u64) != 0u64) { v = v >> 2u64; r += 2u64 }
    if ((v >> 1u64) != 0u64) { r += 1u64 }
    return r
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zExtentBinFor(granules: UInt64): UInt64 {
    if (granules <= 8u64) {
        return if (granules == 0u64) { 0u64 } else { granules - 1u64 }
    }
    let b = zxLog2Floor(granules) + 5u64
    return if (b < 31u64) { b } else { 31u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zExtentBinsFor(list: UInt64): UInt64 {
    return if (list == ZH_CACHE_LIST) { ZH_CACHE_BINS } else { ZH_VMEM_BINS }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zExtentBinPush(h: UInt64, list: UInt64, d: UInt64): Unit {
    let bins = h + zExtentBinsFor(list)
    let granules = zLd(d + ZP_SIZE) >> (zGranuleShift(h) & 63u64)
    let b = zExtentBinFor(granules)
    let headSlot = bins + 8u64 + (b << 3u64)
    let oldHead = zLd(headSlot)
    zSt(d + ZP_EXT_BIN_CLASS, b)
    zSt(d + ZP_EXT_BIN_PREV, 0u64)
    zSt(d + ZP_EXT_BIN_NEXT, oldHead)
    if (oldHead != 0u64) {
        zSt(oldHead + ZP_EXT_BIN_PREV, d)
    }
    zSt(headSlot, d)
    zSt(bins, zLd(bins) | (1u64 << (b & 63u64)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zExtentBinRemove(h: UInt64, list: UInt64, d: UInt64): Unit {
    let bins = h + zExtentBinsFor(list)
    let b = zLd(d + ZP_EXT_BIN_CLASS)
    let prev = zLd(d + ZP_EXT_BIN_PREV)
    let next = zLd(d + ZP_EXT_BIN_NEXT)
    if (prev != 0u64) {
        zSt(prev + ZP_EXT_BIN_NEXT, next)
    } else {
        zSt(bins + 8u64 + (b << 3u64), next)
        if (next == 0u64) {
            zSt(bins, zLd(bins) & !(1u64 << (b & 63u64)))
        }
    }
    if (next != 0u64) {
        zSt(next + ZP_EXT_BIN_PREV, prev)
    }
    zSt(d + ZP_EXT_BIN_PREV, 0u64)
    zSt(d + ZP_EXT_BIN_NEXT, 0u64)
}

// --- extent sets (caller holds ZH_ALLOC_LOCK) ---------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zExtentMapSet(h: UInt64, map: UInt64, d: UInt64, value: UInt64): Unit {
    let first = zLd(d + ZP_START) >> (zGranuleShift(h) & 63u64)
    let last = first + (zLd(d + ZP_SIZE) >> (zGranuleShift(h) & 63u64)) - 1u64
    let table = zLd(h + map)
    zSt(table + (first << 3u64), value)
    zSt(table + (last << 3u64), value)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zExtentUnlink(h: UInt64, list: UInt64, map: UInt64, d: UInt64): Unit {
    zExtentMapSet(h, map, d, 0u64)
    zExtentBinRemove(h, list, d)
    let _ = zPageListRemove(zListAt(h, list), zU64ToPagePtr(d))
    zDescFree(h, d)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zExtentInsert(h: UInt64, list: UInt64, map: UInt64, start: UInt64, size: UInt64): Unit {
    let table = zLd(h + map)
    var s = start
    var sz = size
    let index = start >> (zGranuleShift(h) & 63u64)
    if (index > 0u64) {
        let left = zLd(table + ((index - 1u64) << 3u64))
        if (left != 0u64) {
            s = zLd(left + ZP_START)
            sz = sz + zLd(left + ZP_SIZE)
            zExtentUnlink(h, list, map, left)
            zAdd(h + ZH_STAT_COALESCES, 1u64)
        }
    }
    let after = (start + size) >> (zGranuleShift(h) & 63u64)
    if (after < zLd(h + ZH_SLOTS)) {
        let right = zLd(table + (after << 3u64))
        if (right != 0u64) {
            sz = sz + zLd(right + ZP_SIZE)
            zExtentUnlink(h, list, map, right)
            zAdd(h + ZH_STAT_COALESCES, 1u64)
        }
    }
    let d = zDescAlloc(h)
    if (d == 0u64) {
        return // pool holds 4 descriptors per granule, more than pages + extents can need
    }
    zSt(d + ZP_START, s)
    zSt(d + ZP_SIZE, sz)
    zPageInitListNode(zU64ToPagePtr(d))
    zExtentMapSet(h, map, d, d)
    zExtentBinPush(h, list, d)
    let _ = zPageListInsertFirst(zListAt(h, list), zU64ToPagePtr(d))
}

// O(1) segregated best-class fit via bitmask + ctz, splitting larger extents.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zExtentRemove(h: UInt64, list: UInt64, map: UInt64, size: UInt64): UInt64 {
    if (size == 0u64) {
        return Z_NO_OFFSET
    }
    let bins = h + zExtentBinsFor(list)
    let mask = zLd(bins)
    if (mask == 0u64) {
        return Z_NO_OFFSET
    }
    let req = size >> (zGranuleShift(h) & 63u64)
    let b = zExtentBinFor(req)
    var best: UInt64 = 0u64
    // Exact bins (1..8 granules), bin 8 lower bound (9), and power-of-2 requests
    // (< 2^26 granules) are guaranteed to fit every extent in bin `b` and above.
    let exactFloor = req <= 9u64 || (b < 31u64 && (req & (req - 1u64)) == 0u64)
    if (exactFloor) {
        let candidates = mask & (0xFFFF_FFFF_FFFF_FFFFu64 << (b & 63u64))
        if (candidates == 0u64) {
            return Z_NO_OFFSET
        }
        let pick = zxCtz(candidates)
        best = zLd(bins + 8u64 + (pick << 3u64))
    } else {
        // Non-power-of-2 large request: check a bounded prefix (up to 4) of bin `b`,
        // then jump in O(1) to the smallest strictly larger non-empty bin via ctz.
        if ((mask & (1u64 << (b & 63u64))) != 0u64) {
            var cur = zLd(bins + 8u64 + (b << 3u64))
            var steps = 0u64
            while (cur != 0u64 && steps < 4u64) {
                if (zLd(cur + ZP_SIZE) >= size) {
                    best = cur
                    break
                }
                cur = zLd(cur + ZP_EXT_BIN_NEXT)
                steps += 1u64
            }
        }
        if (best == 0u64) {
            let higher = mask & (0xFFFF_FFFF_FFFF_FFFFu64 << ((b + 1u64) & 63u64))
            if (higher != 0u64) {
                let pick = zxCtz(higher)
                best = zLd(bins + 8u64 + (pick << 3u64))
            } else if ((mask & (1u64 << (b & 63u64))) != 0u64) {
                // No larger bin exists: finish scanning bin `b` so we never false-OOM.
                var cur = zLd(bins + 8u64 + (b << 3u64))
                while (cur != 0u64) {
                    if (zLd(cur + ZP_SIZE) >= size) {
                        best = cur
                        break
                    }
                    cur = zLd(cur + ZP_EXT_BIN_NEXT)
                }
            }
        }
    }
    if (best == 0u64) {
        return Z_NO_OFFSET
    }
    let start = zLd(best + ZP_START)
    let bestSize = zLd(best + ZP_SIZE)
    zExtentUnlink(h, list, map, best)
    if (bestSize > size) {
        zExtentInsert(h, list, map, start + size, bestSize - size)
        zAdd(h + ZH_STAT_SPLITS, 1u64)
    }
    return start
}

// Returns least-recently-used cached memory to the OS and makes it inaccessible.
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zUncommitPages(addr: UInt64, sizeBytes: UInt64): Bool {
    // On Windows, `vmemDiscardPages` calls `VirtualFree(MEM_DECOMMIT)`, which both
    // releases physical backing and transitions the range to `MEM_RESERVE` (no access).
    // Calling `VirtualProtect(PAGE_NOACCESS)` on decommitted pages fails with error 487.
    return vmemDiscardPages(addr, sizeBytes)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zUncommitPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return vmemUncommitReserved(addr, sizeBytes)
}

@When[os != "Windows" && os != "macOS" && os != "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zUncommitPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return vmemDiscardPages(addr, sizeBytes) && vmemGuardPages(addr, sizeBytes)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zUncommitLocked(h: UInt64, bytes: UInt64): UInt64 {
    var done: UInt64 = 0u64
    while (done < bytes) {
        let d = intrusiveListLast(zListAt(h, ZH_CACHE_LIST))
        if (d == 0u64) {
            break
        }
        let start = zLd(d + ZP_START)
        let size = zLd(d + ZP_SIZE)
        let rem = bytes - done
        let want = if (rem > !0u64 - (Z_GRANULE_SIZE - 1u64)) { size } else { zAlign(rem, Z_GRANULE_SIZE) }
        let take = if (want < size) { want } else { size }
        let from = start + (size - take)
        let addr = zAddressOf(h, from)
        if (!zUncommitPages(addr, take)) {
            break
        }
        zExtentUnlink(h, ZH_CACHE_LIST, ZH_CACHE_MAP, d)
        if (take < size) {
            zExtentInsert(h, ZH_CACHE_LIST, ZH_CACHE_MAP, start, size - take)
        }
        zExtentInsert(h, ZH_VMEM_LIST, ZH_VMEM_MAP, from, take)
        zSub(h + ZH_CACHED, take)
        zSub(h + ZH_CAPACITY, take)
        zAdd(h + ZH_STAT_UNCOMMITTED, take)
        if (take >= bytes - done) {
            done = bytes
        } else {
            done = done + take
        }
    }
    return done
}

// Reserves a fresh virtual range under ZH_ALLOC_LOCK (uncommitting LRU cache if
// capacity would exceed max), leaving the kernel `vmemCommitReserved` syscall
// outside the lock so concurrent allocators do not stall behind `mprotect`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zReserveNewLocked(h: UInt64, size: UInt64): UInt64 {
    let max = zLd(h + ZH_MAX_CAPACITY)
    if (size == 0u64 || size > max) {
        return Z_NO_OFFSET
    }
    let cap = zLd(h + ZH_CAPACITY)
    if (size > max - cap) {
        let need = size - (max - cap)
        if (need > zLd(h + ZH_CACHED)) {
            return Z_NO_OFFSET
        }
        let _ = zUncommitLocked(h, need)
        if (size > max - zLd(h + ZH_CAPACITY)) {
            return Z_NO_OFFSET
        }
    }
    var start = zExtentRemove(h, ZH_VMEM_LIST, ZH_VMEM_MAP, size)
    if (start == Z_NO_OFFSET) {
        let top = zLd(h + ZH_VIRTUAL_TOP)
        let tailAvail = zLd(h + ZH_VIRTUAL_SIZE) - top
        let shift = zGranuleShift(h) & 63u64
        if (top > 0u64) {
            let lastIdx = (top >> shift) - 1u64
            let tailExt = zLd(zLd(h + ZH_VMEM_MAP) + (lastIdx << 3u64))
            if (tailExt != 0u64) {
                let extStart = zLd(tailExt + ZP_START)
                let extSize = zLd(tailExt + ZP_SIZE)
                if (extStart + extSize == top && size > extSize && size - extSize <= tailAvail) {
                    let extra = size - extSize
                    zExtentUnlink(h, ZH_VMEM_LIST, ZH_VMEM_MAP, tailExt)
                    start = extStart
                    zStRel(h + ZH_VIRTUAL_TOP, top + extra)
                }
            }
        }
        if (start == Z_NO_OFFSET) {
            if (size > tailAvail) {
                return Z_NO_OFFSET
            }
            start = top
            zStRel(h + ZH_VIRTUAL_TOP, top + size)
        }
    }
    zAdd(h + ZH_CAPACITY, size)
    return start
}

// --- pages ------------------------------------------------------------------

// Only the first attempt at a mutator refill can be paced. Keep room
// for the concurrent evacuators and racing refills until this cycle
// finishes. zAllocRaw parks only after dropping all allocation locks.
// Pinned allocations, GC targets and retries can still use the reserve.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zDeferRefill(h: UInt64): Bool {
    if (zCollectionDue(h) && !zPostProactive(h)) { return true }
    let max = zLd(h + ZH_MAX_CAPACITY)
    if (max >= 1024u64 * 1024u64 * 1024u64 &&
        zLdAcq(h + ZH_USED) >= max - (max >> 5u64) && zLdAcq(h + ZH_ACTIVE) != 0u64) {
        zAdd(h + ZH_STAT_PACED_REFILLS, 1u64)
        return true
    }
    return false
}

// Allocates and publishes a page; returns its descriptor or 0 at the capacity limit.
// Only the never-used suffix of the anonymous reservation is known zero.
// Cached and recommitted extents must be cleared again.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zAllocPage(h: UInt64, pageType: UInt8, size: UInt64, age: UInt8): UInt64 {
    return zAllocatePage(h, pageType, size, age, false)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zAllocRegularPage(h: UInt64, pageType: UInt8, size: UInt64, age: UInt8): UInt64 {
    return zAllocatePage(h, pageType, size, age, true)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zAllocatePage(h: UInt64, pageType: UInt8, size: UInt64, age: UInt8, regular: Bool): UInt64 {
    if (size == 0u64) {
        return 0u64
    }
    zLock(h, ZH_ALLOC_LOCK)
    // Pinned runtime objects (including Future) have one retry after a
    // collection. Prevent competing eden refills and evacuation targets
    // from taking the last granule before that carrier can resume.
    let max = zLd(h + ZH_MAX_CAPACITY)
    if (regular && zLdAcq(h + ZH_DRIVER) != 0u64 && max >= 8u64 * Z_PAGE_SIZE_SMALL &&
        size < max && zLd(h + ZH_USED) + size > max - Z_PAGE_SIZE_SMALL) {
        zAdd(h + ZH_STAT_ALLOC_FAILED, 1u64)
        zUnlock(h, ZH_ALLOC_LOCK)
        return 0u64
    }
    let virginTop = zLd(h + ZH_VIRTUAL_TOP)
    var needsCommit = false
    var start = zExtentRemove(h, ZH_CACHE_LIST, ZH_CACHE_MAP, size)
    if (start != Z_NO_OFFSET) {
        zAdd(h + ZH_STAT_CACHE_HITS, 1u64)
        zSub(h + ZH_CACHED, size)
    } else {
        zAdd(h + ZH_STAT_CACHE_MISSES, 1u64)
        start = zReserveNewLocked(h, size)
        needsCommit = start != Z_NO_OFFSET
    }
    if (start == Z_NO_OFFSET) {
        zAdd(h + ZH_STAT_ALLOC_FAILED, 1u64)
        zUnlock(h, ZH_ALLOC_LOCK)
        return 0u64
    }
    let d = zDescAlloc(h)
    if (d == 0u64) {
        if (needsCommit) {
            zSub(h + ZH_CAPACITY, size)
            zExtentInsert(h, ZH_VMEM_LIST, ZH_VMEM_MAP, start, size)
        } else {
            zExtentInsert(h, ZH_CACHE_LIST, ZH_CACHE_MAP, start, size)
            zAdd(h + ZH_CACHED, size)
        }
        zUnlock(h, ZH_ALLOC_LOCK)
        return 0u64
    }
    zAdd(h + ZH_USED, size)
    zUnlock(h, ZH_ALLOC_LOCK)

    if (needsCommit && !vmemCommitReserved(zAddressOf(h, start), size)) {
        zLock(h, ZH_ALLOC_LOCK)
        zSub(h + ZH_USED, size)
        zSub(h + ZH_CAPACITY, size)
        zDescFree(h, d)
        zExtentInsert(h, ZH_VMEM_LIST, ZH_VMEM_MAP, start, size)
        zAdd(h + ZH_STAT_ALLOC_FAILED, 1u64)
        zUnlock(h, ZH_ALLOC_LOCK)
        return 0u64
    }

    let seq = if (age == 15u8) { zLd(h + ZH_OLD_SEQ) } else { zLd(h + ZH_YOUNG_SEQ) }
    var page = ZPage()
    page.initPage(pageType, age, ZOffset.make(start), size, UInt32(seq & 0xFFFF_FFFFu64), 0u32,
        UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
    unsafe { zU64ToPagePtr(d).write(page) }
    zSt(d + ZP_ZERO_END, if (start == virginTop) { start + size } else { start })
    if (g_zPoisonSlab != 0u64 && pageType == Z_PAGE_TYPE_SMALL) {
        zSt(d + ZP_ZERO_END, start)
        let fill = if (size < 65536u64) { size } else { 65536u64 }
        rawMemSet(zAddressOf(h, start), 0xA5u8, fill)
        let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_zPoisonPageBytesTotal) }, fill)
        let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_zPoisonPageEvents) }, 1u64)
    }
    zPageInitListNode(zU64ToPagePtr(d))
    let _ = zPageTableOf(h).insert(zU64ToPagePtr(d))
    if (age == 0u8) { zAdd(h + ZH_EDEN_PAGES, 1u64) }
    return d
}

// One 64-bit bitmap word covers 512 heap bytes. The suffix above top
// was never allocated, or was explicitly cleared by in-place compaction.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zUsedBitmapBytes(d: UInt64): UInt64 {
    return zAlign(zLdAcq(d + ZP_TOP) - zLd(d + ZP_START), 512u64) >> 6u64
}

// Unpublishes a page and caches its memory. Restores the invariant that livemap and both
// remembered-set bitmaps are zero for memory outside pages. Driver only.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zFreePage(h: UInt64, d: UInt64): Unit {
    let start = zLd(d + ZP_START)
    let size = zLd(d + ZP_SIZE)
    let bitmapBytes = zUsedBitmapBytes(d)
    let _ = zPageTableOf(h).remove(zU64ToPagePtr(d))
    zZero(zLd(h + ZH_PAGE_INDEX) + (start >> 6u64), bitmapBytes)
    zZero(zLd(h + ZH_LIVE_MAP) + (start >> 6u64), bitmapBytes)
    // Only old slots are remembered. Promotion changes the page generation
    // before recording any slots, and a page is never demoted in place.
    if (zIsOldPage(d)) {
        zZero(zLd(h + ZH_REMSET_0) + (start >> 6u64), bitmapBytes)
        zZero(zLd(h + ZH_REMSET_1) + (start >> 6u64), bitmapBytes)
    }
    if (g_zPoisonSlab != 0u64) {
        let top = zLdAcq(d + ZP_TOP)
        let touched = if (top > start) { top - start } else { 0u64 }
        let fill = if (touched > size) { size } else { touched }
        if (fill != 0u64) {
            rawMemSet(zAddressOf(h, start), 0xA5u8, fill)
            let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_zPoisonPageBytesTotal) }, fill)
            let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_zPoisonPageEvents) }, 1u64)
        }
    }
    zLock(h, ZH_ALLOC_LOCK)
    zSub(h + ZH_USED, size)
    zAdd(h + ZH_CACHED, size)
    zDescFree(h, d)
    zExtentInsert(h, ZH_CACHE_LIST, ZH_CACHE_MAP, start, size)
    zUnlock(h, ZH_ALLOC_LOCK)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zUncommit(h: UInt64, bytes: UInt64): UInt64 {
    zLock(h, ZH_ALLOC_LOCK)
    let done = zUncommitLocked(h, bytes)
    zUnlock(h, ZH_ALLOC_LOCK)
    return done
}

// Recheck under the allocator lock so a racing refill cannot eat into the
// warm reserve. Limit work per pass while mutators are allocating.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zTrimCache(h: UInt64, keep: UInt64, limit: UInt64): UInt64 {
    zLock(h, ZH_ALLOC_LOCK)
    let cached = zLd(h + ZH_CACHED)
    let extra = if (cached > keep) { (cached - keep) & !(Z_GRANULE_SIZE - 1u64) } else { 0u64 }
    let done = zUncommitLocked(h, if (extra < limit) { extra } else { limit })
    zUnlock(h, ZH_ALLOC_LOCK)
    return done
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zPageTypeFor(bytes: UInt64): UInt8 {
    if (bytes <= Z_OBJECT_SIZE_LIMIT_SMALL) {
        return Z_PAGE_TYPE_SMALL
    }
    if (bytes <= Z_CYCLE_OBJECT_LIMIT_MEDIUM) {
        return Z_PAGE_TYPE_MEDIUM
    }
    return Z_PAGE_TYPE_LARGE
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageSizeFor(pageType: UInt8, bytes: UInt64): UInt64 {
    if (pageType == Z_PAGE_TYPE_SMALL) {
        return Z_PAGE_SIZE_SMALL
    }
    if (pageType == Z_PAGE_TYPE_MEDIUM) {
        return Z_CYCLE_PAGE_SIZE_MEDIUM
    }
    if (bytes > !0u64 - (Z_GRANULE_SIZE - 1u64)) {
        return 0u64
    }
    return zAlign(bytes, Z_GRANULE_SIZE)
}

// Committed free extents in LRU order. A value handle: copying it copies no state.
public struct ZPageCache {
    public let h: UInt64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public init(heap: UInt64) {
        h = heap
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func bytes(): UInt64 {
        return zLd(h + ZH_CACHED)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func extents(): UInt64 {
        return zPageListSize(zListAt(h, ZH_CACHE_LIST))
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func hits(): UInt64 {
        return zLd(h + ZH_STAT_CACHE_HITS)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func misses(): UInt64 {
        return zLd(h + ZH_STAT_CACHE_MISSES)
    }

    // Uncommits up to `size` bytes, least recently used extents first.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func evict(size: UInt64): UInt64 {
        return zUncommit(h, size)
    }
}

public struct ZPageAllocator {
    public let h: UInt64
    public let cache: ZPageCache

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public init(heap: UInt64) {
        h = heap
        cache = ZPageCache(heap)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func allocPage(pageType: UInt8, objectBytes: UInt64, age: UInt8): UInt64 {
        return zAllocPage(h, pageType, zPageSizeFor(pageType, objectBytes), age)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func freePage(page: UInt64): Unit {
        zFreePage(h, page)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func capacity(): UInt64 {
        return zLd(h + ZH_CAPACITY)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func used(): UInt64 {
        return zLd(h + ZH_USED)
    }
}

// --- live ZPageAllocator entries of the C++ runtime (CJCJ_SELFHOST_ZGC_CYCLE) --
// The C++ allocator lock is held by every caller. Capacity words have lock-free readers, so they stay atomic.
// Every parameter and result is one UInt64: a Unit result would take a hidden sret pointer.

// zPageAllocator.cpp:648-659 increase_capacity; the caller cancels the uncommit cycle for a non-zero result.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPartitionLiveIncreaseCapacity(capacity: UInt64, maxCapacity: UInt64, size: UInt64): UInt64 {
    let room = atomicLoadU64(zU64ToU64Ptr(maxCapacity), MEMORY_ORDER_ACQUIRE) -
        atomicLoadU64(zU64ToU64Ptr(capacity), MEMORY_ORDER_ACQUIRE)
    let increased = if (size < room) { size } else { room }
    if (increased != 0u64) {
        let _ = atomicFetchAddU64(zU64ToU64Ptr(capacity), increased)
    }
    return increased
}

// zPageAllocator.cpp:661-676 decrease_capacity. Returns the new capacity.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPartitionLiveDecreaseCapacity(capacity: UInt64, maxCapacity: UInt64, size: UInt64, setMax: UInt64): UInt64 {
    let next = atomicFetchSubU64(zU64ToU64Ptr(capacity), size) - size
    if (setMax != 0u64) {
        atomicStoreU64(zU64ToU64Ptr(maxCapacity), next, MEMORY_ORDER_RELEASE)
    }
    return next
}

// Bytes to harvest from the mapped cache before committing more: only when the claim would exceed the soft limit.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPartitionLiveHarvestTarget(size: UInt64, soft: UInt64, committed: UInt64, maxCapacity: UInt64, cached: UInt64): UInt64 {
    if (soft >= maxCapacity) {
        return 0u64
    }
    let softRoom = if (soft < committed) { 0u64 } else { soft - committed }
    if (size <= softRoom) {
        return 0u64
    }
    return if (size < cached) { size } else { cached }
}

// zPageAllocator.cpp:678-683 increase_used. Returns the new value.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPartitionLiveChargeUsed(used: UInt64, size: UInt64): UInt64 {
    let next = zLd(used) + size
    zSt(used, next)
    return next
}

// zPageAllocator.cpp:685-690 decrease_used. Returns the previous value, which the caller checks against size.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPartitionLiveReleaseUsed(used: UInt64, size: UInt64): UInt64 {
    let before = zLd(used)
    zSt(used, before - size)
    return before
}

// Round-robin partition choice of claim_capacity: (next + visited) mod count. Callers keep next < count and
// visited <= count, so one subtraction is enough; `%` would pull in the divide-by-zero throw path.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPageAllocatorLivePartitionIndex(next: UInt64, visited: UInt64, count: UInt64): UInt64 {
    let sum = next + visited
    return if (sum >= count) { sum - count } else { sum }
}


// Dynamic medium page size via HotSpot ZHeuristics::set_medium_page_size (zHeuristics.cpp:36):
// 1/32 of max heap clamped to 1..16 granules, rounded down to a power of two, but always large
// enough to fit `bytes` (aligned to medium object alignment and granule size).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleMediumPageSize(h: UInt64, bytes: UInt64): UInt64 {
    let granule = zGranuleSize(h)
    let heur = zCycleLiveHeurMediumPageSize(zLd(h + ZH_MAX_CAPACITY), granule)
    let align = 1u64 << (UInt64(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT) & 63u64)
    let need = zAlign(zAlign(bytes, align), granule)
    return if (need > heur) { need } else { heur }
}

// Keep larger small objects in their original size class and use as
// many contiguous granules as necessary to hold the complete object.
// Medium pages scale dynamically with heap capacity via zCycleLiveHeurMediumPageSize.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCyclePageSize(h: UInt64, kind: UInt8, bytes: UInt64): UInt64 {
    if (kind == Z_PAGE_TYPE_MEDIUM) { return zCycleMediumPageSize(h, bytes) }
    if (kind != Z_PAGE_TYPE_SMALL) { return zPageSizeFor(kind, bytes) }
    let granule = zGranuleSize(h)
    return if (bytes <= granule) { granule } else { zAlign(bytes, granule) }
}
