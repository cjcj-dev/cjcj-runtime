// Comprehensive Unit Tests for Pure-Cangjie Generational ZGC Prototype (rt_zgc)
// Covers: colored pointer bit layout & flips, 2 MiB granule map invariants,
// page states & page table deduplication, TLAB bump allocator & 8 KiB progressive
// zeroing, lock-free linear-probing forwarding table, load/store barrier fast
// paths & self-healing, and striped mark stack entries & chunks.

package rt_zgc

import rt_mem.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class RtZgcTest {
    // =========================================================================
    // 1. Colored Pointer Bit Layout, Masks & Phase Flips (z_address.cj)
    // =========================================================================

    @TestCase
    public func testColoredPointerBitLayoutConstants(): Unit {
        @Expect(Z_POINTER_RESERVED_MASK, 0x000Fu64)
        @Expect(Z_POINTER_REMEMBERED_MASK, 0x0030u64)
        @Expect(Z_POINTER_FINALIZABLE_MASK, 0x00C0u64)
        @Expect(Z_POINTER_MARKED_YOUNG_MASK, 0x0300u64)
        @Expect(Z_POINTER_MARKED_OLD_MASK, 0x0C00u64)
        @Expect(Z_POINTER_MARKED_MASK, 0x0FC0u64)
        @Expect(Z_POINTER_REMAPPED_MASK, 0xF000u64)
        @Expect(Z_POINTER_LOAD_METADATA_MASK, 0xF000u64)
        @Expect(Z_POINTER_MARK_METADATA_MASK, 0xFFC0u64)
        @Expect(Z_POINTER_STORE_METADATA_MASK, 0xFFF0u64)
        @Expect(Z_POINTER_ALL_METADATA_MASK, 0xFFF0u64)
        @Expect(Z_POINTER_FIXED_ADDRESS_SHIFT, 16u64)
        @Expect(Z_POINTER_ALL_METADATA_MASK >> Z_POINTER_FIXED_ADDRESS_SHIFT, 0u64)
        // Pairwise disjointness of all 5 metadata bit fields
        @Expect(Z_POINTER_RESERVED_MASK & Z_POINTER_REMEMBERED_MASK, 0u64)
        @Expect(Z_POINTER_REMEMBERED_MASK & Z_POINTER_MARKED_MASK, 0u64)
        @Expect(Z_POINTER_MARKED_MASK & Z_POINTER_REMAPPED_MASK, 0u64)
        @Expect(Z_POINTER_RESERVED_MASK | Z_POINTER_ALL_METADATA_MASK, 0xFFFFu64)
    }

    @TestCase
    public func testColorEpochFlipsAndBadMasksX86(): Unit {
        var cfg = ZColorState.create(42u64, false)
        // Initial: Remapped00 (0x1000), MarkedYoung0 (0x0100), MarkedOld0 (0x0400), Remembered0 (0x0010)
        @Expect(cfg.remapped, Z_POINTER_REMAPPED_00)
        @Expect(cfg.loadGoodMask, 0x1000u64)
        @Expect(cfg.loadBadMask, 0xE000u64)
        @Expect(cfg.markGoodMask, 0x1500u64)
        @Expect(cfg.markBadMask, 0xEAC0u64)
        @Expect(cfg.storeGoodMask, 0x1510u64)
        @Expect(cfg.storeBadMask, 0xEAE0u64)

        let objAddr = cfg.offsetToAddress(ZOffset.make(0x400000u64))
        @Expect(cfg.isValidAddress(objAddr), true)
        let p0 = cfg.storeGood(objAddr)
        @Expect(cfg.isValidPointer(p0), true)
        @Expect(cfg.isLoadGood(p0), true)
        @Expect(cfg.isMarkGood(p0), true)
        @Expect(cfg.isStoreGood(p0), true)
        @Expect(cfg.uncolor(p0).raw, objAddr.raw)

        // Young mark start flips MarkedYoung & Remembered (load stays good!)
        cfg.flipYoungMarkStart()
        @Expect(cfg.isLoadGood(p0), true)
        @Expect(cfg.isMarkBad(p0), true)
        @Expect(cfg.isStoreBad(p0), true)

        // Young relocate start flips RemappedYoung: 00 -> 01
        cfg.flipYoungRelocateStart()
        @Expect(cfg.remapped, Z_POINTER_REMAPPED_01)
        @Expect(cfg.isLoadBad(p0), true)
        @Expect(cfg.isOldLoadGood(p0), true)
        @Expect(cfg.isYoungLoadGood(p0), false)

        // Old mark start flips MarkedOld & Finalizable
        cfg.flipOldMarkStart()
        @Expect(cfg.markedOld, Z_POINTER_MARKED_OLD_1)
        @Expect(cfg.finalizable, Z_POINTER_FINALIZABLE_1)

        // Old relocate start flips RemappedOld: 01 -> 11
        cfg.flipOldRelocateStart()
        @Expect(cfg.remapped, Z_POINTER_REMAPPED_11)
        @Expect(cfg.isOldLoadGood(p0), false)
        @Expect(cfg.isYoungLoadGood(p0), false)

        // Next young relocate: 11 -> 10; next old relocate: 10 -> 00
        cfg.flipYoungRelocateStart()
        @Expect(cfg.remapped, Z_POINTER_REMAPPED_10)
        cfg.flipOldRelocateStart()
        @Expect(cfg.remapped, Z_POINTER_REMAPPED_00)
    }

    @TestCase
    public func testAArch64ComplementedRemapBits(): Unit {
        var cfg = ZColorState.create(42u64, true)
        // On AArch64, remap bits are complemented: 3 good bits, 1 bad bit
        @Expect(cfg.loadGoodMask, 0xE000u64)
        @Expect(cfg.loadBadMask, 0x1000u64)

        let addr = cfg.offsetToAddress(ZOffset.make(0x200000u64))
        let ptr = cfg.storeGood(addr)
        @Expect(cfg.isValidPointer(ptr), true)
        @Expect(cfg.isLoadGood(ptr), true)
        @Expect(cfg.isStoreGood(ptr), true)
        @Expect(cfg.isRemapped(ptr), true)
        @Expect(cfg.uncolor(ptr).raw, addr.raw)

        cfg.flipYoungRelocateStart()
        @Expect(cfg.isLoadBad(ptr), true)
        @Expect(cfg.isRemapped(ptr), false)
    }

    @TestCase
    public func testPointerValidationAndColorHelpers(): Unit {
        let cfg = ZColorState.create(42u64, false)
        let addr = cfg.offsetToAddress(ZOffset.make(0x10000u64))
        let p = cfg.storeGood(addr)

        // Valid colored null preserves nullness across isNullAny()
        let cn = cfg.colorNull()
        @Expect(cn.isNull(), false)
        @Expect(cn.isNullAny(), true)
        @Expect(cfg.isLoadGood(cn), true)
        @Expect(cfg.isValidPointer(cn), true)
        @Expect(cfg.uncolor(cn).isNull(), true)

        // Reject invalid pointers: raw 0, dirty reserved bit, misaligned address, missing heap base
        @Expect(cfg.isValidPointer(ZPointer.nullPtr()), false)
        @Expect(cfg.isValidPointer(ZPointer.make(p.raw | Z_POINTER_RESERVED_0)), false)
        let misaligned = cfg.color(ZAddress.make(addr.raw | 4u64), cfg.storeGoodMask)
        @Expect(cfg.isValidPointer(misaligned), false)
        let noBase = cfg.color(ZAddress.make(0x10000u64), cfg.storeGoodMask)
        @Expect(cfg.isValidPointer(noBase), false)

        // Finalizable & markOldGood / markYoungGood transitions
        let fin = cfg.finalizableGood(addr, p)
        @Expect(cfg.isValidPointer(fin), true)
        @Expect(cfg.isMarkedFinalizable(fin), true)
        @Expect(cfg.isMarkedAnyOld(fin), true)
        @Expect(cfg.isMarkedOld(fin), false)
    }

    @TestCase
    public func testThreadGCDataMasksAbiOffsetsAndHeapRanges(): Unit {
        var cfg = ZColorState.create(42u64, false)
        let rawMasks = zRawCallocBytes(1u64, UInt64(sizeOf<ThreadGCDataMasks>()))
        let masksPtr = CPointer<ThreadGCDataMasks>(rawMasks)
        cfg.publishToThreadMasks(masksPtr)

        let words = CPointer<UInt64>(rawMasks)
        // Verified #371 ABI offsets: loadGood@0, loadBad@8, markBad@16, storeGood@24, storeBad@32
        @Expect(unsafe { words.read(0) }, cfg.loadGoodMask)
        @Expect(unsafe { words.read(1) }, cfg.loadBadMask)
        @Expect(unsafe { words.read(2) }, cfg.markBadMask)
        @Expect(unsafe { words.read(3) }, cfg.storeGoodMask)
        @Expect(unsafe { words.read(4) }, cfg.storeBadMask)
        zRawFreeBytes(rawMasks)

        // Single-range fast path and multi-range table path
        let starts = CPointer<UInt64>(zRawCallocBytes(100u64, 8u64))
        let ends = CPointer<UInt64>(zRawCallocBytes(100u64, 8u64))
        cfg.bindHeapRangeTables(starts, ends)
        @Expect(cfg.addHeapRange(0x400_0000_0000u64, 0x400_1000_0000u64), true)
        @Expect(cfg.isHeapAddress(0x400_0000_0000u64), true)
        @Expect(cfg.isHeapAddress(0x400_1000_0000u64), false)
        @Expect(cfg.addHeapRange(0x400_8000_0000u64, 0x400_9000_0000u64), true)
        @Expect(cfg.isHeapAddress(0x400_8500_0000u64), true)
        @Expect(cfg.isHeapAddress(0x400_5000_0000u64), false)
        zRawFreeBytes(CPointer<UInt8>(starts))
        zRawFreeBytes(CPointer<UInt8>(ends))
    }

    // =========================================================================
    // 2. 2 MiB Granule Map Invariants (z_granule_map.cj)
    // =========================================================================

    @TestCase
    public func testGranuleMapInvariants(): Unit {
        @Expect(Z_GRANULE_SIZE, 2u64 * 1024u64 * 1024u64)

        // Non-granule-aligned maxOffset must fail cleanly
        var badMap = ZGranuleMap.create(Z_GRANULE_SIZE + 4096u64)
        @Expect(badMap.isValid(), false)

        // 64 MiB virtual domain = 32 granules
        let domainSize = 32u64 * Z_GRANULE_SIZE
        var gmap = ZGranuleMap.create(domainSize)
        @Expect(gmap.isValid(), true)
        @Expect(gmap.size(), 32u64)

        // Single granule write: every offset inside granule 5 reads the same entry
        let g5 = ZOffset.make(5u64 * Z_GRANULE_SIZE)
        @Expect(gmap.releasePut(g5, 0xCAFE_0005u64), true)
        @Expect(gmap.get(g5), 0xCAFE_0005u64)
        @Expect(gmap.getAcquire(ZOffset.make(5u64 * Z_GRANULE_SIZE + 0x1F_FFF8u64)), 0xCAFE_0005u64)
        @Expect(gmap.get(ZOffset.make(4u64 * Z_GRANULE_SIZE)), 0u64)
        @Expect(gmap.get(ZOffset.make(6u64 * Z_GRANULE_SIZE)), 0u64)

        // Multi-granule range write: granules 10..17 (16 MiB)
        let g10 = ZOffset.make(10u64 * Z_GRANULE_SIZE)
        @Expect(gmap.releasePutRange(g10, 8u64 * Z_GRANULE_SIZE, 0xBEEF_0010u64), true)
        @Expect(gmap.get(ZOffset.make(9u64 * Z_GRANULE_SIZE)), 0u64)
        @Expect(gmap.get(ZOffset.make(10u64 * Z_GRANULE_SIZE)), 0xBEEF_0010u64)
        @Expect(gmap.get(ZOffset.make(17u64 * Z_GRANULE_SIZE + 128u64)), 0xBEEF_0010u64)
        @Expect(gmap.get(ZOffset.make(18u64 * Z_GRANULE_SIZE)), 0u64)

        // Out-of-bounds range must be rejected without corrupting map
        @Expect(gmap.putRange(ZOffset.make(30u64 * Z_GRANULE_SIZE), 4u64 * Z_GRANULE_SIZE, 99u64), false)

        // Sequential iterator visits all 32 slots and sees 1 + 8 = 9 non-zero entries
        var it = ZGranuleMapIterator.create(gmap)
        var nonZero: UInt64 = 0u64
        var visited: UInt64 = 0u64
        while (true) {
            let (ok, val) = it.next()
            if (!ok) { break }
            visited = visited + 1u64
            if (val != 0u64) { nonZero = nonZero + 1u64 }
        }
        @Expect(visited, 32u64)
        @Expect(nonZero, 9u64)

        gmap.destroy()
        @Expect(gmap.isValid(), false)
    }

    // =========================================================================
    // 3. Page States, Page Table Deduplication & TLAB 8 KiB Progressive Zeroing
    // =========================================================================

    @TestCase
    public func testPageStatesAllocationAndPageTableDeduplication(): Unit {
        let cfg = ZColorState.create(42u64, false)
        var pt = ZPageTable.create(32u64 * Z_GRANULE_SIZE)

        // Allocate 2 off-heap ZPage descriptors: 1 small (2 MiB) + 1 large (6 MiB = 3 granules)
        let pSmallRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let pLargeRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let pSmallPtr = CPointer<ZPage>(pSmallRaw)
        let pLargePtr = CPointer<ZPage>(pLargeRaw)

        var pSmall = ZPage()
        pSmall.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_EDEN, ZOffset.make(2u64 * Z_GRANULE_SIZE),
            Z_PAGE_SIZE_SMALL, 7u32, 0u32, UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
        @Expect(pSmall.isSmall(), true)
        @Expect(pSmall.isYoung(), true)
        @Expect(pSmall.isAllocating(7u32), true)
        @Expect(pSmall.isRelocatable(7u32), false)
        @Expect(pSmall.isRelocatable(8u32), true)
        @Expect(pSmall.objectAlignment(), 8u64)
        @Expect(pSmall.objectMaxCount(), UInt32(Z_PAGE_SIZE_SMALL / 8u64))

        // Bump-pointer allocation + livemap bitIndex round-trip + undo
        let a1 = pSmall.allocObject(24u64, cfg.heapBase)
        let a2 = pSmall.allocObject(13u64, cfg.heapBase) // aligns up to 16B
        @Expect(a1, cfg.heapBase | (2u64 * Z_GRANULE_SIZE))
        @Expect(a2, a1 + 24u64)
        @Expect(pSmall.used(), 40u64)
        let off2 = cfg.addressToOffset(ZAddress.make(a2))
        let bi2 = pSmall.bitIndex(off2)
        @Expect(bi2, 6u64) // (24 >> 3) * 2
        @Expect(pSmall.offsetFromBitIndex(bi2).raw, off2.raw)

        pSmall.zeroedTail = 1u8
        @Expect(pSmall.undoAllocObject(a2, 13u64, cfg.heapBase), true)
        @Expect(pSmall.zeroedTail, 0u8)
        @Expect(pSmall.used(), 24u64)
        unsafe { pSmallPtr.write(pSmall) }

        // Atomic bump allocation on CPointer<ZPage>
        let a3 = zPageAllocObjectAtomic(pSmallPtr, 32u64, cfg.heapBase)
        @Expect(a3, a1 + 24u64)
        @Expect(unsafe { pSmallPtr.read() }.used(), 56u64)

        var pLarge = ZPage()
        pLarge.initPage(Z_PAGE_TYPE_LARGE, Z_PAGE_AGE_OLD, ZOffset.make(10u64 * Z_GRANULE_SIZE),
            3u64 * Z_GRANULE_SIZE, 3u32, 0u32, UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
        let _ = pLarge.allocObject(5u64 * 1024u64 * 1024u64, cfg.heapBase)
        @Expect(pLarge.isLarge(), true)
        @Expect(pLarge.isOld(), true)
        @Expect(pLarge.objectMaxCount(), 1u32)
        unsafe { pLargePtr.write(pLarge) }

        // Insert both into ZPageTable & verify lookup + isIn + deduplicating iterator
        @Expect(pt.insert(pSmallPtr), true)
        @Expect(pt.insert(pLargePtr), true)
        @Expect(zPagePtrToU64(pt.get(ZAddress.make(a1), cfg)), zPagePtrToU64(pSmallPtr))
        @Expect(pt.isIn(ZAddressUnsafe.make(a1), cfg), true)
        @Expect(pt.isIn(ZAddressUnsafe.make(a1 + 4096u64), cfg), false) // beyond top
        // Lookup at 3rd granule of large page hits pLargePtr
        let largeThirdGranuleAddr = cfg.offsetToAddress(ZOffset.make(12u64 * Z_GRANULE_SIZE + 64u64))
        @Expect(zPagePtrToU64(pt.get(largeThirdGranuleAddr, cfg)), zPagePtrToU64(pLargePtr))

        var it = ZPageTableIterator.create(pt)
        var pageCount: UInt64 = 0u64
        while (true) {
            let (ok, _) = it.next()
            if (!ok) { break }
            pageCount = pageCount + 1u64
        }
        // 1 small (1 granule) + 1 large (3 granules) => iterator MUST yield exactly 2 unique pages!
        @Expect(pageCount, 2u64)

        @Expect(pt.remove(pSmallPtr), true)
        @Expect(pt.get(ZAddress.make(a1), cfg).isNull(), true)

        pt.destroy()
        zRawFreeBytes(pSmallRaw)
        zRawFreeBytes(pLargeRaw)
    }

    @TestCase
    public func testTlabAbiAndProgressive8KiBZeroing(): Unit {
        // Allocate a 32 KiB backing slice and poison every byte with 0xAA
        let sliceSize = 32u64 * 1024u64
        let backing = zRawCallocBytes(1u64, sliceSize)
        var i: Int64 = 0
        while (i < Int64(sliceSize)) {
            unsafe { backing.write(i, 0xAAu8) }
            i = i + 1
        }
        let startAddr = zBytePtrToU64(backing)

        // Allocate ZAllocBuffer off-heap to verify compiler-visible TLAB ABI offsets
        let bufRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZAllocBuffer>()))
        let bufPtr = CPointer<ZAllocBuffer>(bufRaw)
        var tlab = ZAllocBuffer.create()
        @Expect(tlab.fillProgressive(startAddr, sliceSize), true)
        unsafe { bufPtr.write(tlab) }

        // Verify #371 / zThreadLocalAllocBuffer.cpp:123-125 ABI offsets:
        //   top@0, end@8, start@16, hardEnd@24
        let abiWords = CPointer<UInt64>(bufRaw)
        @Expect(unsafe { abiWords.read(0) }, startAddr)                  // top
        @Expect(unsafe { abiWords.read(1) }, startAddr + 8192u64)        // end (initial 8 KiB step)
        @Expect(unsafe { abiWords.read(2) }, startAddr)                  // start
        @Expect(unsafe { abiWords.read(3) }, startAddr + sliceSize)      // hardEnd

        // First 8 KiB is zeroed; bytes at [8192, 32768) are STILL untouched 0xAA!
        @Expect(unsafe { backing.read(0) }, 0u8)
        @Expect(unsafe { backing.read(8191) }, 0u8)
        @Expect(unsafe { backing.read(8192) }, 0xAAu8)
        @Expect(tlab.zeroedBytesTotal, 8192u64)

        // Fast-path bump allocations inside first 8 KiB do NOT trigger additional zeroing
        let p1 = tlab.allocate(4096u64)
        let p2 = tlab.allocate(4096u64)
        @Expect(p1, startAddr)
        @Expect(p2, startAddr + 4096u64)
        @Expect(tlab.zeroedBytesTotal, 8192u64)
        @Expect(unsafe { backing.read(8192) }, 0xAAu8)

        // Next allocation crosses 8 KiB frontier -> progressive zero extends by 8 KiB + 4 KiB
        // (top=8192, size=4096, spare=20480 >= 12288 => ahead=8192 => newEnd = 20480)
        let p3 = tlab.allocate(4096u64)
        @Expect(p3, startAddr + 8192u64)
        @Expect(tlab.bounds.end, startAddr + 20480u64)
        @Expect(unsafe { backing.read(8192) }, 0u8)
        @Expect(unsafe { backing.read(20479) }, 0u8)
        @Expect(unsafe { backing.read(20480) }, 0xAAu8)

        // Next allocation reaching near end: spare < 12 KiB folds remaining tail to hardEnd
        let p4 = tlab.allocate(12288u64)
        @Expect(p4, startAddr + 12288u64)
        @Expect(tlab.bounds.end, startAddr + sliceSize)
        @Expect(unsafe { backing.read(Int64(sliceSize) - 1) }, 0u8)
        @Expect(tlab.zeroedBytesTotal, sliceSize)

        // Allocation larger than remaining 8 KiB returns 0 (needs page refill)
        @Expect(tlab.allocate(16384u64), 0u64)

        // Retire records remaining 8 KiB as gcWaste
        let waste = tlab.retire(true)
        @Expect(waste, 8192u64)
        @Expect(tlab.stats.gcWaste, 8192u64)
        @Expect(tlab.stats.used(), sliceSize - 8192u64)

        zRawFreeBytes(bufRaw)
        zRawFreeBytes(backing)
    }

    // =========================================================================
    // 4. Lock-Free Linear-Probing Forwarding Table (z_forwarding.cj)
    // =========================================================================

    @TestCase
    public func testForwardingEntryBitLayoutAndTable(): Unit {
        // 1/45/18 boundary round-trip
        let maxIdx: UInt64 = Z_FWD_FROM_INDEX_MASK // 262143
        let maxTo: UInt64 = Z_FWD_TO_OFFSET_MASK & (!7u64)
        let e = ZForwardingEntry.make(maxIdx, maxTo)
        @Expect(e.populated(), true)
        @Expect(e.fromIndex(), maxIdx)
        @Expect(e.toOffset(), maxTo)
        @Expect(ZForwardingEntry.empty().populated(), false)

        // Capacity sizing: power-of-two, <= 50% load factor
        @Expect(zForwardingNEntries(0u64), 2u64)
        @Expect(zForwardingNEntries(1u64), 2u64)
        @Expect(zForwardingNEntries(3u64), 8u64)
        @Expect(zForwardingNEntries(500u64), 1024u64)

        let cfg = ZColorState.create(42u64, false)
        let srcPageStart = ZOffset.make(4u64 * Z_GRANULE_SIZE)
        let dstPageStart = ZOffset.make(16u64 * Z_GRANULE_SIZE)
        var fwd = ZForwarding.create(
            srcPageStart, Z_PAGE_SIZE_SMALL, Z_OBJECT_ALIGNMENT_SMALL_SHIFT,
            512u64, Z_PAGE_AGE_EDEN, Z_PAGE_AGE_OLD
        )
        @Expect(fwd.isValid(), true)
        @Expect(fwd.length(), 1024u64)
        @Expect(fwd.isPromotion(), true)

        // Insert 400 objects (well within 512 upper bound -> dense probing & wrap-around)
        var k: UInt64 = 0u64
        while (k < 400u64) {
            let fromOff = ZOffset.make(srcPageStart.raw + k * 64u64)
            let toOff = ZOffset.make(dstPageStart.raw + k * 64u64)
            let (foundBefore, _, cursor) = fwd.findOffset(fromOff)
            @Expect(foundBefore, false)
            let winner = fwd.insertIndex(fwd.indexOf(fromOff), toOff, cursor)
            @Expect(winner.raw, toOff.raw)
            k = k + 1u64
        }

        // Verify every single inserted object resolves to its exact relocated offset
        k = 0u64
        while (k < 400u64) {
            let fromOff = ZOffset.make(srcPageStart.raw + k * 64u64)
            let expectedTo = dstPageStart.raw + k * 64u64
            let (found, toOff, _) = fwd.findOffset(fromOff)
            @Expect(found, true)
            @Expect(toOff.raw, expectedTo)
            k = k + 1u64
        }

        // Concurrent-insert race invariant: inserting same fromIndex with a DIFFERENT
        // toOffset must return the FIRST winner's toOffset and NOT overwrite it!
        let raceFromOff = ZOffset.make(srcPageStart.raw + 7u64 * 64u64)
        let expectedWinner = dstPageStart.raw + 7u64 * 64u64
        let (_, startCur) = fwd.first(fwd.indexOf(raceFromOff))
        let loserAttempt = ZOffset.make(dstPageStart.raw + 0x99990u64)
        let actual = fwd.insertIndex(fwd.indexOf(raceFromOff), loserAttempt, startCur)
        @Expect(actual.raw, expectedWinner)

        // Miss returns found == false
        let missingOff = ZOffset.make(srcPageStart.raw + 999u64 * 64u64)
        let (missFound, _, _) = fwd.findOffset(missingOff)
        @Expect(missFound, false)

        fwd.destroy()
    }

    // The entry points the C++ runtime calls on its own attached entry array.
    @TestCase
    public func testForwardingLiveFindAndInsert(): Unit {
        let capacity = 8u64
        let raw = zRawCallocBytes(capacity + 1u64, 8u64)
        let entries = CPointer<UInt64>(raw)
        let cursor = unsafe { entries + Int64(capacity) }

        // Large to-offsets and the top from-index must survive packing.
        var k: UInt64 = 0u64
        while (k < capacity) {
            let from = 0x3FFF8u64 + k
            let to = 0x1FFFFFFFFF00u64 + k
            let miss = zForwardingLiveFind(entries, capacity, from)
            @Expect(miss & 1u64, 0u64)
            unsafe { cursor.write(miss >> 1u64) }
            @Expect(zForwardingLiveInsert(entries, capacity, from, to, cursor), to)
            k = k + 1u64
        }
        k = 0u64
        while (k < capacity) {
            let from = 0x3FFF8u64 + k
            let to = 0x1FFFFFFFFF00u64 + k
            let entry = zForwardingLiveFind(entries, capacity, from)
            @Expect(entry, 1u64 | (to << 1u64) | (from << 46u64))
            // A losing insert gets the first winner back and leaves the entry alone.
            @Expect(zForwardingLiveInsert(entries, capacity, from, 0x40u64, cursor), to)
            @Expect(zForwardingLiveFind(entries, capacity, from), entry)
            k = k + 1u64
        }

        // A full table terminates: find misses, insert reports UInt64.Max.
        let full = zForwardingLiveFind(entries, capacity, 5u64)
        @Expect(full & 1u64, 0u64)
        unsafe { cursor.write(full >> 1u64) }
        @Expect(zForwardingLiveInsert(entries, capacity, 5u64, 0x40u64, cursor), 0xffffffffffffffffu64)
        zRawFreeBytes(raw)
    }

    @TestCase
    public func testMarkPrefetchRing(): Unit {
        let raw = zRawCallocBytes(34u64, 8u64)
        let ring = CPointer<UInt64>(raw)
        @Expect(zMarkPrefetchRingTake(ring), 0u64)
        // The ring fills up first, then hands objects back in discovery order.
        for (i in 1u64..=16u64) { @Expect(zMarkPrefetchRingSwap(ring, i * 8u64, i, i * 8u64), 0u64) }
        @Expect(zMarkPrefetchRingSwap(ring, 136u64, 17u64, 136u64), 8u64)
        @Expect(unsafe { ring.read(1) }, 1u64)
        for (i in 2u64..=17u64) {
            @Expect(zMarkPrefetchRingTake(ring), i * 8u64)
            @Expect(unsafe { ring.read(1) }, i)
        }
        @Expect(zMarkPrefetchRingTake(ring), 0u64)
        // A partly filled ring drains completely.
        @Expect(zMarkPrefetchRingSwap(ring, 800u64, 5u64, 800u64), 0u64)
        @Expect(zMarkPrefetchRingTake(ring), 800u64)
        @Expect(zMarkPrefetchRingTake(ring), 0u64)
        zRawFreeBytes(raw)
    }

    // The live map entry points work on the C++ ZLiveMap words: 64 segments of 64 bits here.
    @TestCase
    public func testLiveMapLiveSetAndGet(): Unit {
        let bits = 4096u64
        let raw = zRawCallocBytes(5u64 + 64u64, 8u64)
        let map = CPointer<UInt64>(raw)
        let bitmap = unsafe { map + 5 }
        unsafe {
            map.write(0, 64u64 | (6u64 << 32u64))
            map.write(1, 7u64)
            // Stale bits of an earlier cycle in segments 1 and 2.
            bitmap.write(1, 0xffffffffffffffffu64)
            bitmap.write(2, 0xffffffffffffffffu64)
        }
        @Expect(zLiveMapLiveGet(map, bitmap, bits, 70u64, 7u32), 0u64)
        // The first mark of a segment clears its stale bits and leaves the other segments alone.
        @Expect(zLiveMapLiveSet(map, bitmap, bits, 70u64, false), Z_LIVEMAP_SET_MARKED | Z_LIVEMAP_SET_INC_LIVE)
        @Expect(unsafe { bitmap.read(1) }, 3u64 << 6u64)
        @Expect(unsafe { bitmap.read(2) }, 0xffffffffffffffffu64)
        @Expect(unsafe { map.read(3) }, 2u64)
        @Expect(unsafe { map.read(4) }, 2u64)
        @Expect(zLiveMapLiveSet(map, bitmap, bits, 70u64, false), 0u64)
        // Finalizable first, then strong: only the first one counts the object as live.
        @Expect(zLiveMapLiveSet(map, bitmap, bits, 80u64, true), Z_LIVEMAP_SET_MARKED | Z_LIVEMAP_SET_INC_LIVE)
        @Expect(zLiveMapLiveSet(map, bitmap, bits, 80u64, true), 0u64)
        @Expect(zLiveMapLiveSet(map, bitmap, bits, 80u64, false), Z_LIVEMAP_SET_MARKED)
        @Expect(zLiveMapLiveSet(map, bitmap, bits, 80u64, true), 0u64)
        @Expect(zLiveMapLiveGet(map, bitmap, bits, 70u64, 7u32), 1u64)
        @Expect(zLiveMapLiveGet(map, bitmap, bits, 72u64, 7u32), 0u64)
        @Expect(zLiveMapLiveGet(map, bitmap, bits, 70u64, 8u32), 0u64)
        // Segment 2 still holds only stale bits.
        @Expect(zLiveMapLiveGet(map, bitmap, bits, 130u64, 7u32), 0u64)
        @Expect(zLiveMapLiveSet(map, bitmap, bits, bits, false), 0u64)
        zRawFreeBytes(raw)
    }

    @TestCase
    public func testForwardingLiveInsertRace(): Unit {
        let objects = 512u64
        let capacity = zForwardingNEntries(objects)
        let raw = zRawCallocBytes(capacity, 8u64)
        let entries = CPointer<UInt64>(raw)
        let futures = Array<Future<Array<UInt64>>>(4) { t =>
            spawn {
                let cursorRaw = zRawCallocBytes(1u64, 8u64)
                let cursor = CPointer<UInt64>(cursorRaw)
                let winners = Array<UInt64>(Int64(objects)) { i =>
                    let from = UInt64(i)
                    let entry = zForwardingLiveFind(entries, capacity, from)
                    if ((entry & 1u64) != 0u64) {
                        (entry >> 1u64) & 0x1FFFFFFFFFFFu64
                    } else {
                        unsafe { cursor.write(entry >> 1u64) }
                        let to = (from + 1u64) * 64u64 + UInt64(t) * 0x100000u64
                        zForwardingLiveInsert(entries, capacity, from, to, cursor)
                    }
                }
                zRawFreeBytes(cursorRaw)
                winners
            }
        }
        let results = Array<Array<UInt64>>(4) { t => futures[t].get() }
        for (i in 0..Int64(objects)) {
            @Expect(results[0][i] & 0xFFFFFu64, (UInt64(i) + 1u64) * 64u64)
            for (t in 1..4) {
                @Expect(results[t][i], results[0][i])
            }
        }
        zRawFreeBytes(raw)
    }

    // =========================================================================
    // 5. Load & Store Barrier Fast Paths, Self-Healing & Store Buffer (z_barrier.cj)
    // =========================================================================

    @TestCase
    public func testLoadAndStoreBarrierFastPathsAndSelfHeal(): Unit {
        var cfg = ZColorState.create(42u64, false)
        var youngFwd = ZForwardingTable.create(32u64 * Z_GRANULE_SIZE)
        var oldFwd = ZForwardingTable.create(32u64 * Z_GRANULE_SIZE)

        // Setup a relocated young object: src @ granule 2 + 0x100 -> dst @ granule 6 + 0x200
        let srcOff = ZOffset.make(2u64 * Z_GRANULE_SIZE + 0x100u64)
        let dstOff = ZOffset.make(6u64 * Z_GRANULE_SIZE + 0x200u64)
        let srcAddr = cfg.offsetToAddress(srcOff)
        let dstAddr = cfg.offsetToAddress(dstOff)

        let fwdRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZForwarding>()))
        let fwdPtr = CPointer<ZForwarding>(fwdRaw)
        var fwd = ZForwarding.create(
            ZOffset.make(2u64 * Z_GRANULE_SIZE), Z_PAGE_SIZE_SMALL,
            Z_OBJECT_ALIGNMENT_SMALL_SHIFT, 16u64, Z_PAGE_AGE_EDEN, Z_PAGE_AGE_SURVIVOR_1
        )
        let (_, _, cur) = fwd.findOffset(srcOff)
        let _ = fwd.insertIndex(fwd.indexOf(srcOff), dstOff, cur)
        unsafe { fwdPtr.write(fwd) }
        @Expect(youngFwd.insert(fwdPtr), true)

        // Store initial store-good pointer in a heap field slot
        let slotRaw = zRawCallocBytes(1u64, 8u64)
        let slotPtr = CPointer<UInt64>(slotRaw)
        let initialPtr = cfg.storeGood(srcAddr)
        atomicStoreU64(slotPtr, initialPtr.raw, MEMORY_ORDER_RELAXED)

        // Before flip: load barrier hits fast path and returns srcAddr untouched
        let loadedBefore = zBarrierLoadOnOopField(slotPtr, youngFwd, oldFwd, cfg)
        @Expect(loadedBefore.raw, srcAddr.raw)
        @Expect(atomicLoadU64(slotPtr, MEMORY_ORDER_RELAXED), initialPtr.raw)

        // Flip young relocate start -> initialPtr becomes load-bad (old-load-good -> YOUNG gen)
        cfg.flipYoungRelocateStart()
        @Expect(cfg.isLoadBad(initialPtr), true)
        @Expect(zBarrierRemapGeneration(initialPtr, youngFwd, cfg), Z_GEN_YOUNG)

        // Load barrier resolves forwarding table to dstAddr AND self-heals the slot!
        let loadedAfter = zBarrierLoadOnOopField(slotPtr, youngFwd, oldFwd, cfg)
        @Expect(loadedAfter.raw, dstAddr.raw)
        let healedSlot = ZPointer.make(atomicLoadU64(slotPtr, MEMORY_ORDER_RELAXED))
        @Expect(cfg.isLoadGood(healedSlot), true)
        @Expect(cfg.uncolor(healedSlot).raw, dstAddr.raw)

        // Store barrier fast path and the compiler-visible byte cursor
        let sbbPtr = zStoreBarrierBufferCreate(cfg.storeGoodMask)
        let initialCursor = unsafe { CPointer<UInt64>(CPointer<UInt8>(sbbPtr) + Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET).read() }
        @Expect(initialCursor, 512u64)

        // Healed slot is load-good but store-bad (remembered bits both set) -> store barrier buffers it!
        @Expect(cfg.isStoreBad(healedSlot), true)
        let stRes = zBarrierStoreFastOnHeapOopField(slotPtr, true, sbbPtr, cfg)
        @Expect(stRes, Z_STORE_BARRIER_BUFFERED)
        @Expect(zStoreBarrierBufferPending(sbbPtr), 1u64)

        // Store-good pointer hits fast path immediately without touching buffer
        let sgPtr = cfg.storeGood(dstAddr)
        atomicStoreU64(slotPtr, sgPtr.raw, MEMORY_ORDER_RELAXED)
        @Expect(zBarrierStoreFastOnHeapOopField(slotPtr, true, sbbPtr, cfg), Z_STORE_BARRIER_FAST_HIT)
        @Expect(zStoreBarrierBufferPending(sbbPtr), 1u64)

        // Fill remaining 31 entries -> 33rd push signals NEEDS_FLUSH
        atomicStoreU64(slotPtr, healedSlot.raw, MEMORY_ORDER_RELAXED)
        var n: UInt64 = 1u64
        while (n < Z_STORE_BARRIER_BUFFER_LENGTH) {
            @Expect(zBarrierStoreFastOnHeapOopField(slotPtr, true, sbbPtr, cfg), Z_STORE_BARRIER_BUFFERED)
            n = n + 1u64
        }
        @Expect(zStoreBarrierBufferCurrent(sbbPtr), 0u64)
        @Expect(zBarrierStoreFastOnHeapOopField(slotPtr, true, sbbPtr, cfg), Z_STORE_BARRIER_NEEDS_FLUSH)

        // Pop all 32 entries
        var popped: UInt64 = 0u64
        while (true) {
            let popRes = zStoreBarrierBufferPop(sbbPtr)
            if (!popRes.ok) { break }
            @Expect(popRes.entry.slotPtr, zU64PtrToU64(slotPtr))
            @Expect(popRes.entry.prev, healedSlot.raw)
            popped = popped + 1u64
        }
        @Expect(popped, Z_STORE_BARRIER_BUFFER_LENGTH)
        @Expect(zStoreBarrierBufferCurrent(sbbPtr), 512u64)

        zStoreBarrierBufferDestroy(sbbPtr)
        zRawFreeBytes(slotRaw)
        fwd.destroy()
        zRawFreeBytes(fwdRaw)
        youngFwd.destroy()
        oldFwd.destroy()
    }

    // =========================================================================
    // 6. Striped Mark Stack Entries & Chunk Structures (z_mark_stack.cj)
    // =========================================================================

    @TestCase
    public func testMarkStackEntriesAndStripedChunks(): Unit {
        // Object entry 59-bit address + 4 flags
        let objOff: UInt64 = 0x3FF_FFFF_FFF8u64
        let oe = ZMarkStackEntry.forObject(objOff, true, true, false, true)
        @Expect(oe.isPartialArray(), false)
        @Expect(oe.objectAddress(), objOff)
        @Expect(oe.isMark(), true)
        @Expect(oe.isIncLive(), true)
        @Expect(oe.isFollow(), false)
        @Expect(oe.isFinalizable(), true)

        // Partial array entry: 32b offset, 28b length, 2b Cangjie ArrayLayout, 1b finalizable
        let pae = ZMarkStackEntry.forPartialArray(0xDEAD_BEEFu64, 0x0ABC_DEF1u64, true, Z_MARK_ARRAY_PAIR_SECOND_WORD)
        @Expect(pae.isPartialArray(), true)
        @Expect(pae.partialArrayOffset(), 0xDEAD_BEEFu64)
        @Expect(pae.partialArrayLength(), 0x0ABC_DEF1u64)
        @Expect(pae.partialArrayLayout(), Z_MARK_ARRAY_PAIR_SECOND_WORD)
        @Expect(pae.isFinalizable(), true)

        // Striped mark stack set (8 stripes) + per-thread local stacks
        let stripesPtr = zMarkStripeSetCreate(8u64)
        let tlsPtr = zMarkTlsCreate(8u64)

        // Address stripe mapping uses 2 MiB granule bits
        @Expect(zMarkStripeSetStripeIndexForAddress(stripesPtr, 3u64 * Z_GRANULE_SIZE + 64u64), 3u64)
        @Expect(zMarkStripeSetStripeIndexForAddress(stripesPtr, 11u64 * Z_GRANULE_SIZE + 64u64), 3u64)

        // Push 200 entries into stripe 3:
        //   first chunk has capacity 128 -> fills & overflows to stripe 3
        //   second chunk has capacity 512 -> holds remaining 72 entries locally
        var i: UInt64 = 0u64
        while (i < 200u64) {
            let entry = ZMarkStackEntry.forObject(i * 16u64, true, true, true, false)
            @Expect(zMarkTlsPush(tlsPtr, stripesPtr, 3u64, entry, false), true)
            i = i + 1u64
        }
        // Exactly 1 overflowed chunk published to stripe 3 so far
        @Expect(zMarkStripeSetPopulation(stripesPtr), 1u64)

        // Flush publishes the second (72-entry) chunk as well
        @Expect(zMarkTlsFlush(tlsPtr, stripesPtr), true)
        @Expect(zMarkTlsIsEmpty(tlsPtr), true)
        @Expect(zMarkStripeSetPopulation(stripesPtr), 2u64)

        // Verify steal preference: overflowed chunk (entries 0..127) is stolen BEFORE
        // published chunk (entries 128..199)!
        var drained: UInt64 = 0u64
        var firstPoppedAddr: UInt64 = 0xFFFF_FFFFu64
        while (true) {
            let (ok, entry) = zMarkTlsPop(tlsPtr, stripesPtr, 3u64)
            if (!ok) { break }
            if (drained == 0u64) {
                firstPoppedAddr = entry.objectAddress()
            }
            drained = drained + 1u64
        }
        @Expect(drained, 200u64)
        // Top of first (128-entry) overflowed chunk was index 127 -> 127 * 16
        @Expect(firstPoppedAddr, 127u64 * 16u64)
        @Expect(zMarkStripeSetIsEmpty(stripesPtr), true)
        @Expect(zMarkTlsIsEmpty(tlsPtr), true)

        zMarkTlsDestroy(tlsPtr)
        zMarkStripeSetDestroy(stripesPtr)
    }

    @TestCase
    public func testTlabPassTailAndSlowAllocAccounting(): Unit {
        let sliceSize = 24u64 * 1024u64
        let backing = zRawCallocBytes(1u64, sliceSize)
        let startAddr = zBytePtrToU64(backing)

        var donor = ZAllocBuffer.create()
        @Expect(donor.fillProgressive(startAddr, sliceSize), true)
        let first = donor.allocate(2048u64)
        @Expect(first, startAddr)

        let nextRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZAllocBuffer>()))
        let nextPtr = CPointer<ZAllocBuffer>(nextRaw)
        unsafe { nextPtr.write(ZAllocBuffer.create()) }

        // Pass unused 22 KiB tail (6 KiB already zeroed + 16 KiB uncleared) to next carrier
        @Expect(donor.passTail(nextPtr), true)
        @Expect(donor.tlabFree(), 0u64)
        @Expect(donor.retire(false), 0u64) // donor has zero waste after handing tail off

        var nextBuf = unsafe { nextPtr.read() }
        @Expect(nextBuf.bounds.start, startAddr + 2048u64)
        @Expect(nextBuf.tlabSize(), sliceSize - 2048u64)
        @Expect(nextBuf.tlabReadySize(), 8192u64 - 2048u64)
        @Expect(nextBuf.isPrecleared(), true)

        let beforeLimit = nextBuf.refillWasteLimit
        nextBuf.recordSlowAllocation()
        @Expect(nextBuf.refillWasteLimit, beforeLimit + Z_TLAB_REFILL_WASTE_INCREMENT)
        @Expect(nextBuf.stats.slowAllocations, 1u64)

        // Age progression invariant: EDEN -> SURVIVOR_1 -> ... -> OLD at tenuring threshold
        @Expect(zPageAgeIsYoung(Z_PAGE_AGE_EDEN), true)
        @Expect(zPageAgeIsYoung(Z_PAGE_AGE_OLD), false)
        @Expect(zPageAgeNext(Z_PAGE_AGE_EDEN, 4u8), Z_PAGE_AGE_SURVIVOR_1)
        @Expect(zPageAgeNext(4u8, 4u8), Z_PAGE_AGE_OLD)

        zRawFreeBytes(nextRaw)
        zRawFreeBytes(backing)
    }

    @TestCase
    public func testBarrierRemapGenerationAllFiveBranchesAndRemsetColor(): Unit {
        var cfg = ZColorState.create(42u64, false)
        var youngFwd = ZForwardingTable.create(32u64 * Z_GRANULE_SIZE)
        var pt = ZPageTable.create(32u64 * Z_GRANULE_SIZE)

        let youngOff = ZOffset.make(3u64 * Z_GRANULE_SIZE + 0x40u64)
        let oldOff = ZOffset.make(7u64 * Z_GRANULE_SIZE + 0x80u64)
        let youngAddr = cfg.offsetToAddress(youngOff)
        let oldAddr = cfg.offsetToAddress(oldOff)

        // Register young & old pages in ZPageTable
        let pYRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let pORaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let pYPtr = CPointer<ZPage>(pYRaw)
        let pOPtr = CPointer<ZPage>(pORaw)
        var pY = ZPage()
        pY.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_EDEN, ZOffset.make(3u64 * Z_GRANULE_SIZE),
            Z_PAGE_SIZE_SMALL, 1u32, 0u32, UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
        var pO = ZPage()
        pO.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_OLD, ZOffset.make(7u64 * Z_GRANULE_SIZE),
            Z_PAGE_SIZE_SMALL, 1u32, 0u32, UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
        unsafe {
            pYPtr.write(pY)
            pOPtr.write(pO)
        }
        @Expect(pt.insert(pYPtr), true)
        @Expect(pt.insert(pOPtr), true)

        // Register young forwarding entry for granule 3
        let fwdRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZForwarding>()))
        let fwdPtr = CPointer<ZForwarding>(fwdRaw)
        var fwd = ZForwarding.create(ZOffset.make(3u64 * Z_GRANULE_SIZE), Z_PAGE_SIZE_SMALL,
            Z_OBJECT_ALIGNMENT_SMALL_SHIFT, 8u64, Z_PAGE_AGE_EDEN, Z_PAGE_AGE_SURVIVOR_1)
        unsafe { fwdPtr.write(fwd) }
        @Expect(youngFwd.insert(fwdPtr), true)

        let staleBoth = cfg.storeGood(youngAddr)
        let staleBothOldAddr = cfg.storeGood(oldAddr)
        let staleBothRem = cfg.color(youngAddr, cfg.loadGoodMask | cfg.markedYoung | cfg.markedOld | Z_POINTER_REMEMBERED_MASK)

        // Branch 1: flip young relocate only -> oldLoadGood == true => YOUNG
        cfg.flipYoungRelocateStart()
        @Expect(zBarrierRemapGeneration(staleBoth, youngFwd, cfg), Z_GEN_YOUNG)

        // Branch 2: flip young back, flip old relocate -> youngLoadGood == true => OLD
        cfg.flipYoungRelocateStart()
        cfg.flipOldRelocateStart()
        @Expect(zBarrierRemapGeneration(staleBoth, youngFwd, cfg), Z_GEN_OLD)

        // Branches 3, 4, 5: flip young relocate too -> neither old nor young load-good
        cfg.flipYoungRelocateStart()
        // Branch 3: both remembered bits set => OLD
        @Expect(zBarrierRemapGeneration(staleBothRem, youngFwd, cfg), Z_GEN_OLD)
        // Branch 4: address in youngForwardingTable => YOUNG
        @Expect(zBarrierRemapGeneration(staleBoth, youngFwd, cfg), Z_GEN_YOUNG)
        // Branch 5: address NOT in youngForwardingTable => OLD
        @Expect(zBarrierRemapGeneration(staleBothOldAddr, youngFwd, cfg), Z_GEN_OLD)

        // Remset barrier color helper: young target -> markGood, old target -> markYoungGood
        let remYoung = zBarrierColorRemsetGood(youngAddr, staleBoth, pt, cfg)
        let remOld = zBarrierColorRemsetGood(oldAddr, staleBothOldAddr, pt, cfg)
        @Expect(cfg.isMarkGood(remYoung), true)
        @Expect(cfg.isMarkedYoung(remOld), true)

        fwd.destroy()
        zRawFreeBytes(fwdRaw)
        zRawFreeBytes(pYRaw)
        zRawFreeBytes(pORaw)
        pt.destroy()
        youngFwd.destroy()
    }

    @TestCase
    public func testPageTableReplaceAndMarkColorHelpers(): Unit {
        var cfg = ZColorState.create(42u64, false)
        var pt = ZPageTable.create(16u64 * Z_GRANULE_SIZE)

        let p1Raw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let p2Raw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let p1Ptr = CPointer<ZPage>(p1Raw)
        let p2Ptr = CPointer<ZPage>(p2Raw)
        var p1 = ZPage()
        p1.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_EDEN, ZOffset.make(1u64 * Z_GRANULE_SIZE),
            Z_PAGE_SIZE_SMALL, 1u32, 0u32, UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
        var p2 = ZPage()
        p2.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_OLD, ZOffset.make(1u64 * Z_GRANULE_SIZE),
            Z_PAGE_SIZE_SMALL, 2u32, 0u32, UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
        unsafe {
            p1Ptr.write(p1)
            p2Ptr.write(p2)
        }

        @Expect(pt.insert(p1Ptr), true)
        let probeAddr = cfg.offsetToAddress(ZOffset.make(1u64 * Z_GRANULE_SIZE + 16u64))
        @Expect(zPagePtrToU64(pt.get(probeAddr, cfg)), zPagePtrToU64(p1Ptr))
        @Expect(pt.replace(p1Ptr, p2Ptr), true)
        @Expect(zPagePtrToU64(pt.get(probeAddr, cfg)), zPagePtrToU64(p2Ptr))

        // markOldGood preserves prior young-mark bit; markYoungGood preserves prior old-mark bit
        let prev = cfg.storeGood(probeAddr)
        @Expect(cfg.isRememberedExact(prev), true)
        @Expect(cfg.storeGoodOrNull(ZAddress.nullAddr()).isNull(), true)
        @Expect(cfg.storeGoodOrNull(probeAddr).raw, prev.raw)

        cfg.flipOldMarkStart()
        let mo = cfg.markOldGood(probeAddr, prev)
        @Expect(cfg.isMarkedOld(mo), true)
        @Expect(cfg.isMarkedYoung(mo), true) // preserved from prev

        cfg.flipYoungMarkStart()
        let my = cfg.markYoungGood(probeAddr, mo)
        @Expect(cfg.isMarkedYoung(my), true)
        @Expect(cfg.isMarkedOld(my), true) // preserved from mo

        pt.destroy()
        zRawFreeBytes(p1Raw)
        zRawFreeBytes(p2Raw)
    }

    @TestCase
    public func testAbiStructSizesAndOverflowWraparoundGuards(): Unit {
        // Exact @C struct layout sizes matching #371 & C++ runtime ABI
        @Expect(UInt64(sizeOf<ThreadGCDataMasks>()), 48u64)
        @Expect(UInt64(sizeOf<ZPage>()), 80u64)
        @Expect(UInt64(sizeOf<ZForwarding>()), 80u64)
        @Expect(UInt64(sizeOf<ZTLABBounds>()), 32u64)
        @Expect(UInt64(sizeOf<ZStoreBarrierEntry>()), 16u64)
        @Expect(UInt64(sizeOf<ZStoreBarrierBuffer>()), UInt64(Z_STORE_BARRIER_BUFFER_STRUCT_BYTES))
        @Expect(UInt64(sizeOf<ZMarkStripeStack>()), 16u64)
        @Expect(UInt64(sizeOf<ZMarkStackListNode>()), 16u64)
        @Expect(UInt64(sizeOf<ZMarkStripeStackList>()), 24u64)
        @Expect(UInt64(sizeOf<ZMarkStripe>()), 48u64)
        @Expect(UInt64(sizeOf<ZMarkStripeSet>()), 784u64)
        @Expect(UInt64(sizeOf<ZMarkThreadLocalStacks>()), 144u64)

        // Wraparound guards under @OverflowWrapping: huge size must NOT wrap zAlignUp to 0
        let cfg = ZColorState.create(42u64, false)
        var page = ZPage()
        page.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_EDEN, ZOffset.make(0u64),
            Z_PAGE_SIZE_SMALL, 1u32, 0u32, UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
        @Expect(page.allocObject(0xFFFF_FFFF_FFFF_FFFFu64, cfg.heapBase), 0u64)
        @Expect(page.used(), 0u64)

        let backing = zRawCallocBytes(1u64, 16384u64)
        var tlab = ZAllocBuffer.create()
        @Expect(tlab.fillProgressive(zBytePtrToU64(backing), 16384u64), true)
        @Expect(tlab.allocate(0xFFFF_FFFF_FFFF_FFFFu64), 0u64)
        @Expect(tlab.allocateFast(0xFFFF_FFFF_FFFF_FFFFu64), 0u64)
        @Expect(tlab.tlabUsed(), 0u64)
        @Expect(tlab.fill(0xFFFF_FFFF_FFFF_F000u64, 8192u64, 8192u64, false), false)
        zRawFreeBytes(backing)

        // Forwarding capacity overflow guard
        @Expect(zForwardingNEntries(1u64 << 62u64), 0u64)

        // Spillover worker-to-stripe mapping (zMarkStack.cpp:260-280)
        var set = ZMarkStripeSet()
        set.stripeCount = 4u64
        set.nstripesMask = 3u64
        // 6 workers across 4 stripes: workers 0..3 -> natural 0..3; spillover workers 4,5 -> 0, 2
        @Expect(set.stripeIndexForWorker(6u64, 0u64), 0u64)
        @Expect(set.stripeIndexForWorker(6u64, 3u64), 3u64)
        @Expect(set.stripeIndexForWorker(6u64, 4u64), 0u64)
        @Expect(set.stripeIndexForWorker(6u64, 5u64), 2u64)
    }

    // =========================================================================
    // 7. Stage-B Integration: ZPageList over `rt_mem.IntrusiveList`
    // =========================================================================

    @TestCase
    public func testZPageIntrusiveListLifecycle(): Unit {
        let listRaw = zRawCallocBytes(1u64, UInt64(sizeOf<IntrusiveList>()))
        let listPtr = CPointer<IntrusiveList>(listRaw)
        zPageListInit(listPtr)
        @Expect(zPageListIsEmpty(listPtr), true)
        @Expect(zPageListSize(listPtr), 0u64)
        @Expect(zPageListVerify(listPtr), true)

        // Allocate 3 off-heap ZPages and initialize their embedded IntrusiveNode @ offset 64
        let p0Raw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let p1Raw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let p2Raw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let p0 = CPointer<ZPage>(p0Raw)
        let p1 = CPointer<ZPage>(p1Raw)
        let p2 = CPointer<ZPage>(p2Raw)

        var d0 = ZPage()
        d0.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_EDEN, ZOffset.make(0u64), Z_PAGE_SIZE_SMALL, 1u32, 0u32, 10u32)
        d0.incLive(42u32, 0x1234_5678u64)
        var d1 = ZPage()
        d1.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_SURVIVOR_1, ZOffset.make(Z_GRANULE_SIZE), Z_PAGE_SIZE_SMALL, 2u32, 0u32, 10u32)
        d1.incLive(7u32, 0xABCD_0001u64)
        var d2 = ZPage()
        d2.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_OLD, ZOffset.make(2u64 * Z_GRANULE_SIZE), Z_PAGE_SIZE_SMALL, 3u32, 0u32, 10u32)
        d2.incLive(9u32, 0xDEAD_BEEFu64)
        unsafe {
            p0.write(d0)
            p1.write(d1)
            p2.write(d2)
        }
        zPageInitListNode(p0)
        zPageInitListNode(p1)
        zPageInitListNode(p2)
        // Linking/initializing listNode @ offset 64 MUST NOT overwrite liveBytes @ offset 56!
        @Expect(unsafe { p0.read() }.liveBytes, 0x1234_5678u64)
        @Expect(unsafe { p0.read() }.listNode.next, zPagePtrToU64(p0) + Z_PAGE_LIST_NODE_OFFSET)

        // Insert order: p1 (first), p0 (first -> [p0, p1]), p2 (last -> [p0, p1, p2])
        @Expect(zPageListInsertFirst(listPtr, p1), true)
        @Expect(zPageListInsertFirst(listPtr, p0), true)
        @Expect(zPageListInsertLast(listPtr, p2), true)
        @Expect(zPageListSize(listPtr), 3u64)
        @Expect(zPageListVerify(listPtr), true)
        @Expect(unsafe { p0.read() }.liveBytes, 0x1234_5678u64)
        @Expect(unsafe { p1.read() }.liveBytes, 0xABCD_0001u64)
        @Expect(unsafe { p2.read() }.liveBytes, 0xDEAD_BEEFu64)

        // Fail-closed double-insert guard must reject already-linked p1
        @Expect(zPageListInsertLast(listPtr, p1), false)
        @Expect(zPageListSize(listPtr), 3u64)

        // Walk order: p0 -> p1 -> p2 -> null
        let f0 = zPageListFirst(listPtr)
        let f1 = zPageListNext(listPtr, f0)
        let f2 = zPageListNext(listPtr, f1)
        let f3 = zPageListNext(listPtr, f2)
        @Expect(zPagePtrToU64(f0), zPagePtrToU64(p0))
        @Expect(zPagePtrToU64(f1), zPagePtrToU64(p1))
        @Expect(zPagePtrToU64(f2), zPagePtrToU64(p2))
        @Expect(f3.isNull(), true)

        // Middle remove p1 -> [p0, p2], verify integrity
        @Expect(zPageListRemove(listPtr, p1), true)
        @Expect(zPageListRemove(listPtr, p1), false) // second remove fails cleanly
        @Expect(zPageListSize(listPtr), 2u64)
        @Expect(zPageListVerify(listPtr), true)

        // Pop first (p0) & pop last (p2)
        @Expect(zPagePtrToU64(zPageListPopFirst(listPtr)), zPagePtrToU64(p0))
        @Expect(zPagePtrToU64(zPageListPopLast(listPtr)), zPagePtrToU64(p2))
        @Expect(zPageListIsEmpty(listPtr), true)
        @Expect(zPageListPopFirst(listPtr).isNull(), true)
        @Expect(zPageListVerify(listPtr), true)

        zRawFreeBytes(p0Raw)
        zRawFreeBytes(p1Raw)
        zRawFreeBytes(p2Raw)
        zRawFreeBytes(listRaw)
    }

    // =========================================================================
    // 8. Stage-B Integration: 4-Thread Hardware Atomic Contention Stress
    //    Verifies `rt_mem` hardware atomics (`lock cmpxchg`/`lock xadd`/`mfence`)
    //    under live multi-threaded contention across ZPage, ZForwarding, ZBarrier,
    //    and ZMarkStripeSet.
    // =========================================================================

    @TestCase
    public func testMultiThreadedHardwareAtomicsStress(): Unit {
        var cfg = ZColorState.create(42u64, false)
        let numWorkers: Int64 = 4

        // (A) 4 threads x 1,000 objects = 4,000 atomic bump allocations on one ZPage
        let allocsPerWorker: Int64 = 1000
        let objSize: UInt64 = 32u64
        let pageRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZPage>()))
        let pagePtr = CPointer<ZPage>(pageRaw)
        var page = ZPage()
        page.initPage(Z_PAGE_TYPE_SMALL, Z_PAGE_AGE_EDEN, ZOffset.make(0u64),
            Z_PAGE_SIZE_SMALL, 1u32, 0u32, UInt32(Z_OBJECT_ALIGNMENT_MEDIUM_DEFAULT_SHIFT))
        unsafe { pagePtr.write(page) }

        // Per-slot bitmap (4000 slots of UInt64) to detect any duplicate/overlapping offset
        let totalAllocs = numWorkers * allocsPerWorker
        let seenRaw = zRawCallocBytes(UInt64(totalAllocs), 8u64)
        let seenPtr = CPointer<UInt64>(seenRaw)
        let heapBase = cfg.heapBase

        let allocFutures = Array<Future<Int64>>(numWorkers, { _ =>
            spawn {
                var okCount: Int64 = 0
                var k: Int64 = 0
                while (k < allocsPerWorker) {
                    let addr = zPageAllocObjectAtomic(pagePtr, objSize, heapBase)
                    if (addr != 0u64) {
                        let slotIdx = Int64((addr - heapBase) / objSize)
                        if (slotIdx >= 0 && slotIdx < totalAllocs) {
                            let _ = atomicFetchAddU64(unsafe { seenPtr + slotIdx }, 1u64)
                            okCount = okCount + 1
                        }
                    }
                    k = k + 1
                }
                return okCount
            }
        })
        var totalOk: Int64 = 0
        for (f in allocFutures) {
            totalOk = totalOk + f.get()
        }
        @Expect(totalOk, totalAllocs)
        @Expect(unsafe { pagePtr.read() }.used(), UInt64(totalAllocs) * objSize)
        var s: Int64 = 0
        while (s < totalAllocs) {
            @Expect(unsafe { seenPtr.read(s) }, 1u64)
            s = s + 1
        }
        zRawFreeBytes(seenRaw)
        zRawFreeBytes(pageRaw)

        // (B) 4 threads racing on ZForwarding.insertIndex for the SAME 256 objects +
        //     4 threads racing on zForwardingClaimAtomic (exactly 1 winner!)
        let numObjs: Int64 = 256
        let srcStart = ZOffset.make(4u64 * Z_GRANULE_SIZE)
        let fwdRaw = zRawCallocBytes(1u64, UInt64(sizeOf<ZForwarding>()))
        let fwdPtr = CPointer<ZForwarding>(fwdRaw)
        var fwd = ZForwarding.create(
            srcStart, Z_PAGE_SIZE_SMALL, Z_OBJECT_ALIGNMENT_SMALL_SHIFT,
            UInt64(numObjs), Z_PAGE_AGE_EDEN, Z_PAGE_AGE_SURVIVOR_1
        )
        unsafe { fwdPtr.write(fwd) }

        let winnersRaw = zRawCallocBytes(UInt64(numWorkers * numObjs), 8u64)
        let winnersPtr = CPointer<UInt64>(winnersRaw)
        let claimCountRaw = zRawCallocBytes(1u64, 8u64)
        let claimCountPtr = CPointer<UInt64>(claimCountRaw)

        let fwdFutures = Array<Future<Int64>>(numWorkers, { tid =>
            spawn {
                if (zForwardingClaimAtomic(fwdPtr)) {
                    let _ = atomicFetchAddU64(claimCountPtr, 1u64)
                }
                let fCopy = unsafe { fwdPtr.read() }
                var j: Int64 = 0
                while (j < numObjs) {
                    let fromOff = ZOffset.make(srcStart.raw + UInt64(j) * 64u64)
                    // Each thread proposes a distinct candidate destination offset
                    let candidateTo = ZOffset.make(
                        (10u64 + UInt64(tid)) * Z_GRANULE_SIZE + UInt64(j) * 64u64
                    )
                    let (_, startCur) = fCopy.first(fCopy.indexOf(fromOff))
                    let winner = fCopy.insertIndex(fCopy.indexOf(fromOff), candidateTo, startCur)
                    unsafe { winnersPtr.write(tid * numObjs + j, winner.raw) }
                    j = j + 1
                }
                return 0
            }
        })
        for (f in fwdFutures) {
            let _ = f.get()
        }
        // Exactly 1 worker won zForwardingClaimAtomic
        @Expect(atomicLoadAcquireU64(claimCountPtr), 1u64)
        @Expect(zForwardingIsClaimedAtomic(fwdPtr), true)
        // Every thread observed the EXACT SAME winner for each of the 256 objects
        let fFinal = unsafe { fwdPtr.read() }
        var j: Int64 = 0
        while (j < numObjs) {
            let fromOff = ZOffset.make(srcStart.raw + UInt64(j) * 64u64)
            let (found, tableTo, _) = fFinal.findOffset(fromOff)
            @Expect(found, true)
            var t: Int64 = 0
            while (t < numWorkers) {
                @Expect(unsafe { winnersPtr.read(t * numObjs + j) }, tableTo.raw)
                t = t + 1
            }
            j = j + 1
        }
        zRawFreeBytes(claimCountRaw)
        zRawFreeBytes(winnersRaw)
        fwd.destroy()
        zRawFreeBytes(fwdRaw)

        // (C) 4 threads racing on zBarrierSelfHealLoadGood on 64 shared load-bad slots
        let numSlots: Int64 = 64
        let slotsRaw = zRawCallocBytes(UInt64(numSlots), 8u64)
        let slotsPtr = CPointer<UInt64>(slotsRaw)
        let origAddr = cfg.offsetToAddress(ZOffset.make(2u64 * Z_GRANULE_SIZE + 64u64))
        let newAddr = cfg.offsetToAddress(ZOffset.make(8u64 * Z_GRANULE_SIZE + 64u64))
        let stalePtr = cfg.storeGood(origAddr)
        var sl: Int64 = 0
        while (sl < numSlots) {
            atomicStoreU64(unsafe { slotsPtr + sl }, stalePtr.raw, MEMORY_ORDER_RELAXED)
            sl = sl + 1
        }
        cfg.flipYoungRelocateStart()
        let goodHealPtr = cfg.loadGood(newAddr, stalePtr)
        let cfgSnap = cfg
        let healWinsRaw = zRawCallocBytes(1u64, 8u64)
        let healWinsPtr = CPointer<UInt64>(healWinsRaw)
        let healFutures = Array<Future<Int64>>(numWorkers, { _ =>
            spawn {
                var idx: Int64 = 0
                while (idx < numSlots) {
                    if (zBarrierSelfHealLoadGood(unsafe { slotsPtr + idx }, stalePtr, goodHealPtr, false, cfgSnap)) {
                        let _ = atomicFetchAddU64(healWinsPtr, 1u64)
                    }
                    idx = idx + 1
                }
                return 0
            }
        })
        for (f in healFutures) {
            let _ = f.get()
        }
        // Exactly 1 CAS winner per slot (64 total) and every slot is load-good -> newAddr
        @Expect(atomicLoadAcquireU64(healWinsPtr), UInt64(numSlots))
        sl = 0
        while (sl < numSlots) {
            let v = ZPointer.make(atomicLoadAcquireU64(unsafe { slotsPtr + sl }))
            @Expect(cfgSnap.isLoadGood(v), true)
            @Expect(cfgSnap.uncolor(v).raw, newAddr.raw)
            sl = sl + 1
        }
        zRawFreeBytes(healWinsRaw)
        zRawFreeBytes(slotsRaw)

        // (D) 4-thread SIMULTANEOUS concurrent push + pop (`zMarkStripeSetPublish` +
        //     `zMarkStripeSetSteal`) stress: 4 threads each publish 250 tagged chunks
        //     (1,000 total) AND concurrently steal/verify/destroy chunks in real time,
        //     proving zero ABA, zero concurrent-pop UAF, zero lost, zero duplicate!
        let stripesPtr = zMarkStripeSetCreate(4u64)
        let chunksPerWorker: Int64 = 250
        let totalChunks = numWorkers * chunksPerWorker
        let chunkSeenRaw = zRawCallocBytes(UInt64(totalChunks), 8u64)
        let chunkSeenPtr = CPointer<UInt64>(chunkSeenRaw)
        let stolenTotalRaw = zRawCallocBytes(1u64, 8u64)
        let stolenTotalPtr = CPointer<UInt64>(stolenTotalRaw)
        let producersDoneRaw = zRawCallocBytes(1u64, 8u64)
        let producersDonePtr = CPointer<UInt64>(producersDoneRaw)

        let markFutures = Array<Future<Int64>>(numWorkers, { tid =>
            spawn {
                var c: Int64 = 0
                while (c < chunksPerWorker) {
                    let uniqueId = UInt64(tid * chunksPerWorker + c)
                    let st = zMarkStackCreate(true)
                    let entry = ZMarkStackEntry.forObject(uniqueId * 16u64, true, true, true, false)
                    let _ = zMarkStackPush(st, entry)
                    let _ = zMarkStripeSetPublish(stripesPtr, 1u64, st, (c & 1) == 0)

                    // Immediately compete to steal & reclaim a chunk concurrently with other workers
                    let stolen = zMarkStripeSetSteal(stripesPtr, 1u64)
                    if (!stolen.isNull()) {
                        let (ok, poppedEntry) = zMarkStackPop(stolen)
                        if (ok) {
                            let id = Int64(poppedEntry.objectAddress() >> 4u64)
                            if (id >= 0 && id < totalChunks) {
                                let _ = atomicFetchAddU64(unsafe { chunkSeenPtr + id }, 1u64)
                                let _ = atomicFetchAddU64(stolenTotalPtr, 1u64)
                            }
                        }
                        zMarkStackDestroy(stolen)
                    }
                    c = c + 1
                }
                let _ = atomicFetchAddU64(producersDonePtr, 1u64)
                // Keep competing to drain all remaining chunks until all producers done & stripe empty
                while (true) {
                    let stolen = zMarkStripeSetSteal(stripesPtr, 1u64)
                    if (!stolen.isNull()) {
                        let (ok, poppedEntry) = zMarkStackPop(stolen)
                        if (ok) {
                            let id = Int64(poppedEntry.objectAddress() >> 4u64)
                            if (id >= 0 && id < totalChunks) {
                                let _ = atomicFetchAddU64(unsafe { chunkSeenPtr + id }, 1u64)
                                let _ = atomicFetchAddU64(stolenTotalPtr, 1u64)
                            }
                        }
                        zMarkStackDestroy(stolen)
                    } else if (atomicLoadAcquireU64(producersDonePtr) >= UInt64(numWorkers)) {
                        // Re-check once after producersDone observed
                        let last = zMarkStripeSetSteal(stripesPtr, 1u64)
                        if (last.isNull()) { break }
                        let (ok, poppedEntry) = zMarkStackPop(last)
                        if (ok) {
                            let id = Int64(poppedEntry.objectAddress() >> 4u64)
                            if (id >= 0 && id < totalChunks) {
                                let _ = atomicFetchAddU64(unsafe { chunkSeenPtr + id }, 1u64)
                                let _ = atomicFetchAddU64(stolenTotalPtr, 1u64)
                            }
                        }
                        zMarkStackDestroy(last)
                    }
                }
                return 0
            }
        })
        for (f in markFutures) {
            let _ = f.get()
        }
        @Expect(atomicLoadAcquireU64(stolenTotalPtr), UInt64(totalChunks))
        @Expect(zMarkStripeSetIsEmpty(stripesPtr), true)
        @Expect(zMarkStripeSetPopulation(stripesPtr), 0u64)
        var cid: Int64 = 0
        while (cid < totalChunks) {
            @Expect(unsafe { chunkSeenPtr.read(cid) }, 1u64)
            cid = cid + 1
        }
        zRawFreeBytes(producersDoneRaw)
        zRawFreeBytes(stolenTotalRaw)
        zRawFreeBytes(chunkSeenRaw)
        zMarkStripeSetDestroy(stripesPtr)
    }

    @TestCase
    func testCompilerVisibleZgcGlobalsAndHeapRanges(): Unit {
        @Expect(g_cjLoadShift, 16u64)
        @Expect(g_cjFixedLoadShift16, 16u32)
        @Expect(g_cjStoreBarrierBufferCurrentOffset, UInt64(Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET))
        @Expect(g_cjStoreBarrierBufferBufferOffset, 0u64)
        @Expect(g_cjStoreBarrierEntrySize, 16u64)
        @Expect(g_cjStoreBarrierEntryPOffset, 0u64)
        @Expect(g_cjStoreBarrierEntryPrevOffset, 8u64)

        var cfg = ZColorState.create(42u64, false)
        zGlobalsPublishMasks(cfg)
        @Expect(g_cjLoadGoodMask, cfg.loadGoodMask)
        @Expect(g_cjLoadBadMask, cfg.loadBadMask)
        @Expect(g_cjMarkGoodMask, cfg.markGoodMask)
        @Expect(g_cjMarkBadMask, cfg.markBadMask)
        @Expect(g_cjStoreGoodMask, cfg.storeGoodMask)
        @Expect(g_cjStoreBadMask, cfg.storeBadMask)

        cfg.flipYoungMarkStart()
        cfg.flipYoungRelocateStart()
        zGlobalsPublishMasks(cfg)
        @Expect(g_cjLoadGoodMask, cfg.loadGoodMask)
        @Expect(g_cjStoreGoodMask, cfg.storeGoodMask)

        let base: UInt64 = 1u64 << 42u64
        let end: UInt64 = base + (64u64 * 1024u64 * 1024u64)
        zGlobalsPublishHeapRange(base, end)
        @Expect(g_cjHeapRangeCount, 1u64)
        @Expect(g_cjHeapStart, base)
        @Expect(g_cjHeapEnd, end)
        @Expect(g_cjHeapRangeStart.slots[0], base)
        @Expect(g_cjHeapRangeEnd.slots[0], end)
        @Expect(zGlobalsIsHeapAddress(base), true)
        @Expect(zGlobalsIsHeapAddress(base + 4096u64), true)
        @Expect(zGlobalsIsHeapAddress(end - 8u64), true)
        @Expect(zGlobalsIsHeapAddress(base - 8u64), false)
        @Expect(zGlobalsIsHeapAddress(end), false)
        @Expect(zGlobalsIsHeapAddress(0u64), false)

        zGlobalsClearHeapRanges()
        @Expect(g_cjHeapRangeCount, 0u64)
        @Expect(zGlobalsIsHeapAddress(base + 4096u64), false)
    }
}
