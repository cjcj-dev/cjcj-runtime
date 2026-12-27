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
// Deviation from HotSpot: collections are serialized by the calling thread (no minor
// collection runs inside a major one), and the remapping of possibly young references
// before an old relocation happens inside the pause.

package rt_zgc_cycle

import rt_sys.{sysSchedYield}
import rt_mem.{atomicFenceSeqCst, cpuPause}
import rt_obj.{OBJECT_HEADER_SIZE, TYPE_KIND_WEAKREF_CLASS, TYPE_KIND_RAWARRAY}
import rt_zgc.{
    ZMarkStackEntry, ZMarkStripeSet, ZMarkThreadLocalStacks, zMarkTlsPush,
    zMarkTlsPop, zMarkTlsFlush, zMarkStripeSetIsEmpty,
    zU64ToBytePtr
}
import rt_sched.{
    HandshakeTargetMutator, HandshakeState, HandshakeOperation, HandshakePollRegistry,
    executeHandshakeAll, handshakeObservedSafe, schedMonotonicNanos
}

// --- marking --------------------------------------------------------------------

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

// Marks an object if its generation is marking. `pair` holds the caller's mark stacks.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMarkObject(h: UInt64, addr: UInt64, pair: UInt64): Unit {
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
    if (!zBitSet(zLd(h + ZH_LIVE_MAP), off)) {
        return
    }
    let ti = zTypeInfoOf(addr)
    zAdd(d + ZP_LIVE_OBJECTS, 1u64)
    zAdd(d + ZP_LIVE_BYTES, zAlign(zObjectSizeForType(addr, ti), zPageAlign(d)))
    zAdd(h + ZH_STAT_MARKED, 1u64)
    // Account for leaves, but do not queue an empty slot walk. Arrays
    // derive their reference layout from the component, not the array flag.
    if (zTypeKind(ti) != TYPE_KIND_RAWARRAY && !zTypeHasRefs(ti)) { return }
    if (!zMarkTlsPush(zTlsOf(pair, old), zMarkSetOf(h, old), 0u64,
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
func zMarkFollow(h: UInt64, old: UInt64): Unit {
    let pair = h + ZH_DRIVER_TLS
    let tls = zTlsOf(pair, old)
    let stripes = zMarkSetOf(h, old)
    while (true) {
        let popped = zMarkTlsPop(tls, stripes, 0u64)
        if (!popped[0]) {
            return
        }
        let obj = zAddressOf(h, popped[1].objectAddress())
        let ti = zTypeInfoOf(obj)
        let isWeakRef = ti != 0u64 && zTypeKind(ti) == TYPE_KIND_WEAKREF_CLASS
        let referentSlot = obj + UInt64(OBJECT_HEADER_SIZE)
        var it = ZSlotIter.forType(obj, ti)
        var slot = it.next()
        while (slot != 0u64) {
            if (!isWeakRef || slot != referentSlot) {
                let _ = zMarkField(h, slot, pair)
            }
            slot = it.next()
        }
    }
}

// Roots are stopped, so they are healed or marked with plain loads and CAS alike.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zVisitRoots(h: UInt64, mark: Bool): Unit {
    var i: UInt64 = 0u64
    while (i < zLd(h + ZH_MUTATOR_COUNT)) {
        let m = zLd(h + ZH_MUTATORS + i * 8u64)
        if (mark) { zMarkCarrierStack(h, m) }
        var r: UInt64 = 0u64
        while (r < zLd(m + ZM_ROOT_COUNT)) {
            if (mark) {
                let _ = zMarkField(h, zRootSlot(m, r), h + ZH_DRIVER_TLS)
            } else {
                let _ = zLoadBarrier(h, zRootSlot(m, r))
            }
            r = r + 1u64
        }
        i = i + 1u64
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
    let started = UInt64(schedMonotonicNanos())
    zStRel(h + ZH_PAUSE_ARMED, 1u64)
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
    let elapsed = UInt64(schedMonotonicNanos()) - started
    zAdd(h + ZH_STAT_PAUSES, 1u64)
    zAdd(h + ZH_STAT_PAUSE_NS, elapsed)
    if (elapsed > zLd(h + ZH_STAT_PAUSE_MAX_NS)) {
        zSt(h + ZH_STAT_PAUSE_MAX_NS, elapsed)
    }
    zStRel(h + ZH_PAUSE_ARMED, 0u64)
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
    // Retire allocation pages: new objects must land on pages of the new sequence.
    zSt(h + ZH_EDEN_MEDIUM, 0u64)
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
    zVisitRoots(h, true)
    zPauseEnd(h, started)
}

// Pause Mark End: false if stopped mutators still held unmarked work.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPauseMarkEnd(h: UInt64, old: UInt64): Bool {
    let started = zPauseBegin(h)
    let complete = zMarkStripeSetIsEmpty(zMarkSetOf(h, old))
    if (complete) {
        zStRel(h + ZH_YOUNG_PHASE + (old << 3u64), Z_PHASE_MARK_COMPLETE)
        zResetRelocationSet(h, old == 0u64)
    } else {
        zAdd(h + ZH_STAT_MARK_CONTINUES, 1u64)
    }
    zPauseEnd(h, started)
    return complete
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPauseRelocateStart(h: UInt64, old: UInt64): Unit {
    let started = zPauseBegin(h)
    if (old == 1u64) {
        zRemapYoungReferences(h)
    }
    var cfg = zColor(h)
    if (old == 1u64) {
        cfg.flipOldRelocateStart()
    } else {
        cfg.flipYoungRelocateStart()
        zFlipAgePages(h)
    }
    zSetColor(h, cfg)
    zStRel(h + ZH_YOUNG_PHASE + (old << 3u64), Z_PHASE_RELOCATE)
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
    zVisitRoots(h, false)
    let remset = zRemsetCurrentMap(h)
    var index: UInt64 = 0u64
    while (index < zGranulesInUse(h)) {
        let d = zPageStartingAt(h, index)
        index = index + 1u64
        if (d == 0u64) {
            continue
        }
        if (zIsYoungPage(d) || zIsAllocatingPage(h, d)) {
            zHealPageFields(h, d)
        } else {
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
    var off = if (sparse) { zBitNext(live, start, end) } else { start }
    while (off < end) {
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
    while (!zPauseMarkEnd(h, 0u64)) {
        zMarkFollow(h, 0u64)
    }
    zProcessWeakAndFinalizers(h, false)
    let selected = zSelectRelocationSet(h, true)
    zPauseRelocateStart(h, 0u64)
    zRelocateAll(h, true)
    zVisitRoots(h, false)
    zStRel(h + ZH_YOUNG_PHASE, Z_PHASE_IDLE)
    return selected
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCollectOld(h: UInt64): Bool {
    zMarkFollow(h, 1u64)
    while (!zPauseMarkEnd(h, 1u64)) {
        zMarkFollow(h, 1u64)
    }
    zProcessWeakAndFinalizers(h, true)
    let selected = zSelectRelocationSet(h, false)
    zPauseRelocateStart(h, 1u64)
    zRelocateAll(h, false)
    zVisitRoots(h, false)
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
        let t0 = UInt64(schedMonotonicNanos())
        zStRel(h + ZH_STAT_GC_RUNNING, 1u64)
        let ok = zCollectYoung(h, false)
        let dt = UInt64(schedMonotonicNanos()) - t0
        zAdd(h + ZH_STAT_GC_TIME_NS, dt)
        zStRel(h + ZH_STAT_GC_RUNNING, 0u64)
        zAdd(h + ZH_STAT_MINOR, 1u64)
        return ok
    }

    // Young collection that also starts old marking, then the old collection.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func collectMajor(): Bool {
        let t0 = UInt64(schedMonotonicNanos())
        zStRel(h + ZH_STAT_GC_RUNNING, 1u64)
        let young = zCollectYoung(h, true)
        let old = zCollectOld(h)
        let dt = UInt64(schedMonotonicNanos()) - t0
        zAdd(h + ZH_STAT_GC_TIME_NS, dt)
        zStRel(h + ZH_STAT_GC_RUNNING, 0u64)
        zAdd(h + ZH_STAT_MAJOR, 1u64)
        return young && old
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func stat(which: UInt64): UInt64 {
        return zDriverStat(h, which)
    }
}

// Freestanding-safe pure-Cangjie free-function entrypoints mirroring ZDriver so
// hosted callers can invoke minor/major ZGC cycles directly via libcangjie-runtime.so
// without requiring a ZDriver TypeInfo symbol.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zDriverCollectMinor(heap: UInt64): Bool {
    let t0 = UInt64(schedMonotonicNanos())
    zStRel(heap + ZH_STAT_GC_RUNNING, 1u64)
    let ok = zCollectYoung(heap, false)
    let dt = UInt64(schedMonotonicNanos()) - t0
    zAdd(heap + ZH_STAT_GC_TIME_NS, dt)
    zStRel(heap + ZH_STAT_GC_RUNNING, 0u64)
    zAdd(heap + ZH_STAT_MINOR, 1u64)
    return ok
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zDriverCollectMajor(heap: UInt64): Bool {
    let t0 = UInt64(schedMonotonicNanos())
    zStRel(heap + ZH_STAT_GC_RUNNING, 1u64)
    let young = zCollectYoung(heap, true)
    let old = zCollectOld(heap)
    let dt = UInt64(schedMonotonicNanos()) - t0
    zAdd(heap + ZH_STAT_GC_TIME_NS, dt)
    zStRel(heap + ZH_STAT_GC_RUNNING, 0u64)
    zAdd(heap + ZH_STAT_MAJOR, 1u64)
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
