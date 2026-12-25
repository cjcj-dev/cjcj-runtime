// Pure-Cangjie ZGC Page Table (2 MiB Granule Map -> CPointer<ZPage>)
//
// HotSpot ZGC anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zPageTable.hpp:31-70
//   - reference/jdk/src/hotspot/share/gc/z/zPageTable.inline.hpp:43-76
//   - reference/jdk/src/hotspot/share/gc/z/zPageTable.cpp:36-70
//
// Cangjie C++ ZGC runtime anchors:
//   - wt_007_rt_int/runtime/src/Heap/z/zPageTable.hpp:18-63
//   - wt_007_rt_int/runtime/src/Heap/z/zPageTable.inline.hpp:15-80

package rt_zgc

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zPagePtrToU64(page: CPointer<ZPage>): UInt64 {
    return UInt64(page.toUIntNative())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zU64ToPagePtr(raw: UInt64): CPointer<ZPage> {
    if (raw == 0u64) {
        return CPointer<ZPage>()
    }
    return CPointer<ZPage>(zU64ToBytePtr(raw))
}

public struct ZPageTable {
    public var map: ZGranuleMap = ZGranuleMap()

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(maxOffset: UInt64): ZPageTable {
        var pt = ZPageTable()
        pt.map = ZGranuleMap.create(maxOffset)
        return pt
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func fromBuffer(buf: CPointer<UInt64>, slotCount: UInt64): ZPageTable {
        var pt = ZPageTable()
        pt.map = ZGranuleMap.fromBuffer(buf, slotCount)
        return pt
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
    public func count(): UInt64 {
        return map.size()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func at(index: UInt64): CPointer<ZPage> {
        return zU64ToPagePtr(map.at(index))
    }

    // ZPageTable::get (zPageTable.inline.hpp:16-22; HotSpot zPageTable.inline.hpp:43-50)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func getUnsafe(addr: ZAddressUnsafe, cfg: ZColorState): CPointer<ZPage> {
        if (addr.isNull() || (addr.raw - cfg.heapBase) >= cfg.offsetMax) {
            return CPointer<ZPage>()
        }
        return zU64ToPagePtr(map.get(cfg.addressUnsafeToOffset(addr)))
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func get(addr: ZAddress, cfg: ZColorState): CPointer<ZPage> {
        return getUnsafe(addr.toUnsafe(), cfg)
    }

    // ZPageTable::is_in (zPageTable.inline.hpp:34-38)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isIn(addr: ZAddressUnsafe, cfg: ZColorState): Bool {
        let pagePtr = getUnsafe(addr, cfg)
        if (pagePtr.isNull()) {
            return false
        }
        let page = unsafe { pagePtr.read() }
        return page.isInOffset(cfg.addressUnsafeToOffset(addr))
    }

    // ZPageTable::insert (HotSpot zPageTable.cpp:42-50): release-publish across all granules of page
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func insert(pagePtr: CPointer<ZPage>): Bool {
        if (pagePtr.isNull()) {
            return false
        }
        let page = unsafe { pagePtr.read() }
        return map.releasePutRange(page.start(), page.size(), zPagePtrToU64(pagePtr))
    }

    // ZPageTable::remove (HotSpot zPageTable.cpp:52-58)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func remove(pagePtr: CPointer<ZPage>): Bool {
        if (pagePtr.isNull()) {
            return false
        }
        let page = unsafe { pagePtr.read() }
        return map.putRange(page.start(), page.size(), 0u64)
    }

    // ZPageTable::replace (HotSpot zPageTable.cpp:60-68)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func replace(oldPagePtr: CPointer<ZPage>, newPagePtr: CPointer<ZPage>): Bool {
        if (oldPagePtr.isNull() || newPagePtr.isNull()) {
            return false
        }
        let oldPage = unsafe { oldPagePtr.read() }
        let newPage = unsafe { newPagePtr.read() }
        if (oldPage.vmemStart != newPage.vmemStart || oldPage.vmemSize != newPage.vmemSize) {
            return false
        }
        return map.releasePutRange(newPage.start(), newPage.size(), zPagePtrToU64(newPagePtr))
    }
}

// Deduplicating page table iterator (zPageTable.inline.hpp:47-60; HotSpot zPageTable.inline.hpp:64-75)
// Medium/large pages span multiple consecutive granules; skip repeated pointers.
public struct ZPageTableIterator {
    public var iter: ZGranuleMapIterator = ZGranuleMapIterator()
    public var prevRaw: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(table: ZPageTable): ZPageTableIterator {
        var it = ZPageTableIterator()
        it.iter = ZGranuleMapIterator.create(table.map)
        it.prevRaw = 0u64
        return it
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func next(): (Bool, CPointer<ZPage>) {
        while (true) {
            let (hasMore, entry) = iter.next()
            if (!hasMore) {
                return (false, CPointer<ZPage>())
            }
            if (entry != 0u64 && entry != prevRaw) {
                prevRaw = entry
                return (true, zU64ToPagePtr(entry))
            }
        }
        return (false, CPointer<ZPage>())
    }
}
