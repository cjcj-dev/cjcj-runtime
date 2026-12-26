// Executable suite for rt_zgc_cycle. Usage: rt_zgc_cycle_test <test-name>
// Each test builds its own heap; run_tests.sh runs every test in a separate process.

import rt_sys.{vmemCommitAnon, sysSchedYield}
import rt_zgc.{zU64ToU64Ptr}
import rt_zgc_cycle.*

const KIB: UInt64 = 1024u64
const MIB: UInt64 = 1024u64 * 1024u64

var failures: Int64 = 0
var checks: Int64 = 0

func check(ok: Bool, what: String): Unit {
    checks++
    if (!ok) {
        failures++
        println("  FAIL ${what}")
    }
}

func eq(actual: UInt64, expected: UInt64, what: String): Unit {
    check(actual == expected, "${what}: got ${actual}, want ${expected}")
}

// Native TypeInfo records, laid out as rt_obj's 64-bit TypeInfo mirror.
struct Types {
    let node: UInt64    // class { ref a @8; ref b @16; u64 id @24 }
    let nodes: UInt64   // Array<node>
    let bytes: UInt64   // Array<UInt8>

    init() {
        let block = vmemCommitAnon(4096u64)
        node = block
        nodes = block + 256u64
        bytes = block + 512u64
        let byteType = block + 768u64
        make(node, 0x80u64, 1u64, 24u64, 0x8000_0000_0000_0003u64, 0u64)
        make(nodes, 0x82u64, 1u64, 8u64, 0u64, node)
        make(byteType, 5u64, 0u64, 1u64, 0u64, 0u64)
        make(bytes, 0x82u64, 0u64, 1u64, 0u64, byteType)
    }

    static func make(ti: UInt64, kind: UInt64, flag: UInt64, size: UInt64, gctib: UInt64, component: UInt64): Unit {
        zSt8(ti + 8u64, kind)
        zSt8(ti + 9u64, flag)
        zSt32(ti + 12u64, size)
        zSt(ti + 16u64, gctib)
        zSt(ti + 64u64, component)
    }
}

func newNode(m: UInt64, t: Types, id: UInt64): UInt64 {
    let obj = zMutatorAlloc(m, t.node, 0u64)
    if (obj != 0u64) {
        zSt(obj + 24u64, id)
    }
    return obj
}

func ageOf(h: UInt64, obj: UInt64): UInt64 {
    let d = zPageOf(h, obj)
    return if (d == 0u64) { 255u64 } else { zLd8(d + ZP_AGE) }
}

// Collections for single-threaded tests: the mutator parks while the driver runs.
func minor(d: ZDriver, m: UInt64): Unit {
    zMutatorPark(m)
    check(d.collectMinor(), "minor collection completes")
    zMutatorResume(m)
}

func major(d: ZDriver, m: UInt64): Unit {
    zMutatorPark(m)
    check(d.collectMajor(), "major collection completes")
    zMutatorResume(m)
}

func finish(h: UInt64, m: UInt64): Unit {
    eq(zLd(h + ZH_STAT_BAD_REFS), 0u64, "references outside live pages")
    zMutatorPark(m)
    zHeapDestroy(h)
}

func testPages(): Unit {
    let h = zHeapCreate(128u64 * MIB, 512u64 * MIB, 1u64)
    check(h != 0u64, "heap created")
    let a = ZPageAllocator(h)
    let s1 = a.allocPage(0u8, 0u64, 0u8)
    let s2 = a.allocPage(0u8, 0u64, 0u8)
    let med = a.allocPage(1u8, 0u64, 0u8)
    let big = a.allocPage(2u8, 5u64 * MIB, 0u8)
    check(s1 != 0u64 && s2 != 0u64 && med != 0u64 && big != 0u64, "all page types allocate")
    eq(zLd(s1 + ZP_SIZE), 2u64 * MIB, "small page size")
    eq(zLd(med + ZP_SIZE), 32u64 * MIB, "medium page size")
    eq(zLd(big + ZP_SIZE), 6u64 * MIB, "large page size rounds up to granules")
    eq(a.used(), 42u64 * MIB, "used bytes")
    eq(a.cache.misses(), 4u64, "cold allocations miss")
    eq(a.cache.hits(), 0u64, "no hits yet")
    let start = zLd(s1 + ZP_START)
    zSt(zAddressOf(h, start), 77u64)

    a.freePage(s1)
    eq(a.cache.extents(), 1u64, "one cached extent")
    let again = a.allocPage(0u8, 0u64, 0u8)
    eq(a.cache.hits(), 1u64, "warm allocation hits")
    eq(zLd(again + ZP_START), start, "hit reuses the cached range")
    a.freePage(again)
    a.freePage(s2)
    a.freePage(med)
    a.freePage(big)
    eq(a.cache.extents(), 1u64, "neighbours coalesce into one extent")
    eq(a.cache.bytes(), 42u64 * MIB, "everything is cached")
    let split = a.allocPage(0u8, 0u64, 0u8)
    check(zLd(h + ZH_STAT_SPLITS) >= 1u64, "larger extent is split")
    eq(a.cache.bytes(), 40u64 * MIB, "split leaves the remainder cached")
    a.freePage(split)

    eq(a.cache.evict(10u64 * MIB), 10u64 * MIB, "partial uncommit")
    eq(a.capacity(), 32u64 * MIB, "capacity shrinks")
    eq(a.cache.evict(1024u64 * MIB), 32u64 * MIB, "uncommit stops at the cache size")
    eq(a.capacity(), 0u64, "nothing committed")
    let fresh = a.allocPage(0u8, 0u64, 0u8)
    eq(zLd(zAddressOf(h, zLd(fresh + ZP_START))), 0u64, "recommitted memory reads zero")
    a.freePage(fresh)
    check(a.allocPage(2u8, 130u64 * MIB, 0u8) == 0u64, "capacity limit refuses")
    let whole = a.allocPage(2u8, 128u64 * MIB, 0u8)
    check(whole != 0u64, "cached memory is uncommitted to satisfy a full-size page")
    eq(a.capacity(), 128u64 * MIB, "capacity never exceeds the limit")
    zHeapDestroy(h)
}

func testMinor(): Unit {
    let h = zHeapCreate(64u64 * MIB, 512u64 * MIB, 2u64)
    let t = Types()
    let m = zMutatorCreate(h, 8u64)
    let d = ZDriver(h)
    zMutatorResume(m)
    let a = newNode(m, t, 11u64)
    let b = newNode(m, t, 22u64)
    zFieldStore(m, a + 8u64, b)
    zRootSet(m, 0u64, a)
    var i: UInt64 = 0u64
    while (i < 100000u64) { // 3.2 MB of garbage over two pages
        let _ = newNode(m, t, 99u64)
        i++
    }
    let usedBefore = zLd(h + ZH_USED)
    let colorBefore = zColor(h)
    minor(d, m)
    let colorAfter = zColor(h)
    check(colorBefore.markedYoung != colorAfter.markedYoung, "young mark color flips")
    check(colorBefore.remapped != colorAfter.remapped, "remap color flips")
    check(colorBefore.remembered != colorAfter.remembered, "remembered color flips")
    check(colorBefore.markedOld == colorAfter.markedOld, "old mark color is untouched by a minor")
    eq(zLd(h + ZH_STAT_PAUSES), 3u64, "three pauses")
    eq(zLd(h + ZH_STAT_ARRIVALS), 3u64, "one handshake arrival per pause")
    eq(zLd(h + ZH_STAT_MARKED), 2u64, "only reachable objects are marked")
    check(zLd(h + ZH_USED) < usedBefore, "garbage pages are reclaimed")
    eq(zLd(h + ZH_USED), 2u64 * MIB, "one survivor page remains")
    let a1 = zRootGet(m, 0u64)
    check(a1 != a, "object moved")
    eq(ageOf(h, a1), 1u64, "eden object is now a survivor")
    eq(zLd(a1 + 24u64), 11u64, "payload survives")
    eq(zTypeInfoOf(a1), t.node, "StateWord survives")
    let b1 = zFieldLoad(m, a1 + 8u64)
    eq(ageOf(h, b1), 1u64, "child is on a live survivor page")
    eq(zLd(b1 + 24u64), 22u64, "child payload")
    check((zColor(h).loadBadMask & zLd(a1 + 8u64)) == 0u64, "load barrier healed the field")
    minor(d, m)
    minor(d, m)
    let a2 = zRootGet(m, 0u64)
    eq(ageOf(h, a2), 15u64, "survivor is promoted to old")
    eq(zLd(zFieldLoad(m, a2 + 8u64) + 24u64), 22u64, "promoted child payload")
    eq(zLd(h + ZH_STAT_PROMOTED), 2u64, "both objects were promoted")
    finish(h, m)
}

func testRemset(): Unit {
    let h = zHeapCreate(64u64 * MIB, 512u64 * MIB, 2u64)
    let t = Types()
    let m = zMutatorCreate(h, 8u64)
    let d = ZDriver(h)
    let rs = ZRememberedSet(h)
    zMutatorResume(m)
    zRootSet(m, 0u64, newNode(m, t, 1u64))
    minor(d, m)
    minor(d, m)
    minor(d, m)
    let a = zRootGet(m, 0u64)
    eq(ageOf(h, a), 15u64, "holder is old")
    let y = newNode(m, t, 42u64)
    check(!rs.remember(y, y + 8u64), "young holders are not remembered")
    zFieldStore(m, a + 8u64, y) // the only reference to y
    let scannedBefore = zLd(h + ZH_STAT_REMSET_SCANNED)
    minor(d, m)
    check(zLd(h + ZH_STAT_REMSET_SCANNED) > scannedBefore, "remembered field is scanned")
    let y1 = zFieldLoad(m, zRootGet(m, 0u64) + 8u64)
    check(zPageOf(h, y1) != 0u64, "old-to-young target survives on a live page")
    check(y1 != y, "old-to-young reference is remapped")
    eq(ageOf(h, y1), 1u64, "target is a survivor")
    eq(zLd(y1 + 24u64), 42u64, "target payload")
    check(rs.isRemembered(a + 8u64), "field stays remembered while its target is young")
    check(!rs.isRememberedPrevious(a + 8u64), "previous bit is consumed")
    minor(d, m)
    minor(d, m)
    minor(d, m)
    let y2 = zFieldLoad(m, zRootGet(m, 0u64) + 8u64)
    eq(ageOf(h, y2), 15u64, "target is promoted")
    eq(zLd(y2 + 24u64), 42u64, "promoted target payload")
    check(!rs.isRemembered(a + 8u64), "field is forgotten once its target is old")
    finish(h, m)
}

func testRemsetCopyAndClear(): Unit {
    let block = vmemCommitAnon(4096u64)
    let current = zU64ToU64Ptr(block)
    let previous = zU64ToU64Ptr(block + 128u64)
    zSt(block, 0x5u64)
    zSt(block + 8u64, 0x3u64)
    zSt(block + 128u64, 0x8u64)
    zSt(block + 136u64, 0x4u64)

    check(zRememberedSetLiveCopyAndClear(current, previous, 65u64) == 1u64, "copy-and-clear accepts bitmap")
    eq(zLd(block), 0u64, "copy-and-clear clears full current word")
    eq(zLd(block + 128u64), 0xDu64, "copy-and-clear ORs full word into previous")
    eq(zLd(block + 8u64), 0x2u64, "copy-and-clear preserves tail padding")
    eq(zLd(block + 136u64), 0x5u64, "copy-and-clear ORs valid tail bits")

    check(zRememberedSetLiveCopyAndClear(current, previous, 65u64) == 1u64, "copy-and-clear handles empty valid tail")
    eq(zLd(block + 8u64), 0x2u64, "empty valid tail does not disturb padding")
}

// Root 0 holds a table; entry i heads a two-node chain with ids i and i + 1000000.
func fillTable(m: UInt64, t: Types, count: UInt64): Bool {
    let table = zMutatorAlloc(m, t.nodes, count)
    if (table == 0u64) {
        return false
    }
    zRootSet(m, 0u64, table)
    var i: UInt64 = 0u64
    while (i < count) {
        let head = newNode(m, t, i)
        let tail = newNode(m, t, i + 1000000u64)
        if (head == 0u64 || tail == 0u64) {
            return false
        }
        zFieldStore(m, head + 8u64, tail)
        zFieldStore(m, table + 16u64 + i * 8u64, head)
        i++
    }
    return true
}

func verifyTable(h: UInt64, m: UInt64, count: UInt64, stride: UInt64, what: String): Unit {
    let table = zRootGet(m, 0u64)
    var bad: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (i < count) {
        let head = zFieldLoad(m, table + 16u64 + i * 8u64)
        if (i % stride != 0u64) {
            if (head != 0u64) { bad++ }
        } else if (head == 0u64 || zPageOf(h, head) == 0u64 || zLd(head + 24u64) != i) {
            bad++
        } else {
            let tail = zFieldLoad(m, head + 8u64)
            if (tail == 0u64 || zPageOf(h, tail) == 0u64 || zLd(tail + 24u64) != i + 1000000u64) { bad++ }
        }
        i++
    }
    eq(bad, 0u64, "${what}: damaged entries")
}

func dropAllBut(m: UInt64, count: UInt64, stride: UInt64): Unit {
    let table = zRootGet(m, 0u64)
    var i: UInt64 = 0u64
    while (i < count) {
        if (i % stride != 0u64) {
            zFieldStore(m, table + 16u64 + i * 8u64, 0u64)
        }
        i++
    }
}

func testMajor(): Unit {
    let h = zHeapCreate(128u64 * MIB, 512u64 * MIB, 1u64)
    let t = Types()
    let m = zMutatorCreate(h, 8u64)
    let d = ZDriver(h)
    zMutatorResume(m)
    let count = 200000u64
    check(fillTable(m, t, count), "table fits")
    minor(d, m)
    minor(d, m)
    minor(d, m)
    verifyTable(h, m, count, 1u64, "after promotion")
    eq(ageOf(h, zFieldLoad(m, zRootGet(m, 0u64) + 16u64)), 15u64, "entries are old")
    dropAllBut(m, count, 8u64)
    let used = zLd(h + ZH_USED)
    minor(d, m)
    check(zLd(h + ZH_USED) >= used, "a minor collection does not reclaim old garbage")
    let y = newNode(m, t, 7777u64)
    zFieldStore(m, zFieldLoad(m, zRootGet(m, 0u64) + 16u64) + 16u64, y)
    let relocated = zLd(h + ZH_STAT_RELOCATED)
    let before = zColor(h)
    let entry = zFieldLoad(m, zRootGet(m, 0u64) + 16u64)
    major(d, m)
    check(before.markedOld != zColor(h).markedOld, "old mark color flips")
    // 7/8 of the 12.8 MB of nodes died; the table alone keeps a 32 MiB medium page in use.
    check(used - zLd(h + ZH_USED) >= 8u64 * MIB, "old garbage is reclaimed")
    check(zLd(h + ZH_STAT_RELOCATED) - relocated >= count / 4u64, "old objects are relocated")
    check(zFieldLoad(m, zRootGet(m, 0u64) + 16u64) != entry, "old entry moved")
    verifyTable(h, m, count, 8u64, "after major")
    let held = zFieldLoad(m, zFieldLoad(m, zRootGet(m, 0u64) + 16u64) + 16u64)
    eq(zLd(held + 24u64), 7777u64, "young object held by a relocated old object")
    minor(d, m)
    minor(d, m)
    major(d, m)
    verifyTable(h, m, count, 8u64, "after second major")
    let kept = zFieldLoad(m, zFieldLoad(m, zRootGet(m, 0u64) + 16u64) + 16u64)
    check(zPageOf(h, kept) != 0u64, "remembered bit moved with the old object")
    eq(zLd(kept + 24u64), 7777u64, "payload after second major")
    finish(h, m)
}

func testInPlace(): Unit {
    let h = zHeapCreate(8u64 * MIB, 512u64 * MIB, 1u64)
    let t = Types()
    let m = zMutatorCreate(h, 8u64)
    let d = ZDriver(h)
    zMutatorResume(m)
    let count = 30000u64 // about 2.2 MB
    check(fillTable(m, t, count), "table fits")
    dropAllBut(m, count, 2u64)
    while (newNode(m, t, 5u64) != 0u64) {} // exhaust the heap
    eq(zLd(h + ZH_USED), 8u64 * MIB, "heap is full")
    minor(d, m)
    check(zLd(h + ZH_STAT_IN_PLACE) + zLd(h + ZH_STAT_FREED_PAGES) > 0u64, "collection makes progress")
    verifyTable(h, m, count, 2u64, "after minor at the limit")
    // Fill again with half-live pages so that no page is empty and none is free.
    let inPlace = zLd(h + ZH_STAT_IN_PLACE)
    var last: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (true) {
        let n = newNode(m, t, i)
        if (n == 0u64) { break }
        if (i % 2u64 == 0u64) {
            zFieldStore(m, n + 8u64, last)
            last = n
        }
        i++
    }
    zRootSet(m, 1u64, last)
    minor(d, m)
    check(zLd(h + ZH_STAT_IN_PLACE) > inPlace, "young pages are compacted in place")
    verifyChain(h, m, i, "after in-place young compaction")
    verifyTable(h, m, count, 2u64, "table after in-place young compaction")
    minor(d, m)
    minor(d, m)
    verifyChain(h, m, i, "after promotion at the limit")
    // Drop three quarters of the old table, refill the heap, and force an old compaction.
    dropAllBut(m, count, 8u64)
    zRootSet(m, 2u64, newNode(m, t, 123u64))
    while (newNode(m, t, 5u64) != 0u64) {}
    let oldInPlace = zLd(h + ZH_STAT_IN_PLACE)
    major(d, m)
    verifyTable(h, m, count, 8u64, "table after major at the limit")
    verifyChain(h, m, i, "chain after major at the limit")
    println("  in-place pages: young=${oldInPlace} major=${zLd(h + ZH_STAT_IN_PLACE) - oldInPlace}")
    check(zLd(h + ZH_STAT_IN_PLACE) > oldInPlace, "major compacts in place")
    finish(h, m)
}

// Old pages must compact in place: they are sparse, and live eden pages fill the rest of
// the heap, so neither generation can obtain a target page.
func testInPlaceOld(): Unit {
    let h = zHeapCreate(8u64 * MIB, 512u64 * MIB, 1u64)
    let t = Types()
    let m = zMutatorCreate(h, 8u64)
    let d = ZDriver(h)
    zMutatorResume(m)
    let count = 30000u64
    check(fillTable(m, t, count), "table fits")
    minor(d, m)
    minor(d, m)
    minor(d, m)
    let entry = zFieldLoad(m, zRootGet(m, 0u64) + 16u64 + 64u64)
    eq(ageOf(h, entry), 15u64, "table entries are old")
    dropAllBut(m, count, 8u64)
    var length: UInt64 = 0u64
    while (true) {
        let n = newNode(m, t, length * 2u64)
        if (n == 0u64) { break }
        zFieldStore(m, n + 8u64, zRootGet(m, 1u64))
        zRootSet(m, 1u64, n)
        length++
    }
    eq(zLd(h + ZH_USED), 8u64 * MIB, "heap is full of live data")
    zFieldStore(m, entry + 16u64, zRootGet(m, 1u64)) // old-to-young across the compaction
    major(d, m)
    check(zLd(h + ZH_STAT_IN_PLACE_OLD) > 0u64, "old pages are compacted in place")
    verifyTable(h, m, count, 8u64, "table after old in-place compaction")
    verifyChain(h, m, length * 2u64, "chain after old in-place compaction")
    let moved = zFieldLoad(m, zRootGet(m, 0u64) + 16u64 + 64u64)
    check(moved != entry, "old entry slid within its page")
    check(ZRememberedSet(h).isRemembered(moved + 16u64), "remembered bit slid with the old entry")
    minor(d, m)
    minor(d, m)
    let held = zFieldLoad(m, zFieldLoad(m, zRootGet(m, 0u64) + 16u64 + 64u64) + 16u64)
    check(held == zRootGet(m, 1u64), "old-to-young reference follows its target")
    verifyChain(h, m, length * 2u64, "chain after promotion")
    println("  old in-place pages=${zLd(h + ZH_STAT_IN_PLACE_OLD)}")
    finish(h, m)
}

// Root 1 links the even ids below `limit` in descending order.
func verifyChain(h: UInt64, m: UInt64, limit: UInt64, what: String): Unit {
    var node = zRootGet(m, 1u64)
    var expected = (limit - 1u64) / 2u64 * 2u64
    var length: UInt64 = 0u64
    while (node != 0u64 && zPageOf(h, node) != 0u64 && zLd(node + 24u64) == expected) {
        length++
        expected = if (expected >= 2u64) { expected - 2u64 } else { UInt64.Max }
        node = zFieldLoad(m, node + 8u64)
    }
    eq(length, (limit + 1u64) / 2u64, "${what}: chain length")
}

func testBigObjects(): Unit {
    let h = zHeapCreate(256u64 * MIB, 1024u64 * MIB, 1u64)
    let t = Types()
    let m = zMutatorCreate(h, 8u64)
    let d = ZDriver(h)
    zMutatorResume(m)
    let med = zMutatorAlloc(m, t.bytes, 1u64 * MIB)
    let big = zMutatorAlloc(m, t.bytes, 9u64 * MIB)
    let refs = zMutatorAlloc(m, t.nodes, 1000000u64) // large reference array
    let deadBig = zMutatorAlloc(m, t.bytes, 20u64 * MIB)
    check(med != 0u64 && big != 0u64 && refs != 0u64 && deadBig != 0u64, "big objects allocate")
    eq(zLd8(zPageOf(h, med)), 1u64, "1 MiB object is on a medium page")
    eq(zLd8(zPageOf(h, big)), 2u64, "9 MiB object is on a large page")
    zSt(med + 16u64 + 4096u64, 0xABCDu64)
    zSt(big + 16u64 + 8u64 * MIB, 0x1234u64)
    zFieldStore(m, refs + 16u64 + 999999u64 * 8u64, newNode(m, t, 31u64))
    zRootSet(m, 0u64, med)
    zRootSet(m, 1u64, big)
    zRootSet(m, 2u64, refs)
    let used = zLd(h + ZH_USED)
    minor(d, m)
    check(used - zLd(h + ZH_USED) >= 20u64 * MIB, "dead large page is reclaimed")
    eq(zRootGet(m, 1u64), big, "large object ages without moving")
    check(zRootGet(m, 0u64) != med, "medium object moves")
    minor(d, m)
    minor(d, m)
    eq(ageOf(h, big), 15u64, "large page is flip-promoted")
    let y = newNode(m, t, 32u64)
    zFieldStore(m, zRootGet(m, 2u64) + 16u64 + 5u64 * 8u64, y)
    minor(d, m)
    major(d, m)
    let r = zRootGet(m, 2u64)
    eq(zLd(zFieldLoad(m, r + 16u64 + 999999u64 * 8u64) + 24u64), 31u64, "last array element")
    eq(zLd(zFieldLoad(m, r + 16u64 + 40u64) + 24u64), 32u64, "element stored after promotion")
    eq(zLd(zRootGet(m, 0u64) + 16u64 + 4096u64), 0xABCDu64, "medium payload")
    eq(zLd(zRootGet(m, 1u64) + 16u64 + 8u64 * MIB), 0x1234u64, "large payload")
    finish(h, m)
}

// Shared words of the stress test: [0] stop flag, [1] finished count, [2] damage, [3] operations.
const SLOTS: UInt64 = 4096u64

func allocPolling(m: UInt64, t: Types, id: UInt64, shared: UInt64): UInt64 {
    while (zLdAcq(shared) == 0u64) {
        let n = newNode(m, t, id)
        if (n != 0u64) {
            return n
        }
        zMutatorPoll(m)
        let _ = sysSchedYield()
    }
    return 0u64
}

func damaged(h: UInt64, node: UInt64, id: UInt64): Bool {
    return node != 0u64 && (zPageOf(h, node) == 0u64 || zLd(node + 24u64) != id)
}

// Every node reachable through `a` from table entry i has id i; `b` leads to some entry j.
func stressMutator(h: UInt64, m: UInt64, t: Types, shared: UInt64, seed: UInt64): Unit {
    zMutatorResume(m)
    var rng = seed
    var ops: UInt64 = 0u64
    var bad: UInt64 = 0u64
    while (zLdAcq(shared) == 0u64) {
        zMutatorPoll(m)
        rng = rng ^ ((rng & 0x7FFFFFFFFFFu64) << 13u64)
        rng = rng ^ (rng >> 7u64)
        rng = rng ^ ((rng & 0x7FFFFFFFFFFFu64) << 17u64)
        let i = (rng >> 8u64) % SLOTS
        let j = (rng >> 24u64) % SLOTS
        let fresh = allocPolling(m, t, i, shared)
        if (fresh == 0u64) {
            break
        }
        let table = zRootGet(m, 0u64)
        let head = zFieldLoad(m, table + 16u64 + i * 8u64)
        zFieldStore(m, fresh + 8u64, head)
        let other = zFieldLoad(m, table + 16u64 + j * 8u64)
        zFieldStore(m, fresh + 16u64, other)
        zFieldStore(m, table + 16u64 + i * 8u64, fresh)
        var node = fresh
        var depth = 0
        while (node != 0u64) {
            if (damaged(h, node, i)) {
                bad++
                break
            }
            let cross = zFieldLoad(m, node + 16u64)
            if (cross != 0u64 && (zPageOf(h, cross) == 0u64 || zLd(cross + 24u64) >= SLOTS)) {
                bad++
            }
            depth++
            if (depth == 6) {
                zFieldStore(m, node + 8u64, 0u64)
                zFieldStore(m, node + 16u64, 0u64)
                break
            }
            node = zFieldLoad(m, node + 8u64)
        }
        ops++
    }
    zAdd(shared + 16u64, bad)
    zAdd(shared + 24u64, ops)
    zMutatorPark(m)
    zAdd(shared + 8u64, 1u64)
}

func testStress(capacity: UInt64, tight: Bool): Unit {
    let h = zHeapCreate(capacity, 1024u64 * MIB, 2u64)
    let t = Types()
    let shared = vmemCommitAnon(4096u64)
    let threads = 4u64
    var i: UInt64 = 0u64
    while (i < threads) {
        let m = zMutatorCreate(h, 4u64)
        zMutatorResume(m)
        zRootSet(m, 0u64, zMutatorAlloc(m, t.nodes, SLOTS))
        zMutatorPark(m)
        let seed = 0x9E3779B97F4Au64 + i * 7919u64
        spawn { => stressMutator(h, m, t, shared, seed) }
        i++
    }
    let d = ZDriver(h)
    var cycle = 0
    var ok = true
    while (cycle < 60) {
        ok = (if (cycle % 6 == 5) { d.collectMajor() } else { d.collectMinor() }) && ok
        cycle++
    }
    zStRel(shared, 1u64)
    while (zLdAcq(shared + 8u64) != threads) {
        let _ = sysSchedYield()
    }
    ok = d.collectMajor() && ok
    println("  ops=${zLd(shared + 24u64)} marked=${d.stat(ZH_STAT_MARKED)} relocated=${d.stat(ZH_STAT_RELOCATED)} by-mutators=${d.stat(ZH_STAT_MUTATOR_RELOCATED)} promoted=${d.stat(ZH_STAT_PROMOTED)} remset-scanned=${d.stat(ZH_STAT_REMSET_SCANNED)} in-place=${d.stat(ZH_STAT_IN_PLACE)} mark-continues=${d.stat(ZH_STAT_MARK_CONTINUES)}")
    println("  pauses=${d.stat(ZH_STAT_PAUSES)} arrivals=${d.stat(ZH_STAT_ARRIVALS)} max-pause-us=${d.stat(ZH_STAT_PAUSE_MAX_NS) / 1000u64}")
    check(ok, "all collections complete")
    eq(zLd(shared + 16u64), 0u64, "damaged objects seen by mutators")
    eq(d.stat(ZH_STAT_BAD_REFS), 0u64, "references outside live pages")
    eq(d.stat(ZH_STAT_ARRIVALS), d.stat(ZH_STAT_PAUSES) * threads, "every pause handshakes every mutator")
    check(zLd(shared + 24u64) > 10000u64, "mutators made progress")
    check(d.stat(ZH_STAT_PROMOTED) > 0u64, "objects were promoted")
    check(d.stat(ZH_STAT_MUTATOR_RELOCATED) > 0u64, "mutators relocated objects through the load barrier")
    if (tight) {
        check(d.stat(ZH_STAT_IN_PLACE) > 0u64, "pages were compacted in place under load")
    }
    zHeapDestroy(h)
}

// The native allocator and safepoint-requester entries, on hand-built native records.
func testLive(): Unit {
    let b = vmemCommitAnon(8192u64)
    let base = 1u64 << 44u64
    let slot = b
    let seen = b + 8u64
    func page(at: UInt64, start: UInt64, size: UInt64): UInt64 {
        zSt8(at + 3u64, 3u64)
        zSt(at + 16u64, start)
        zSt(at + 24u64, size)
        zSt(at + 32u64, start)
        return at
    }
    let small = page(b + 256u64, 4096u64, 32u64)
    let other = page(b + 512u64, 8192u64, 64u64)
    eq(zObjectAllocatorLiveAlloc(slot, seen, 16u64, base), 0u64, "no shared page")
    eq(zLd(seen), 0u64, "null page observed")
    eq(zObjectAllocatorLiveRemaining(slot), 0u64, "nothing available without a page")
    eq(zObjectAllocatorLiveInstall(slot, 0u64, small, 16u64, base), 0u64, "first install wins")
    eq(zLd(slot), small, "page installed")
    eq(zObjectAllocatorLiveAlloc(slot, seen, 12u64, base), base | 4096u64, "aligned bump")
    eq(zObjectAllocatorLiveRemaining(slot), 16u64, "bytes left")
    eq(zObjectAllocatorLiveInstall(slot, 0u64, other, 16u64, base), base | 4112u64, "loser allocates in the winner")
    eq(zLd(slot), small, "loser does not replace the winner")
    eq(zObjectAllocatorLiveAlloc(slot, seen, 8u64, base), 0u64, "page full")
    eq(zLd(seen), small, "full page observed")
    eq(zObjectAllocatorLiveInstall(slot, 0u64, other, 16u64, base), 0u64, "a full winner is replaced")
    eq(zLd(slot), other, "replacement installed")

    let tlab = b + 1024u64
    eq(zTlabLiveAllocate(tlab, 8u64), 0u64, "empty tlab")
    eq(zLd(tlab), 0u64, "a miss leaves top")
    zTlabLiveFill(tlab, 0x10000u64, 0x8000u64, 0x40u64)
    eq(zTlabLiveAllocate(tlab, 0x40u64), 0x10000u64, "exact fit")
    eq(zTlabLiveAllocate(tlab, 8u64), 0u64, "past the ready part")
    eq(zLd(tlab), 0x10040u64, "top unchanged")
    eq(zTlabLiveExtendedEnd(tlab, 8u64, 0x2000u64), 0x12048u64, "one step ahead")
    eq(zTlabLiveExtendedEnd(tlab, 0x7000u64, 0x2000u64), 0x18000u64, "no short last step")
    zSt(tlab + 8u64, 0x18000u64)
    eq(zTlabLiveExtendedEnd(tlab, 8u64, 0x2000u64), 0u64, "already ready")

    let words = b + 1280u64
    for (i in 0..5) {
        zSt(words + UInt64(i) * 8u64, 7u64)
    }
    zObjArrayLiveFillPairs(words, 32u64, 8u64, 0x55u64)
    eq(zLd(words), 0u64, "plain word cleared")
    eq(zLd(words + 8u64), 0x55u64, "reference coloured")
    eq(zLd(words + 24u64), 0x55u64, "second pair coloured")
    eq(zLd(words + 32u64), 7u64, "segment end respected")

    let list = b + 2048u64
    for (i in 0..4) {
        let mutator = b + 3072u64 + UInt64(i) * 64u64
        zSt(list + UInt64(i) * 8u64, mutator)
        zSt32(mutator + 20u64, if (i % 2 == 1) { 9u64 } else { 5u64 })
        zSt32(mutator + 24u64, 4u64)
    }
    zMutatorLiveRequestAll(list, 4u64, 24u64, 2u64)
    let first = b + 3072u64
    eq(zLd(first + 24u64) & 0xffffu64, 6u64, "request keeps other bits")
    eq(zLd(first + 192u64 + 24u64) & 0xffffu64, 6u64, "last mutator requested")
    zMutatorLiveClearSuspension(first + 24u64, 2u64)
    eq(zLd(first + 24u64) & 0xffffu64, 4u64, "clear keeps other bits")
    zMutatorLiveSetSuspension(first + 24u64, 2u64)
    eq(zLd(first + 24u64) & 0xffffu64, 6u64, "single request")
    eq(zMutatorLiveCompactRunning(list, 4u64, 20u64, 9u64), 2u64, "running mutators")
    eq(zLd(list), first + 64u64, "first running mutator")
    eq(zLd(list + 8u64), first + 192u64, "second running mutator")
}

// zRelocate entries served to the C++ runtime.
func testLiveRelocate(): Unit {
    let a = vmemCommitAnon(4096u64)
    var i = 0u64
    while (i < 32u64) {
        zSt(a + i * 8u64, 0x1000u64 + i)
        i += 1u64
    }
    eq(zRelocateLiveCopyObject(a, a + 1024u64, 101u64, 0u64), 101u64, "copy returns size")
    eq(zLd(a + 1024u64), 0x1000u64, "copy first word")
    eq(zLd(a + 1024u64 + 88u64), 0x100Bu64, "copy last full word")
    eq(zLd8(a + 1024u64 + 96u64), 0x0Cu64, "copy tail byte")
    eq(zLd8(a + 1024u64 + 101u64), 0u64, "copy stops at size")
    let _ = zRelocateLiveCopyObject(a, a + 16u64, 96u64, 1u64)
    eq(zLd(a + 16u64), 0x1000u64, "overlap up first word")
    eq(zLd(a + 104u64), 0x100Bu64, "overlap up last word")
    let _ = zRelocateLiveCopyObject(a + 16u64, a, 96u64, 1u64)
    eq(zLd(a), 0x1000u64, "overlap down first word")
    eq(zLd(a + 88u64), 0x100Bu64, "overlap down last word")
    eq(zRelocateLiveToAge(0u64, 3u64), 1u64, "eden ages")
    eq(zRelocateLiveToAge(3u64, 3u64), 15u64, "threshold promotes")
    eq(zRelocateLiveToAge(15u64, 20u64), 15u64, "old stays old")
    eq(zRelocateLiveDroppedAge(13u64), 14u64, "dropped page ages")
    eq(zRelocateLiveDroppedAge(14u64), 14u64, "dropped page is not promoted")
}

// zPageAllocator entries served to the C++ runtime.
func testLiveSelect(): Unit {
    let mem = vmemCommitAnon(65536u64)
    let ctx = mem
    let rows = mem + 1024u64
    let sorted = mem + 2048u64
    zSt(ctx, rows)
    zSt(ctx + 8u64, sorted)
    zSt(ctx + 16u64, mem + 4096u64)
    zSt(ctx + 24u64, 4u64)
    zSt(ctx + 32u64, 2u64 * MIB - 256u64 * KIB)
    zSt(ctx + 40u64, 95000u64)
    // page, live, entries, age. The fullest page must sort last and stay out of the relocation set.
    selRow(rows, 11u64, 1700u64 * KIB, 64u64, 0u64)
    selRow(rows + 40u64, 12u64, 200u64 * KIB, 8u64, 1u64)
    selRow(rows + 80u64, 13u64, 100u64 * KIB, 4u64, 0u64)
    selRow(rows + 120u64, 14u64, 200u64 * KIB, 16u64, 1u64)
    eq(zCycleLiveSelect(ctx), 3u64, "selected pages")
    eq(zLd(sorted), 13u64, "sparsest page first")
    eq(zLd(sorted + 40u64), 12u64, "equal pages keep their order (first)")
    eq(zLd(sorted + 80u64), 14u64, "equal pages keep their order (second)")
    eq(zLd(sorted + 120u64), 11u64, "fullest page last")
    eq(zLd(ctx + 48u64), 28u64, "forwarding entries of the selected pages")
    eq(zLd(ctx + 56u64), 100u64 * KIB, "relocated bytes, age 0")
    eq(zLd(ctx + 64u64), 400u64 * KIB, "relocated bytes, age 1")
    eq(zLd(ctx + 184u64), 1u64, "selected pages, age 0")
    eq(zLd(ctx + 192u64), 2u64, "selected pages, age 1")
}

func selRow(row: UInt64, page: UInt64, live: UInt64, entries: UInt64, age: UInt64): Unit {
    zSt(row, page)
    zSt(row + 8u64, live)
    zSt(row + 16u64, entries)
    zSt(row + 24u64, age)
    zSt(row + 32u64, 2u64 * MIB)
}

func testLiveRoots(): Unit {
    eq(zRootsLiveReferenceInactive(2u64, 0u64), 0u64, "active final reference")
    eq(zRootsLiveReferenceInactive(2u64, 8u64), 1u64, "final reference with next set")
    eq(zRootsLiveReferenceInactive(1u64, 0u64), 1u64, "cleared weak reference")
    eq(zRootsLiveReferenceInactive(1u64, 8u64), 0u64, "weak reference with a referent")
    eq(zRootsLiveReferenceSoftlyLive(0u64, 0u64), 1u64, "soft reference kept by policy")
    eq(zRootsLiveReferenceSoftlyLive(0u64, 1u64), 0u64, "soft reference cleared by policy")
    eq(zRootsLiveReferenceSoftlyLive(1u64, 0u64), 0u64, "weak reference ignores soft policy")
    let mem = vmemCommitAnon(4096u64)
    eq(zRootsLiveListAppend(mem, 0x100u64), 0u64, "first append links nothing")
    eq(zRootsLiveListAppend(mem, 0x200u64), 0x100u64, "second append links the first")
    eq(zRootsLiveListAppend(mem, 0x300u64), 0x200u64, "third append links the second")
    eq(zLd(mem), 0x100u64, "list head")
    eq(zLd(mem + 8u64), 0x300u64, "list tail")
    eq(zRootsLiveListTake(mem), 0x100u64, "take returns the head")
    eq(zRootsLiveListTake(mem), 0u64, "take empties the slot")
    let pending = mem + 64u64
    eq(zRootsLivePendingPublish(pending, pending + 8u64, 0x10u64, 0x20u64), 0u64, "publish on an empty list")
    eq(zRootsLivePendingPublish(pending, pending + 8u64, 0x30u64, 0x40u64), 0x10u64, "publish prepends")
    eq(zLd(pending), 0x30u64, "pending head is the newest list")
    eq(zLd(pending + 8u64), 0x20u64, "pending tail is the oldest list")
    let rows = mem + 1024u64
    for (worker in 0..3) {
        for (kind in 0..5) {
            zSt(rows + UInt64(worker) * 320u64 + UInt64(kind) * 8u64, UInt64(worker * 10 + kind + 1))
        }
    }
    eq(zRootsLiveCountersSum(rows, 320u64, 3u64, 0u64), 33u64, "first counter over workers")
    eq(zRootsLiveCountersSum(rows, 320u64, 3u64, 3u64), 42u64, "last counter over workers")
    eq(zRootsLiveCountersReset(rows, 320u64, 2u64), 2u64, "reset workers")
    eq(zRootsLiveCountersSum(rows, 320u64, 3u64, 1u64), 22u64, "worker past the reset range")
    eq(zLd(rows + 32u64), 5u64, "word after the counters is kept")
    eq(zRootsLiveWorkerGate(1u64, 1u64, 0u64, 0u64), 0u64, "handler waits")
    eq(zRootsLiveWorkerGate(1u64, 1u64, 1u64, 0u64), 1u64, "handler serves")
    eq(zRootsLiveWorkerGate(1u64, 0u64, 1u64, 0u64), 1u64, "ready handler serves after stop")
    eq(zRootsLiveWorkerGate(1u64, 0u64, 0u64, 0u64), 2u64, "handler unavailable after stop")
    eq(zRootsLiveWorkerGate(0u64, 0u64, 0u64, 0u64), 0u64, "finalizer waits for the handler")
    eq(zRootsLiveWorkerGate(0u64, 1u64, 0u64, 1u64), 1u64, "finalizer serves")
    eq(zRootsLiveWorkerGate(0u64, 1u64, 0u64, 2u64), 3u64, "finalizer exits")
    eq(zRootsLivePendingPresent(0x0F00u64, 0xFFFFu64), 0u64, "coloured null")
    eq(zRootsLivePendingPresent(0x12_0F00u64, 0xFFFFu64), 1u64, "coloured object")
    // A dirty record must come out as {bad mask, 1}, {}, {}.
    let marks = mem + 512u64
    for (i in 0..6) {
        zSt(marks + UInt64(i) * 8u64, 99u64)
    }
    eq(zRootsLiveWatermarkReset(marks, 7u64), 0u64, "reset newest")
    eq(zLd(marks), 7u64, "reset colour")
    eq(zLd(marks + 8u64), 1u64, "reset watermark")
    eq(zLd(marks + 24u64), 0u64, "reset clears the rest")
    // Partial intervals append, a wider one replaces from the first it covers, zero covers all.
    eq(zRootsLiveWatermarkSave(marks, 0u64, 11u64, 0u64), 0u64, "a finished stack replaces everything")
    eq(zRootsLiveWatermarkSave(marks, 0u64, 12u64, 0x900u64), 1u64, "partial interval appends")
    eq(zRootsLiveWatermarkSave(marks, 1u64, 13u64, 0x500u64), 2u64, "narrower interval appends")
    eq(zRootsLiveWatermarkSave(marks, 2u64, 14u64, 0x100u64), 3u64, "no room")
    eq(zRootsLiveWatermarkColor(marks, 2u64, 0x500u64), 13u64, "frame at the newest watermark")
    eq(zRootsLiveWatermarkColor(marks, 2u64, 0x501u64), 12u64, "frame in the middle interval")
    eq(zRootsLiveWatermarkColor(marks, 2u64, 0x901u64), 11u64, "frame in the oldest interval")
    eq(zRootsLiveWatermarkShift(marks, 2u64, 0x1000u64), 2u64, "two positions shift")
    eq(zLd(marks + 8u64), 0u64, "whole-stack marker is kept")
    eq(zLd(marks + 40u64), 0x1500u64, "shifted watermark")
    eq(zRootsLiveWatermarkShift(marks, 2u64, 0xFFFF_FFFF_FFFF_F000u64), 2u64, "negative shift")
    eq(zRootsLiveWatermarkSave(marks, 2u64, 15u64, 0x900u64), 1u64, "equal interval replaces")
    zSt(marks + 8u64, 0x10u64)
    eq(zRootsLiveWatermarkColor(marks, 0u64, 0x11u64), 0xFFFF_FFFF_FFFF_FFFFu64, "no interval")
    let masks = mem + 2048u64
    for (i in 0..5) {
        zSt(masks + UInt64(i) * 8u64, UInt64(i) + 21u64)
    }
    zSt(masks + 104u64, 77u64)
    eq(zRootsLiveInstallMasks(masks + 64u64, masks), 25u64, "installed store bad mask")
    for (i in 0..5) {
        eq(zLd(masks + 64u64 + UInt64(i) * 8u64), UInt64(i) + 21u64, "installed mask ${i}")
    }
    eq(zLd(masks + 104u64), 77u64, "word after the masks is kept")
}

func testLiveControl(): Unit {
    eq(zCycleLiveMarkNStripes(0u64, 16u64), 1u64, "no workers")
    eq(zCycleLiveMarkNStripes(7u64, 16u64), 4u64, "seven workers")
    eq(zCycleLiveMarkNStripes(100u64, 16u64), 16u64, "stripe capacity")
    eq(zCycleLiveMarkStripeIndex(5u64, 3u64, 3u64), 3u64, "full round")
    eq(zCycleLiveMarkStripeIndex(6u64, 4u64, 3u64), 0u64, "first spillover worker")
    eq(zCycleLiveMarkStripeIndex(6u64, 5u64, 3u64), 2u64, "second spillover worker")
    eq(zCycleLiveMarkStripeIndex(3u64, 2u64, 15u64), 10u64, "fewer workers than stripes")
    let granule = 2u64 * MIB
    eq(zCycleLiveHeurMediumPageSize(64u64 * MIB, granule), granule, "small heap medium page")
    eq(zCycleLiveHeurMediumPageSize(300u64 * MIB, granule), 8u64 * MIB, "medium page rounds down")
    eq(zCycleLiveHeurMediumPageSize(8192u64 * MIB, granule), 32u64 * MIB, "medium page cap")
    eq(zCycleLiveHeurEffectiveMedium(100u64 * MIB, 4u64 * MIB, 32u64 * MIB), 4u64 * MIB, "effective minimum")
    eq(zCycleLiveHeurEffectiveMedium(600u64 * MIB, 4u64 * MIB, 32u64 * MIB), 16u64 * MIB, "effective medium page")
    eq(zCycleLiveHeurInitialSoftMax(1024u64 * MIB, granule), 64u64 * MIB, "soft max floor")
    eq(zCycleLiveHeurInitialSoftMax(33u64 * MIB, granule), 32u64 * MIB, "soft max within the heap")
    eq(zCycleLiveHeurInitialSoftMax(65536u64 * MIB, granule), 512u64 * MIB, "soft max cap")
    eq(zCycleLiveHeurShardCount(48u64 * MIB, 32u64, 32u64), 1u64, "one shard")
    eq(zCycleLiveHeurShardCount(64u64 * MIB, 32u64, 32u64), 4u64, "four shards")
    eq(zCycleLiveHeurShardCount(4096u64 * MIB, 192u64, 192u64), 16u64, "shard cap")
    eq(zCycleLiveHeurShardCount(4096u64 * MIB, 32u64, 3u64), 3u64, "slot cap")
    eq(zCycleLiveHeurTenuringLimit(10u64, 25u64, 15u64), 3u64, "tenuring limit")
    eq(zCycleLiveHeurTenuringLimit(0u64, 25u64, 15u64), 15u64, "tenuring limit cap")
    eq(zCycleLiveHeurTenuringLimit(10u64, 0u64, 15u64), 0u64, "no tenuring budget")
    let io = vmemCommitAnon(4096u64)
    let words = [500u64, 90u64, 20u64, 10u64, 600u64, 700u64, 550u64, 1000u64, 450u64, 300u64, 80u64, 4u64, 9u64, 2u64, 7u64]
    for (i in 0..15) {
        zSt(io + UInt64(i) * 8u64, words[i])
    }
    eq(zCycleLiveStatHeapDerive(io), 60u64, "reclaimed result")
    let want = [400u64, 450u64, 300u64, 290u64, 20u64, 120u64, 60u64, 9u64, 2u64]
    for (i in 0..9) {
        eq(zLd(io + 120u64 + UInt64(i) * 8u64), want[i], "derived word ${i}")
    }
}

func testLivePageAllocator(): Unit {
    let cap = vmemCommitAnon(4096u64)
    let max = cap + 8u64
    let used = cap + 16u64
    zSt(cap, 10u64)
    zSt(max, 100u64)
    eq(zPartitionLiveIncreaseCapacity(cap, max, 30u64), 30u64, "increase in full")
    eq(zPartitionLiveIncreaseCapacity(cap, max, 100u64), 60u64, "increase is clamped to max")
    eq(zPartitionLiveIncreaseCapacity(cap, max, 1u64), 0u64, "increase at max")
    eq(zLd(cap), 100u64, "capacity after increases")
    eq(zPartitionLiveDecreaseCapacity(cap, max, 20u64, 0u64), 80u64, "decrease")
    eq(zLd(max), 100u64, "max kept")
    eq(zPartitionLiveDecreaseCapacity(cap, max, 20u64, 1u64), 60u64, "decrease and lower max")
    eq(zLd(max), 60u64, "max lowered")
    eq(zPartitionLiveHarvestTarget(8u64, 100u64, 90u64, 100u64, 50u64), 0u64, "no soft limit")
    eq(zPartitionLiveHarvestTarget(8u64, 50u64, 42u64, 100u64, 50u64), 0u64, "fits under soft limit")
    eq(zPartitionLiveHarvestTarget(9u64, 50u64, 42u64, 100u64, 50u64), 9u64, "above soft limit")
    eq(zPartitionLiveHarvestTarget(9u64, 50u64, 60u64, 100u64, 4u64), 4u64, "clamped to cached bytes")
    eq(zPartitionLiveChargeUsed(used, 7u64), 7u64, "charge")
    eq(zPartitionLiveReleaseUsed(used, 5u64), 7u64, "release returns previous")
    eq(zLd(used), 2u64, "used after release")
    eq(zPageAllocatorLivePartitionIndex(2u64, 1u64, 3u64), 0u64, "partition index wraps")
}

main(args: Array<String>): Int64 {
    let name = if (args.size > 0) { args[0] } else { "" }
    match (name) {
        case "pages" => testPages()
        case "live" => testLive()
        case "minor" => testMinor()
        case "remset" => testRemset()
        case "remset-copy-clear" => testRemsetCopyAndClear()
        case "major" => testMajor()
        case "inplace" => testInPlace()
        case "inplace-old" => testInPlaceOld()
        case "big" => testBigObjects()
        case "live-relocate" => testLiveRelocate()
        case "live-pagealloc" => testLivePageAllocator()
        case "live-select" => testLiveSelect()
        case "live-control" => testLiveControl()
        case "live-roots" => testLiveRoots()
        case "stress" => testStress(96u64 * MIB, false)
        case "stress-tight" => testStress(20u64 * MIB, true)
        case _ =>
            println("usage: rt_zgc_cycle_test pages|live|minor|remset|remset-copy-clear|major|inplace|inplace-old|big|live-relocate|live-pagealloc|live-select|live-control|live-roots|stress|stress-tight")
            return 2
    }
    println("${if (failures == 0) { "PASS" } else { "FAIL" }} ${name} checks=${checks} failures=${failures}")
    return if (failures == 0) { 0 } else { 1 }
}
