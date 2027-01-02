// Executable suite for rt_zgc_cycle. Usage: rt_zgc_cycle_test <test-name>
// Each test builds its own heap; run_tests.sh runs every test in a separate process.

import rt_sys.{vmemCommitAnon, vmemRelease, sysSchedYield, sysClose, sysSyscall2, TLD_OFFSET_MUTATOR, TLD_OFFSET_TID, TLD_OFFSET_POLLING_WORD}
import rt_zgc.{
    Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET, zU64ToU64Ptr, zGlobalsIsHeapAddress, g_cjLoadGoodMask, g_cjStoreGoodMask,
    g_cjHeapRangeCount, g_cjHeapRangeStart, g_cjHeapRangeEnd, zGlobalsPublishHeapRange,
    g_cjFixedLoadShift16, g_cjStoreBarrierBufferCurrentOffset
}
import rt_sched.{CJT_TLS, CJT_SP, CJT_CTX_FP_OFF, TASK_WATERMARK,
    schedLiveScheduleAttrInitWithParams, schedLiveScheduleNew, SCHD_TYPE_DEFAULT,
    schedLiveTestStackCJThreadNew, schedLiveStackBaseAddrGetByCJThrd, schedLiveCJThreadSetState,
    CJTHREAD_STATE_PENDING, schedLiveScheduleSetToCurrentThread, schedLiveSetSchedulerState,
    SCHD_STATE_RUNNING, schedLiveScheduleExitMode}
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

// Force a cache hit with stale words on both sides of an 8 KiB boundary.
func testEdenZeroing(): Unit {
    let h = zHeapCreate(8u64 * MIB, 32u64 * MIB, 2u64)
    let a = ZPageAllocator(h)
    let d = a.allocPage(0u8, 0u64, 0u8)
    let start = zAddressOf(h, zLd(d + ZP_START))
    zSt(start + 16u64, 11u64)
    zSt(start + 8192u64, 22u64)
    zSt(start + 16384u64, 33u64)
    a.freePage(d)
    let m = zMutatorCreate(h, 1u64)
    zMutatorResume(m)
    let t = Types()
    let first = zMutatorAlloc(m, t.bytes, 8168u64)
    eq(first, start, "private eden reuses the dirty page")
    eq(zLd(first + 16u64), 0u64, "first chunk cleared on refill")
    zSt(first + 16u64, 44u64)
    let next = zMutatorAlloc(m, t.bytes, 8192u64)
    eq(zLd(next + 8u64), 8192u64, "array header crosses the chunk boundary")
    eq(zLd(next + 8200u64), 0u64, "payload cleared through the next chunk")
    eq(zLd(first + 16u64), 44u64, "progressive clearing preserves earlier objects")
    finish(h, m)
    let _ = vmemRelease(t.node, 4096u64)
}

// Simulate carrier allocation buffers without needing 128 OS threads.
func testSharedEden(): Unit {
    let h = zHeapCreate(256u64 * MIB, 512u64 * MIB, 2u64)
    let t = Types()
    let tls = vmemCommitAnon(128u64 * 4096u64)
    for (_ in 0..128) { check(zMutatorCreate(h, 1u64) != 0u64, "register carrier") }
    for (i in 0u64..128u64) {
        let m = zLd(h + ZH_MUTATORS + i * 8u64)
        let slot = tls + i * 4096u64
        zSt(slot, slot + 128u64)
        zBindCarrierStack(m, slot + 4096u64, 0u64, slot + TLD_OFFSET_POLLING_WORD)
        zMutatorResume(m)
        let obj = zMutatorAlloc(m, t.bytes, 16u64)
        check(obj != 0u64, "carrier gets an eden slice")
        if (obj != 0u64) {
            zSt(obj + 16u64, i)
            zRootSet(m, 0u64, obj)
        }
        zMutatorPark(m)
        zBindCarrierStack(m, 0u64, 0u64, 0u64)
    }
    eq(zLd(h + ZH_USED), 2u64 * MIB, "128 carriers share one eden page in 16 KiB slices")
    check(zDriverCollectMinor(h), "retire and collect shared slices")
    var intact = true
    for (i in 0u64..128u64) {
        let m = zLd(h + ZH_MUTATORS + i * 8u64)
        let obj = zRootGet(m, 0u64)
        if (obj == 0u64 || zLd(obj + 16u64) != i) { intact = false }
    }
    check(intact, "all shared slice roots survive retirement")
    zHeapDestroy(h)
    let _ = vmemRelease(tls, 128u64 * 4096u64)
    let _ = vmemRelease(t.node, 4096u64)
}

// The runtime uses 64 KiB granules at 256 MiB. A 33rd registration used
// to switch every carrier to 16 KiB slices based on the standalone 2 MiB size.
func testPrivateEden(): Unit {
    let h = zRuntimeHeapInit(256u64 * MIB, 512u64 * MIB, 2u64)
    let m = zLd(h + ZH_MUTATORS)
    zMutatorPark(m)
    for (_ in 0..32) { check(zMutatorCreate(h, 0u64) != 0u64, "register parked carrier") }
    let tls = vmemCommitAnon(4096u64)
    zSt(tls, tls + 128u64)
    zBindCarrierStack(m, tls + 4096u64, 0u64, tls + TLD_OFFSET_POLLING_WORD)
    zMutatorResume(m)
    let t = Types()
    let first = zMutatorAlloc(m, t.bytes, 16u64)
    check(first != 0u64, "first allocation")
    eq(zMutatorAlloc(m, t.bytes, 64u64 * KIB - 48u64), first + 32u64, "one private granule")
    eq(zLd(h + ZH_USED), 64u64 * KIB, "first refill stays small")
    let next = zMutatorAlloc(m, t.bytes, 16u64)
    check(next != 0u64, "busy carrier refills")
    eq(zLd(h + ZH_USED), 320u64 * KIB, "busy carrier gets a full TLAB")
    let a = ZPageAllocator(h)
    let pressure = a.allocPage(2u8, 128u64 * MIB, 0u8)
    check(pressure != 0u64, "reserve half the heap")
    let before = a.used()
    check(zMutatorAlloc(m, t.bytes, 64u64 * KIB - 16u64) != 0u64, "consume second granule")
    check(zMutatorAlloc(m, t.bytes, 192u64 * KIB - 48u64) != 0u64, "consume TLAB tail")
    let last = zMutatorAlloc(m, t.bytes, 16u64)
    check(last != 0u64, "refill under pressure")
    eq(a.used() - before, 64u64 * KIB, "pressure limits refill to a granule")
    a.freePage(pressure)
    zMutatorPark(m)
    zBindCarrierStack(m, 0u64, 0u64, 0u64)
    check(zDriverCollectMinor(h), "retire private buffers")
    eq(zDriverStat(h, ZH_STAT_ALLOCATED_BYTES), 320u64 * KIB + 32u64, "charge used bytes only")
    let _ = zRuntimeHeapShutdown()
    let _ = vmemRelease(tls, 4096u64)
    let _ = vmemRelease(t.node, 4096u64)
}

func testPages(): Unit {
    testPrivateEden()
    testSharedEden()
    testEdenZeroing()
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
    let firstBlock = zLd(h + ZH_YOUNG_FWD_BLOCK)
    check(firstBlock != 0u64, "first relocation uses a forwarding block")
    minor(d, m)
    eq(zLd(h + ZH_YOUNG_FWD_BLOCK), firstBlock, "reuse detached forwarding block")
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
    // A stale store-good color must not become valid again when the
    // remembered epoch wraps and the slot has fallen out of the set.
    zFieldStore(m, a + 16u64, a)
    minor(d, m)
    minor(d, m)
    check(!rs.isRemembered(a + 16u64), "old self-reference was forgotten")
    zFieldStore(m, a + 16u64, newNode(m, t, 123u64))
    minor(d, m)
    let next = zFieldLoad(m, a + 16u64)
    eq(ageOf(h, next), 1u64, "replacement survives the wrapped epoch")
    if (zPageOf(h, next) != 0u64) {
        eq(zLd(next + 24u64), 123u64, "replacement payload")
    }
    finish(h, m)
}

// The managed test runner may migrate a single test across kernel threads.
// Keep its one simulated carrier bound for the entire allocation/GC loop.
var testTls = 0u64

@C
func testCarrierTls(_: UInt64, _: UInt64, _: UInt64): UInt64 { return testTls }

func bindTestCarrier(h: UInt64): Unit {
    testTls = vmemCommitAnon(4096u64)
    zSt(testTls + TLD_OFFSET_MUTATOR, zLd(h + ZH_MUTATORS))
    zSt(testTls + TLD_OFFSET_TID, 1u64)
    let getter: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = testCarrierTls
    zRuntimeInstallHooks(UInt64(CPointer<Unit>(getter).toUIntNative()), 0u64)
    eq(zRuntimeCurrentMutator(h), zLd(h + ZH_MUTATORS), "bound mutator")
}

func unbindTestCarrier(): Unit {
    zRuntimeInstallHooks(0u64, 0u64)
    let _ = vmemRelease(testTls, 4096u64)
    testTls = 0u64
}

func testStaticRoots(): Unit {
    let h = zRuntimeHeapInit(64u64 * MIB, 512u64 * MIB, 2u64)
    bindTestCarrier(h)
    let t = Types()
    let slots = vmemCommitAnon(65536u64)
    eq(zLd(h + ZH_GC_THRESHOLD), 48u64 * MIB, "initial soft limit")
    var i = 0u64
    while (i < 5000u64) {
        let obj = zMccNewObject(t.node, 32u32)
        zSt(obj + 24u64, i + 1u64)
        let _ = zMccWriteStaticRef(obj, slots + i * 8u64)
        let _ = zMccWriteStaticRef(obj, slots + i * 8u64)
        i++
    }
    for (_ in 0..8) {
        check(zMccNewArray8(t.bytes, 6 * 1024 * 1024) != 0u64, "large temporary array")
    }
    check(zMccGetGCCount() > 0u64, "soft limit triggers before allocation failure")
    for (_ in 0..4) {
        let _ = zMccInvokeGC(true)
        i = 0u64
        while (i < 5000u64) {
            let obj = zMccReadStaticRef(slots + i * 8u64)
            if (zPageOf(h, obj) == 0u64 || zLd(obj + 24u64) != i + 1u64) {
                check(false, "lost static root ${i}")
                break
            }
            i++
        }
    }
    eq(zLd(h + ZH_STAT_BAD_REFS), 0u64, "static references stay valid")
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
    let _ = vmemRelease(slots, 65536u64)
}

// Use the mark-start root hook to allocate after eden retirement, before
// the completion snapshot. This makes the interval deterministic.
var duringMarkType = 0u64

@C
func allocateDuringMark(_: UInt64, h: UInt64, mark: UInt64): UInt64 {
    if (mark != 0u64 && zLd(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK) {
        return zMccNewObject(duringMarkType, 32u32)
    }
    return 0u64
}

func testGCHeadroom(): Unit {
    let h = zRuntimeHeapInit(32u64 * MIB, 128u64 * MIB, 2u64)
    bindTestCarrier(h)
    duringMarkType = Types().node
    let getter: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = testCarrierTls
    let roots: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = allocateDuringMark
    zRuntimeInstallHooks(UInt64(CPointer<Unit>(getter).toUIntNative()), UInt64(CPointer<Unit>(roots).toUIntNative()))
    eq(zLd(h + ZH_ALLOC_HEADROOM), 0u64, "initial headroom")
    let _ = zMccInvokeGC(true)
    eq(zDriverStat(h, ZH_STAT_ALLOCATED_BYTES), 32u64, "one object allocated during marking")
    eq(zLd(h + ZH_USED), 64u64 * 1024u64, "one new eden page")
    eq(zLd(h + ZH_ALLOC_HEADROOM), 64u64 * 1024u64, "reserve covers the entire new page")
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
}

func testLargeHeapPacing(): Unit {
    let h = zRuntimeHeapInit(8192u64 * MIB, 16384u64 * MIB, 2u64)
    bindTestCarrier(h)
    let m = zLd(h + ZH_MUTATORS)
    zMutatorPark(m)
    zBindCarrierStack(m, testTls + 4096u64, 0u64, testTls + TLD_OFFSET_POLLING_WORD)
    zBindCarrierStack(m, 0u64, 0u64, 0u64)
    zMutatorResume(m)
    let a = ZPageAllocator(h)
    let burst = a.allocPage(2u8, 96u64 * MIB, 0u8)
    check(burst != 0u64, "burst allocation")
    a.freePage(burst)
    let _ = zMccInvokeGC(true)
    eq(zLd(h + ZH_GC_THRESHOLD), 64u64 * MIB, "empty 8 GiB heap has a bounded nursery")
    eq(a.capacity(), 96u64 * MIB, "recently freed pages stay warm")
    let _ = zMccInvokeGC(false)
    eq(a.capacity(), 96u64 * MIB, "rapid collections do not thrash")
    for (_ in 0..80) {
        if (zLdAcq(h + ZH_STAT_UNCOMMITTED) == 64u64 * MIB) { break }
        sleep(Duration.millisecond * 50)
    }
    eq(zLdAcq(h + ZH_CACHED), 32u64 * MIB, "idle driver retains a warm cache")
    eq(zLdAcq(h + ZH_STAT_UNCOMMITTED), 64u64 * MIB, "idle driver trims surplus")
    let again = a.allocPage(2u8, 64u64 * MIB, 0u8)
    check(again != 0u64, "recommit after idle")
    zSt(zAddressOf(h, zLd(again + ZP_START)), 123u64)
    a.freePage(again)
    zRuntimeSetGCThreshold(128u64 * MIB)
    let _ = zMccInvokeGC(true)
    eq(zLd(h + ZH_GC_THRESHOLD), 128u64 * MIB, "explicit threshold overrides adaptive budget")
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
}

func testGCTight(): Unit {
    let h = zRuntimeHeapInit(64u64 * MIB, 128u64 * MIB, 2u64)
    bindTestCarrier(h)
    let t = Types()
    let root = vmemCommitAnon(4096u64)
    let large = zMccNewArray8(t.bytes, 60 * 1024 * 1024 - 16)
    check(large != 0u64, "allocate live array")
    let _ = zMccWriteStaticRef(large, root)
    let _ = zMccInvokeGC(true)
    eq(zLd(h + ZH_USED), 60u64 * MIB, "93.75% live after collection")
    let before = zMccGetGCCount()
    // The threshold is 60.5 MiB. Seven 256 KiB allocations reach
    // half the remaining 3.5 MiB exactly. Each requires a refill with
    // compact granules, so the following refill should collect.
    for (_ in 0..7) {
        check(zMccNewArray8(t.bytes, 256 * 1024 - 16) != 0u64, "fill eden")
    }
    eq(zLd(h + ZH_USED), 60u64 * MIB + 7u64 * 256u64 * 1024u64, "1.75 MiB of eden")
    eq(zMccGetGCCount(), before, "no premature collection")
    check(zMccNewObject(t.node, 32u32) != 0u64, "refill succeeds")
    eq(zMccGetGCCount(), before + 1u64, "proactive collection on refill")
    eq(zLd(h + ZH_STAT_ALLOC_FAILED), 0u64, "no allocation stall")
    eq(zMccReadStaticRef(root), large, "live large page retained")
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
    let _ = vmemRelease(root, 4096u64)
}

func testPinnedRetry(): Unit {
    let h = zRuntimeHeapInit(8u64 * MIB, 64u64 * MIB, 2u64)
    bindTestCarrier(h)
    let t = Types()
    check(zMccNewArray8(t.bytes, 6 * 1024 * 1024) != 0u64, "fill heap with garbage")
    check(zMccNewPinnedObject(t.node, 6u32 * 1024u32 * 1024u32) != 0u64, "retry large pinned allocation")
    eq(zLd(h + ZH_STAT_MAJOR), 1u64, "one major collection on pinned stall")
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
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

// Reach padded objects through fields, so their sizes are charged by
// the follow worker. Duplicate edges must not charge either object twice.
func testMarkBytes(): Unit {
    let h = zRuntimeHeapInit(128u64 * MIB, 512u64 * MIB, 1u64)
    bindTestCarrier(h)
    let t = Types()
    let root = vmemCommitAnon(4096u64)
    let table = zMccNewObjArray(t.nodes, 4)
    let medium = zMccNewArray8(t.bytes, 1024 * 1024 + 1)
    let large = zMccNewArray8(t.bytes, 5 * 1024 * 1024 + 3)
    let child = zMccNewObject(t.node, 32u32)
    let _ = zMccWriteStaticRef(table, root)
    let _ = zMccWriteRefFieldStrong(medium, table, table + 16u64)
    let _ = zMccWriteRefFieldStrong(child, table, table + 24u64)
    let _ = zMccWriteRefFieldStrong(large, table, table + 32u64)
    let _ = zMccWriteRefFieldStrong(child, table, table + 40u64)
    let _ = zMccWriteRefFieldStrong(large, child, child + 8u64)
    let _ = zMccWriteRefFieldStrong(medium, child, child + 16u64)
    let _ = zMccNewArray8(t.bytes, 1024 * 1024)
    // 48-byte table, 32-byte node and two arrays with a 16-byte header
    // and an 8-byte rounded tail. Placement padding is not object data.
    for (_ in 0..3) {
        let before = zLd(h + ZH_STAT_MARKED)
        let _ = zMccInvokeGC(true)
        eq(zLd(h + ZH_STAT_MARKED) - before, 4u64, "unique marks across page types")
        eq(zMccGetAllocatedHeapSize(), 6u64 * MIB + 128u64, "exact bytes across promotion")
    }
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
    let _ = vmemRelease(root, 4096u64)
    let _ = vmemRelease(t.node, 4096u64)
}

func testMarkWorkers(): Unit {
    let h = zHeapCreate(192u64 * MIB, 512u64 * MIB, 1u64)
    let t = Types()
    let m = zMutatorCreate(h, 8u64)
    let d = ZDriver(h)
    // Start the heap's worker pool with a parked carrier, then use
    // explicit roots only. A single mutator can fill all four stripes.
    let carrier = vmemCommitAnon(4096u64)
    zBindCarrierStack(m, carrier + 4096u64, 0u64, carrier)
    zBindCarrierStack(m, 0u64, 0u64, 0u64)
    zMutatorResume(m)
    // A medium table and sixteen small pages cross the dispatch threshold.
    let count = 500001u64
    check(fillTable(m, t, count), "multi-page table fits")
    for (_ in 0..3) {
        let before = d.stat(ZH_STAT_MARKED)
        major(d, m)
        eq(d.stat(ZH_STAT_MARKED) - before, count * 2u64 + 1u64, "all worker totals published")
    }
    dropAllBut(m, count, 8u64)
    let before = d.stat(ZH_STAT_MARKED)
    major(d, m)
    eq(d.stat(ZH_STAT_MARKED) - before, (count / 8u64 + 1u64) * 2u64 + 1u64, "only retained chains are marked")
    verifyTable(h, m, count, 8u64, "after parallel marking and relocation")
    finish(h, m)
    let _ = vmemRelease(carrier, 4096u64)
    let _ = vmemRelease(t.node, 4096u64)
}

// One driver, more distinct small pages than cache entries. Repeated
// collections exercise both eviction and the final flush of the used list.
func testMarkCache(): Unit {
    let h = zRuntimeHeapInit(192u64 * MIB, 512u64 * MIB, 1u64)
    bindTestCarrier(h)
    let t = Types()
    // Keep the raw table pointer stable until all stores are installed.
    zRuntimeSetGCThreshold(160u64 * MIB)
    let n = 1031u64
    let table = zMccNewObjArray(t.nodes, Int64(n))
    let handle = zMccCreateExportHandle(table)
    var i = 0u64
    while (i < n) {
        let child = zMccNewArray8(t.bytes, 65520)
        let _ = zMccWriteRefFieldStrong(child, table, table + 16u64 + i * 8u64)
        i++
    }
    eq(zMccGetGCCount(), 0u64, "no collection during cache setup")
    for (_ in 0..2) {
        let before = zLd(h + ZH_STAT_MARKED)
        let _ = zMccInvokeGC(true)
        eq(zLd(h + ZH_STAT_MARKED) - before, n + 1u64, "marks survive cache conflicts")
        eq(zMccGetAllocatedHeapSize(), n * 65536u64 + n * 8u64 + 16u64, "exact bytes after cache eviction")
    }
    let _ = zMccRemoveExportedRef(handle)
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
    let _ = vmemRelease(t.node, 4096u64)
}

// Publish a single root. The serial prefix lets idle workers reach the
// termination barrier before the last node exposes the array.
func testPartialArray(): Unit {
    let h = zHeapCreate(160u64 * MIB, 512u64 * MIB, 1u64)
    let t = Types()
    let m = zMutatorCreate(h, 4u64)
    let d = ZDriver(h)
    let poll = vmemCommitAnon(4096u64)
    zBindCarrierStack(m, poll + 4096u64, 0u64, poll)
    zBindCarrierStack(m, 0u64, 0u64, 0u64)
    zMutatorResume(m)
    let count = 524287u64
    check(fillTable(m, t, count), "array with a one-slot trailing chunk fits")
    var root = zRootGet(m, 0u64)
    let prefix = 4096u64
    var i = 0u64
    while (i < prefix) {
        let parent = newNode(m, t, i)
        zFieldStore(m, parent + 8u64, root)
        root = parent
        i++
    }
    zRootSet(m, 0u64, root)
    for (_ in 0..3) {
        let before = d.stat(ZH_STAT_MARKED)
        let chunks = d.stat(ZH_STAT_PARTIAL_ARRAYS)
        major(d, m)
        eq(d.stat(ZH_STAT_MARKED) - before, count * 2u64 + 1u64 + prefix, "array closure marked once")
        eq(d.stat(ZH_STAT_PARTIAL_ARRAYS) - chunks, 512u64, "all aligned chunks including the tail")
        eq(d.stat(ZH_STAT_MARK_CONTINUES), 0u64, "no extra mark-end handshake")
    }
    check(d.stat(ZH_STAT_PARTIAL_HELPERS) > 0u64, "helpers followed partial entries")
    root = zRootGet(m, 0u64)
    i = 0u64
    while (i < prefix) {
        root = zFieldLoad(m, root + 8u64)
        i++
    }
    zRootSet(m, 0u64, root)
    verifyTable(h, m, count, 1u64, "partial array after promotion")
    finish(h, m)
    let _ = vmemRelease(poll, 4096u64)
    let _ = vmemRelease(t.node, 4096u64)
}

func testParallelWeak(): Unit {
    let h = zRuntimeHeapInit(128u64 * MIB, 512u64 * MIB, 1u64)
    bindTestCarrier(h)
    let m = zRuntimeCurrentMutator(h)
    zMutatorPark(m)
    zBindCarrierStack(m, testTls + 4096u64, 0u64, testTls + TLD_OFFSET_POLLING_WORD)
    zBindCarrierStack(m, 0u64, 0u64, 0u64)
    zMutatorResume(m)
    let blk = makeMccTypes()
    let count = 8195u64
    let wrappers = zMccNewObjArray(blk + 768u64, Int64(count))
    let tableHandle = zMccCreateExportHandle(wrappers)
    let live = zMccNewObject(blk, 32u32)
    let liveHandle = zMccCreateExportHandle(live)
    var i = 0u64
    while (i < count) {
        let weak = zMccNewWeakRefObject(blk + 256u64, 16u32)
        let target = if (i % 2u64 == 0u64) { live } else { zMccNewObject(blk, 32u32) }
        let _ = zMccWriteRefFieldWeak(target, weak, weak + 8u64)
        if (i % 3u64 != 0u64) {
            let _ = zMccWriteRefFieldStrong(weak, wrappers, wrappers + 16u64 + 8u64 * i)
        }
        i++
    }
    // A finalizer can resurrect a wrapper that had no strong path at
    // the first weak cut. Its weak field must already have been cleared.
    let finalizable = zMccNewObject(blk, 32u32)
    let hidden = zMccNewWeakRefObject(blk + 256u64, 16u32)
    let _ = zMccWriteRefFieldStrong(hidden, finalizable, finalizable + 8u64)
    let _ = zMccWriteRefFieldWeak(finalizable, hidden, hidden + 8u64)
    let _ = zMccOnFinalizerCreated(finalizable)
    // Both byte strings hash to bucket 42. The second canonical must
    // remain discoverable through the first canonical's vacated bucket.
    let bytes = blk + 2048u64
    let first = zMccNewArray8(bytes, 2)
    let second = zMccNewArray8(bytes, 2)
    zSt32(first + 16u64, 432u64)
    zSt32(second + 16u64, 513u64)
    let _ = zMccStringDedupCanonical(bytes, first)
    let _ = zMccStringDedupCanonical(bytes, second)
    let stringHandle = zMccCreateExportHandle(second)
    let _ = zMccInvokeGC(true)
    let pending = zReferencePollPending()
    check(pending != 0u64, "finalizer enqueued")
    if (pending != 0u64) {
        let wrapper = zMccReadRefField(pending, pending + 8u64)
        check(wrapper != 0u64 && zMccReadWeakRef(wrapper, wrapper + 8u64) == 0u64,
            "finalizer sees a cleared weak edge")
    }
    let duplicate = zMccNewArray8(bytes, 2)
    zSt32(duplicate + 16u64, 513u64)
    eq(zMccStringDedupCanonical(bytes, duplicate), zMccGetExportedRef(stringHandle), "live dedup collision")
    let replacement = zMccNewArray8(bytes, 2)
    zSt32(replacement + 16u64, 432u64)
    eq(zMccStringDedupCanonical(bytes, replacement), replacement, "dead canonical dropped")
    for (round in 0..2) {
        let table = zMccGetExportedRef(tableHandle)
        let kept = zMccGetExportedRef(liveHandle)
        var bad = 0u64
        i = 0u64
        while (i < count) {
            if (i % 3u64 != 0u64) {
                let weak = zMccReadRefField(table, table + 16u64 + 8u64 * i)
                let expected = if (round == 0 && i % 2u64 == 0u64) { kept } else { 0u64 }
                if (weak == 0u64 || zMccReadWeakRef(weak, weak + 8u64) != expected) { bad++ }
                if (round == 0) {
                    let young = zMccNewObject(blk, 32u32)
                    let _ = zMccWriteRefFieldWeak(young, weak, weak + 8u64)
                }
            }
            i++
        }
        eq(bad, 0u64, "mixed live and dead wrappers after compaction, round ${round}")
        if (round == 0) { let _ = zMccInvokeGC(false) }
    }
    eq(zLd(h + ZH_STAT_BAD_REFS), 0u64, "no stale weak edges")
    let _ = zMccRemoveExportedRef(stringHandle)
    let _ = zMccRemoveExportedRef(liveHandle)
    let _ = zMccRemoveExportedRef(tableHandle)
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
    let _ = vmemRelease(blk, 4096u64)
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

// Shared words: [0] stop flag, [1] finished count, [2] damage, [3] operations, [4] started count.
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
    zAdd(shared + 32u64, 1u64)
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
    // A parked mutator counts as arrived even before its worker has started.
    while (zLdAcq(shared + 32u64) != threads) {
        let _ = sysSchedYield()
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

var g_finalizerCalls: UInt64 = 0u64
var g_finalizerLastObj: UInt64 = 0u64

@C
func testFinalizerCallback(obj: UInt64, _: UInt64): Unit {
    g_finalizerCalls = g_finalizerCalls + 1u64
    g_finalizerLastObj = obj
}

func makeMccTypes(): UInt64 {
    // 4 KiB page holding TypeInfo records at 256B offsets:
    //   +0    : nodeClass   (class: ref a @8, ref b @16, u64 id @24; instSize=24, gctib=0x8000..0003)
    //   +256  : weakClass   (WeakRef class: kind=-123, ref referent @8; instSize=8, gctib=0x8000..0001)
    //   +512  : pairStruct  (struct: kind=22, ref r @0, u64 tag @8; instSize=16, gctib=0x8000..0001)
    //   +768  : refArrTi    (RawArray<nodeClass>)
    //   +1024 : u8Ti        (UInt8: kind=4, size=1)
    //   +1280 : u16Ti       (UInt16: kind=5, size=2)
    //   +1536 : u32Ti       (UInt32: kind=6, size=4)
    //   +1792 : u64Ti       (UInt64: kind=7, size=8)
    //   +2048 : arr8Ti      (RawArray<UInt8>)
    //   +2304 : arr16Ti     (RawArray<UInt16>)
    //   +2560 : arr32Ti     (RawArray<UInt32>)
    //   +2816 : arr64Ti     (RawArray<UInt64>)
    //   +3072 : pairArrTi   (RawArray<pairStruct>)
    //   +3328 : tupleTi     (Tuple(nodeClass, UInt64): kind=21, fieldNum=2, instSize=16)
    //   +3584 : tupleFieldOffsets (u32[2] = {0, 8})
    //   +3648 : tupleFieldTypes   (u64[2] = {nodeClass, u64Ti})
    //   +3712 : boxU64Ti    (UInt64 boxed wrapper: instSize=8, no refs)
    let blk = vmemCommitAnon(4096u64)
    let nodeClass = blk + 0u64
    let weakClass = blk + 256u64
    let pairStruct = blk + 512u64
    let refArrTi = blk + 768u64
    let u8Ti = blk + 1024u64
    let u16Ti = blk + 1280u64
    let u32Ti = blk + 1536u64
    let u64Ti = blk + 1792u64
    let arr8Ti = blk + 2048u64
    let arr16Ti = blk + 2304u64
    let arr32Ti = blk + 2560u64
    let arr64Ti = blk + 2816u64
    let pairArrTi = blk + 3072u64
    let tupleTi = blk + 3328u64
    let tupleOffs = blk + 3584u64
    let tupleTypes = blk + 3648u64
    let boxU64Ti = blk + 3712u64

    Types.make(nodeClass, 0x80u64, 1u64, 24u64, 0x8000_0000_0000_0003u64, 0u64)
    // Install finalizer callback on nodeClass (@+40, typeArgsNum@+29 == 0)
    let finFnPtr: CFunc<(UInt64, UInt64) -> Unit> = testFinalizerCallback
    zSt(nodeClass + 40u64, UInt64(CPointer<Unit>(finFnPtr).toUIntNative()))

    Types.make(weakClass, 0x85u64, 1u64, 8u64, 0x8000_0000_0000_0001u64, 0u64) // -123 == 0x85
    Types.make(pairStruct, 22u64, 1u64, 16u64, 0x8000_0000_0000_0001u64, 0u64)
    Types.make(refArrTi, 0x82u64, 1u64, 8u64, 0u64, nodeClass)
    Types.make(u8Ti, 4u64, 0u64, 1u64, 0u64, 0u64)
    Types.make(u16Ti, 5u64, 0u64, 2u64, 0u64, 0u64)
    Types.make(u32Ti, 6u64, 0u64, 4u64, 0u64, 0u64)
    Types.make(u64Ti, 7u64, 0u64, 8u64, 0u64, 0u64)
    Types.make(arr8Ti, 0x82u64, 0u64, 1u64, 0u64, u8Ti)
    Types.make(arr16Ti, 0x82u64, 0u64, 2u64, 0u64, u16Ti)
    Types.make(arr32Ti, 0x82u64, 0u64, 4u64, 0u64, u32Ti)
    Types.make(arr64Ti, 0x82u64, 0u64, 8u64, 0u64, u64Ti)
    Types.make(pairArrTi, 0x82u64, 1u64, 16u64, 0u64, pairStruct)

    Types.make(tupleTi, 21u64, 1u64, 16u64, 0x8000_0000_0000_0001u64, 0u64) // TYPE_KIND_TUPLE=21
    zSt8(tupleTi + 10u64, 2u64) // fieldNum = 2
    zSt8(tupleTi + 11u64, 0u64)
    zSt(tupleTi + 32u64, tupleOffs)
    zSt(tupleTi + 56u64, tupleTypes)
    zSt32(tupleOffs + 0u64, 0u64)
    zSt32(tupleOffs + 4u64, 8u64)
    zSt(tupleTypes + 0u64, nodeClass)
    zSt(tupleTypes + 8u64, u64Ti)

    Types.make(boxU64Ti, 7u64, 0u64, 8u64, 0u64, 0u64)
    return blk
}

func testMccAlloc(): Unit {
    let h = zRuntimeHeapInit(64u64 * MIB, 512u64 * MIB, 2u64)
    check(h != 0u64, "runtime heap initialized")
    eq(g_cjHeapRangeCount, 1u64, "g_cjHeapRangeCount published")
    eq(UInt64(g_cjFixedLoadShift16), 16u64, "g_cjFixedLoadShift16 is 16")
    eq(g_cjStoreBarrierBufferCurrentOffset, UInt64(Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET), "store barrier cursor")

    let blk = makeMccTypes()
    let nodeClass = blk + 0u64
    let refArrTi = blk + 768u64
    let arr8Ti = blk + 2048u64
    let arr16Ti = blk + 2304u64
    let arr32Ti = blk + 2560u64
    let arr64Ti = blk + 2816u64
    let pairArrTi = blk + 3072u64
    let tupleTi = blk + 3328u64
    let boxU64Ti = blk + 3712u64

    let obj = zMccNewObject(nodeClass, 32u32)
    check(obj != 0u64 && zGlobalsIsHeapAddress(obj), "NewObject allocates in heap")
    eq(zMccGetAllocatedHeapSize(), 32u64, "first object excludes unused eden space")
    eq(zTypeInfoOf(obj), nodeClass, "NewObject sets StateWord TypeInfo")
    zSt(obj + 24u64, 0xCAFEu64)

    let pinned = zMccNewPinnedObject(nodeClass, 32u32)
    check(pinned != 0u64 && zGlobalsIsHeapAddress(pinned), "NewPinnedObject allocates in heap")
    eq(zMccGetAllocatedHeapSize(), 64u64, "pinned allocation counts once")
    let pins = zPageOf(h, pinned) + ZP_PINNED
    zRuntimePinArray(pinned, true)
    zRuntimePinArray(pinned, true)
    eq(zLd(pins), 5u64, "two outstanding borrows plus permanent pin")
    zRuntimePinArray(pinned, false)
    eq(zLd(pins), 3u64, "one borrow still active")
    zRuntimePinArray(pinned, false)
    zRuntimePinArray(pinned, false)
    eq(zLd(pins), 1u64, "unmatched release preserves permanent pin")
    zSt(pinned + 24u64, 0xBEEFu64)

    // Keep both obj & pinned rooted across GC, allocate garbage to force evacuation.
    let hObj = zMccCreateExportHandle(obj)
    let hPin = zMccCreateExportHandle(pinned)
    var i: UInt64 = 0u64
    while (i < 70000u64) {
        let _ = zMccNewObject(nodeClass, 32u32)
        i = i + 1u64
    }
    let _ = zMccInvokeGC(true)
    let objAfter = zMccGetExportedRef(hObj)
    let pinAfter = zMccGetExportedRef(hPin)
    eq(zMccGetAllocatedHeapSize(), 64u64, "GC counts only the relocated and pinned survivors")
    check(objAfter != 0u64 && objAfter != obj, "normal object relocated during GC")
    eq(zLd(objAfter + 24u64), 0xCAFEu64, "relocated object payload preserved")
    eq(pinAfter, pinned, "pinned object never relocates during GC")
    eq(zLd(pinAfter + 24u64), 0xBEEFu64, "pinned object payload preserved")
    let _ = zMccRemoveExportedRef(hObj)
    let _ = zMccRemoveExportedRef(hPin)

    // Placement alignment is 1 KiB / 2 MiB, but both objects have 16-byte headers.
    let med = zMccCreateExportHandle(zMccNewArray8(arr8Ti, 1024 * 1024))
    eq(zMccGetAllocatedHeapSize(), 64u64 + MIB + 16u64, "medium allocation excludes padding")
    let big = zMccCreateExportHandle(zMccNewArray8(arr8Ti, 5 * 1024 * 1024))
    eq(zMccGetAllocatedHeapSize(), 64u64 + 6u64 * MIB + 32u64, "large allocation excludes padding")
    let _ = zMccInvokeGC(true)
    eq(zMccGetAllocatedHeapSize(), 6u64 * MIB + 32u64, "only rooted array bytes survive")
    let _ = zMccRemoveExportedRef(med)
    let _ = zMccRemoveExportedRef(big)

    // Typed & generic array allocations
    let a8 = zMccNewArray8(arr8Ti, 13)
    let a16 = zMccNewArray16(arr16Ti, 7)
    let a32 = zMccNewArray32(arr32Ti, 5)
    let a64 = zMccNewArray64(arr64Ti, 4)
    let aObj = zMccNewObjArray(refArrTi, 3)
    let aStruct = zMccNewArray(pairArrTi, 2)
    let aGenRef = zMccNewArrayGeneric(refArrTi, 4)
    let aGen8 = zMccNewArrayGeneric(arr8Ti, 9)
    let aGen64 = zMccNewArrayGeneric(arr64Ti, 6)
    eq(zLd(a8 + 8u64), 13u64, "NewArray8 length")
    eq(zLd(a16 + 8u64), 7u64, "NewArray16 length")
    eq(zLd(a32 + 8u64), 5u64, "NewArray32 length")
    eq(zLd(a64 + 8u64), 4u64, "NewArray64 length")
    eq(zLd(aObj + 8u64), 3u64, "NewObjArray length")
    eq(zLd(aStruct + 8u64), 2u64, "NewArray struct length")
    eq(zLd(aGenRef + 8u64), 4u64, "NewArrayGeneric ref length")
    eq(zLd(aGen8 + 8u64), 9u64, "NewArrayGeneric u8 length")
    eq(zLd(aGen64 + 8u64), 6u64, "NewArrayGeneric u64 length")
    eq(zMccNewArray8(arr8Ti, -1), 0u64, "negative array length rejected")
    eq(zMccNewArray64(arr64Ti, 0x2000_0000_0000_0000), 0u64, "overflow array length rejected")

    // NewAndInitEnumTupleObject: tuple(nodeClass, UInt64)
    let child = zMccNewObject(nodeClass, 32u32)
    zSt(child + 24u64, 777u64)
    let boxedVal = zMccNewObject(boxU64Ti, 16u32)
    zSt(boxedVal + 8u64, 0x12345678u64)
    let argArr = zMccNewObjArray(refArrTi, 2)
    let _ = zMccWriteRefFieldStrong(child, argArr, argArr + 16u64)
    let _ = zMccWriteRefFieldStrong(boxedVal, argArr, argArr + 24u64)
    let cjArrBuf = vmemCommitAnon(4096u64)
    zSt(cjArrBuf + 0u64, argArr)
    zSt(cjArrBuf + 8u64, 0u64)
    zSt(cjArrBuf + 16u64, 2u64)
    let tup = zMccNewAndInitEnumTupleObject(tupleTi, cjArrBuf)
    check(tup != 0u64, "NewAndInitEnumTupleObject created tuple")
    eq(zMccReadRefField(tup, tup + 8u64), child, "tuple ref field initialized")
    eq(zLd(tup + 16u64), 0x12345678u64, "tuple primitive field initialized")

    zSt(cjArrBuf + 16u64, 3u64)
    eq(zMccNewAndInitEnumTupleObject(tupleTi, cjArrBuf), 0u64, "reject view longer than backing array")
    zSt(cjArrBuf + 8u64, !0u64)
    zSt(cjArrBuf + 16u64, 2u64)
    eq(zMccNewAndInitEnumTupleObject(tupleTi, cjArrBuf), 0u64, "reject wrapping argument view")
    let padded = zMccNewObjArray(refArrTi, 3)
    let _ = zMccWriteRefFieldStrong(child, padded, padded + 24u64)
    let _ = zMccWriteRefFieldStrong(boxedVal, padded, padded + 32u64)
    zSt(cjArrBuf, padded)
    zSt(cjArrBuf + 8u64, 1u64)
    let sliced = zMccNewAndInitEnumTupleObject(tupleTi, cjArrBuf)
    eq(zMccReadRefField(sliced, sliced + 8u64), child, "tuple uses view start")
    eq(zLd(sliced + 16u64), 0x12345678u64, "tuple uses view length")

    // A reused mutator retains its allocation history but no managed
    // roots, local mappings, or poll address from the previous owner.
    let m = zRuntimeCurrentMutator(h)
    let before = zDriverStat(h, ZH_STAT_ALLOCATED_BYTES)
    let _ = zMccNewObject(nodeClass, 32u32)
    zRootSet(m, 0u64, child)
    let _ = zMccStartLocalRegion(1u64)
    let localObj = zMccNewLocalObject(nodeClass, 32u32)
    check(zIsLocalAddress(localObj), "local object before detach")
    zRuntimeDetach(m)
    let reused = zRuntimeAttach(h, 0u64, 0u64, cjArrBuf)
    eq(reused, m, "retired mutator reused")
    eq(zRootGet(reused, 0u64), 0u64, "retired root reset")
    check(!zIsLocalAddress(localObj), "retired local mapping released")
    eq(zDriverStat(h, ZH_STAT_ALLOCATED_BYTES), before + 32u64, "allocation count survives reuse")
    zRuntimeDetach(reused)
    zSt(cjArrBuf, 123u64)
    let _ = zRuntimeCurrentMutator(h)
    // Fill all three handshake arrays up to the reserved driver slot.
    var count = zLd(h + ZH_MUTATOR_COUNT)
    while (count < Z_MAX_MUTATORS - 1u64 && zMutatorCreate(h, 1u64) != 0u64) { count++ }
    eq(count, Z_MAX_MUTATORS - 1u64, "full mutator capacity")
    eq(zMutatorCreate(h, 1u64), 0u64, "driver slot reserved")
    let _ = zMccInvokeGC(true)
    eq(zLd(cjArrBuf), 123u64, "GC never arms a detached poll")
    let _ = vmemRelease(cjArrBuf, 4096u64)
    let _ = vmemRelease(blk, 4096u64)
    let _ = zRuntimeHeapShutdown()

    // The native runtime registers a bootstrap arena before starting ZGC.
    // Generated code checks only the first range before calling a helper.
    let arena = vmemCommitAnon(4096u64)
    zGlobalsPublishHeapRange(arena, arena + 4096u64)
    let heap = zRuntimeHeapInit(64u64 * MIB, 128u64 * MIB, 2u64)
    let base = zLd(heap + ZH_HEAP_BASE)
    eq(g_cjHeapRangeCount, 2u64, "both arenas registered")
    eq(g_cjHeapRangeStart.slots[0], base, "mutator heap checked inline")
    eq(g_cjHeapRangeEnd.slots[0], base + 128u64 * MIB, "full virtual range checked inline")
    check(zGlobalsIsHeapAddress(arena) && !zGlobalsIsHeapAddress(arena + 4096u64), "bootstrap bounds preserved")
    let _ = zRuntimeHeapShutdown()
    let _ = vmemRelease(arena, 4096u64)
}

func testMccBarriers(): Unit {
    let h = zRuntimeHeapInit(64u64 * MIB, 512u64 * MIB, 2u64)
    bindTestCarrier(h)
    let blk = makeMccTypes()
    let nodeClass = blk + 0u64
    let pairStruct = blk + 512u64
    let refArrTi = blk + 768u64
    let pairArrTi = blk + 3072u64

    let n1 = zMccNewObject(nodeClass, 32u32)
    let n2 = zMccNewObject(nodeClass, 32u32)
    let n3 = zMccNewObject(nodeClass, 32u32)
    zSt(n1 + 24u64, 101u64)
    zSt(n2 + 24u64, 202u64)
    zSt(n3 + 24u64, 303u64)

    // WriteRefField / ReadRefField + StaticRef surviving live GC relocation
    let _ = zMccWriteRefField(n2, n1, n1 + 8u64)
    eq(zMccReadRefField(n1, n1 + 8u64), n2, "ReadRefField matches WriteRefField")

    let staticBuf = vmemCommitAnon(4096u64)
    let staticSlot = staticBuf
    let _ = zMccWriteStaticRef(n1, staticSlot)
    eq(zMccReadStaticRef(staticSlot), n1, "ReadStaticRef matches WriteStaticRef")

    // ArrayCopyRef (disjoint + backward overlapping)
    let arrA = zMccNewObjArray(refArrTi, 4)
    let arrB = zMccNewObjArray(refArrTi, 4)
    let _ = zMccWriteRefFieldStrong(n1, arrA, arrA + 16u64)
    let _ = zMccWriteRefFieldStrong(n2, arrA, arrA + 24u64)
    let _ = zMccWriteRefFieldStrong(n3, arrA, arrA + 32u64)
    let _ = zMccArrayCopyRef(arrB, arrB + 16u64, 24u64, arrA, arrA + 16u64, 24u64)
    eq(zMccReadRefField(arrB, arrB + 16u64), n1, "ArrayCopyRef[0]")
    eq(zMccReadRefField(arrB, arrB + 24u64), n2, "ArrayCopyRef[1]")
    eq(zMccReadRefField(arrB, arrB + 32u64), n3, "ArrayCopyRef[2]")
    // Overlapping shift right by 1 element inside arrB: [n1, n2, n3, 0] -> [n1, n1, n2, n3]
    let _ = zMccArrayCopyRef(arrB, arrB + 24u64, 24u64, arrB, arrB + 16u64, 24u64)
    eq(zMccReadRefField(arrB, arrB + 24u64), n1, "ArrayCopyRef overlap[1]")
    eq(zMccReadRefField(arrB, arrB + 32u64), n2, "ArrayCopyRef overlap[2]")
    eq(zMccReadRefField(arrB, arrB + 40u64), n3, "ArrayCopyRef overlap[3]")

    // Struct read/write & ArrayCopyStruct & ArrayCopyGeneric (struct {ref, u64})
    let sArr = zMccNewArray(pairArrTi, 3)
    let stackPair = staticBuf + 256u64
    zSt(stackPair + 0u64, n2)
    zSt(stackPair + 8u64, 0xABCDu64)
    let gctibPair = 0x8000_0000_0000_0001u64
    let _ = zMccWriteStructField(sArr, sArr + 16u64, 16u64, stackPair, 16u64, gctibPair)
    let _ = zMccArrayCopyGeneric(sArr, sArr + 32u64, 16u64, sArr, sArr + 16u64, 16u64)
    let outPair = staticBuf + 512u64
    let _ = zMccReadStructField(outPair, sArr, sArr + 32u64, 16u64, gctibPair)
    eq(zLd(outPair + 0u64), n2, "ReadStructField/ArrayCopyGeneric ref preserved")
    eq(zLd(outPair + 8u64), 0xABCDu64, "ReadStructField/ArrayCopyGeneric prim preserved")

    // WriteStaticStruct / ReadStaticStruct
    let staticStruct = staticBuf + 768u64
    let _ = zMccWriteStaticStruct(staticStruct, 16u64, stackPair, 16u64, gctibPair)
    let outStaticStruct = staticBuf + 896u64
    let _ = zMccReadStaticStruct(outStaticStruct, 16u64, staticStruct, 16u64, gctibPair)
    eq(zLd(outStaticStruct + 0u64), n2, "ReadStaticStruct ref preserved")
    eq(zLd(outStaticStruct + 8u64), 0xABCDu64, "ReadStaticStruct prim preserved")

    // WriteGeneric / ReadGeneric / WriteGenericPayload / ReadGenericPayload / AssignGeneric
    let boxSrc = zMccNewObject(pairStruct, 24u32)
    let boxDst = zMccNewObject(pairStruct, 24u32)
    let _ = zMccWriteGenericPayload(boxSrc, stackPair, 16u64)
    let _ = zMccAssignGeneric(boxDst, boxSrc, pairStruct)
    let outPayload = staticBuf + 1024u64
    let _ = zMccReadGenericPayload(outPayload, boxDst, 16u64)
    eq(zLd(outPayload + 0u64), n2, "AssignGeneric/ReadGenericPayload ref")
    eq(zLd(outPayload + 8u64), 0xABCDu64, "AssignGeneric/ReadGenericPayload prim")
    let boxDst2 = zMccNewObject(pairStruct, 24u32)
    let _ = zMccWriteGeneric(sArr, sArr + 48u64, boxSrc, 16u64)
    let _ = zMccReadGeneric(boxDst2, sArr, sArr + 48u64, 16u64)
    eq(zMccReadRefField(boxDst2, boxDst2 + 8u64), n2, "WriteGeneric/ReadGeneric ref")
    eq(zLd(boxDst2 + 16u64), 0xABCDu64, "WriteGeneric/ReadGeneric prim")

    // Value-only boxes bypass reference classification, including for packed fields.
    let prim = zMccNewObject(blk + 3712u64, 16u32)
    let packed = staticBuf + 1201u64
    zSt(prim + 8u64, 0x0123456789ABCDEFu64)
    zSt8(packed + 8u64, 42u64)
    let _ = zMccWriteGeneric(0u64, packed, prim, 8u64)
    zSt(prim + 8u64, 0u64)
    let _ = zMccReadGeneric(prim, 0u64, packed, 8u64)
    eq(zLd(prim + 8u64), 0x0123456789ABCDEFu64, "packed generic round trip")
    eq(zLd8(packed + 8u64), 42u64, "packed copy respects bounds")

    // Shift a pair of references to the right in the same array.
    let _ = zMccWriteStructField(arrB, arrB + 32u64, 16u64, arrB + 24u64, 16u64, 0x8000_0000_0000_0003u64)
    eq(zMccReadRefField(arrB, arrB + 32u64), n1, "inline move first reference")
    eq(zMccReadRefField(arrB, arrB + 40u64), n2, "inline move preserves unread reference")

    // Atomic Read / Write / Swap / CompareSwap across live GC phase flip!
    let _ = zMccAtomicWriteReference(n2, n1, n1 + 16u64, 5i32)
    eq(zMccAtomicReadReference(n1, n1 + 16u64, 2i32), n2, "AtomicReadReference")
    let prevSwap = zMccAtomicSwapReference(n3, n1, n1 + 16u64, 5i32)
    eq(prevSwap, n2, "AtomicSwapReference returns previous")
    check(!zMccAtomicCompareSwapReference(n2, n1, n1, n1 + 16u64, 5i32, 2i32), "AtomicCAS rejects mismatch")
    check(zMccAtomicCompareSwapReference(n3, n2, n1, n1 + 16u64, 5i32, 2i32), "AtomicCAS succeeds on match")

    // Trigger live GC relocation while n1 is rooted only via staticSlot!
    var i: UInt64 = 0u64
    while (i < 70000u64) {
        let _ = zMccNewObject(nodeClass, 32u32)
        i = i + 1u64
    }
    let _ = zMccInvokeGC(true)
    let n1New = zMccReadStaticRef(staticSlot)
    check(n1New != 0u64 && n1New != n1, "static root survived and relocated")
    eq(zLd(n1New + 24u64), 101u64, "relocated static root payload intact")
    // Preloaded load barrier on stale-colored field of n1New must remap & self-heal!
    let staleRaw = zLd(n1New + 8u64)
    let n2New = zMccLoadBarrierOnOopFieldPreloaded(staleRaw, n1New + 8u64)
    check(n2New != 0u64 && n2New != n2, "preloaded load barrier remapped child")
    eq(zLd(n2New + 24u64), 202u64, "remapped child payload intact")
    eq(zLd(n1New + 8u64) & zColor(h).loadBadMask, 0u64, "preloaded load barrier self-healed slot")
    // Atomic CAS against n1New+16u64 (which held n2 before GC) must match relocated n2New!
    check(zMccAtomicCompareSwapReference(n2New, n1New, n1New, n1New + 16u64, 5i32, 2i32),
        "AtomicCAS matches uncolored relocated identity after GC")
    eq(zMccAtomicReadReference(n1New, n1New + 16u64, 2i32), n1New, "AtomicCAS wrote new ref")

    let _ = vmemRelease(staticBuf, 4096u64)
    let _ = vmemRelease(blk, 4096u64)
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
}

func testMccLocalRegion(): Unit {
    let h = zRuntimeHeapInit(64u64 * MIB, 512u64 * MIB, 2u64)
    bindTestCarrier(h)
    let blk = makeMccTypes()
    let nodeClass = blk + 0u64
    let pairStruct = blk + 512u64
    let arr8Ti = blk + 2048u64
    let arr32Ti = blk + 2560u64
    let refArrTi = blk + 768u64
    g_finalizerCalls = 0u64
    g_finalizerLastObj = 0u64

    eq(zMccGetAllocatedLocalObjectSize(), 0u64, "local size starts at 0")
    let _ = zMccStartLocalRegion(0x1000u64)
    let outerObj = zMccNewLocalObject(nodeClass, 32u32)
    check(outerObj != 0u64 && zIsLocalAddress(outerObj), "NewLocalObject in local region")
    let afterOuter = zMccGetAllocatedLocalObjectSize()
    check(afterOuter >= 32u64, "local allocated bytes grew")

    // Store a heap object inside outerObj via MaybeLocalWriteRef, then force GC evacuation!
    let heapTarget = zMccNewObject(nodeClass, 32u32)
    zSt(heapTarget + 24u64, 9876u64)
    let _ = zMccMaybeLocalWriteRef(heapTarget, outerObj, outerObj + 8u64)
    eq(zMccReadRefField(outerObj, outerObj + 8u64), heapTarget, "local field holds heap target")

    // Inner nested region with local arrays + local finalizers
    let _ = zMccStartLocalRegion(0x2000u64)
    let innerObj = zMccNewLocalFinalizer(nodeClass, 32u32)
    let innerEarly = zMccNewLocalFinalizer(nodeClass, 32u32)
    let lArr8 = zMccNewLocalArray8(arr8Ti, 16)
    let lArr32 = zMccNewLocalArray32(arr32Ti, 4)
    let lGenArr = zMccNewLocalGenericArray(refArrTi, 2)
    check(lArr8 != 0u64 && lArr32 != 0u64 && lGenArr != 0u64, "local arrays allocated")
    check(zMccGetAllocatedLocalObjectSize() > afterOuter, "inner local bytes grew")

    // Register two finalizers; remove one early, let EndLocalRegion run the other.
    let _ = zMccAddLocalFinalizer(innerObj)
    let _ = zMccAddLocalFinalizer(innerEarly)
    let _ = zMccRemoveLocalFinalizer(innerEarly)
    eq(g_finalizerCalls, 1u64, "RemoveLocalFinalizer ran early finalizer")
    eq(g_finalizerLastObj, innerEarly, "early finalizer received innerEarly")

    // Modal struct & generic writes into local object
    let localBox = zMccNewLocalObject(pairStruct, 24u32)
    let localBox2 = zMccNewLocalObject(pairStruct, 24u32)
    let tmpPair = vmemCommitAnon(4096u64)
    zSt(tmpPair, heapTarget)
    zSt(tmpPair + 8u64, 555u64)
    let _ = zMccMaybeLocalWriteStruct(localBox, localBox + 8u64, 16u64, tmpPair, 16u64, 0x8000_0000_0000_0001u64)
    let _ = zMccWriteGenericPayload(localBox2, tmpPair, 16u64)
    eq(zLd(localBox2 + 8u64), heapTarget, "generic local payload uses plain reference")
    eq(zLd(localBox2 + 16u64), 555u64, "generic local payload preserves primitive")
    let _ = zMccAssignLocalGeneric(localBox2, localBox, pairStruct)
    eq(zMccReadRefField(localBox2, localBox2 + 8u64), heapTarget, "AssignLocalGeneric copied ref")
    eq(zLd(localBox2 + 16u64), 555u64, "AssignLocalGeneric copied prim")

    let _ = zMccEndLocalRegion(0x2000u64)
    eq(g_finalizerCalls, 2u64, "EndLocalRegion ran remaining inner finalizer")
    eq(g_finalizerLastObj, innerObj, "inner finalizer received innerObj")
    eq(zMccGetAllocatedLocalObjectSize(), afterOuter, "inner local bytes reclaimed cleanly")

    // Trigger GC while heapTarget is rooted ONLY through outerObj's local-root entry!
    var i: UInt64 = 0u64
    while (i < 70000u64) {
        let _ = zMccNewObject(nodeClass, 32u32)
        i = i + 1u64
    }
    let _ = zMccInvokeGC(true)
    let remappedTarget = zMccReadRefField(outerObj, outerObj + 8u64)
    check(remappedTarget != 0u64 && remappedTarget != heapTarget, "local root kept heap target alive and remapped it")
    eq(zLd(remappedTarget + 24u64), 9876u64, "remapped heap target payload intact")

    let _ = zMccEndLocalRegion(0x1000u64)
    eq(zMccGetAllocatedLocalObjectSize(), 0u64, "outer local bytes reclaimed to 0")
    check(!zIsLocalAddress(outerObj), "outerObj no longer a local address after EndLocalRegion")

    let _ = vmemRelease(tmpPair, 4096u64)
    let _ = vmemRelease(blk, 4096u64)
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
}

func testMccGcRefsAndDedup(): Unit {
    let h = zRuntimeHeapInit(64u64 * MIB, 512u64 * MIB, 2u64)
    bindTestCarrier(h)
    let blk = makeMccTypes()
    let nodeClass = blk + 0u64
    let weakClass = blk + 256u64
    let arr8Ti = blk + 2048u64
    g_finalizerCalls = 0u64
    g_finalizerLastObj = 0u64

    // Stats before GC
    eq(zMccGetMaxHeapSize(), 64u64 * MIB, "GetMaxHeapSize")
    eq(zMccGetGCCount(), 0u64, "GetGCCount starts 0")
    check(!zMccIsGCRunning(), "IsGCRunning false at rest")

    // Export handles + ABA generation safety + CrossAccessBarrier
    let expObj = zMccNewObject(nodeClass, 32u32)
    zSt(expObj + 24u64, 4242u64)
    let h1 = zMccCreateExportHandle(expObj)
    check(h1 != Z_INVALID_EXPORT_HANDLE, "CreateExportHandle succeeded")
    eq(zMccGetExportedRef(h1), expObj, "GetExportedRef returns object")
    let _ = zMccCrossAccessBarrier(h1)
    let _ = zMccRemoveExportedRef(h1)
    eq(zMccGetExportedRef(h1), 0u64, "GetExportedRef returns 0 after remove")
    let expObj2 = zMccNewObject(nodeClass, 32u32)
    let h2 = zMccCreateExportHandle(expObj2)
    check(h2 != h1, "reused export slot bumps ABA generation")
    eq(zMccGetExportedRef(h1), 0u64, "stale handle rejected after slot reuse")
    eq(zMccGetExportedRef(h2), expObj2, "new handle resolves")
    let _ = zMccRemoveExportedRef(h2)

    // WeakRef clearing across GC
    let wRef = zMccNewWeakRefObject(weakClass, 16u32)
    let wTarget = zMccNewObject(nodeClass, 32u32)
    let _ = zMccWriteRefFieldWeak(wTarget, wRef, wRef + 8u64)
    eq(zMccReadWeakRef(wRef, wRef + 8u64), wTarget, "ReadWeakRef returns live referent before GC")
    let hWeak = zMccCreateExportHandle(wRef)

    // Finalizer registration & resurrection across GC
    let _ = zMccSetReferenceMethods(0x111u64, 0x222u64, 0x333u64)
    check(zMccReferenceRuntimeRunning(), "ReferenceRuntimeRunning true")
    let finObj = zMccNewObject(nodeClass, 32u32)
    zSt(finObj + 24u64, 8888u64)
    eq(zMccOnFinalizerCreated(finObj), finObj, "OnFinalizerCreated returns object")

    // String deduplication
    let s1 = zMccNewArray8(arr8Ti, 5)
    let s2 = zMccNewArray8(arr8Ti, 5)
    let s3 = zMccNewArray8(arr8Ti, 5)
    zSt32(s1 + 16u64, 0x6C6C6568u64) // "hell"
    zSt8(s1 + 20u64, 0x6Fu64)        // "o"
    zSt32(s2 + 16u64, 0x6C6C6568u64)
    zSt8(s2 + 20u64, 0x6Fu64)
    zSt32(s3 + 16u64, 0x726F7721u64)
    zSt8(s3 + 20u64, 0x64u64)
    let hStr = zMccCreateExportHandle(s1)
    eq(zMccStringDedupCanonical(arr8Ti, s1), s1, "first canonical installs s1")
    eq(zMccStringDedupCanonical(arr8Ti, s2), s1, "duplicate s2 deduplicates to s1")
    eq(zMccStringDedupCanonical(arr8Ti, s3), s3, "distinct s3 installs s3")

    // Force GC: wTarget is dead (weak only), finObj is unreachable (must be resurrected to pending),
    // s1 is live (rooted via hStr) while s3 is dead.
    var i: UInt64 = 0u64
    while (i < 70000u64) {
        let _ = zMccNewObject(nodeClass, 32u32)
        i = i + 1u64
    }
    let _ = zMccInvokeGC(true)
    check(zMccGetGCCount() >= 1u64, "GetGCCount incremented")
    check(zMccGetGCFreedSize() > 0u64, "GetGCFreedSize positive after garbage reclamation")
    check(zMccGetRealHeapSize() >= 0, "GetRealHeapSize non-negative")
    check(zMccGetAllocatedHeapSize() > 0u64, "GetAllocatedHeapSize positive")

    let wRefAfter = zMccGetExportedRef(hWeak)
    eq(zMccReadWeakRef(wRefAfter, wRefAfter + 8u64), 0u64, "WeakRef referent cleared after GC")

    let pendingObj = zMccReferenceWaitPending()
    check(pendingObj != 0u64, "unreachable finalizer object enqueued to pending list")
    eq(zLd(pendingObj + 24u64), 8888u64, "resurrected finalizer object payload intact")
    let _ = zMccReferenceInvokeFinalize(pendingObj)
    eq(g_finalizerCalls, 1u64, "ReferenceInvokeFinalize invoked finalizer callback")
    eq(g_finalizerLastObj, pendingObj, "finalizer received resurrected object")

    // Heap dump to a real pipe fd (Linux SYS_pipe2 = 293 on x86_64)
    check(!zMccDumpCJHeapData(-1i32), "DumpCJHeapData rejects negative fd")
    let pipeBuf = vmemCommitAnon(4096u64)
    let pr = sysSyscall2(293, Int64(pipeBuf), 0)
    if (pr.isOk()) {
        let rfd = Int32(zLd32(pipeBuf))
        let wfd = Int32(zLd32(pipeBuf + 4u64))
        check(zMccDumpCJHeapData(wfd), "DumpCJHeapData writes binary snapshot to pipe fd")
        let _ = sysClose(wfd)
        let _ = sysClose(rfd)
    }

    let _ = zMccRemoveExportedRef(hWeak)
    let _ = zMccRemoveExportedRef(hStr)

    // Grow all three registries and the pending queue. The earlier pop
    // leaves the ring head nonzero, exercising wraparound during resize.
    let handles = vmemCommitAnon(65536u64)
    i = 0u64
    while (i < 5000u64) {
        let weak = zMccNewWeakRefObject(weakClass, 16u32)
        let obj = zMccNewObject(nodeClass, 32u32)
        zSt(obj + 24u64, i + 1u64)
        let _ = zMccWriteRefFieldWeak(obj, weak, weak + 8u64)
        zSt(handles + i * 8u64, zMccCreateExportHandle(weak))
        let _ = zMccOnFinalizerCreated(obj)
        i++
    }
    let _ = zMccInvokeGC(true)
    let _ = zMccInvokeGC(true)
    i = 0u64
    while (i < 5000u64) {
        let handle = zLd(handles + i * 8u64)
        let weak = zMccGetExportedRef(handle)
        let obj = zReferencePollPending()
        if (weak == 0u64 || obj == 0u64 || zLd(obj + 24u64) != i + 1u64 ||
            zMccReadWeakRef(weak, weak + 8u64) != 0u64) {
            check(false, "reference table growth lost entry ${i}")
            break
        }
        let _ = zMccRemoveExportedRef(handle)
        i++
    }
    eq(zReferencePollPending(), 0u64, "all pending entries consumed")
    let _ = vmemRelease(handles, 65536u64)
    let _ = vmemRelease(pipeBuf, 4096u64)
    let _ = vmemRelease(blk, 4096u64)
    unbindTestCarrier()
    let _ = zRuntimeHeapShutdown()
}

// Verifies 64-bit word-op zRemsetMoveObject against a bit-by-bit oracle across
// arbitrary bit offsets, cross-word boundaries, disjoint moves, and overlapping
// downward in-place slides with stale destination bits and guard bits.
@OverflowWrapping
func testRemsetWordMove(): Unit {
    let h = zHeapCreate(16u64 * MIB, 128u64 * MIB, 2u64)
    let a = ZPageAllocator(h)
    let p0 = a.allocPage(0u8, 64u64, 15u8) // old page 0
    let p1 = a.allocPage(0u8, 64u64, 15u8) // old page 1
    check(p0 != 0u64 && p1 != 0u64, "allocated two old pages")
    let rs = ZRememberedSet(h)
    let base0 = zAddressOf(h, zLd(p0 + ZP_START))
    let base1 = zAddressOf(h, zLd(p1 + ZP_START))
    let map = zLd(h + ZH_REMSET_0 + (zLdAcq(h + ZH_REMSET_CURRENT) << 3u64))
    let windowBits = 512u64 // 8 words = 4096 heap bytes per test region

    func runCase(samePage: Bool, sBitOff: UInt64, dBitOff: UInt64, nBits: UInt64, seed: UInt64): Bool {
        // Clear both 512-bit windows
        zZero(map + (zOffsetOf(h, base0) >> 6u64), 64u64)
        zZero(map + (zOffsetOf(h, base1) >> 6u64), 64u64)
        // Build expected bit array for region 0 (and region 1 if disjoint)
        let exp0 = Array<Bool>(Int64(windowBits), repeat: false)
        let exp1 = Array<Bool>(Int64(windowBits), repeat: false)
        var rng = seed
        var b = 0u64
        while (b < windowBits) {
            rng = rng ^ (rng << 13u64)
            rng = rng ^ (rng >> 7u64)
            rng = rng ^ (rng << 17u64)
            if ((rng & 3u64) == 0u64) {
                let _ = rs.remember(base0, base0 + b * 8u64)
                exp0[Int64(b)] = true
            }
            if (!samePage && ((rng >> 4u64) & 3u64) == 0u64) {
                let _ = rs.remember(base1, base1 + b * 8u64)
                exp1[Int64(b)] = true
            }
            b += 1u64
        }
        // Apply bit-by-bit reference oracle
        var k = 0u64
        while (k < nBits) {
            let bit = exp0[Int64(sBitOff + k)]
            exp0[Int64(sBitOff + k)] = false
            if (samePage) {
                exp0[Int64(dBitOff + k)] = bit
            } else {
                exp1[Int64(dBitOff + k)] = bit
            }
            k += 1u64
        }
        let fromAddr = base0 + sBitOff * 8u64
        let toAddr = (if (samePage) { base0 } else { base1 }) + dBitOff * 8u64
        zRemsetMoveObject(h, fromAddr, toAddr, nBits * 8u64)
        // Verify EVERY bit in both windows (including guards outside [src/dst])
        b = 0u64
        while (b < windowBits) {
            if (rs.isRemembered(base0 + b * 8u64) != exp0[Int64(b)]) { return false }
            if (!samePage && rs.isRemembered(base1 + b * 8u64) != exp1[Int64(b)]) { return false }
            b += 1u64
        }
        return true
    }

    let offsets: Array<UInt64> = [0u64, 1u64, 7u64, 31u64, 62u64, 63u64, 64u64, 65u64, 127u64]
    let lengths: Array<UInt64> = [1u64, 2u64, 7u64, 8u64, 63u64, 64u64, 65u64, 128u64, 193u64]
    var okDisjoint = true
    var okOverlap = true
    var seed = 0x123456789ABCDEFu64
    for (so in offsets) {
        for (doff in offsets) {
            for (len in lengths) {
                seed += 0x9E3779B97F4A7C15u64
                if (!runCase(false, so, doff, len, seed)) { okDisjoint = false }
                if (doff <= so) {
                    if (!runCase(true, so, doff, len, seed ^ 0x55AA55AAu64)) { okOverlap = false }
                }
            }
        }
    }
    check(okDisjoint, "word-op zRemsetMoveObject matches oracle across all disjoint alignments/sizes")
    check(okOverlap, "word-op zRemsetMoveObject matches oracle across all overlapping in-place slides")
    a.freePage(p0)
    a.freePage(p1)
    zHeapDestroy(h)
}

// Many mutators racing concurrently with GC workers to relocate the EXACT SAME
// shared pages simultaneously (minor, major old-to-old, and tight in-place).
func testRelocateRace(): Unit {
    let h = zHeapCreate(24u64 * MIB, 512u64 * MIB, 1u64)
    let t = Types()
    let d = ZDriver(h)
    let shared = vmemCommitAnon(4096u64) // [0]=stop, [1]=done, [2]=bad, [3]=loads, [4]=sharedTable
    let threads = 8u64
    let tableLen = 2048u64

    // Build one shared table of nodes with old-to-young cross edges so every mutator
    // races on the exact same pages during every single minor & major relocation.
    let initM = zMutatorCreate(h, 4u64)
    zMutatorResume(initM)
    let tbl = zMutatorAlloc(initM, t.nodes, tableLen)
    var k = 0u64
    while (k < tableLen) {
        let n = newNode(initM, t, k + 1000u64)
        let child = newNode(initM, t, k + 100000u64)
        zFieldStore(initM, n + 8u64, child)
        zFieldStore(initM, tbl + 16u64 + k * 8u64, n)
        k += 1u64
    }
    zRootSet(initM, 0u64, tbl)
    zMutatorPark(initM)

    // Spawn 8 mutators that all hold the SAME shared table root and hammer loads
    // & allocations concurrently while GC drives minor + major + tight collections.
    var i = 0u64
    while (i < threads) {
        let m = zMutatorCreate(h, 4u64)
        zMutatorResume(m)
        zRootSet(m, 0u64, tbl)
        zMutatorPark(m)
        let tid = i
        spawn { =>
            zMutatorResume(m)
            var rng = 0xCAFEBABE1234567u64 + tid * 31337u64
            var bad = 0u64
            var loads = 0u64
            while (zLdAcq(shared) == 0u64) {
                zMutatorPoll(m)
                let rootTbl = zRootGet(m, 0u64)
                if (rootTbl == 0u64 || zPageOf(h, rootTbl) == 0u64) {
                    bad += 1u64
                    break
                }
                // Walk a contiguous stripe of the shared table to maximize same-page CAS races
                var s = 0u64
                while (s < 32u64) {
                    rng = rng ^ ((rng & 0x7FFFFFFFFFFu64) << 13u64)
                    rng = rng ^ (rng >> 7u64)
                    rng = rng ^ ((rng & 0x7FFFFFFFFFFFu64) << 17u64)
                    let idx = (rng >> 8u64) % tableLen
                    let n = zFieldLoad(m, rootTbl + 16u64 + idx * 8u64)
                    if (n == 0u64 || zPageOf(h, n) == 0u64 || zLd(n + 24u64) != idx + 1000u64) {
                        bad += 1u64
                    } else {
                        let ch = zFieldLoad(m, n + 8u64)
                        if (ch == 0u64 || zPageOf(h, ch) == 0u64 || zLd(ch + 24u64) != idx + 100000u64) {
                            bad += 1u64
                        }
                    }
                    loads += 2u64
                    s += 1u64
                }
                // Create young churn & occasional old->young updates
                let garbage = newNode(m, t, 777u64)
                if (garbage != 0u64 && (loads & 255u64) == 0u64) {
                    let idx = (rng >> 16u64) % tableLen
                    let n = zFieldLoad(m, rootTbl + 16u64 + idx * 8u64)
                    if (n != 0u64) {
                        let fresh = newNode(m, t, idx + 100000u64)
                        if (fresh != 0u64) {
                            zFieldStore(m, n + 8u64, fresh)
                        }
                    }
                }
            }
            zAdd(shared + 16u64, bad)
            zAdd(shared + 24u64, loads)
            zMutatorPark(m)
            zAdd(shared + 8u64, 1u64)
        }
        i += 1u64
    }

    var cycle = 0
    var ok = true
    while (cycle < 40) {
        ok = (if (cycle % 3 == 2) { d.collectMajor() } else { d.collectMinor() }) && ok
        cycle += 1
    }
    zStRel(shared, 1u64)
    while (zLdAcq(shared + 8u64) != threads) {
        let _ = sysSchedYield()
    }
    ok = d.collectMajor() && ok

    // Final single-threaded full integrity verification of every shared table entry
    zMutatorResume(initM)
    let finalTbl = zRootGet(initM, 0u64)
    var intact = 0u64
    k = 0u64
    while (k < tableLen) {
        let n = zFieldLoad(initM, finalTbl + 16u64 + k * 8u64)
        if (n != 0u64 && zPageOf(h, n) != 0u64 && zLd(n + 24u64) == k + 1000u64) {
            let ch = zFieldLoad(initM, n + 8u64)
            if (ch != 0u64 && zPageOf(h, ch) != 0u64 && zLd(ch + 24u64) == k + 100000u64) {
                intact += 1u64
            }
        }
        k += 1u64
    }
    zMutatorPark(initM)
    println("  reloc-race: loads=${zLd(shared + 24u64)} intact=${intact}/${tableLen} mutator-reloc=${d.stat(ZH_STAT_MUTATOR_RELOCATED)} promoted=${d.stat(ZH_STAT_PROMOTED)} in-place=${d.stat(ZH_STAT_IN_PLACE)} bad=${zLd(shared + 16u64)}")
    check(ok, "all concurrent race cycles complete")
    eq(zLd(shared + 16u64), 0u64, "zero damaged objects under 8-thread same-page relocation race")
    eq(intact, tableLen, "all 2048 shared nodes and old-to-young children intact after race")
    eq(d.stat(ZH_STAT_BAD_REFS), 0u64, "zero bad refs under concurrent relocation race")
    check(d.stat(ZH_STAT_MUTATOR_RELOCATED) > 0u64, "mutators actively raced to relocate objects")
    let _ = vmemRelease(shared, 4096u64)
    zHeapDestroy(h)
}

func writeTestBits(buf: UInt64, bitPos: UInt64, value: UInt64, len: UInt64): UInt64 {
    var i = 0u64
    while (i < len) {
        if (((value >> i) & 1u64) != 0u64) {
            let p = bitPos + i
            let byteAddr = buf + (p >> 3u64)
            let cur = zLd8(byteAddr)
            zSt8(byteAddr, cur | (1u64 << (p & 7u64)))
        }
        i += 1u64
    }
    return bitPos + len
}

func writeTestVarInt(buf: UInt64, bitPos: UInt64, value: UInt64): UInt64 {
    if (value <= 11u64) {
        return writeTestBits(buf, bitPos, value, 4u64)
    }
    let p = writeTestBits(buf, bitPos, 12u64, 4u64)
    return writeTestBits(buf, p, value, 8u64)
}

var g_testStackMapBuf: UInt64 = 0u64
var g_testStackMapHasSp: UInt64 = 0u64
const TEST_START_PC: UInt64 = 0x10000u64
const TEST_MAPPED_PC: UInt64 = 0x10020u64
const TEST_SPARG_PC: UInt64 = 0x10040u64
const TEST_NATIVE_PC: UInt64 = 0x20020u64

@C
func testFrameLookup(pc: UInt64, out: UInt64, _: UInt64): UInt64 {
    if (pc == TEST_MAPPED_PC - 1u64 || pc == TEST_SPARG_PC - 1u64) {
        zSt(out, TEST_START_PC)
        zSt(out + 8u64, g_testStackMapHasSp)
        return g_testStackMapBuf
    }
    return 0u64
}

// Real x86-64 scheduler descriptor with a synthetic Mcall frame. The lookup
// observes the scanner from inside its claim. Introduce a new raw pointer
// in the already-visited prefix so only the relocation scan can veto it.
var watermarkHeap = 0u64
var watermarkSp = 0u64
var watermarkSlot = 0u64
var watermarkLate = 0u64
var watermarkWalks = 0u64
var watermarkInvalid = 0u64
var watermarkOwner = 0u64
var watermarkPeer = 0u64
var watermarkWorkerPoll = 0u64

@C
func watermarkLookup(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let epoch = zLdAcq(watermarkHeap + ZH_STACK_WATERMARK_EPOCH)
    if (zLdAcq(watermarkHeap + ZH_PAUSE_ARMED) != 0u64 || zLdAcq(watermarkSlot) != (epoch | 1u64)) {
        watermarkInvalid++
    }
    if (watermarkWalks == 0u64) { zSt(watermarkSp + 8u64, watermarkLate) }
    // The driver is the only worker in this test. Dispatch the next
    // descriptor before it reaches the sweep cursor, then park it again.
    let top = schedLiveStackBaseAddrGetByCJThrd(watermarkPeer)
    zMutatorResume(watermarkOwner)
    zSwitchStack(watermarkOwner, top, watermarkPeer + CJT_TLS + TLD_OFFSET_POLLING_WORD)
    zSwitchStack(watermarkOwner, 0u64, watermarkWorkerPoll)
    zMutatorPark(watermarkOwner)
    watermarkWalks++
    return 0u64
}

func testStackWatermark(): Unit {
    let h = zHeapCreate(128u64 * MIB, 512u64 * MIB, 4u64)
    let m = zMutatorCreate(h, 1u64)
    let t = Types()
    let d = ZDriver(h)
    let _ = zRuntimeHeapBind(h, m)
    let attr = vmemCommitAnon(4096u64)
    let _ = schedLiveScheduleAttrInitWithParams(attr, 128u64, 64u64, 1u32, false, true)
    let sch = schedLiveScheduleNew(SCHD_TYPE_DEFAULT, attr)
    let cjt = schedLiveTestStackCJThreadNew(sch)
    let high = schedLiveStackBaseAddrGetByCJThrd(cjt)
    let sp = high - 256u64
    let task = cjt + CJT_TLS
    watermarkHeap = h
    watermarkSp = sp
    watermarkSlot = task + TASK_WATERMARK
    watermarkOwner = m
    watermarkPeer = schedLiveTestStackCJThreadNew(sch)
    watermarkWorkerPoll = attr + 64u64
    let peerSp = schedLiveStackBaseAddrGetByCJThrd(watermarkPeer) - 128u64
    zSt(watermarkPeer + CJT_SP, peerSp)
    let _ = schedLiveCJThreadSetState(watermarkPeer, Int32(CJTHREAD_STATE_PENDING))
    let lookup: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = watermarkLookup
    zInstallFrameLookup(UInt64(CPointer<Unit>(lookup).toUIntNative()))
    zMutatorResume(m)
    let witness = newNode(m, t, 101u64)
    zSt(sp, witness)
    zSt(peerSp, newNode(m, t, 105u64))
    zSt(cjt + CJT_SP, sp)
    zSt(cjt + CJT_CTX_FP_OFF, sp + 64u64)
    zSt(sp + 64u64, sp + 160u64)
    zSt(sp + 72u64, TEST_NATIVE_PC)
    zSt(cjt + 40u64, newNode(m, t, 102u64)) // saved register
    zSt(task + 520u64, newNode(m, t, 103u64)) // pending exception
    let _ = schedLiveCJThreadSetState(cjt, Int32(CJTHREAD_STATE_PENDING))
    zMutatorPark(m)
    let other = zMutatorCreate(h, 1u64)
    zMutatorResume(other)
    watermarkLate = newNode(other, t, 104u64)
    zRootSet(other, 0u64, watermarkLate)
    zMutatorPark(other)
    check(d.collectMinor(), "watermark minor completes")
    eq(watermarkWalks, 2u64, "parked image scanned once per epoch")
    eq(watermarkInvalid, 0u64, "stack claimed outside pause")
    eq(d.stat(ZH_STAT_MARKED), 5u64, "both stacks, register and exception marked")
    eq(d.stat(ZH_STAT_STACK_MARK_RESUMES), 1u64, "owner won mark claim")
    eq(d.stat(ZH_STAT_STACK_REPIN_RESUMES), 1u64, "owner won repin claim")
    eq(d.stat(ZH_STACK_WATERMARK_EPOCH), 4u64, "mark and relocate epochs")
    eq(zLdAcq(watermarkSlot), 4u64, "parked image released")
    check(zPageOf(h, witness) != 0u64 && zLd(witness + 24u64) == 101u64, "stack-only root survives")
    zMutatorResume(other)
    eq(zRootGet(other, 0u64), watermarkLate, "late raw reference vetoes evacuation")
    zMutatorPark(other)

    // A completed image can dispatch immediately.
    zMutatorResume(m)
    zSwitchStack(m, high, task + TLD_OFFSET_POLLING_WORD)
    zSwitchStack(m, 0u64, watermarkWorkerPoll)
    eq(watermarkWalks, 2u64, "completed dispatch skips scan")
    zMutatorPark(m)
    check(d.collectMajor(), "watermark major completes")
    eq(zLdAcq(watermarkSlot), 10u64, "major joins both relocation epochs")
    eq(d.stat(ZH_STAT_BAD_REFS), 0u64, "no stale roots after sweep")
    zInstallFrameLookup(0u64)
    let _ = schedLiveScheduleSetToCurrentThread(sch)
    let _ = schedLiveSetSchedulerState(Int32(SCHD_STATE_RUNNING))
    let _ = schedLiveScheduleExitMode(sch)
    let _ = zRuntimeHeapShutdown()
    zHeapDestroy(h)
    let _ = vmemRelease(attr, 4096u64)
    let _ = vmemRelease(t.node, 4096u64)
}

func testRootWorkers(): Unit {
    let h = zHeapCreate(192u64 * MIB, 512u64 * MIB, 4u64)
    let t = Types()
    let d = ZDriver(h)
    let mutators = vmemCommitAnon(4096u64)
    let poll = vmemCommitAnon(4096u64)
    let count = 48u64
    var i = 0u64
    while (i < count) {
        let m = zMutatorCreate(h, 4u64)
        zSt(mutators + i * 8u64, m)
        if (i == 0u64) {
            // Start helper workers on this heap, then detach carrier stack.
            zBindCarrierStack(m, poll + 4096u64, 0u64, poll)
            zBindCarrierStack(m, 0u64, 0u64, 0u64)
        }
        zMutatorResume(m)
        let a = newNode(m, t, i * 10u64 + 1u64)
        let b = newNode(m, t, i * 10u64 + 2u64)
        zFieldStore(m, a + 8u64, b)
        zRootSet(m, 0u64, a)
        zMutatorPark(m)
        i += 1u64
    }
    for (_ in 0..3) {
        let before = d.stat(ZH_STAT_MARKED)
        check(d.collectMinor(), "parallel root minor completes")
        eq(d.stat(ZH_STAT_MARKED) - before, count * 2u64, "all parallel mutator roots marked")
    }
    let beforeMajor = d.stat(ZH_STAT_MARKED)
    check(d.collectMajor(), "parallel root major completes")
    eq(d.stat(ZH_STAT_MARKED) - beforeMajor, count * 2u64, "all parallel major roots marked")
    i = 0u64
    while (i < count) {
        let m = zLd(mutators + i * 8u64)
        zMutatorResume(m)
        let a = zRootGet(m, 0u64)
        let b = zFieldLoad(m, a + 8u64)
        eq(zLd(a + 24u64), i * 10u64 + 1u64, "root node intact after parallel scan")
        eq(zLd(b + 24u64), i * 10u64 + 2u64, "child node intact after parallel scan")
        zMutatorPark(m)
        i += 1u64
    }
    eq(d.stat(ZH_STAT_BAD_REFS), 0u64, "zero bad refs after parallel root scan")
    zHeapDestroy(h)
    let _ = vmemRelease(mutators, 4096u64)
    let _ = vmemRelease(poll, 4096u64)
    let _ = vmemRelease(t.node, 4096u64)
}

func testExactStackMap(): Unit {
    let h = zHeapCreate(128u64 * MIB, 512u64 * MIB, 2u64)
    let t = Types()
    let d = ZDriver(h)
    // Allocate 7 witness objects on 7 distinct private small pages so each page's
    // pin/evacuation outcome is independently observable.
    let allocOne = { id: UInt64 =>
        let m = zMutatorCreate(h, 2u64)
        zMutatorResume(m)
        let o = newNode(m, t, id)
        zMutatorPark(m)
        (m, o)
    }
    let (_, objBottom) = allocOne(101u64)
    let (_, objBoundary) = allocOne(102u64)
    let (_, objExact) = allocOne(103u64)
    let (_, objPrologue) = allocOne(104u64)
    let (mDead, objDead) = allocOne(105u64)
    // Place a live peer on objDead's page via an explicit root slot to prove the
    // page is relocated (not falsely pinned by objDead in an unmapped exact slot).
    zMutatorResume(mDead)
    let objPeer = newNode(mDead, t, 106u64)
    zRootSet(mDead, 0u64, objPeer)
    zMutatorPark(mDead)
    let (_, objNative) = allocOne(107u64)
    let (_, objTail) = allocOne(108u64)

    // Encode a valid uncompressed StackMap:
    //   prologue: frameSize=64, slotFormat=0, calleeSavedBitmap=1 (offset 1 -> caller-8)
    //   1 PC row: pcOffset=0x20, slotIdx=1 -> baseOffset=-16, bitmap=0b0001 (ONLY caller-16 live)
    let sm = vmemCommitAnon(4096u64)
    var bp = 0u64
    bp = writeTestVarInt(sm, bp, 64u64)  // frameSize
    bp = writeTestVarInt(sm, bp, 0u64)   // slotFormat = plain, no oop slot
    bp = writeTestVarInt(sm, bp, 1u64)   // calleeSavedBitmap = bit 0
    bp = writeTestVarInt(sm, bp, 1u64)   // reg 0 saved at caller - 8
    // StackMapTable (hasStackPointerMap = false)
    bp = writeTestVarInt(sm, bp, 1u64)   // recordNum = 1
    bp = writeTestVarInt(sm, bp, 1u64)   // regBitsLen = 1
    bp = writeTestVarInt(sm, bp, 1u64)   // slotBitsLen = 1
    bp = writeTestVarInt(sm, bp, 1u64)   // lineNumBitsLen = 1
    bp = writeTestVarInt(sm, bp, 1u64)   // derivePtrBitsLen = 1
    bp = writeTestVarInt(sm, bp, 0u64)   // padding = 0
    bp = writeTestBits(sm, bp, 0x20u64, 32u64) // pcOffset = 0x20
    bp = writeTestBits(sm, bp, 0u64, 1u64)     // regIdx = 0
    bp = writeTestBits(sm, bp, 1u64, 1u64)     // slotIdx = 1
    bp = writeTestBits(sm, bp, 0u64, 1u64)     // lineNumIdx = 0
    bp = writeTestBits(sm, bp, 0u64, 1u64)     // derivedPtrIdx = 0
    // RegTable: 0 records
    bp = writeTestVarInt(sm, bp, 0u64)
    bp = writeTestVarInt(sm, bp, 0u64)
    // SlotTable: 1 record, baseOffBitsLen=8, bitMapBitsLen=4
    bp = writeTestVarInt(sm, bp, 1u64)
    bp = writeTestVarInt(sm, bp, 8u64)
    bp = writeTestVarInt(sm, bp, 4u64)
    bp = writeTestBits(sm, bp, 0xF0u64, 8u64)  // baseOffset = -16
    bp = writeTestBits(sm, bp, 0b0001u64, 4u64) // bit 0 only -> caller - 16
    // LineNumTable + DerivedPtrTable: empty
    bp = writeTestVarInt(sm, bp, 0u64)
    bp = writeTestVarInt(sm, bp, 0u64)
    let _ = writeTestVarInt(sm, bp, 0u64)

    g_testStackMapBuf = sm
    let lookup: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = testFrameLookup
    zInstallFrameLookup(UInt64(CPointer<Unit>(lookup).toUIntNative()))

    // Build a synthetic 4-frame stack [stk, stk + 512):
    //   [low, fp0):         bottom native frame -> objBottom
    //   [fp0+16, fp1):      boundary mapped frame (prevMapped=false) -> objBoundary at unmapped slot
    //   [fp1+16, fp2):      exact mapped->mapped frame -> objExact@fp2-16, objPrologue@fp2-8, objDead@fp2-24
    //   [fp2+16, fp3):      unmapped native frame (pc=TEST_NATIVE_PC) -> objNative
    //   [fp3+16, high):     tail after broken FP chain (*fp3 == 0) -> objTail
    let stk = vmemCommitAnon(4096u64)
    let low = stk
    let high = stk + 512u64
    let fp0 = stk + 64u64
    let fp1 = stk + 160u64
    let fp2 = stk + 256u64
    let fp3 = stk + 352u64
    zSt(low + 16u64, objBottom)
    zSt(fp0, fp1); zSt(fp0 + 8u64, TEST_MAPPED_PC)
    zSt(fp1 - 24u64, objBoundary)
    zSt(fp1, fp2); zSt(fp1 + 8u64, TEST_MAPPED_PC)
    zSt(fp2 - 16u64, objExact)
    zSt(fp2 - 8u64, objPrologue)
    zSt(fp2 - 24u64, objDead)
    zSt(fp2, fp3); zSt(fp2 + 8u64, TEST_NATIVE_PC)
    zSt(fp3 - 24u64, objNative)
    zSt(fp3, 0u64); zSt(fp3 + 8u64, TEST_NATIVE_PC)
    zSt(fp3 + 32u64, objTail)

    let mStack = zMutatorCreate(h, 2u64)
    zBindCarrierStack(mStack, high, 0u64, 0u64)
    zSt(mStack + 56u64, low)   // ZM_STACK_LOW
    zSt(mStack + 112u64, fp0)  // ZM_STACK_FP

    check(d.collectMinor(), "exact-stackmap minor completes")

    check(zPageOf(h, objBottom) != 0u64 && zLd(objBottom + 24u64) == 101u64, "bottom native root survived")
    check(zPageOf(h, objBoundary) != 0u64 && zLd(objBoundary + 24u64) == 102u64, "boundary frame conservative root survived")
    check(zPageOf(h, objExact) != 0u64 && zLd(objExact + 24u64) == 103u64, "exact stackmap slot root survived")
    check(zPageOf(h, objPrologue) != 0u64 && zLd(objPrologue + 24u64) == 104u64, "prologue callee-saved root survived")
    check(zPageOf(h, objNative) != 0u64 && zLd(objNative + 24u64) == 107u64, "unmapped native frame root survived")
    check(zPageOf(h, objTail) != 0u64 && zLd(objTail + 24u64) == 108u64, "post-chain tail root survived")

    // Positive proof of exact scanning & zero false page pinning:
    // objDead sat in an unmapped slot of the exact frame -> its page was NOT pinned,
    // so objPeer relocated and objDead's source page was reclaimed!
    zMutatorResume(mDead)
    let movedPeer = zRootGet(mDead, 0u64)
    check(movedPeer != objPeer && zLd(movedPeer + 24u64) == 106u64, "peer on unmapped-slot page relocated without false pin")
    eq(zPageOf(h, objDead), 0u64, "dead unmapped-slot page was reclaimed")
    zMutatorPark(mDead)
    eq(d.stat(ZH_STAT_BAD_REFS), 0u64, "zero bad refs after exact stackmap scan")

    zInstallFrameLookup(0u64)
    g_testStackMapBuf = 0u64
    g_testStackMapHasSp = 0u64
    zHeapDestroy(h)
    let _ = vmemRelease(stk, 4096u64)
    let _ = vmemRelease(sm, 4096u64)
    let _ = vmemRelease(t.node, 4096u64)

    // Second check: `hasStackPointerMap = true` with `SPSlotIdx` (`entry.stackSlotRow`)
    // holding incoming stack ref args at positive offsets `[caller+16, +24, +32, +40]`
    // on a boundary frame (`prevMapped == false`, simulating `CJ_MCC_StackGrowStub`)
    // whose caller IS mapped (`prevMapped == true` on the next frame, exact-scanned!).
    let t2 = Types()
    let h2 = zHeapCreate(128u64 * MIB, 512u64 * MIB, 2u64)
    let d2 = ZDriver(h2)
    let allocOnOwnPage = { v: UInt64 =>
        let m = zMutatorCreate(h2, 2u64)
        zMutatorResume(m)
        let o = newNode(m, t2, v)
        zMutatorPark(m)
        return o
    }
    let objArg0 = allocOnOwnPage(201u64)
    let objArg1 = allocOnOwnPage(202u64)
    let objArg2 = allocOnOwnPage(203u64)
    let objArg3 = allocOnOwnPage(204u64)

    let sm2 = vmemCommitAnon(4096u64)
    var bp2 = 0u64
    bp2 = writeTestVarInt(sm2, bp2, 64u64) // frameSize
    bp2 = writeTestVarInt(sm2, bp2, 0u64)  // slotFormat = plain, no oop slot
    bp2 = writeTestVarInt(sm2, bp2, 0u64)  // calleeSavedBitmap = 0
    // StackMapTable (hasStackPointerMap = true), 2 rows:
    //   row 0 (pcOff=0x20): caller frame, no base/stack slots
    //   row 1 (pcOff=0x40): StackGrowStub site, slotIdx=0, stackSlotIdx=1 ([+40,+32,+24,+16])
    bp2 = writeTestVarInt(sm2, bp2, 2u64)  // recordNum = 2
    bp2 = writeTestVarInt(sm2, bp2, 1u64)  // regBitsLen
    bp2 = writeTestVarInt(sm2, bp2, 1u64)  // slotBitsLen
    bp2 = writeTestVarInt(sm2, bp2, 1u64)  // lineNumBitsLen
    bp2 = writeTestVarInt(sm2, bp2, 1u64)  // derivePtrBitsLen
    bp2 = writeTestVarInt(sm2, bp2, 1u64)  // stackRegBitsLen
    bp2 = writeTestVarInt(sm2, bp2, 1u64)  // stackSlotBitsLen
    bp2 = writeTestVarInt(sm2, bp2, 0u64)  // padding
    // row 0: pcOff=0x20, all indices 0
    bp2 = writeTestBits(sm2, bp2, 0x20u64, 32u64)
    bp2 = writeTestBits(sm2, bp2, 0u64, 6u64)
    // row 1: pcOff=0x40, stackSlotIdx=1
    bp2 = writeTestBits(sm2, bp2, 0x40u64, 32u64)
    bp2 = writeTestBits(sm2, bp2, 0u64, 5u64)
    bp2 = writeTestBits(sm2, bp2, 1u64, 1u64)
    // RegTable: empty
    bp2 = writeTestVarInt(sm2, bp2, 0u64)
    bp2 = writeTestVarInt(sm2, bp2, 0u64)
    // SlotTable: 1 record, baseOffBitsLen=8, bitMapBitsLen=4, baseOffset=+40, bits=0b1111
    bp2 = writeTestVarInt(sm2, bp2, 1u64)
    bp2 = writeTestVarInt(sm2, bp2, 8u64)
    bp2 = writeTestVarInt(sm2, bp2, 4u64)
    bp2 = writeTestBits(sm2, bp2, 40u64, 8u64)
    bp2 = writeTestBits(sm2, bp2, 0b1111u64, 4u64)
    // LineNumTable + DerivedPtrTable: empty
    bp2 = writeTestVarInt(sm2, bp2, 0u64)
    bp2 = writeTestVarInt(sm2, bp2, 0u64)
    let _ = writeTestVarInt(sm2, bp2, 0u64)

    g_testStackMapBuf = sm2
    g_testStackMapHasSp = 1u64
    zInstallFrameLookup(UInt64(CPointer<Unit>(lookup).toUIntNative()))

    let stk2 = vmemCommitAnon(4096u64)
    let low2 = stk2
    let high2 = stk2 + 512u64
    let sfp0 = stk2 + 64u64
    let sfp1 = stk2 + 160u64
    let sfp2 = stk2 + 320u64
    // Frame 0 (StackGrowStub): fp=sfp0 -> caller=sfp1, pc=TEST_SPARG_PC (prevMapped=false)
    // Incoming stack args sit at sfp1 + 16, +24, +32, +40 (ABOVE sfp1!).
    // Frame 1 (mapped caller): fp=sfp1 -> caller=sfp2, pc=TEST_MAPPED_PC (prevMapped=true, exact-scanned with 0 slots!)
    zSt(sfp0, sfp1); zSt(sfp0 + 8u64, TEST_SPARG_PC)
    zSt(sfp1 + 16u64, objArg0)
    zSt(sfp1 + 24u64, objArg1)
    zSt(sfp1 + 32u64, objArg2)
    zSt(sfp1 + 40u64, objArg3)
    zSt(sfp1, sfp2); zSt(sfp1 + 8u64, TEST_MAPPED_PC)
    zSt(sfp2, 0u64); zSt(sfp2 + 8u64, TEST_NATIVE_PC)

    let mStack2 = zMutatorCreate(h2, 2u64)
    zBindCarrierStack(mStack2, high2, 0u64, 0u64)
    zSt(mStack2 + 56u64, low2)
    zSt(mStack2 + 112u64, sfp0)

    check(d2.collectMinor(), "stackSlotRow minor completes")
    check(zPageOf(h2, objArg0) != 0u64 && zLd(objArg0 + 24u64) == 201u64, "SPSlotIdx +16 arg survived & pinned")
    check(zPageOf(h2, objArg1) != 0u64 && zLd(objArg1 + 24u64) == 202u64, "SPSlotIdx +24 arg survived & pinned")
    check(zPageOf(h2, objArg2) != 0u64 && zLd(objArg2 + 24u64) == 203u64, "SPSlotIdx +32 arg survived & pinned")
    check(zPageOf(h2, objArg3) != 0u64 && zLd(objArg3 + 24u64) == 204u64, "SPSlotIdx +40 arg survived & pinned")
    eq(d2.stat(ZH_STAT_BAD_REFS), 0u64, "zero bad refs after stackSlotRow scan")

    zInstallFrameLookup(0u64)
    g_testStackMapBuf = 0u64
    g_testStackMapHasSp = 0u64
    zHeapDestroy(h2)
    let _ = vmemRelease(stk2, 4096u64)
    let _ = vmemRelease(sm2, 4096u64)
    let _ = vmemRelease(t2.node, 4096u64)
}

// Fragmented page-cache stress test for O(1) segregated size-class freelists:
// exercises exact bins (1..8 granules), power-of-2 bins (>=9 granules),
// non-power-of-2 fallback scanning, splits, coalescing, LRU eviction/recommit,
// and dynamic medium page sizing via zCycleLiveHeurMediumPageSize.
func testPagesFragmented(): Unit {
    // 1. Dynamic medium page size scaling (zCycleLiveHeurMediumPageSize)
    let hSmall = zHeapCreate(64u64 * MIB, 128u64 * MIB, 2u64)
    eq(zCycleMediumPageSize(hSmall, 512u64 * KIB), 2u64 * MIB, "64M/2M-granule medium page = 2M")
    eq(zCycleMediumPageSize(hSmall, 3u64 * MIB), 4u64 * MIB, "oversized medium object rounds to granule")
    zHeapDestroy(hSmall)

    let hMed = zHeapCreate(256u64 * MIB, 512u64 * MIB, 2u64)
    eq(zCycleMediumPageSize(hMed, 512u64 * KIB), 8u64 * MIB, "256M/2M-granule medium page = 8M")
    zHeapDestroy(hMed)

    let hBig = zHeapCreate(2048u64 * MIB, 4096u64 * MIB, 2u64)
    eq(zCycleMediumPageSize(hBig, 512u64 * KIB), 32u64 * MIB, "2G/2M-granule medium page caps at 32M")
    zHeapDestroy(hBig)

    // 2. Fragmented 64 KiB-granule heap: 256 MiB => 4096 granules
    let h = zRuntimeHeapInit(256u64 * MIB, 512u64 * MIB, 2u64)
    check(h != 0u64, "fragmented runtime heap created")
    eq(zCycleMediumPageSize(h, 512u64 * KIB), 1u64 * MIB, "256M/64K-granule medium page = 1M")
    let a = ZPageAllocator(h)
    let g = 64u64 * KIB

    // Allocate 1200 single-granule pages, free every odd one -> 600 disjoint 1-granule extents.
    let n = 1200u64
    let pages = vmemCommitAnon(n * 8u64)
    var i = 0u64
    while (i < n) {
        let d = zAllocPage(h, 0u8, g, 0u8)
        check(d != 0u64, "alloc fragmented small page")
        zSt(pages + i * 8u64, d)
        i += 1u64
    }
    i = 1u64
    while (i < n) {
        zFreePage(h, zLd(pages + i * 8u64))
        zSt(pages + i * 8u64, 0u64)
        i += 2u64
    }
    eq(a.cache.extents(), n / 2u64, "600 disjoint 1-granule cached extents")
    eq(a.cache.bytes(), (n / 2u64) * g, "cached bytes match 600 granules")

    // Re-allocate 200 single-granule pages from bin 0 (O(1) exact hits, 0 splits).
    let hitsBefore = a.cache.hits()
    let splitsBefore = zLd(h + ZH_STAT_SPLITS)
    i = 1u64
    var got = 0u64
    while (got < 200u64) {
        let d = zAllocPage(h, 0u8, g, 0u8)
        check(d != 0u64, "reuse bin-0 page")
        zSt(pages + i * 8u64, d)
        i += 2u64
        got += 1u64
    }
    eq(a.cache.hits() - hitsBefore, 200u64, "all 200 small allocations hit bin 0")
    eq(zLd(h + ZH_STAT_SPLITS), splitsBefore, "exact bin-0 hits cause zero splits")

    // Allocate mixed multi-granule sizes spanning exact bins 1..7, bin 8 ([9,15]),
    // bin 9 ([16,31]), and non-power-of-2 sizes (10, 12, 20, 24).
    let mixCount = 14u64
    let mix = vmemCommitAnon(mixCount * 8u64)
    let sizes = [2u64, 3u64, 4u64, 5u64, 6u64, 7u64, 8u64, 9u64, 10u64, 12u64, 16u64, 20u64, 24u64, 32u64]
    var k = 0
    while (k < 14) {
        let d = zAllocPage(h, 2u8, sizes[k] * g, 0u8)
        check(d != 0u64, "alloc multi-granule extent")
        zSt(mix + UInt64(k) * 8u64, d)
        k += 1
    }
    // Free alternating mixed extents so they stay uncoalesced across multiple bins,
    // including a 12-granule and 24-granule extent.
    k = 0
    while (k < 14) {
        if (k % 2 == 1) {
            zFreePage(h, zLd(mix + UInt64(k) * 8u64))
            zSt(mix + UInt64(k) * 8u64, 0u64)
        }
        k += 1
    }
    // Request a 12-granule extent (non-power-of-2 in bin 8) and 24-granule (bin 9)
    // when bin 10 (32-granule) is also present, then when no larger bin is present.
    let m12 = zAllocPage(h, 2u8, 12u64 * g, 0u8)
    let m24 = zAllocPage(h, 2u8, 24u64 * g, 0u8)
    let m32 = zAllocPage(h, 2u8, 32u64 * g, 0u8)
    check(m12 != 0u64 && m24 != 0u64 && m32 != 0u64, "non-pow2 and pow2 bin hits succeed")
    // Now free 10-granule (bin 8) and 14-granule (bin 8) separated by a live 1-granule page,
    // with NO larger extents in cache; request 13 granules (must scan bin 8 and find 14).
    let d10 = zAllocPage(h, 2u8, 10u64 * g, 0u8)
    let sep = zAllocPage(h, 0u8, g, 0u8)
    let d14 = zAllocPage(h, 2u8, 14u64 * g, 0u8)
    let sep2 = zAllocPage(h, 0u8, g, 0u8)
    zFreePage(h, d14)
    zFreePage(h, d10) // d10 is now bin-8 head (< 13), d14 is second in bin 8 (>= 13)
    let hitsBin8 = a.cache.hits()
    let d13 = zAllocPage(h, 2u8, 13u64 * g, 0u8)
    check(d13 != 0u64, "bin-8 fallback finds larger extent behind smaller head")
    eq(a.cache.hits() - hitsBin8, 1u64, "bin-8 fallback hit cache without miss")
    zFreePage(h, d13)
    zFreePage(h, sep)
    zFreePage(h, sep2)
    zFreePage(h, m12)
    zFreePage(h, m24)
    zFreePage(h, m32)

    // Free all remaining pages; everything must coalesce back into a single extent.
    k = 0
    while (k < 14) {
        let d = zLd(mix + UInt64(k) * 8u64)
        if (d != 0u64) { zFreePage(h, d) }
        k += 1
    }
    i = 0u64
    while (i < n) {
        let d = zLd(pages + i * 8u64)
        if (d != 0u64) { zFreePage(h, d) }
        i += 1u64
    }
    eq(a.used(), 0u64, "all fragmented pages freed")
    eq(a.cache.extents(), 1u64, "all freed fragmented extents coalesce to 1")
    eq(a.cache.bytes(), a.capacity(), "all capacity accounted in single coalesced extent")

    // Evict half to ZH_VMEM_BINS, then re-allocate to exercise VMEM bin lookup.
    let capBefore = a.capacity()
    let half = (capBefore >> 1u64) & !(2u64 * MIB - 1u64)
    if (half > 0u64) {
        eq(a.cache.evict(half), half, "evict half to vmem bins")
        let recommit = zAllocPage(h, 2u8, 4u64 * MIB, 0u8)
        check(recommit != 0u64, "recommit from vmem segregated bins")
        zFreePage(h, recommit)
    }

    let _ = vmemRelease(pages, n * 8u64)
    let _ = vmemRelease(mix, mixCount * 8u64)
    let _ = zRuntimeHeapShutdown()
}

// Relocation-set selection (zCycleLiveSelect) and dynamic tenuring
// (zCycleLiveHeurTenuringLimit) end-to-end test.
func testRelocSelectAndTenuring(): Unit {
    let t = Types()

    // Part A: Young semi-sort + fragmentation-ratio prefix selection.
    // Build 6 young small pages (2 MiB each): 3 sparse (~15% live) and 3 dense (~68% live).
    // Under Z_YOUNG_COMPACTION_LIMIT=25%, all 6 pass per-page pre-filter (garbage > 25%),
    // but zCycleLiveSelect rejects the 3 dense pages (aging them in place via flip-age)
    // and only evacuates the 3 sparse pages into 1 target page!
    let h = zHeapCreate(128u64 * MIB, 512u64 * MIB, 4u64)
    let m = zMutatorCreate(h, 16u64)
    let d = ZDriver(h)
    zMutatorResume(m)

    // Each page holds 128 arrays of 16 KiB (header 16B + payload 16368B = 16384B = 16 KiB).
    let objsPerPage = 128u64
    let denseKeep = 93u64   // 93 / 128 = 72.6% live (27.4% garbage > 25%, but 3 sparse + 3 dense > 3*1792 KiB)
    let sparseKeep = 20u64  // 20 / 128 = 15.6% live (84.4% garbage > 25%)
    let holder = zMutatorAlloc(m, t.nodes, 6u64 * objsPerPage)
    zRootSet(m, 0u64, holder)
    // Retire holder's page by running one minor so our 6 test pages are clean small eden pages.
    minor(d, m)

    let denseAnchors = vmemCommitAnon(64u64)
    let sparseAnchors = vmemCommitAnon(64u64)
    var slot = 0u64
    // Allocate 3 dense pages then 3 sparse pages (reverse order proves semi-sort works!).
    var p = 0u64
    while (p < 6u64) {
        let keepCount = if (p < 3u64) { denseKeep } else { sparseKeep }
        var j = 0u64
        while (j < objsPerPage) {
            let arr = zMutatorAlloc(m, t.bytes, 16368u64)
            if (j < keepCount) {
                zSt(arr + 16u64, p * 1000u64 + j)
                let tbl = zRootGet(m, 0u64)
                zFieldStore(m, tbl + 16u64 + slot * 8u64, arr)
                if (j == 0u64) {
                    if (p < 3u64) {
                        zSt(denseAnchors + p * 8u64, arr)
                        zRootSet(m, 1u64 + p, arr)
                    } else {
                        zSt(sparseAnchors + (p - 3u64) * 8u64, arr)
                        zRootSet(m, 1u64 + p, arr)
                    }
                }
                slot += 1u64
            }
            j += 1u64
        }
        p += 1u64
    }

    let flipBefore = d.stat(ZH_STAT_FLIP_AGED)
    let relocBefore = d.stat(ZH_STAT_RELOCATED)
    minor(d, m)
    let flipDelta = d.stat(ZH_STAT_FLIP_AGED) - flipBefore
    let relocDelta = d.stat(ZH_STAT_RELOCATED) - relocBefore

    check(flipDelta >= 2u64, "dense ~68%-live young pages flip-aged without copying")
    check(relocDelta < 3u64 * denseKeep, "zCycleLiveSelect skipped dense tail copies")
    var movedSparse = 0u64
    var stayedDense = 0u64
    p = 0u64
    while (p < 3u64) {
        if (zRootGet(m, 1u64 + p) == zLd(denseAnchors + p * 8u64)) { stayedDense += 1u64 }
        if (zRootGet(m, 4u64 + p) != zLd(sparseAnchors + p * 8u64)) { movedSparse += 1u64 }
        p += 1u64
    }
    check(stayedDense >= 2u64, "dense young page objects kept original address (flip-aged)")
    check(movedSparse >= 2u64, "sparse young page objects were evacuated")

    // Part B: Old-gen fragmentation-ratio prefix rejection (80%-live old pages).
    // Promote everything to old, then run a major: 80%-live old pages (20% garbage > 5%)
    // cannot reclaim any page under usable=87.5%, so zCycleLiveSelect selects 0 of them!
    let hOld = zHeapCreate(128u64 * MIB, 512u64 * MIB, 1u64)
    let mOld = zMutatorCreate(hOld, 16u64)
    let dOld = ZDriver(hOld)
    zMutatorResume(mOld)
    let oldTbl = zMutatorAlloc(mOld, t.nodes, 4u64 * objsPerPage)
    zRootSet(mOld, 0u64, oldTbl)
    minor(dOld, mOld)
    var oldSlot = 0u64
    let oldKeep = 104u64 // 104 / 128 = 81.25% live (18.75% garbage > 5% limit, but > 87.5% packing => 0 pages reclaimed)
    p = 0u64
    while (p < 4u64) {
        var j = 0u64
        while (j < objsPerPage) {
            let arr = zMutatorAlloc(mOld, t.bytes, 16368u64)
            if (j < oldKeep) {
                zSt(arr + 16u64, 7000u64 + p * 1000u64 + j)
                let tbl = zRootGet(mOld, 0u64)
                zFieldStore(mOld, tbl + 16u64 + oldSlot * 8u64, arr)
                if (j == 0u64) { zRootSet(mOld, 1u64 + p, arr) }
                oldSlot += 1u64
            }
            j += 1u64
        }
        p += 1u64
    }
    minor(dOld, mOld)
    minor(dOld, mOld)
    let oldAnchors = vmemCommitAnon(64u64)
    p = 0u64
    while (p < 4u64) {
        let obj = zRootGet(mOld, 1u64 + p)
        eq(ageOf(hOld, obj), 15u64, "dense page promoted to old")
        zSt(oldAnchors + p * 8u64, obj)
        p += 1u64
    }
    let oldRelocBefore = dOld.stat(ZH_STAT_RELOCATED)
    major(dOld, mOld)
    let oldRelocDelta = dOld.stat(ZH_STAT_RELOCATED) - oldRelocBefore
    // oldTbl (4 KiB) + 1 dense page (1664 KiB) can pack into 1 target page (<= 1792 KiB),
    // while the remaining 3 dense old pages cannot reclaim any page and stay untouched.
    check(oldRelocDelta < 2u64 * oldKeep, "zCycleLiveSelect avoided copying 81%-live old pages")
    var oldStayed = 0u64
    p = 0u64
    while (p < 4u64) {
        if (zRootGet(mOld, 1u64 + p) == zLd(oldAnchors + p * 8u64)) { oldStayed += 1u64 }
        p += 1u64
    }
    check(oldStayed >= 3u64, "dense old pages stayed in place without wasted copy")
    finish(hOld, mOld)
    let _ = vmemRelease(oldAnchors, 64u64)

    // Part C: Dynamic tenuring via zCycleLiveHeurTenuringLimit prevents premature promotion.
    let hTight = zHeapCreate(8u64 * MIB, 32u64 * MIB, 2u64)
    eq(zCycleTenuringLimit(hTight), 1u64, "tight 8M heap caps tenuring limit at 1")
    zHeapDestroy(hTight)

    let hDyn = zHeapCreate(256u64 * MIB, 512u64 * MIB, 2u64)
    check(zCycleTenuringLimit(hDyn) >= 6u64, "256M heap allows higher dynamic tenuring limit")
    zSetDynamicTenuring(hDyn, true)
    let mDyn = zMutatorCreate(hDyn, 8u64)
    let dDyn = ZDriver(hDyn)
    zMutatorResume(mDyn)
    // Batch 0 stays alive for 4 minor cycles while each cycle allocates fresh short-lived
    // and decaying objects; under hardcoded tenuring=2 batch 0 would be prematurely promoted
    // on cycle 3, whereas dynamic tenuring keeps it in young gen until it dies!
    let batch0 = newNode(mDyn, t, 555u64)
    zRootSet(mDyn, 0u64, batch0)
    var cyc = 0u64
    while (cyc < 4u64) {
        // Allocate short-lived garbage + 1 decaying batch per cycle
        var g2 = 0u64
        while (g2 < 2000u64) {
            let _ = newNode(mDyn, t, g2)
            g2 += 1u64
        }
        zRootSet(mDyn, 1u64 + (cyc & 3u64), newNode(mDyn, t, 800u64 + cyc))
        minor(dDyn, mDyn)
        cyc += 1u64
    }
    check(zLd(hDyn + ZH_TENURING) > 2u64, "dynamic tenuring climbed above hardcoded 2")
    check(zLd(hDyn + ZH_TENURING) <= zCycleTenuringLimit(hDyn), "dynamic tenuring respects zCycleTenuringLimit")
    let batch0After = zRootGet(mDyn, 0u64)
    check(ageOf(hDyn, batch0After) < 15u64, "medium-lived batch stayed in young without premature promotion")
    eq(dDyn.stat(ZH_STAT_PROMOTED), 0u64, "zero premature promotions during 4-cycle generational run")
    finish(hDyn, mDyn)

    finish(h, m)
    let _ = vmemRelease(denseAnchors, 64u64)
    let _ = vmemRelease(sparseAnchors, 64u64)
    let _ = vmemRelease(t.node, 4096u64)
}

main(args: Array<String>): Int64 {
    let name = if (args.size > 0) { args[0] } else { "" }
    match (name) {
        case "pages" => testPages()
        case "pages-frag" => testPagesFragmented()
        case "reloc-select" => testRelocSelectAndTenuring()
        case "live" => testLive()
        case "minor" => testMinor()
        case "remset" => testRemset()
        case "remset-word-move" => testRemsetWordMove()
        case "reloc-race" => testRelocateRace()
        case "static-roots" => testStaticRoots()
        case "gc-headroom" => testGCHeadroom()
        case "gc-large" => testLargeHeapPacing()
        case "gc-tight" => testGCTight()
        case "pinned-retry" => testPinnedRetry()
        case "remset-copy-clear" => testRemsetCopyAndClear()
        case "mark-bytes" => testMarkBytes()
        case "mark-cache" => testMarkCache()
        case "partial-array" => testPartialArray()
        case "parallel-weak" => testParallelWeak()
        case "mark-workers" => testMarkWorkers()
        case "stack-watermark" => testStackWatermark()
        case "root-workers" => testRootWorkers()
        case "exact-stackmap" => testExactStackMap()
        case "major" => testMajor()
        case "inplace" => testInPlace()
        case "inplace-old" => testInPlaceOld()
        case "big" => testBigObjects()
        case "live-relocate" => testLiveRelocate()
        case "live-pagealloc" => testLivePageAllocator()
        case "live-select" => testLiveSelect()
        case "live-control" => testLiveControl()
        case "live-roots" => testLiveRoots()
        case "mcc-alloc" => testMccAlloc()
        case "mcc-barriers" => testMccBarriers()
        case "mcc-local" => testMccLocalRegion()
        case "mcc-gc-refs" => testMccGcRefsAndDedup()
        case "stress" => testStress(96u64 * MIB, false)
        case "stress-tight" => testStress(20u64 * MIB, true)
        case _ =>
            println("usage: rt_zgc_cycle_test pages|live|minor|remset|static-roots|gc-headroom|gc-tight|pinned-retry|remset-copy-clear|mark-bytes|mark-workers|mark-cache|partial-array|parallel-weak|root-workers|stack-watermark|exact-stackmap|major|inplace|inplace-old|big|live-relocate|live-pagealloc|live-select|live-control|live-roots|mcc-alloc|mcc-barriers|mcc-local|mcc-gc-refs|stress|stress-tight")
            return 2
    }
    println("${if (failures == 0) { "PASS" } else { "FAIL" }} ${name} checks=${checks} failures=${failures}")
    return if (failures == 0) { 0 } else { 1 }
}
