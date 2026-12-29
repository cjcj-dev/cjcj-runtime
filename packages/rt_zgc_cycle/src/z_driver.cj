// rt_zgc_cycle - ZDriver: minor and major collection state machine over rt_sched.
//
// HotSpot anchors (jdk/src/hotspot/share/gc/z):
//   ZDriverMinor::gc / ZDriverMajor::gc      zDriver.cpp:187 / :442
//   collect_young / collect_old              zDriver.cpp:416 / :437
//   ZGenerationYoung::collect                zGeneration.cpp:538
//   ZGenerationYoung::mark_start             zGeneration.cpp:855
//   ZGenerationYoung::mark_end               zGeneration.cpp:897
//   ZGenerationYoung::relocate_start         zGeneration.cpp:918
//   ZGenerationYoung::flip_promote           zGeneration.cpp:941
//   ZGenerationOld::collect                  zGeneration.cpp:1015
//   ZGenerationOld::mark_start / mark_end    zGeneration.cpp:1212 / :1261
//   ZGenerationOld::relocate_start           zGeneration.cpp:1379
//   ZGenerationOld::remap_young_roots        zGeneration.cpp:1509
//   ZRemembered::remap_current               zRemembered.cpp:451
//
// Handshakes alone do not stop threads together, so a pause arms a flag, handshakes every
// mutator, and then waits until all of them are observed safe. Colors, sequence numbers,
// remembered-set polarity and page ages change only inside a pause.
//
// One driver serializes minor and major cycles. Standalone heaps can also
// drive the same protocol from a non-mutator thread.

package rt_zgc_cycle


import rt_sys.{sysSchedYield}
import rt_mem.{atomicFenceSeqCst, cpuPause}
import rt_obj.{OBJECT_HEADER_SIZE, TYPE_KIND_WEAKREF_CLASS, TYPE_KIND_RAWARRAY, TI64_SUPER_OFFSET, isRefTypeKind}
import rt_zgc.{
    Z_PAGE_TYPE_SMALL, ZMarkStackEntry, ZMarkStripeSet, ZMarkThreadLocalStacks, zMarkTlsPush,
    zMarkTlsPop, zMarkTlsFlush, zMarkStripeSetIsEmpty,
    zU64ToBytePtr
}
import rt_sched.{
    HandshakeTargetMutator, HandshakeState, HandshakeOperation, HandshakePollRegistry,
    executeHandshakeAll, handshakeObservedSafe, schedMonotonicNanos,
    schedStoppedStacksBegin, schedStoppedStacksEnd
}

@When[os == "Windows"]
import rt_sys.{sysOsThreadCreateCrt, sysOsThreadJoin, winCloseHandle, sysWinProcessorCount}
@When[os == "macOS" || os == "iOS"]
import rt_sys.{sysDarwinCpuCount}
import rt_sys.{osAddrWait32, osAddrWakeOne32, osAddrWakeAll32, sysSchedGetAffinity}
import rt_mem.{atomicLoadAcquireU32, atomicStoreReleaseU32, atomicFetchAddU64, futexMutexLock, futexMutexUnlock}
import rt_zgc.{zMarkTlsCreate, zMarkTlsDestroy, zU64ToU64Ptr}

@When[os != "Windows"]
@FastNative
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, start: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@When[os != "Windows"]
@FastNative
foreign func pthread_join(id: UInt64, result: UInt64): Int32

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zThreadStart(fn: CFunc<(UInt64) -> UInt64>, arg: UInt64): UInt64 {
    var id = 0u64
    let rc = unsafe { pthread_create(CPointer<UInt64>(inout id), 0u64, fn, arg) }
    return if (rc == 0i32) { id } else { 0u64 }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zThreadStart(fn: CFunc<(UInt64) -> UInt64>, arg: UInt64): UInt64 {
    return sysOsThreadCreateCrt(UInt64(CPointer<Unit>(fn).toUIntNative()), arg, 0u32, CPointer<UInt32>())
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zThreadJoin(id: UInt64): Unit {
    if (unsafe { pthread_join(id, 0u64) } != 0i32) { unsafe { abort() } }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zThreadJoin(id: UInt64): Unit {
    if (sysOsThreadJoin(id, 0xffffffffu32) != 0i32) { unsafe { abort() } }
    let _ = winCloseHandle(id)
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCpuCount(): UInt64 { return UInt64(sysWinProcessorCount()) }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCpuCount(): UInt64 { return UInt64(sysDarwinCpuCount()) }

@When[os != "Windows" && os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCpuCount(): UInt64 {
    var mask = VArray<UInt8, $128>(repeat: 0u8)
    let result = sysSchedGetAffinity(0i32, 128u64, unsafe { CPointer<UInt8>(inout mask) })
    if (!result.isOk()) { return 0u64 }
    var count = 0u64
    var i = 0i64
    while (i < 128i64) {
        var bits = mask[i]
        while (bits != 0u8) {
            bits = bits & (bits - 1u8)
            count += 1u64
        }
        i += 1
    }
    return count
}

// Heap-owned driver and up to seven helpers. The driver participates as worker zero.
// Only the driver issues jobs. A worker returns its mailbox to zero after publishing
// all cross-generation mark work. The next job cannot start until every reply arrives.
const ZH_REQUEST_LOCK = 1152u64
const ZH_EXPLICIT_GC_LOCK = 1160u64
const ZH_DRIVER = 1216u64
const ZH_REQUEST = 1224u64
const ZH_COMPLETE = 1232u64
const ZH_ACTIVE = 1240u64
const ZH_HELPERS = 1248u64
const ZH_LOCAL_REMAP = 1256u64
const ZH_CURSOR = 1280u64
const ZH_LIMIT = 1288u64
const ZH_ROOT_HAS_STOPPED = 1312u64
const ZW_HEAP = 0u64
const ZW_ID = 8u64
const ZW_THREAD = 16u64
const ZW_JOB = 24u64
const ZW_TLS = 32u64
const Z_JOB_REMSET = 1u32
const Z_JOB_MARK_YOUNG = 2u32
const Z_JOB_MARK_OLD = 3u32
const Z_JOB_RELOCATE_YOUNG = 4u32
const Z_JOB_RELOCATE_OLD = 5u32
const Z_JOB_REMAP = 6u32
const Z_JOB_ROOT_MARK = 7u32
const Z_JOB_ROOT_REPIN_YOUNG = 8u32
const Z_JOB_ROOT_REPIN_OLD = 9u32
const Z_STOP = 0xffffffffu32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zSignal(word: UInt64, value: UInt32): Unit {
    atomicStoreReleaseU32(zU32Ptr(word), value)
    let _ = osAddrWakeOne32(zU32Ptr(word))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zAwaitChange(word: UInt64, expected: UInt32): UInt32 {
    let ptr = zU32Ptr(word)
    var v = atomicLoadAcquireU32(ptr)
    while (v == expected) {
        let _ = osAddrWait32(ptr, expected, 0u64)
        v = atomicLoadAcquireU32(ptr)
    }
    return v
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zClaimPage(h: UInt64): UInt64 {
    return atomicFetchAddU64(zU64ToU64Ptr(h + ZH_CURSOR), 1u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRunJob(h: UInt64, pair: UInt64, id: UInt64, job: UInt32): Unit {
    if (job == Z_JOB_REMSET) {
        zRemsetWorker(h, pair)
    } else if (job == Z_JOB_MARK_YOUNG || job == Z_JOB_MARK_OLD) {
        zFollowWorker(h, UInt64(job - Z_JOB_MARK_YOUNG), pair, id)
    } else if (job == Z_JOB_REMAP) {
        zRemapYoungReferences(h)
    } else if (job == Z_JOB_ROOT_MARK) {
        zRootMarkWorker(h, pair)
    } else if (job == Z_JOB_ROOT_REPIN_YOUNG || job == Z_JOB_ROOT_REPIN_OLD) {
        zRootRepinWorker(h, UInt64(job - Z_JOB_ROOT_REPIN_YOUNG))
    } else {
        zRelocateWorker(h, job == Z_JOB_RELOCATE_YOUNG, id)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zDispatchRoots(h: UInt64, job: UInt32, workUnits: UInt64): Unit {
    let available = zLd(h + ZH_HELPERS)
    let helpers = if (available == 0u64 || workUnits < 16u64) {
        0u64
    } else {
        let want = workUnits >> 4u64
        if (want >= available) { available } else if (want == 0u64) { 1u64 } else { want }
    }
    let end = h + ZH_WORKERS + helpers * ZW_SIZE
    var w = h + ZH_WORKERS
    while (w < end) {
        zSignal(w + ZW_JOB, job)
        w += ZW_SIZE
    }
    zRunJob(h, h + ZH_DRIVER_TLS, 0u64, job)
    w = h + ZH_WORKERS
    while (w < end) {
        let _ = zAwaitChange(w + ZW_JOB, job)
        w += ZW_SIZE
    }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zWorkerMain(w: UInt64): UInt64 {
    let h = zLd(w + ZW_HEAP)
    while (true) {
        let job = zAwaitChange(w + ZW_JOB, 0u32)
        if (job == Z_STOP) { break }
        zRunJob(h, w + ZW_TLS, zLd(w + ZW_ID), job)
        zFlushMarkStacks(h, w + ZW_TLS)
        zSignal(w + ZW_JOB, 0u32)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zDispatch(h: UInt64, job: UInt32): Unit {
    zSt(h + ZH_CURSOR, 0u64)
    zSt(h + ZH_LIMIT, zGranulesInUse(h))
    if (job == Z_JOB_MARK_YOUNG || job == Z_JOB_MARK_OLD) {
        zFlushMarkStacks(h, h + ZH_DRIVER_TLS)
        if (zMarkStripeSetIsEmpty(zMarkSetOf(h, UInt64(job - Z_JOB_MARK_YOUNG)))) { return }
    }
    // A small page walk costs less than waking every helper. The driver
    // can drain all four mark stripes even with no helpers.
    // A single mutator can retain a large graph. During a major mark,
    // use the full pool for tracing and the overlapping young collection.
    let available = zLd(h + ZH_HELPERS)
    let helpers = if (zLd(h + ZH_LIMIT) < 32u64) {
        0u64
    } else if (available > 1u64 && zLdAcq(h + ZH_MUTATOR_COUNT) <= 2u64 &&
        zLdAcq(h + ZH_OLD_PHASE) != Z_PHASE_MARK) {
        1u64
    } else { available }
    let end = h + ZH_WORKERS + helpers * ZW_SIZE
    var w = h + ZH_WORKERS
    while (w < end) {
        zSignal(w + ZW_JOB, job)
        w += ZW_SIZE
    }
    zRunJob(h, h + ZH_DRIVER_TLS, 0u64, job)
    w = h + ZH_WORKERS
    while (w < end) {
        let _ = zAwaitChange(w + ZW_JOB, job)
        w += ZW_SIZE
    }
}

// Called under the registry lock when the first polling carrier binds. Embedders
// without carrier polls use the synchronous entrypoints and explicit root slots.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zStartDriver(h: UInt64): Unit {
    if (zLdAcq(h + ZH_DRIVER) != 0u64) { return }
    let driver = zThreadStart(zDriverMain, h)
    if (driver == 0u64) { return }
    let n = zCpuCount() >> 2u64
    let total = if (n < 2u64) { 2u64 } else if (n > Z_STRIPES) { Z_STRIPES } else { n }
    var i = 1u64
    while (i < total) {
        let w = h + ZH_WORKERS + (i - 1u64) * ZW_SIZE
        zSt(w + ZW_HEAP, h)
        zSt(w + ZW_ID, i)
        zSt(w + ZW_TLS, UInt64(zMarkTlsCreate(Z_STRIPES).toUIntNative()))
        zSt(w + ZW_TLS + 8u64, UInt64(zMarkTlsCreate(Z_STRIPES).toUIntNative()))
        var id = 0u64
        if (zLd(w + ZW_TLS) != 0u64 && zLd(w + ZW_TLS + 8u64) != 0u64) {
            id = zThreadStart(zWorkerMain, w)
        }
        if (id == 0u64) {
            zMarkTlsDestroy(zTlsOf(w + ZW_TLS, 0u64))
            zMarkTlsDestroy(zTlsOf(w + ZW_TLS, 1u64))
            break
        }
        zSt(w + ZW_THREAD, id)
        zSt(h + ZH_HELPERS, i)
        i += 1u64
    }
    zStRel(h + ZH_DRIVER, driver)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zStopDriver(h: UInt64): Unit {
    if (h == 0u64 || zLdAcq(h + ZH_DRIVER) == 0u64) { return }
    zLock(h, ZH_REQUEST_LOCK)
    let id = zLd(h + ZH_DRIVER)
    zSignal(h + ZH_REQUEST, Z_STOP)
    zUnlock(h, ZH_REQUEST_LOCK)
    zThreadJoin(id)
    var w = h + ZH_WORKERS
    let end = w + zLd(h + ZH_HELPERS) * ZW_SIZE
    while (w < end) {
        zSignal(w + ZW_JOB, Z_STOP)
        zThreadJoin(zLd(w + ZW_THREAD))
        zMarkTlsDestroy(zTlsOf(w + ZW_TLS, 0u64))
        zMarkTlsDestroy(zTlsOf(w + ZW_TLS, 1u64))
        zZero(w, ZW_SIZE)
        w += ZW_SIZE
    }
    zSt(h + ZH_HELPERS, 0u64)
    zSt32(h + ZH_REQUEST, 0u64)
    zStRel(h + ZH_DRIVER, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zTlsOf(pair: UInt64, old: UInt64): CPointer<ZMarkThreadLocalStacks> {
    return CPointer<ZMarkThreadLocalStacks>(zU64ToBytePtr(zLd(pair + (old << 3u64))))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMarkSetOf(h: UInt64, old: UInt64): CPointer<ZMarkStripeSet> {
    return CPointer<ZMarkStripeSet>(zU64ToBytePtr(zLd(h + ZH_YOUNG_MARK_SET + (old << 3u64))))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFlushMarkStacks(h: UInt64, pair: UInt64): Unit {
    let _ = zMarkTlsFlush(zTlsOf(pair, 0u64), zMarkSetOf(h, 0u64))
    let _ = zMarkTlsFlush(zTlsOf(pair, 1u64), zMarkSetOf(h, 1u64))
}

// Accumulate consecutive marks on the same page locally. Selection reads
// the totals only after all follow workers have returned. Other callers
// (roots, barriers) account immediately.
@C
struct ZMarkStats {
    var page = 0u64
    var objects = 0u64
    var bytes = 0u64

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    func flush(): Unit {
        if (page == 0u64) { return }
        zAdd(page + ZP_LIVE_OBJECTS, objects)
        zAdd(page + ZP_LIVE_BYTES, bytes)
    }
}

// Marks an object if its generation is marking. `pair` holds the caller's mark stacks.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMarkObject(h: UInt64, addr: UInt64, pair: UInt64): Unit {
    zMarkObject(h, addr, pair, CPointer<ZMarkStats>())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zMarkObject(h: UInt64, addr: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    let d = zPageOf(h, addr)
    if (d == 0u64) {
        zAdd(h + ZH_STAT_BAD_REFS, 1u64)
        return
    }
    let old = zLd8(d + ZP_GEN)
    if (zLdAcq(h + ZH_YOUNG_PHASE + (old << 3u64)) != Z_PHASE_MARK || zIsAllocatingPage(h, d)) {
        return
    }
    let off = zOffsetOf(h, addr)
    let liveMap = zLd(h + ZH_LIVE_MAP)
    if (zBitTest(liveMap, off) || !zBitSet(liveMap, off)) {
        return
    }
    let ti = zTypeInfoOf(addr)
    let objectBytes = zObjectSizeForType(addr, ti)
    // zObjectSizeForType already includes 8-byte alignment. Small
    // pages use that same alignment and never need a second byte total.
    // Charge the rarer padded pages directly, keeping the worker's
    // consecutive-page counters independent of placement padding.
    if (zLd8(d + ZP_TYPE) != UInt64(Z_PAGE_TYPE_SMALL)) {
        zAdd(d + ZP_LIVE_OBJECTS, 1u64)
        zAdd(d + ZP_LIVE_BYTES, zAlign(objectBytes, zPageAlign(d)))
        zAdd(d + ZP_MARK_OBJECT_BYTES, objectBytes)
    } else if (stats.isNull()) {
        zAdd(d + ZP_LIVE_OBJECTS, 1u64)
        zAdd(d + ZP_LIVE_BYTES, objectBytes)
    } else {
        var local = unsafe { stats.read() }
        if (local.page != d) {
            local.flush()
            local.page = d
            local.objects = 0u64
            local.bytes = 0u64
        }
        local.objects += 1u64
        local.bytes += objectBytes
        unsafe { stats.write(local) }
    }
    // Account for leaves, but do not queue an empty slot walk. Arrays
    // derive their reference layout from the component, not the array flag.
    if (zTypeKind(ti) == TYPE_KIND_RAWARRAY) {
        let component = zLd(ti + UInt64(TI64_SUPER_OFFSET))
        if (component == 0u64 || (!isRefTypeKind(zTypeKind(component)) && !zTypeHasRefs(component))) { return }
    } else if (!zTypeHasRefs(ti)) { return }
    if (!zMarkTlsPush(zTlsOf(pair, old), zMarkSetOf(h, old), (off >> 13u64) & (Z_STRIPES - 1u64),
        ZMarkStackEntry.forObject(off, true, true, true, false), false)) { unsafe { abort() } }
}

// Heals and marks through one field; returns the current target address or 0.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMarkField(h: UInt64, slot: UInt64, pair: UInt64): UInt64 {
    let addr = zLoadBarrier(h, slot)
    if (addr != 0u64) { zMarkObject(h, addr, pair) }
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMarkField(h: UInt64, slot: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): UInt64 {
    let addr = zLoadBarrier(h, slot)
    if (addr != 0u64) { zMarkObject(h, addr, pair, stats) }
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMarkFollow(h: UInt64, old: UInt64): Unit {
    zDispatch(h, if (old == 0u64) { Z_JOB_MARK_YOUNG } else { Z_JOB_MARK_OLD })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zFollowWorker(h: UInt64, old: UInt64, pair: UInt64, id: UInt64): Unit {
    let tls = zTlsOf(pair, old)
    let stripes = zMarkSetOf(h, old)
    var stats = ZMarkStats()
    let counts = unsafe { CPointer<ZMarkStats>(inout stats) }
    var stripe = id
    var missed = 0u64
    while (missed < Z_STRIPES) {
        let popped = zMarkTlsPop(tls, stripes, stripe)
        if (!popped[0]) {
            stripe = (stripe + 1u64) & (Z_STRIPES - 1u64)
            missed += 1u64
            continue
        }
        missed = 0u64
        let obj = zAddressOf(h, popped[1].objectAddress())
        let ti = zTypeInfoOf(obj)
        let isWeakRef = ti != 0u64 && zTypeKind(ti) == TYPE_KIND_WEAKREF_CLASS
        let referentSlot = obj + UInt64(OBJECT_HEADER_SIZE)
        var it = ZSlotIter.forType(obj, ti)
        var slot = it.next()
        while (slot != 0u64) {
            if (!isWeakRef || slot != referentSlot) {
                let addr = zLoadBarrier(h, slot)
                if (addr != 0u64) { zMarkObject(h, addr, pair, counts) }
            }
            slot = it.next()
        }
    }
    stats.flush()
}

// Roots are stopped, so they are healed or marked with plain loads and CAS alike.
// Parallel STW root workers claim mutators and stopped CJThread chunks atomically.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRootMarkWorker(h: UInt64, pair: UInt64): Unit {
    var stats = ZMarkStats()
    let counts = unsafe { CPointer<ZMarkStats>(inout stats) }
    let limit = zLd(h + ZH_LIMIT)
    while (true) {
        let i = zClaimPage(h)
        if (i >= limit) { break }
        let m = zLd(h + ZH_MUTATORS + i * 8u64)
        zMarkCarrierStack(h, m, pair, counts)
        var r: UInt64 = 0u64
        while (r < zLd(m + ZM_ROOT_COUNT)) {
            let _ = zMarkField(h, zRootSlot(m, r), pair, counts)
            r = r + 1u64
        }
    }
    if (zLd(h + ZH_ROOT_HAS_STOPPED) != 0u64) {
        zVisitSuspendedChunkMark(h, pair, counts)
    }
    stats.flush()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRootRepinWorker(h: UInt64, old: UInt64): Unit {
    let limit = zLd(h + ZH_LIMIT)
    while (true) {
        let i = zClaimPage(h)
        if (i >= limit) { break }
        zPinOneCarrierStack(h, zLd(h + ZH_MUTATORS + i * 8u64), old)
    }
    if (zLd(h + ZH_ROOT_HAS_STOPPED) != 0u64) {
        zVisitSuspendedChunkRepin(h, old)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRepinAllStacks(h: UInt64, old: UInt64): Unit {
    let mCount = zLd(h + ZH_MUTATOR_COUNT)
    let sCount = if (h == zRuntimeBoundHeap()) { schedStoppedStacksBegin() } else { 0u64 }
    let fallback = sCount == 0xFFFF_FFFF_FFFF_FFFFu64
    let stopped = if (fallback) { 0u64 } else { sCount }
    zSt(h + ZH_CURSOR, 0u64)
    zSt(h + ZH_LIMIT, mCount)
    zSt(h + ZH_ROOT_HAS_STOPPED, if (stopped > 0u64) { 1u64 } else { 0u64 })
    zDispatchRoots(h, if (old == 0u64) { Z_JOB_ROOT_REPIN_YOUNG } else { Z_JOB_ROOT_REPIN_OLD }, mCount + stopped)
    if (stopped > 0u64) { schedStoppedStacksEnd() }
    if (fallback) { zVisitSuspendedFallbackRepin(h, old) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zVisitRoots(h: UInt64, mark: Bool): Unit {
    if (mark) {
        let mCount = zLd(h + ZH_MUTATOR_COUNT)
        let sCount = if (h == zRuntimeBoundHeap()) { schedStoppedStacksBegin() } else { 0u64 }
        let fallback = sCount == 0xFFFF_FFFF_FFFF_FFFFu64
        let stopped = if (fallback) { 0u64 } else { sCount }
        zSt(h + ZH_CURSOR, 0u64)
        zSt(h + ZH_LIMIT, mCount)
        zSt(h + ZH_ROOT_HAS_STOPPED, if (stopped > 0u64) { 1u64 } else { 0u64 })
        zDispatchRoots(h, Z_JOB_ROOT_MARK, mCount + stopped)
        if (stopped > 0u64) { schedStoppedStacksEnd() }
        if (fallback) { zVisitSuspendedFallbackMark(h, h + ZH_DRIVER_TLS) }
    } else {
        var i: UInt64 = 0u64
        while (i < zLd(h + ZH_MUTATOR_COUNT)) {
            let m = zLd(h + ZH_MUTATORS + i * 8u64)
            var r: UInt64 = 0u64
            while (r < zLd(m + ZM_ROOT_COUNT)) {
                let _ = zLoadBarrier(h, zRootSlot(m, r))
                r = r + 1u64
            }
            i = i + 1u64
        }
    }
    zVisitRuntimeRoots(h, mark)
}

// --- pauses -----------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@C
func zPauseArrive(_: CPointer<HandshakeTargetMutator>, ctx: CPointer<Unit>): Unit {
    zAdd(UInt64(ctx.toUIntNative()) + ZH_STAT_ARRIVALS, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPauseBegin(h: UInt64): UInt64 {
    if (h == zRuntimeBoundHeap()) { futexMutexLock(zRegistryLock(zRtStatePeek())) }
    let started = UInt64(schedMonotonicNanos())
    zStRel(h + ZH_PAUSE_ARMED, 1u64)
    zStRel(h + ZH_CARRIER_PAUSE, 1u64)
    zCarrierPolls(h, 1u64)
    atomicFenceSeqCst()
    let count = zLdAcq(h + ZH_MUTATOR_COUNT)
    if (count != 0u64) {
        let driver = CPointer<HandshakeTargetMutator>(zU64ToBytePtr(h + ZH_HS_DRIVER))
        let _ = executeHandshakeAll(
            CPointer<HandshakeOperation>(zU64ToBytePtr(h + ZH_HS_OP)), zPauseArrive,
            CPointer<Unit>(zU64ToBytePtr(h)),
            CPointer<CPointer<HandshakeState>>(zU64ToBytePtr(h + ZH_HS_STATES)),
            CPointer<CPointer<HandshakeState>>(zU64ToBytePtr(h + ZH_HS_SCRATCH)), count,
            driver, driver,
            CPointer<HandshakePollRegistry>(zU64ToBytePtr(h + ZH_HS_REGISTRY)), 4u32)
        atomicFenceSeqCst()
    }
    var i: UInt64 = 0u64
    while (i < count) {
        let s = CPointer<HandshakeState>(zU64ToBytePtr(zLd(h + ZH_HS_STATES + i * 8u64)))
        while (!handshakeObservedSafe(s)) {
            cpuPause()
            let _ = sysSchedYield()
        }
        i = i + 1u64
    }
    // Buffered stores belong to the phase that is ending.
    i = 0u64
    while (i < count) {
        zMutatorFlush(zLd(h + ZH_MUTATORS + i * 8u64))
        i = i + 1u64
    }
    return started
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPauseEnd(h: UInt64, started: UInt64): Unit {
    zCarrierPolls(h, 0xffff_ffff_ffff_fffeu64)
    let elapsed = UInt64(schedMonotonicNanos()) - started
    zAdd(h + ZH_STAT_PAUSES, 1u64)
    zAdd(h + ZH_STAT_PAUSE_NS, elapsed)
    if (elapsed > zLd(h + ZH_STAT_PAUSE_MAX_NS)) {
        zSt(h + ZH_STAT_PAUSE_MAX_NS, elapsed)
    }
    zStRel(h + ZH_PAUSE_ARMED, 0u64)
    zStRel(h + ZH_CARRIER_PAUSE, 0u64)
    let _ = osAddrWakeAll32(zU32Ptr(h + ZH_CARRIER_PAUSE))
    if (h == zRuntimeBoundHeap()) { futexMutexUnlock(zRegistryLock(zRtStatePeek())) }
}

// Pause Mark Start. A major collection starts old marking in the same pause, so young
// marking also discovers every young-to-old root.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPauseMarkStart(h: UInt64, major: Bool): Unit {
    let started = zPauseBegin(h)
    var cfg = zColor(h)
    cfg.flipYoungMarkStart()
    if (major) {
        cfg.flipOldMarkStart()
        zSt(h + ZH_OLD_SEQ, zLd(h + ZH_OLD_SEQ) + 1u64)
        zStRel(h + ZH_OLD_PHASE, Z_PHASE_MARK)
    }
    zSetColor(h, cfg)
    zRemsetFlip(h)
    zSt(h + ZH_YOUNG_SEQ, zLd(h + ZH_YOUNG_SEQ) + 1u64)
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_MARK)
    zRetireEdens(h)
    // All TLABs have been charged. Bytes allocated after this pause
    // belong to the next cycle and must survive this cycle's subtraction.
    zSt(h + ZH_MARK_ALLOCATED, zDriverStat(h, ZH_STAT_ALLOCATED_BYTES))
    if (major) { zSt(h + ZH_OLD_LIVE_BYTES, 0u64) }
    zVisitRoots(h, true)
    zPauseEnd(h, started)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRetireEdens(h: UInt64): Unit {
    // Retire allocation pages: new objects must land on pages of the new sequence.
    zSt(h + ZH_EDEN_MEDIUM, 0u64)
    zSt(h + ZH_SHARED_EDEN, 0u64)
    zSt(h + ZH_SHARED_INITIAL, 0u64)
    zSt(h + ZH_SHARED_OVERFLOW, 0u64)
    // Pinned affects relocation only. Newly initialized pinned objects must
    // still be young, since initialization stores can elide the barrier.
    zSt(h + ZH_PINNED_PAGE, 0u64)
    var i: UInt64 = 0u64
    while (i < zLd(h + ZH_MUTATOR_COUNT)) {
        let m = zLd(h + ZH_MUTATORS + i * 8u64)
        zRetireTLAB(m, true)
        zSt(m + ZM_EDEN, 0u64)
        i = i + 1u64
    }
}

// Pause Mark End: false if stopped mutators still held unmarked work.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPauseMarkEnd(h: UInt64, old: UInt64, processed: Bool): Bool {
    let started = zPauseBegin(h)
    if (!zMarkStripeSetIsEmpty(zMarkSetOf(h, old))) {
        zAdd(h + ZH_STAT_MARK_CONTINUES, 1u64)
        zPauseEnd(h, started)
        return false
    }
    // Weak reads keep their referent alive only in MARK. Linearize clearing
    // with the last SATB flush so a reader cannot resurrect a cleared edge.
    let pending = zClearWeakReferences(h, old == 1u64)
    if (pending && !processed) {
        // Finish finalizer discovery and transitive marking with the world
        // running. Retain the previous forwardings through that traversal.
        zPauseEnd(h, started)
        zProcessFinalizers(h, old == 1u64)
        zMarkFollow(h, old)
        return zPauseMarkEnd(h, old, true)
    }
    zStRel(h + ZH_YOUNG_PHASE + (old << 3u64), Z_PHASE_MARK_COMPLETE)
    // Detach the old table while readers are stopped. The backing storage
    // is private to the driver from here on, including the OS unmap.
    zDetachForwardings(h, old == 0u64)
    zPauseEnd(h, started)
    zReleaseForwardings(h, old == 0u64)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPauseRelocateStart(h: UInt64, old: UInt64): Unit {
    let started = zPauseBegin(h)
    if (old == 1u64) {
        zVisitRoots(h, false)
    } else if (zLd(h + ZH_OLD_PHASE) == Z_PHASE_MARK) {
        // Close pre-flip allocation pages before the concurrent remap walk.
        zRetireEdens(h)
    }
    // With no forwarding block no stack word can veto a move. A
    // major still has to tag closed young pages for its remap walk.
    let block = if (old == 0u64) { ZH_YOUNG_FWD_BLOCK } else { ZH_OLD_FWD_BLOCK }
    if (zLd(h + block) != 0u64) {
        zRepinAllStacks(h, old)
        zPruneForwardings(h, old == 0u64)
    } else if (old == 0u64 && zLd(h + ZH_OLD_PHASE) == Z_PHASE_MARK) {
        zPruneForwardings(h, true)
    }
    zZero(h + ZH_TARGET_SMALL, 256u64)
    zZero(h + ZH_WORKER_TARGETS, Z_STRIPES * 128u64)
    var cfg = zColor(h)
    if (old == 1u64) {
        cfg.flipOldRelocateStart()
    } else {
        cfg.flipYoungRelocateStart()
        zFlipAgePages(h)
    }
    zSetColor(h, cfg)
    zStRel(h + ZH_YOUNG_PHASE + (old << 3u64), Z_PHASE_RELOCATE)
    // Plain local slots lack color bits. Resolve them exactly once before
    // their owners resume. Colored roots can be healed lazily.
    if (h == zRuntimeBoundHeap()) {
        zStRel(h + ZH_LOCAL_REMAP, 1u64)
        zVisitLocalRoots(h, false)
        zStRel(h + ZH_LOCAL_REMAP, 0u64)
    }
    zPauseEnd(h, started)
}

// Heals every field that old marking did not visit and that may still need the young
// forwarding tables (zGeneration.cpp:1509 remap_young_roots): roots, young objects,
// objects promoted during this collection, and remembered fields.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRemapYoungReferences(h: UInt64): Unit {
    let remset = zRemsetCurrentMap(h)
    while (true) {
        let index = zClaimPage(h)
        if (index >= zLd(h + ZH_LIMIT)) { break }
        let d = zPageStartingAt(h, index)
        if (d == 0u64) {
            continue
        }
        if (zLd8(d + ZP_REMAP) != 0u64 || (zIsOldPage(d) && zIsAllocatingPage(h, d))) {
            zHealPageFields(h, d)
            zSt8(d + ZP_REMAP, 0u64)
        } else if (zIsOldPage(d)) {
            let end = zLdAcq(d + ZP_TOP)
            var off = zBitNext(remset, zLd(d + ZP_START), end)
            while (off < end) {
                let _ = zLoadBarrier(h, zAddressOf(h, off))
                off = zBitNext(remset, off + 8u64, end)
            }
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zHealPageFields(h: UInt64, d: UInt64): Unit {
    let end = zLdAcq(d + ZP_TOP)
    let start = zLd(d + ZP_START)
    // Flip-aged pages have the new sequence too, but only their
    // survivors can be healed. Dead fields may refer to recycled pages.
    let sparse = zLd(d + ZP_RETAINED) != 0u64 || (zLd(d + ZP_PINNED) & 1u64) != 0u64
    let live = zLd(h + ZH_PAGE_INDEX)
    let align = zPageAlign(d)
    let shared = !sparse && zLd8(d + ZP_SHARED_EDEN) != 0u64
    var off = if (sparse) { zBitNext(live, start, end) } else { start }
    while (off < end) {
        if (shared && off >= zLd(zSliceEndSlot(h, off))) {
            off = zSliceStart(off) + Z_SHARED_SLICE
            continue
        }
        let obj = zAddressOf(h, off)
        let ti = zTypeInfoOf(obj)
        var it = ZSlotIter.forType(obj, ti)
        var slot = it.next()
        while (slot != 0u64) {
            let _ = zLoadBarrier(h, slot)
            slot = it.next()
        }
        off = if (sparse) { zBitNext(live, off + 8u64, end) } else {
            off + zAlign(zObjectSizeForType(obj, ti), align)
        }
    }
}

// --- cycles -----------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCollectYoung(h: UInt64, major: Bool): Bool {
    zPauseMarkStart(h, major)
    zRemsetScan(h)
    zMarkFollow(h, 0u64)
    while (!zPauseMarkEnd(h, 0u64, false)) {
        zMarkFollow(h, 0u64)
    }
    let selected = zSelectRelocationSet(h, true)
    zPauseRelocateStart(h, 0u64)
    zRelocateAll(h, true)
    if (major) { zDispatch(h, Z_JOB_REMAP) }
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_IDLE)
    return selected
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCollectOld(h: UInt64): Bool {
    zMarkFollow(h, 1u64)
    while (!zPauseMarkEnd(h, 1u64, false)) {
        zMarkFollow(h, 1u64)
    }
    let selected = zSelectRelocationSet(h, false)
    zPauseRelocateStart(h, 1u64)
    zRelocateAll(h, false)
    zStRel(h + ZH_OLD_PHASE, Z_PHASE_IDLE)
    return selected
}

// Runs collections on the calling thread, which must not be a running mutator. At most
// one collection may run at a time.
public struct ZDriver {
    public let h: UInt64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public init(heap: UInt64) {
        h = heap
    }

    // Young collection. False if forwarding memory was unavailable and pages stayed put.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func collectMinor(): Bool {
        return zDriverCollectMinor(h)
    }

    // Young collection that also starts old marking, then the old collection.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func collectMajor(): Bool {
        return zDriverCollectMajor(h)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func stat(which: UInt64): UInt64 {
        return zDriverStat(h, which)
    }
}

// Match ZGC serviceability: only the net decrease in occupied pages
// across the entire cycle counts. Evacuation can release a source page
// and consume an equally large destination, including across generations.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zFinishCycle(heap: UInt64, before: UInt64, start: Int64, counter: UInt64): Unit {
    let after = zLdAcq(heap + ZH_USED)
    if (before > after) { zAdd(heap + ZH_STAT_GC_FREED_BYTES, before - after) }
    let end = schedMonotonicNanos()
    if (start > 0i64 && end > start) { zAdd(heap + ZH_STAT_GC_TIME_NS, UInt64(end - start)) }
    zAdd(heap + counter, 1u64)
    // Only proactive trigger hysteresis uses this object-byte baseline.
    // The next cycle's reserve is based on occupied page capacity.
    zStRel(heap + ZH_ALLOCATED_BASELINE, zDriverStat(heap, ZH_STAT_ALLOCATED_BYTES))
    zStRel(heap + ZH_STAT_GC_RUNNING, 0u64)
}

// Freestanding-safe pure-Cangjie free-function entrypoints mirroring ZDriver so
// hosted callers can invoke minor/major ZGC cycles directly via libcangjie-runtime.so
// without requiring a ZDriver TypeInfo symbol.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zDriverCollectMinor(heap: UInt64): Bool {
    let t0 = schedMonotonicNanos()
    let before = zLdAcq(heap + ZH_USED)
    zStRel(heap + ZH_STAT_GC_RUNNING, 1u64)
    let ok = zCollectYoung(heap, false)
    zFinishCycle(heap, before, t0, ZH_STAT_MINOR)
    return ok
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zDriverCollectMajor(heap: UInt64): Bool {
    let t0 = schedMonotonicNanos()
    let before = zLdAcq(heap + ZH_USED)
    zStRel(heap + ZH_STAT_GC_RUNNING, 1u64)
    let young = zCollectYoung(heap, true)
    let old = zCollectOld(heap)
    zFinishCycle(heap, before, t0, ZH_STAT_MAJOR)
    return young && old
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zDriverStat(heap: UInt64, which: UInt64): UInt64 {
    var value = zLdAcq(heap + which)
    if (which == ZH_STAT_ALLOCATED_BYTES) {
        let n = zLdAcq(heap + ZH_MUTATOR_COUNT)
        var i = 0u64
        while (i < n) {
            value += zLdAcq(zLd(heap + ZH_MUTATORS + i * 8u64) + ZM_ALLOCATED)
            i += 1u64
        }
    }
    return value
}
