// rt_zgc_cycle - mutator side: safepoint polls, allocation, roots and barriers.
//
// Contract: raw object addresses are valid only until the owning thread's next
// zMutatorPoll/zMutatorPark. References that must survive a poll live in root slots.

package rt_zgc_cycle

import rt_asm.{asmReadSp, asmReadFp, asmCallFn3}
import rt_sys.{TLD_OFFSET_BUFFER, TLD_OFFSET_POLLING_WORD, vmemCommitAnon, vmemRelease, sysSchedYield, osAddrWait32}
import rt_mem.{
    rawMemSet, atomicStoreReleaseU64, atomicCasValU64, atomicFetchAddU64, atomicFenceSeqCst, atomicFenceAcquire, atomicFenceRelease, cpuPause, atomicLoadU32, atomicFetchOrU32, atomicFetchAndU32
}
import rt_obj.{
    decodeFrameEntryInPlace, BorrowedSlotRow, FramePrologueView, aarch64CalleeSavedByteOffset,
    initObjectHeaderRelease, TYPE_KIND_RAWARRAY, OBJECT_HEADER_SIZE, ARRAY_HEADER_SIZE,
    TI64_INSTANCE_SIZE_OFFSET
}
import rt_zgc.{
    ZAllocBuffer, Z_OBJECT_SIZE_LIMIT_SMALL, Z_TLAB_ZEROING_STEP, ZAddress, ThreadGCDataMasks, ZStoreBarrierBuffer, zStoreBarrierBufferPop, zStoreBarrierBufferClear,
    zStoreBarrierBufferTryPush, ZPointer, zU64ToU64Ptr, zU64ToBytePtr,
    zU64ToPagePtr, zPageAllocObjectAtomic, Z_PAGE_TYPE_SMALL, Z_PAGE_TYPE_MEDIUM,
    ZMarkThreadLocalStacks, zMarkTlsCreate, zMarkTlsDestroy
}
import rt_sched.{
    HandshakeTargetMutator, HandshakeState, HandshakeQueueNode, targetMutatorInit,
    handshakeStateInit, handshakeHasOperation, handshakeProcessBySelf, handshakeEnterSafe,
    handshakeObservedSafe, handshakeLeaveSafe,
    TLS_DISARMED_POLL_WORD, TASK_WATERMARK
}

// Fixed slices span two parse checkpoint buckets and bound tail waste
// on tight heaps. Larger objects use an independently locked overflow page.
const Z_SHARED_SLICE = 16384u64
const ZP_SHARED_EDEN = 5u64 // descriptor padding, cleared on page initialization
const ZM_HEAP: UInt64 = 0u64
const ZM_EDEN: UInt64 = 8u64          // private small eden page
const ZM_ROOT_COUNT: UInt64 = 16u64
const ZM_POLL_WORD: UInt64 = 24u64
const ZM_TLS: UInt64 = 32u64          // {young, old} mark stacks for SATB entries
const ZM_STACK_BASE: UInt64 = 48u64
const ZM_STACK_LOW: UInt64 = 56u64
const ZM_THREAD_SLOT: UInt64 = 64u64
const ZM_CARRIER_POLL: UInt64 = 72u64
const ZM_ALLOCATED: UInt64 = 80u64   // cumulative, including previous owners
const ZM_TLAB: UInt64 = 88u64        // carrier-owned ZAllocBuffer*, cleared on detach
const ZM_TLAB_SEQ: UInt64 = 96u64    // even outside retirement and slice publication
const ZM_DISPATCH_LOCK = 104u64
const ZM_STACK_FP = 112u64
const ZM_TASK = 120u64           // dispatched CJThread TLS, zero on scheduler/native stacks
const ZM_STACK_WATERMARK = 192u64
const ZM_MASKS: UInt64 = 128u64       // ThreadGCDataMasks, shared with generated code
const ZM_TARGET: UInt64 = 256u64      // HandshakeTargetMutator
const ZM_STATE: UInt64 = 512u64       // HandshakeState
const ZM_BUFFER: UInt64 = 1024u64     // ZStoreBarrierBuffer
const ZM_NODES: UInt64 = 2048u64
const ZM_NODE_CAPACITY: UInt64 = 16u64
const ZM_PARK_FRAME: UInt64 = 2560u64
const ZM_REGISTERS: UInt64 = 3840u64
const ZM_ROOTS: UInt64 = 4096u64

// AAPCS64 can place saved x19..x28 and d8..d15 above the x29/x30 pair.
// On x86-64 the nonvolatile spills are below the frame record.
@When[arch == "aarch64"]
const ZM_FRAME_TAIL: UInt64 = 160u64
@When[arch != "aarch64"]
const ZM_FRAME_TAIL: UInt64 = 16u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMutatorBytes(roots: UInt64): UInt64 {
    return zAlign(ZM_ROOTS + roots * 8u64, 4096u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMutatorState(m: UInt64): CPointer<HandshakeState> {
    return CPointer<HandshakeState>(zU64ToBytePtr(m + ZM_STATE))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMutatorBuffer(m: UInt64): CPointer<ZStoreBarrierBuffer> {
    return CPointer<ZStoreBarrierBuffer>(zU64ToBytePtr(m + ZM_BUFFER))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zHandshakeInit(h: UInt64): Unit {
    zSt(h + ZH_HS_REGISTRY + 8u64, h + ZH_HS_POLL_SLOTS)
    zSt(h + ZH_HS_REGISTRY + 16u64, Z_MAX_MUTATORS)
    targetMutatorInit(CPointer<HandshakeTargetMutator>(zU64ToBytePtr(h + ZH_HS_DRIVER)),
        Z_MAX_MUTATORS - 1u64, 1u64, zU64ToU64Ptr(h + ZH_HS_DRIVER_POLL))
    zSt(h + ZH_HS_POLL_SLOTS + (Z_MAX_MUTATORS - 1u64) * 8u64, h + ZH_HS_DRIVER_POLL)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zMutatorMasks(m: UInt64): UInt64 {
    return m + ZM_MASKS
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zMutatorPublishMasks(m: UInt64): Unit {
    let dst = zMutatorMasks(m)
    zColor(zLd(m + ZM_HEAP)).publishToThreadMasks(CPointer<ThreadGCDataMasks>(zU64ToBytePtr(dst)))
    zSt(dst + 40u64, m + ZM_BUFFER)
}

// Registers a mutator with `roots` root slots; it starts parked. Must not run concurrently
// with a collection or another registration. Returns its handle, or 0.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorCreate(h: UInt64, roots: UInt64): UInt64 {
    let id = zLd(h + ZH_MUTATOR_COUNT)
    if (id >= Z_MAX_MUTATORS - 1u64) {
        return 0u64
    }
    let m = vmemCommitAnon(zMutatorBytes(roots))
    if (m == 0u64) {
        return 0u64
    }
    zSt(m + ZM_HEAP, h)
    zSt(m + ZM_STACK_WATERMARK, zLdAcq(h + ZH_STACK_WATERMARK_EPOCH))
    zSt(m + ZM_ROOT_COUNT, roots)
    zSt(m + ZM_TLS, UInt64(zMarkTlsCreate(Z_STRIPES).toUIntNative()))
    zSt(m + ZM_TLS + 8u64, UInt64(zMarkTlsCreate(Z_STRIPES).toUIntNative()))
    zStoreBarrierBufferClear(zMutatorBuffer(m))
    zMutatorPublishMasks(m)
    let target = CPointer<HandshakeTargetMutator>(zU64ToBytePtr(m + ZM_TARGET))
    targetMutatorInit(target, id, 1u64, zU64ToU64Ptr(m + ZM_POLL_WORD))
    let ready = handshakeStateInit(zMutatorState(m), target,
        CPointer<HandshakeQueueNode>(zU64ToBytePtr(m + ZM_NODES)), ZM_NODE_CAPACITY)
    if (!ready || zLd(m + ZM_TLS) == 0u64 || zLd(m + ZM_TLS + 8u64) == 0u64) {
        zMutatorDestroy(m)
        return 0u64
    }
    zSt(h + ZH_HS_POLL_SLOTS + id * 8u64, m + ZM_POLL_WORD)
    zSt(h + ZH_HS_STATES + id * 8u64, m + ZM_STATE)
    zSt(h + ZH_MUTATORS + id * 8u64, m)
    zStRel(h + ZH_MUTATOR_COUNT, id + 1u64)
    return m
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMutatorDestroy(m: UInt64): Unit {
    var i: UInt64 = 0u64
    while (i < 2u64) {
        let tls = zLd(m + ZM_TLS + i * 8u64)
        if (tls != 0u64) {
            zMarkTlsDestroy(CPointer<ZMarkThreadLocalStacks>(zU64ToBytePtr(tls)))
        }
        i = i + 1u64
    }
    let _ = vmemRelease(m, zMutatorBytes(zLd(m + ZM_ROOT_COUNT)))
}

// --- safepoints -----------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zWaitDisarmed(h: UInt64): Unit {
    while (zLdAcq(h + ZH_PAUSE_ARMED) != 0u64 || zLdAcq(h + ZH_CARRIER_PAUSE) != 0u64) {
        if (zLdAcq(h + ZH_CARRIER_PAUSE) != 0u64) {
            // Value checking closes the race with release at pause end.
            let _ = osAddrWait32(zU32Ptr(h + ZH_CARRIER_PAUSE), 1u32, 0u64)
        } else {
            cpuPause()
            let _ = sysSchedYield()
        }
    }
}

// Starts running managed code. The recheck after leaving the safe state pairs with the
// driver arming before it observes safe states: one side always sees the other.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorResume(m: UInt64): Unit {
    let h = zLd(m + ZM_HEAP)
    while (true) {
        zWaitDisarmed(h)
        let _ = handshakeLeaveSafe(zMutatorState(m))
        atomicFenceSeqCst()
        if (zLdAcq(h + ZH_PAUSE_ARMED) == 0u64 && zLdAcq(h + ZH_CARRIER_PAUSE) == 0u64) {
            if (zLdAcq(m + ZM_STACK_WATERMARK) != zLdAcq(h + ZH_STACK_WATERMARK_EPOCH)) {
                zProcessCarrier(h, m, m + ZM_TLS, CPointer<ZMarkStats>())
            }
            return
        }
        let _ = handshakeEnterSafe(zMutatorState(m))
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zMutatorIsParked(m: UInt64): Bool {
    return handshakeObservedSafe(zMutatorState(m))
}

// Stops running managed code; pauses proceed without this thread.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorPark(m: UInt64): Unit {
    if (zLd(m + ZM_STACK_BASE) != 0u64) {
        zSaveRegisters(m + ZM_REGISTERS)
        // The prologue itself may have repurposed nonvolatile registers.
        // Preserve its spills too, before the caller reuses this frame.
        let sp = asmReadSp()
        let fp = asmReadFp()
        var bytes = if (fp >= sp) { fp - sp + ZM_FRAME_TAIL } else { 0u64 }
        if (ZM_FRAME_TAIL > 16u64) {
            let high = zLd(m + ZM_STACK_BASE)
            if (high <= sp) { bytes = 0u64 }
            else if (bytes > high - sp) { bytes = high - sp }
        }
        if (bytes > ZM_REGISTERS - ZM_PARK_FRAME) { bytes = ZM_REGISTERS - ZM_PARK_FRAME }
        zCopyUp(sp, m + ZM_PARK_FRAME, bytes)
        zSt(m + ZM_STACK_LOW, sp)
        zSt(m + ZM_STACK_FP, if (fp >= sp && fp + 16u64 <= zLd(m + ZM_STACK_BASE)) { zLd(fp) } else { 0u64 })
    }
    let _ = handshakeEnterSafe(zMutatorState(m))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorPoll(m: UInt64): Unit {
    let s = zMutatorState(m)
    if (handshakeHasOperation(s)) {
        let _ = handshakeProcessBySelf(s)
    }
    let heap = zLd(m + ZM_HEAP)
    if (zLdAcq(heap + ZH_PAUSE_ARMED) != 0u64 || zLdAcq(heap + ZH_CARRIER_PAUSE) != 0u64) {
        zMutatorPark(m)
        zMutatorResume(m)
    }
}

// --- roots ------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootSlot(m: UInt64, index: UInt64): UInt64 {
    return m + ZM_ROOTS + index * 8u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootSet(m: UInt64, index: UInt64, addr: UInt64): Unit {
    let cfg = zColor(zLd(m + ZM_HEAP))
    zStRel(zRootSlot(m, index), if (addr == 0u64) { 0u64 } else { cfg.storeGood(ZAddress.make(addr)).raw })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootGet(m: UInt64, index: UInt64): UInt64 {
    return zLoadBarrier(zLd(m + ZM_HEAP), zRootSlot(m, index))
}

// --- field access -------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zFieldLoad(m: UInt64, slot: UInt64): UInt64 {
    return zLoadBarrier(zLd(m + ZM_HEAP), slot)
}

// Store barrier: the first store to a field per phase buffers {slot, previous value}. The
// strict (heal = true) check is required: a raw-null field of a promoted object is not yet
// remembered, and the null-tolerant check would let the store through unrecorded.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zFieldStore(m: UInt64, slot: UInt64, value: UInt64): Unit {
    let h = zLd(m + ZM_HEAP)
    zPreStore(h, m, slot)
    zStoreColored(h, slot, value)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zStoreColored(h: UInt64, slot: UInt64, value: UInt64): Unit {
    let colored = if (value == 0u64) { zLd(h + ZH_COLOR_NULL) } else {
        (value << 16u64) | zLd(h + ZH_STORE_GOOD)
    }
    atomicStoreReleaseU64(zU64ToU64Ptr(slot), colored)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zPreStore(h: UInt64, m: UInt64, slot: UInt64): Unit {
    let prev = zLdAcq(slot)
    if (prev != 0u64 && (prev & zLd(h + ZH_STORE_BAD)) == 0u64) { return }
    // A first store in young space has neither an SATB predecessor nor
    // an old-to-young edge. Old zero slots still need remembering.
    if (prev == 0u64 && zIsYoungPage(zPageOf(h, slot))) { return }
    zPreStoreSlow(h, m, slot, prev)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPreStoreSlow(h: UInt64, m: UInt64, slot: UInt64, prev: UInt64): Unit {
    // Resolve carrier TLS only on the first bad store in this phase.
    let owner = if (m == 0u64) { zRuntimeCurrentMutator(h) } else { m }
    if (owner == 0u64) {
        if (zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK || zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK) {
            let addr = zMakeLoadGood(h, prev, zColor(h))
            if (addr != 0u64) { zMarkObjectGlobal(h, addr) }
        }
        zRemember(h, slot)
        return
    }
    let buffer = zMutatorBuffer(owner)
    if (!zStoreBarrierBufferTryPush(buffer, slot, ZPointer.make(prev))) {
        zMutatorFlush(owner)
        let _ = zStoreBarrierBufferTryPush(buffer, slot, ZPointer.make(prev))
    }
}

// Processes buffered stores: snapshot-marks previous values and remembers old fields.
// Called by the owner, or by the driver while the owner is stopped.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMutatorFlush(m: UInt64): Unit {
    let h = zLd(m + ZM_HEAP)
    let cfg = zColor(h)
    let marking = zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK || zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK
    let buffer = zMutatorBuffer(m)
    while (true) {
        let popped = zStoreBarrierBufferPop(buffer)
        if (!popped.ok) {
            break
        }
        if (marking) {
            let previous = zMakeLoadGood(h, popped.entry.prev, cfg)
            if (previous != 0u64) {
                zMarkObject(h, previous, m + ZM_TLS)
            }
        }
        zRemember(h, popped.entry.slotPtr)
    }
    if (marking) {
        zFlushMarkStacks(h, m + ZM_TLS)
    }
}

// --- allocation -----------------------------------------------------------------------

// rtBindMutator publishes tls[0] *after* zRuntimeAttach. Resolve it on
// first use while running, never from a parked thread or a standalone poll.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCarrierBuffer(m: UInt64): UInt64 {
    let poll = zLd(m + ZM_CARRIER_POLL)
    if (poll == 0u64 || zLd(m + ZM_STACK_BASE) == 0u64) { return 0u64 }
    let buf = zLd(poll - TLD_OFFSET_POLLING_WORD + TLD_OFFSET_BUFFER)
    zStRel(m + ZM_TLAB, buf)
    return buf
}

// Single writer (owner or stopped-world driver). Never keep the sequence
// odd across page reservation: the reader holds ZH_ALLOC_LOCK for detach.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zBeginSliceUpdate(m: UInt64): UInt64 {
    let seq = zLd(m + ZM_TLAB_SEQ)
    zStRel(m + ZM_TLAB_SEQ, seq + 1u64)
    atomicFenceRelease()
    return seq + 2u64
}

// Normal bumps only advance top within a stable slice. Retry a mixed
// sample even if it looks empty or both slices have identical bounds.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zMutatorAllocatedBytes(m: UInt64): UInt64 {
    while (true) {
        let seq = zLdAcq(m + ZM_TLAB_SEQ)
        if ((seq & 1u64) != 0u64) { cpuPause(); continue }
        let retired = zLdAcq(m + ZM_ALLOCATED)
        let buf = zLdAcq(m + ZM_TLAB)
        var active = 0u64
        if (buf != 0u64) {
            let start = zLdAcq(buf + 16u64)
            let top = zLdAcq(buf)
            let end = zLdAcq(buf + 24u64)
            if (start != 0u64 && top >= start && top <= end && end - start <= Z_OBJECT_SIZE_LIMIT_SMALL) {
                active = top - start
            }
        }
        atomicFenceAcquire()
        if (zLdAcq(m + ZM_TLAB_SEQ) == seq) { return retired + active }
    }
    return 0u64
}

// A slice is always the last reservation on the private page. Return
// its unused suffix to eden so even a partially cleared tail leaves no
// gap to parse. The owner or the stopped-world driver is the sole writer.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRetireTLAB(m: UInt64, gc: Bool): Unit {
    let buf = zLd(m + ZM_TLAB)
    if (buf == 0u64 || zLd(buf + 16u64) == 0u64) { return }
    let ptr = CPointer<ZAllocBuffer>(zU64ToBytePtr(buf))
    var b = unsafe { ptr.read() }
    let d = zLd(m + ZM_EDEN)
    let used = b.tlabUsed()
    let ready = zOffsetOf(zLd(m + ZM_HEAP), b.bounds.end)
    let start = b.bounds.start
    let seq = zBeginSliceUpdate(m)
    zStRel(m + ZM_ALLOCATED, zLd(m + ZM_ALLOCATED) + used)
    let waste = b.retire(gc)
    unsafe { ptr.write(b) }
    zStRel(m + ZM_TLAB_SEQ, seq)
    if (zLd8(d + ZP_SHARED_EDEN) != 0u64) {
        // The next reservation can already belong to another carrier. Keep
        // the true end beside this slice's first checkpoint instead of
        // returning its unused tail to the shared bump pointer.
        let h = zLd(m + ZM_HEAP)
        let off = zOffsetOf(h, start)
        zSt(zSliceEndSlot(h, off), off + used)
        zSt(m + ZM_EDEN, 0u64)
        return
    }
    if (ready > zLd(d + ZP_ZERO_END)) { zSt(d + ZP_ZERO_END, ready) }
    zStRel(d + ZP_TOP, zLd(d + ZP_TOP) - waste)
}

// Shared TLAB slices are fixed size and aligned. The second
// word of each checkpoint bucket is unused until zClearLive replaces
// checkpoints with the exact survivor bitmap.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zSliceStart(off: UInt64): UInt64 {
    return off & !(Z_SHARED_SLICE - 1u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zSliceEndSlot(h: UInt64, off: UInt64): UInt64 {
    return zLd(h + ZH_PAGE_INDEX) + (zSliceStart(off) >> 6u64) + 8u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zReserveSharedTLAB(h: UInt64, m: UInt64, proactive: Bool): UInt64 {
    if (proactive && zDeferRefill(h)) { return 0u64 }
    // Long-lived stack roots tend to come from a carrier's first slice.
    // Group these together so they don't pin a different busy eden page
    // for every carrier that starts while the others are allocating.
    let initial = zLd(m + ZM_ALLOCATED) == 0u64 && zLd(h + ZH_MAX_CAPACITY) > 128u64 * 1024u64 * 1024u64
    let slot = h + (if (initial) { ZH_SHARED_INITIAL } else { ZH_SHARED_EDEN })
    zLock(h, ZH_SHARED_LOCK)
    var d = zLd(slot)
    if (d == 0u64 || zLd(d + ZP_TOP) == zLd(d + ZP_START) + zLd(d + ZP_SIZE)) {
        d = zAllocRegularPage(h, Z_PAGE_TYPE_SMALL, zGranuleSize(h), 0u8)
        if (d == 0u64) {
            d = zLd(h + (if (initial) { ZH_SHARED_EDEN } else { ZH_SHARED_INITIAL }))
            if (d == 0u64 || zLd(d + ZP_TOP) == zLd(d + ZP_START) + zLd(d + ZP_SIZE)) {
                zUnlock(h, ZH_SHARED_LOCK)
                return 0u64
            }
        } else {
            zSt8(d + ZP_SHARED_EDEN, 1u64)
            zSt(slot, d)
        }
    }
    zSt(m + ZM_EDEN, d)
    let top = zLd(d + ZP_TOP)
    zStRel(d + ZP_TOP, top + Z_SHARED_SLICE)
    zUnlock(h, ZH_SHARED_LOCK)
    return zAddressOf(h, top)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zStressTriggerRefill(h: UInt64, proactive: Bool): Bool {
    if (g_zGcStress == 0u64 || !proactive) { return false }
    let max = zLd(h + ZH_MAX_CAPACITY)
    let minRes = zGranuleSize(h) << 1u64
    let pctRes = max >> 2u64
    let reserve = if (minRes > pctRes) { minRes } else { pctRes }
    let used = zLdAcq(h + ZH_USED)
    if (used == 0u64 || max <= reserve || used + reserve >= max) { return false }
    let n = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_zGcStressRefills) }, 1u64) + 1u64
    // Pace synchronously for the first 16 cycles (and every 256th slow refill
    // thereafter) so short-lived workloads undergo multiple full relocations,
    // while waking the concurrent background driver on every 4th slow refill
    // so large workloads (e.g. cjc) run GC continuously without mutator stalls.
    let cycles = zLdAcq(h + ZH_STAT_MINOR) + zLdAcq(h + ZH_STAT_MAJOR)
    if ((n & 31u64) == 0u64 && cycles < 16u64) {
        return true
    }
    if ((n & 255u64) == 0u64) {
        return true
    }
    if ((n & 3u64) == 0u64) {
        if (cycles == 0u64) { return true }
        let _ = zPostProactive(h)
        if (zLdAcq(h + ZH_DRIVER) == 0u64) { return true }
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRefillShared(h: UInt64, m: UInt64, buf: UInt64, bytes: UInt64, proactive: Bool): UInt64 {
    if (zStressTriggerRefill(h, proactive)) { return 0u64 }
    if (bytes > Z_SHARED_SLICE) {
        zLock(h, ZH_OVERFLOW_LOCK)
        let addr = zAllocFromSlot(h, h + ZH_SHARED_OVERFLOW, Z_PAGE_TYPE_SMALL, bytes, proactive)
        zUnlock(h, ZH_OVERFLOW_LOCK)
        if (addr != 0u64) { zStRel(m + ZM_ALLOCATED, zLd(m + ZM_ALLOCATED) + bytes) }
        return addr
    }
    let start = zReserveSharedTLAB(h, m, proactive)
    if (start == 0u64) { return 0u64 }
    return zFillSlice(h, m, buf, zOffsetOf(h, start), Z_SHARED_SLICE, bytes)
}

// Keep private eden reservations within a quarter of the heap. The count
// is a high-water mark, including parked carriers whose slots can be reused.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRefillTLAB(h: UInt64, m: UInt64, buf: UInt64, bytes: UInt64, proactive: Bool): UInt64 {
    zRetireTLAB(m, false)
    let maxCap = zLd(h + ZH_MAX_CAPACITY)
    let granule = zGranuleSize(h)
    let count = zLdAcq(h + ZH_MUTATOR_COUNT)
    if (maxCap <= 128u64 * 1024u64 * 1024u64 || count * 4u64 * granule > maxCap) {
        return zRefillShared(h, m, buf, bytes, proactive)
    }
    if (zStressTriggerRefill(h, proactive)) { return 0u64 }
    var d = zLd(m + ZM_EDEN)
    if (d == 0u64 || zLd(d + ZP_START) + zLd(d + ZP_SIZE) - zLd(d + ZP_TOP) < bytes) {
        if (proactive && zDeferRefill(h)) { return 0u64 }
        // Start each cycle with a single granule to limit stack pinning.
        // Busy carriers can amortize ZH_ALLOC_LOCK over a full TLAB while
        // the heap is less than half full and all buffers fit in 1/16 of it.
        // A larger contiguous extent is optional, even on the first attempt.
        let required = zAlign(bytes, granule)
        let grow = d != 0u64 && required < Z_OBJECT_SIZE_LIMIT_SMALL && count >= 16u64 &&
            count * Z_OBJECT_SIZE_LIMIT_SMALL <= (maxCap >> 4u64) && zLdAcq(h + ZH_USED) < (maxCap >> 1u64)
        d = if (grow) { zAllocRegularPage(h, Z_PAGE_TYPE_SMALL, Z_OBJECT_SIZE_LIMIT_SMALL, 0u8) } else { 0u64 }
        if (d == 0u64) { d = zAllocRegularPage(h, Z_PAGE_TYPE_SMALL, required, 0u8) }
        // A partial shared page can still satisfy this request at capacity.
        if (d == 0u64) { return zRefillShared(h, m, buf, bytes, false) }
        zSt(m + ZM_EDEN, d)
    }
    let top = zLd(d + ZP_TOP)
    let free = zLd(d + ZP_START) + zLd(d + ZP_SIZE) - top
    let maxSlice = if (g_zGcStress == 0u64) {
        Z_OBJECT_SIZE_LIMIT_SMALL
    } else {
        let small = if (bytes > 4096u64) { zAlign(bytes, 4096u64) } else { 4096u64 }
        if (small < Z_OBJECT_SIZE_LIMIT_SMALL) { small } else { Z_OBJECT_SIZE_LIMIT_SMALL }
    }
    let size = if (free < maxSlice) { free } else { maxSlice }
    zStRel(d + ZP_TOP, top + size)
    return zFillSlice(h, m, buf, top, size, bytes)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zFillSlice(h: UInt64, m: UInt64, buf: UInt64, top: UInt64, size: UInt64, bytes: UInt64): UInt64 {
    zRecordCheckpoint(h, top)
    let start = zAddressOf(h, top)
    // Use the guaranteed-zero prefix of a virgin page or retired private
    // slice. On recycled pages clear enough for the first request in one
    // pass, including requests larger than a progressive step.
    let frontier = zLd(zLd(m + ZM_EDEN) + ZP_ZERO_END)
    let cleared = if (frontier > top) { frontier - top } else { 0u64 }
    var ready = if (cleared > size) { size } else { cleared }
    var zeroed = 0u64
    if (ready < bytes) {
        let end = zAlign(bytes, Z_TLAB_ZEROING_STEP)
        ready = if (end < size) { end } else { size }
        zeroed = ready - cleared
        rawMemSet(start + cleared, 0u8, zeroed)
    }
    // The reservation already checked the aligned request fits.
    let ptr = CPointer<ZAllocBuffer>(zU64ToBytePtr(buf))
    var b = unsafe { ptr.read() }
    let _ = b.fill(start, size, ready, true)
    b.zeroedBytesTotal += zeroed
    b.bounds.top = start + bytes
    let seq = zBeginSliceUpdate(m)
    unsafe { ptr.write(b) }
    zStRel(m + ZM_TLAB_SEQ, seq)
    return start
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zAllocRaw(m: UInt64, bytes: UInt64, proactive: Bool): UInt64 {
    let addr = zTryAllocRaw(m, bytes, proactive)
    if (addr != 0u64 || !proactive) { return addr }
    return zRetryAfterCollection(m, bytes)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRetryAfterCollection(m: UInt64, bytes: UInt64): UInt64 {
    let h = zLd(m + ZM_HEAP)
    if (bytes > zLd(h + ZH_MAX_CAPACITY)) { return 0u64 }
    // Standalone heaps have no driver to accept a proactive request.
    if (zLdAcq(h + ZH_DRIVER) == 0u64 && zCollectionDue(h)) {
        zMutatorPark(m)
        zCollectIfDue(h)
        zMutatorResume(m)
        let retry = zTryAllocRaw(m, bytes, false)
        if (retry != 0u64) { return retry }
    }
    // Join an active cycle or request a minor, then require a full cycle
    // without progress before reporting exhaustion. A competing carrier may
    // take a reclaimed page before we wake, leaving net usage unchanged.
    var cycles = 0u64
    while (true) {
        let eden = zLdAcq(h + ZH_EDEN_PAGES)
        let freed = zLdAcq(h + ZH_STAT_GC_FREED_BYTES)
        zMutatorPark(m)
        zRuntimeCollect(h, cycles != 0u64)
        zMutatorResume(m)
        let retry = zTryAllocRaw(m, bytes, false)
        if (retry != 0u64) { return retry }
        if (cycles != 0u64) {
            let progress = eden != zLdAcq(h + ZH_EDEN_PAGES) || freed != zLdAcq(h + ZH_STAT_GC_FREED_BYTES)
            if (!progress && zLdAcq(h + ZH_ACTIVE) == 0u64) { return 0u64 }
            // Give a competing allocation a second major cycle, but do not
            // wait forever for a contiguous extent on unrelated page churn.
            if (bytes > Z_OBJECT_SIZE_LIMIT_SMALL && cycles >= 2u64) { return 0u64 }
        }
        cycles++
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zTryAllocRaw(m: UInt64, bytes: UInt64, proactive: Bool): UInt64 {
    // A TLAB is at most Z_OBJECT_SIZE_LIMIT_SMALL. A successful bump
    // needs no heap descriptor, page classification or refill state.
    let buf = zLd(m + ZM_TLAB)
    if (buf != 0u64) {
        let top = zLd(buf)
        if (bytes <= zLd(buf + 8u64) - top) {
            zSt(buf, top + bytes)
            return top
        }
    }
    return zAllocRawSlow(m, bytes, proactive)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zAllocRawSlow(m: UInt64, bytes: UInt64, proactive: Bool): UInt64 {
    let h = zLd(m + ZM_HEAP)
    let base = zLd(h + ZH_HEAP_BASE)
    let kind = zPageTypeFor(bytes)
    if (kind == Z_PAGE_TYPE_SMALL) {
        var buf = zLd(m + ZM_TLAB)
        if (buf == 0u64) { buf = zCarrierBuffer(m) }
        if (buf != 0u64) {
            let top = zLd(buf)
            if (top + bytes <= zLd(buf + 24u64)) {
                let ptr = CPointer<ZAllocBuffer>(zU64ToBytePtr(buf))
                var b = unsafe { ptr.read() }
                zRecordCheckpoint(h, top - base)
                let _ = b.extendProgressiveZero(bytes)
                b.bounds.top = top + bytes
                unsafe { ptr.write(b) }
                return top
            }
            return zRefillTLAB(h, m, buf, bytes, proactive)
        }
        return zAllocFromSlot(h, m + ZM_EDEN, kind, bytes, proactive)
    }
    if (kind == Z_PAGE_TYPE_MEDIUM) {
        zLock(h, ZH_MEDIUM_LOCK)
        let addr = zAllocFromSlot(h, h + ZH_EDEN_MEDIUM, kind, bytes, proactive)
        zUnlock(h, ZH_MEDIUM_LOCK)
        return addr
    }
    if (proactive && zDeferRefill(h)) { return 0u64 }
    let d = zAllocRegularPage(h, kind, zCyclePageSize(h, kind, bytes), 0u8)
    return if (d == 0u64) { 0u64 } else { zPageAllocObjectAtomic(zU64ToPagePtr(d), bytes, base) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zBumpPage(d: UInt64, kind: UInt8, bytes: UInt64, base: UInt64): UInt64 {
    if (kind != Z_PAGE_TYPE_SMALL) { return zPageAllocObjectAtomic(zU64ToPagePtr(d), bytes, base) }
    // Small pages have one owner (carrier or locked relocator) and aligned sizes.
    let top = zLd(d + ZP_TOP)
    if (top + bytes > zLd(d + ZP_START) + zLd(d + ZP_SIZE)) { return 0u64 }
    zStRel(d + ZP_TOP, top + bytes)
    return base + top
}

// Only the owner advances a private eden. Both the refill and fast paths
// advance the same zero frontier. Never clear ahead in a shared or relocation page.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zBumpEden(d: UInt64, bytes: UInt64, base: UInt64): UInt64 {
    let top = zLd(d + ZP_TOP)
    let next = top + bytes
    let limit = zLd(d + ZP_START) + zLd(d + ZP_SIZE)
    if (next > limit) { return 0u64 }
    let ready = zLd(d + ZP_ZERO_END)
    if (next > ready) {
        let end = zAlign(next, Z_TLAB_ZEROING_STEP)
        let clearTo = if (end > limit) { limit } else { end }
        rawMemSet(base + ready, 0u8, clearTo - ready)
        zSt(d + ZP_ZERO_END, clearTo)
    }
    zStRel(d + ZP_TOP, next)
    return base + top
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zBumpMutatorPage(d: UInt64, kind: UInt8, bytes: UInt64, base: UInt64): UInt64 {
    if (kind == Z_PAGE_TYPE_SMALL) { return zBumpEden(d, bytes, base) }
    return zPageAllocObjectAtomic(zU64ToPagePtr(d), bytes, base)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zAllocFromSlot(h: UInt64, slot: UInt64, kind: UInt8, bytes: UInt64, proactive: Bool): UInt64 {
    let base = zLd(h + ZH_HEAP_BASE)
    let current = zLd(slot)
    if (current != 0u64) {
        let addr = zBumpMutatorPage(current, kind, bytes, base)
        if (addr != 0u64) {
            return addr
        }
    }
    if (proactive && zDeferRefill(h)) { return 0u64 }
    let d = zAllocRegularPage(h, kind, zCyclePageSize(h, kind, bytes), 0u8)
    if (d == 0u64) {
        return 0u64
    }
    zSt(slot, d)
    return zBumpMutatorPage(d, kind, bytes, base)
}

// Allocates a zeroed eden object. `count` is the element count for array types and is
// ignored otherwise. Returns 0 when the heap is full: poll and retry after a collection.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorAlloc(m: UInt64, typeInfo: UInt64, count: UInt64): UInt64 {
    let isArray = zTypeKind(typeInfo) == TYPE_KIND_RAWARRAY
    let unit = zLd32(typeInfo + UInt64(TI64_INSTANCE_SIZE_OFFSET))
    var rawBytes = 0u64
    if (isArray) {
        if (unit > 0u64 && count > (!0u64 - UInt64(ARRAY_HEADER_SIZE) - 7u64) / unit) {
            return 0u64
        }
        rawBytes = UInt64(ARRAY_HEADER_SIZE) + count * unit
    } else {
        rawBytes = UInt64(OBJECT_HEADER_SIZE) + unit
    }
    let bytes = zAlign(rawBytes, 8u64)
    let addr = zAllocRaw(m, bytes, false)
    if (addr == 0u64) {
        return 0u64
    }
    if (zPageTypeFor(bytes) != Z_PAGE_TYPE_SMALL) { zZero(addr, bytes) }
    if (isArray) {
        zSt(addr + 8u64, count)
    }
    unsafe { initObjectHeaderRelease(UIntNative(addr), typeInfo, false) }
    return addr
}

// =============================================================================
// Live native mutators (CJCJ_SELFHOST_ZGC_ALLOC): the requester side of a safepoint.
//
// `mutators` is a native array of Mutator*. Field offsets come from C++ offsetof because
// std::mutex, and so the layout of Mutator, differs between targets. Request bits and state
// loads are sequentially consistent: a requester that misses the unsafe state must have
// its request seen by the mutator that leaves the safe region (safepoint.cpp:277-).
// =============================================================================

const Z_ORDER_SEQ_CST: Int32 = 5i32

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zU32Ptr(addr: UInt64): CPointer<UInt32> {
    return CPointer<UInt32>(zU64ToBytePtr(addr))
}

// The entries that C++ calls for effect return UInt64: a Unit result is passed through a
// hidden pointer, which would shift every argument of a C call.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorLiveSetSuspension(flagAddr: UInt64, flag: UInt64): UInt64 {
    let _ = atomicFetchOrU32(zU32Ptr(flagAddr), UInt32(flag))
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorLiveClearSuspension(flagAddr: UInt64, flag: UInt64): UInt64 {
    let _ = atomicFetchAndU32(zU32Ptr(flagAddr), !UInt32(flag))
    return 0u64
}

// Posts one request to every mutator, before the caller arms the thread polls.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorLiveRequestAll(mutators: UInt64, count: UInt64, flagOffset: UInt64, flag: UInt64): UInt64 {
    let bits = UInt32(flag)
    var i: UInt64 = 0u64
    while (i < count) {
        let _ = atomicFetchOrU32(zU32Ptr(zLd(mutators + i * 8u64) + flagOffset), bits)
        i = i + 1u64
    }
    return 0u64
}

// safepoint.cpp:230-270: keeps the mutators that still run at the front of the array, in
// order, and returns how many there are.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMutatorLiveCompactRunning(mutators: UInt64, count: UInt64, stateOffset: UInt64, running: UInt64): UInt64 {
    let runningState = UInt32(running)
    var remaining: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (i < count) {
        let mutator = zLd(mutators + i * 8u64)
        if (atomicLoadU32(zU32Ptr(mutator + stateOffset), Z_ORDER_SEQ_CST) == runningState) {
            zSt(mutators + remaining * 8u64, mutator)
            remaining = remaining + 1u64
        }
        i = i + 1u64
    }
    return remaining
}

// The standalone carrier crosses native frames without managed stack maps.
// Bound conservative scanning by its entry frame and last safe transition.
// Never rewrite an ambiguous word. Only accept known object starts, and
// pin their pages for this collection while tracing the objects normally.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zBindCarrierStack(m: UInt64, base: UInt64, threadSlot: UInt64, poll: UInt64): Unit {
    zSt(m + ZM_THREAD_SLOT, threadSlot)
    zSt(m + ZM_STACK_BASE, base)
    // Owner is parked, with the runtime registry locked until resume.
    zStRel(m + ZM_CARRIER_POLL, poll)
    if (poll != 0u64 && base != 0u64) { zStartDriver(zLd(m + ZM_HEAP)) }
}

// At most one known object boundary per 8 KiB. Keep the first one
// in each bucket so an address before it can start in the prior bucket.
// There is no per-object bookkeeping on the compiler's inline path.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRecordCheckpoint(h: UInt64, off: UInt64): Unit {
    let entry = zLd(h + ZH_PAGE_INDEX) + ((off >> 13u64) << 7u64)
    if (zLdAcq(entry) == 0u64) {
        let _ = atomicCasValU64(zU64ToU64Ptr(entry), 0u64, off)
    }
}

// Parallel root workers read and lazily populate checkpoints via CAS.
// Native synchronization objects have an explicit allocation size, so their
// permanent pinned pages use exact bits even before the first mark.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zVerifiedRoot(h: UInt64, d: UInt64, off: UInt64): Bool {
    let index = zLd(h + ZH_PAGE_INDEX)
    if (zLd(d + ZP_RETAINED) != 0u64 || (zLd(d + ZP_PINNED) & 1u64) != 0u64) {
        return zBitTest(index, off)
    }
    let shared = zLd8(d + ZP_SHARED_EDEN) != 0u64
    if (shared && off >= zLd(zSliceEndSlot(h, off))) { return false }
    let start = if (shared) { zSliceStart(off) } else { zLd(d + ZP_START) }
    let align = zPageAlign(d)
    var pos = start
    var bucket = off >> 13u64
    while (bucket > (start >> 13u64)) {
        let checkpoint = zLdAcq(index + (bucket << 7u64))
        if (checkpoint >= start && checkpoint != 0u64 && checkpoint <= off) {
            pos = checkpoint
            break
        }
        bucket -= 1u64
    }
    while (pos < off) {
        let previous = pos
        pos += zAlign(zObjectSize(zAddressOf(h, pos)), align)
        if ((pos >> 13u64) != (previous >> 13u64) && pos < zLd(d + ZP_TOP)) {
            zRecordCheckpoint(h, pos)
        }
    }
    return pos == off
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPinRoot(h: UInt64, addr: UInt64): Unit {
    zPinRoot(h, addr, h + ZH_DRIVER_TLS, CPointer<ZMarkStats>())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPinRoot(h: UInt64, addr: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    let off = zOffsetOf(h, addr)
    if (off >= zLd(h + ZH_VIRTUAL_SIZE) || (off & 7u64) != 0u64) { return }
    let d = zPageOf(h, addr)
    if (d == 0u64 || zIsAllocatingPage(h, d) || off >= zLdAcq(d + ZP_TOP)) { return }
    // An old page is stationary during a minor cycle. Revisit it at
    // the next major instead of carrying a stale pin into that cycle.
    if (zIsOldPage(d) && zLd(h + ZH_OLD_PHASE) != Z_PHASE_MARK) { return }
    if (zBitTest(zLd(h + ZH_LIVE_MAP), off)) {
        if (zLdAcq(d + ZP_STACK_PIN) == 0u64) { zStRel(d + ZP_STACK_PIN, 1u64) }
        return
    }
    if (zVerifiedRoot(h, d, off)) {
        if (zLdAcq(d + ZP_STACK_PIN) == 0u64) { zStRel(d + ZP_STACK_PIN, 1u64) }
        zMarkObject(h, addr, pair, stats)
    }
}

// Compiler-proven base/oop StackMap slots are already exact object starts (or
// null / non-heap constants); skip the linear zVerifiedRoot object walk.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPinExactRoot(h: UInt64, addr: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    let off = zOffsetOf(h, addr)
    if (off >= zLd(h + ZH_VIRTUAL_SIZE) || (off & 7u64) != 0u64) { return }
    let d = zPageOf(h, addr)
    if (d == 0u64 || zIsAllocatingPage(h, d) || off >= zLdAcq(d + ZP_TOP)) { return }
    if (zIsOldPage(d) && zLd(h + ZH_OLD_PHASE) != Z_PHASE_MARK) { return }
    if (zLdAcq(d + ZP_STACK_PIN) == 0u64) { zStRel(d + ZP_STACK_PIN, 1u64) }
    if (zBitTest(zLd(h + ZH_LIVE_MAP), off)) { return }
    zMarkObject(h, addr, pair, stats)
}

// Park can return before the collector scans this carrier. Keep the ABI
// nonvolatile registers in the mutator, not in a transient helper frame.
@When[arch == "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zSaveRegisters(dst: UInt64): Unit {
    unsafe {
        asm("mov [{p}], rbx\nmov [{p}+8], rbp\nmov [{p}+16], r12\nmov [{p}+24], r13\nmov [{p}+32], r14\nmov [{p}+40], r15\nmov [{p}+48], rdi\nmov [{p}+56], rsi",
            p = in("reg") dst, options(nostack))
    }
}

@When[arch == "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zSaveRegisters(dst: UInt64): Unit {
    unsafe {
        asm("stp x19, x20, [{p}]\nstp x21, x22, [{p}, #16]\nstp x23, x24, [{p}, #32]\nstp x25, x26, [{p}, #48]\nstp x27, x28, [{p}, #64]\nstp x29, x30, [{p}, #80]\nstp d8, d9, [{p}, #96]\nstp d10, d11, [{p}, #112]\nstp d12, d13, [{p}, #128]\nstp d14, d15, [{p}, #144]",
            p = in("reg") dst, options(nostack))
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zScanWords(h: UInt64, low: UInt64, base: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    let heapBase = zLd(h + ZH_HEAP_BASE)
    let size = zLd(h + ZH_VIRTUAL_SIZE)
    var slot = low
    while (slot < base) {
        let word = zLd(slot)
        let addr = if (word - heapBase < size) { word } else { word >> 16u64 }
        // Most stack words are neither raw nor colored heap references.
        if (addr - heapBase < size) { zPinRoot(h, addr, pair, stats) }
        slot += 8u64
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zMarkCarrierStack(h: UInt64, m: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    let base = zLd(m + ZM_STACK_BASE)
    if (base == 0u64) { return }
    let threadSlot = zLd(m + ZM_THREAD_SLOT)
    if (threadSlot != 0u64) { zPinRoot(h, zLdAcq(threadSlot), pair, stats) }
    zScanWords(h, m + ZM_PARK_FRAME, m + ZM_REGISTERS + 160u64, pair, stats)
    let low = zLd(m + ZM_STACK_LOW)
    if (low != 0u64) {
        zScanStack(h, low, base, zLd(m + ZM_STACK_FP), pair, stats)
    }
}

// A mutator may have loaded a raw base or derived pointer since mark start.
// At relocate start even an interior hit vetoes evacuation. No object parsing
// is needed here, in particular on pages with outstanding TLAB reservations.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRepinWords(h: UInt64, low: UInt64, high: UInt64, old: UInt64): Unit {
    let base = zLd(h + ZH_HEAP_BASE)
    let size = zLd(h + ZH_VIRTUAL_SIZE)
    var p = low
    while (p < high) {
        let word = zLd(p)
        let addr = if (word - base < size) { word } else { word >> 16u64 }
        if (addr - base < size) {
            let d = zPageOf(h, addr)
            if (d != 0u64 && zLd8(d + ZP_GEN) == old && zLdAcq(d + ZP_STACK_PIN) == 0u64) {
                zStRel(d + ZP_STACK_PIN, 1u64)
            }
        }
        p += 8u64
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPinOneCarrierStack(h: UInt64, m: UInt64, old: UInt64): Unit {
    let base = zLd(m + ZM_STACK_BASE)
    if (base == 0u64) { return }
    let slot = zLd(m + ZM_THREAD_SLOT)
    if (slot != 0u64) { zRepinWords(h, slot, slot + 8u64, old) }
    zRepinWords(h, m + ZM_PARK_FRAME, m + ZM_REGISTERS + 160u64, old)
    let low = zLd(m + ZM_STACK_LOW)
    if (low != 0u64) { zRepinStack(h, low, base, zLd(m + ZM_STACK_FP), old) }
}

// Synchronize the driver's poll write with handoff and descriptor reuse.
// MN_RETURN runs on the scheduler stack after Mcall has saved the image,
// before READY/PENDING publication or descriptor retirement. A new image
// may contain raw pointers loaded since the concurrent repin began.

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zSwitchStack(m: UInt64, base: UInt64, poll: UInt64): Unit {
    let h = zLd(m + ZM_HEAP)
    let prev = zLd(m + ZM_TASK)
    if (prev != 0u64) {
        let action = zLdAcq(h + ZH_STACK_ACTION)
        if (action >= Z_STACK_REPIN) {
            zRepinTaskHead(h, prev, action - Z_STACK_REPIN)
            zProcessSavedStack(h, prev, action, 0u64, CPointer<ZMarkStats>())
        }
        zSt(m + ZM_TASK, 0u64)
    }
    zSt(m + ZM_THREAD_SLOT, 0u64)
    zSt(m + ZM_STACK_LOW, 0u64)
    zSt(m + ZM_STACK_BASE, 0u64)
    zLock(m, ZM_DISPATCH_LOCK)
    zStRel(poll, TLS_DISARMED_POLL_WORD)
    zStRel(m + ZM_CARRIER_POLL, poll)
    zUnlock(m, ZM_DISPATCH_LOCK)
    if (base != 0u64) {
        // If arming targeted the previous word, observe that pause before
        // making the ready stack active. No safepoints until Execute.
        zMutatorPoll(m)
        let task = poll - TLD_OFFSET_POLLING_WORD
        let epoch = zLdAcq(h + ZH_STACK_WATERMARK_EPOCH)
        if (zLdAcq(task + TASK_WATERMARK) != epoch) {
            zProcessTask(h, task, epoch, m + ZM_TLS, CPointer<ZMarkStats>())
        }
        zSt(m + ZM_TASK, task)
        zSt(m + ZM_STACK_BASE, base)
    }
}

var g_frameLookup = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zInstallFrameLookup(lookup: UInt64): Unit {
    g_frameLookup = lookup
    if (zRuntimeBoundHeap() != 0u64) { zInstallTaskWatermarks(lookup != 0u64) }
}

@When[(arch == "x86_64" || arch == "aarch64") && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zExactFramesSupported(): Bool { return true }

@When[(arch != "x86_64" && arch != "aarch64") || os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zExactFramesSupported(): Bool { return false }

@When[arch == "aarch64" && (os == "macOS" || os == "iOS")]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPrologueSlotAddr(caller: UInt64, regIdx: UInt32, slotOffset: UInt32): UInt64 {
    return UInt64(Int64(caller) + aarch64CalleeSavedByteOffset(regIdx, slotOffset, -8))
}

@When[arch == "aarch64" && os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPrologueSlotAddr(caller: UInt64, regIdx: UInt32, slotOffset: UInt32): UInt64 {
    return UInt64(Int64(caller) + aarch64CalleeSavedByteOffset(regIdx, slotOffset, 8))
}

@When[arch != "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPrologueSlotAddr(caller: UInt64, _: UInt32, slotOffset: UInt32): UInt64 {
    return caller - UInt64(slotOffset) * 8u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zVisitExactSlots(h: UInt64, row: BorrowedSlotRow, fp: UInt64, low: UInt64, high: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    if (row.width == 0u32) { return }
    let heapBase = zLd(h + ZH_HEAP_BASE)
    let size = zLd(h + ZH_VIRTUAL_SIZE)
    var stream = row.stream(UIntNative(fp), 8)
    while (true) {
        let slot = UInt64(unsafe { stream.nextSlotAddr() })
        if (slot == 0u64) { break }
        if (slot >= low && slot <= high - 8u64 && (slot & 7u64) == 0u64) {
            let word = zLd(slot)
            let addr = if (word - heapBase < size) { word } else { word >> 16u64 }
            if (addr - heapBase < size) { zPinExactRoot(h, addr, pair, stats) }
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zVisitStackSlots(h: UInt64, row: BorrowedSlotRow, fp: UInt64, low: UInt64, high: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    if (row.width == 0u32) { return }
    var stream = row.stream(UIntNative(fp), 8)
    while (true) {
        let slot = UInt64(unsafe { stream.nextSlotAddr() })
        if (slot == 0u64) { break }
        if (slot >= low && slot <= high - 8u64 && (slot & 7u64) == 0u64) {
            zScanWords(h, slot, slot + 8u64, pair, stats)
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zVisitPrologueSaves(h: UInt64, prologue: FramePrologueView, caller: UInt64, low: UInt64, high: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    if (prologue.calleeSavedBitmap == 0u32) { return }
    var regs = prologue.regStream()
    while (true) {
        let save = unsafe { regs.next() }
        if (!save.valid) { break }
        let slot = zPrologueSlotAddr(caller, save.regIdx, save.slotOffset)
        if (slot >= low && slot <= high - 8u64 && (slot & 7u64) == 0u64) {
            zScanWords(h, slot, slot + 8u64, pair, stats)
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRepinExactSlots(h: UInt64, row: BorrowedSlotRow, fp: UInt64, low: UInt64, high: UInt64, old: UInt64): Unit {
    if (row.width == 0u32) { return }
    let base = zLd(h + ZH_HEAP_BASE)
    let size = zLd(h + ZH_VIRTUAL_SIZE)
    var stream = row.stream(UIntNative(fp), 8)
    while (true) {
        let slot = UInt64(unsafe { stream.nextSlotAddr() })
        if (slot == 0u64) { break }
        if (slot >= low && slot <= high - 8u64 && (slot & 7u64) == 0u64) {
            let word = zLd(slot)
            let addr = if (word - base < size) { word } else { word >> 16u64 }
            if (addr - base < size) {
                let d = zPageOf(h, addr)
                if (d != 0u64 && zLd8(d + ZP_GEN) == old && zLdAcq(d + ZP_STACK_PIN) == 0u64) {
                    zStRel(d + ZP_STACK_PIN, 1u64)
                }
            }
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRepinPrologueSaves(h: UInt64, prologue: FramePrologueView, caller: UInt64, low: UInt64, high: UInt64, old: UInt64): Unit {
    if (prologue.calleeSavedBitmap == 0u32) { return }
    var regs = prologue.regStream()
    while (true) {
        let save = unsafe { regs.next() }
        if (!save.valid) { break }
        let slot = zPrologueSlotAddr(caller, save.regIdx, save.slotOffset)
        if (slot >= low && slot <= high - 8u64 && (slot & 7u64) == 0u64) {
            zRepinWords(h, slot, slot + 8u64, old)
        }
    }
}

// Walks [low, high) using exact StackMap slots + prologue callee-saved spills
// for verified managed->managed frames, and stays fail-closed conservative for
// native/unmapped/boundary frames and any remaining tail above the frame chain.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zScanStack(h: UInt64, low: UInt64, high: UInt64, first: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    if (g_frameLookup == 0u64 || first == 0u64 || first < low || first > high - 16u64 || (first & 7u64) != 0u64) {
        zScanWords(h, low, high, pair, stats)
        return
    }
    if (first > low) { zScanWords(h, low, first, pair, stats) }
    var fp = first
    var cursor = first + 16u64
    var prevMapped = false
    var meta = VArray<UInt64, $2>(repeat: 0u64)
    let out = UInt64(unsafe { CPointer<UInt64>(inout meta).toUIntNative() })
    let canExact = zExactFramesSupported()
    while (fp >= low && fp <= high - 16u64 && (fp & 7u64) == 0u64) {
        let caller = zLd(fp)
        let pc = zLd(fp + 8u64)
        if (caller <= fp || caller > high - 16u64 || (caller & 7u64) != 0u64 || pc == 0u64) { break }
        let map = asmCallFn3(g_frameLookup, pc - 1u64, out, 0u64)
        var mapped = false
        if (map != 0u64) {
            let entry = unsafe { decodeFrameEntryInPlace(zU64ToBytePtr(map),
                UIntNative(meta[0]), UIntNative(pc), meta[1] != 0u64, false) }
            if (entry.isValid()) {
                mapped = true
                if (prevMapped && canExact) {
                    zVisitExactSlots(h, entry.baseSlotRow, caller, low, high, pair, stats)
                    zVisitExactSlots(h, entry.oopSlotRow, caller, low, high, pair, stats)
                    zVisitStackSlots(h, entry.stackSlotRow, caller, low, high, pair, stats)
                    zVisitPrologueSaves(h, entry.prologue, caller, low, high, pair, stats)
                } else {
                    zScanWords(h, cursor, caller, pair, stats)
                    if (canExact) {
                        // Incoming stack args (`SPSlotIdx`) and ELF arm64 callee-saved
                        // slots live at positive offsets above `caller`, outside `[cursor, caller)`.
                        zVisitExactSlots(h, entry.baseSlotRow, caller, caller, high, pair, stats)
                        zVisitExactSlots(h, entry.oopSlotRow, caller, caller, high, pair, stats)
                        zVisitStackSlots(h, entry.stackSlotRow, caller, low, high, pair, stats)
                        zVisitPrologueSaves(h, entry.prologue, caller, low, high, pair, stats)
                    }
                }
            }
        }
        if (!mapped) {
            zScanWords(h, cursor, caller, pair, stats)
        }
        prevMapped = mapped
        fp = caller
        cursor = caller + 16u64
    }
    if (cursor < high) { zScanWords(h, cursor, high, pair, stats) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRepinStack(h: UInt64, low: UInt64, high: UInt64, first: UInt64, old: UInt64): Unit {
    if (g_frameLookup == 0u64 || first == 0u64 || first < low || first > high - 16u64 || (first & 7u64) != 0u64) {
        zRepinWords(h, low, high, old)
        return
    }
    if (first > low) { zRepinWords(h, low, first, old) }
    var fp = first
    var cursor = first + 16u64
    var prevMapped = false
    var meta = VArray<UInt64, $2>(repeat: 0u64)
    let out = UInt64(unsafe { CPointer<UInt64>(inout meta).toUIntNative() })
    let canExact = zExactFramesSupported()
    while (fp >= low && fp <= high - 16u64 && (fp & 7u64) == 0u64) {
        let caller = zLd(fp)
        let pc = zLd(fp + 8u64)
        if (caller <= fp || caller > high - 16u64 || (caller & 7u64) != 0u64 || pc == 0u64) { break }
        let map = asmCallFn3(g_frameLookup, pc - 1u64, out, 0u64)
        var mapped = false
        if (map != 0u64) {
            let entry = unsafe { decodeFrameEntryInPlace(zU64ToBytePtr(map),
                UIntNative(meta[0]), UIntNative(pc), meta[1] != 0u64, false) }
            if (entry.isValid()) {
                mapped = true
                if (prevMapped && canExact) {
                    zRepinExactSlots(h, entry.baseSlotRow, caller, low, high, old)
                    zRepinExactSlots(h, entry.oopSlotRow, caller, low, high, old)
                    zRepinExactSlots(h, entry.stackSlotRow, caller, low, high, old)
                    zRepinPrologueSaves(h, entry.prologue, caller, low, high, old)
                } else {
                    zRepinWords(h, cursor, caller, old)
                    if (canExact) {
                        zRepinExactSlots(h, entry.baseSlotRow, caller, caller, high, old)
                        zRepinExactSlots(h, entry.oopSlotRow, caller, caller, high, old)
                        zRepinExactSlots(h, entry.stackSlotRow, caller, low, high, old)
                        zRepinPrologueSaves(h, entry.prologue, caller, low, high, old)
                    }
                }
            }
        }
        if (!mapped) {
            zRepinWords(h, cursor, caller, old)
        }
        prevMapped = mapped
        fp = caller
        cursor = caller + 16u64
    }
    if (cursor < high) { zRepinWords(h, cursor, high, old) }
}
