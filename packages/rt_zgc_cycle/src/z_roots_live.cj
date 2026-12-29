// rt_zgc_cycle - reference processing, stack watermark and thread-local mask entries the C++ runtime calls live
// under CJCJ_SELFHOST_ZGC_CYCLE.
//
// HotSpot anchors (jdk/src/hotspot/share/gc/z):
//   ZReferenceProcessor::is_inactive                 zReferenceProcessor.cpp:142
//   ZReferenceProcessor::is_softly_live              zReferenceProcessor.cpp:162
//   ZReferenceProcessor::process_worker_discovered_list  zReferenceProcessor.cpp:285
//   ZReferenceProcessor::work                        zReferenceProcessor.cpp:333
//   ZReferenceProcessor::reset_statistics            zReferenceProcessor.cpp:358
//   ZReferenceProcessor::collect_statistics          zReferenceProcessor.cpp:386
//   ZColorWatermark::covers                          zStackWatermark.cpp:64
//   ZStackWatermark::prev_frame_color                zStackWatermark.cpp:83
//   ZStackWatermark::save_old_watermark              zStackWatermark.cpp:95
//   ZThreadLocalData::set_*_mask                     zThreadLocalData.hpp:73-89
//
// The live bridge entries return UInt64 to avoid a hidden Unit sret pointer.
// The standalone stack walker below uses the Cangjie scheduler and StackMaps.

package rt_zgc_cycle

import rt_mem.{atomicExchangeU64, atomicCasValU64, atomicFetchAddU64, atomicLoadAcquireU32, cpuPause}
import rt_sched.{g_schedMgrPtr, CJTHREAD_STATE_IDLE, COARGS_SIZE_MAX, LWT_DATA_BYTES,
    SCHED_HOOK_CONSTRUCT_MUTATOR, CJT_SHARDS, SHARD_LIST, MGR_SHARDS_BASE, MGR_SHARD_STRIDE}
import rt_zgc.{zU64ToU64Ptr}

// --- ZReferenceProcessor -----------------------------------------------------

// ReferenceType: SOFT 0, WEAK 1, FINAL 2, PHANTOM 3 (zReferenceDiscoverer.hpp).
const ZROOTS_TYPE_SOFT: UInt64 = 0u64
const ZROOTS_TYPE_FINAL: UInt64 = 2u64
const ZROOTS_TYPE_COUNT: UInt64 = 4u64

// is_inactive: a FinalReference is inactive once its next field is set, any other type once its referent is null.
// `word` is the next field for FINAL and the referent otherwise.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveReferenceInactive(kind: UInt64, word: UInt64): UInt64 {
    if (kind == ZROOTS_TYPE_FINAL) {
        return if (word != 0u64) { 1u64 } else { 0u64 }
    }
    return if (word == 0u64) { 1u64 } else { 0u64 }
}

// is_softly_live: only SOFT references survive on policy.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveReferenceSoftlyLive(kind: UInt64, clearAll: UInt64): UInt64 {
    return if (kind == ZROOTS_TYPE_SOFT && clearAll == 0u64) { 1u64 } else { 0u64 }
}

// Appends to the worker's keep list. `list` is {head, tail}. Returns the previous tail, whose discovered field the
// caller links to `reference`, or 0 for the first element.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveListAppend(list: UInt64, reference: UInt64): UInt64 {
    let previousTail = zLd(list + 8u64)
    if (zLd(list) == 0u64) {
        zSt(list, reference)
        zSt(list + 8u64, reference)
        return 0u64
    }
    zSt(list + 8u64, reference)
    return previousTail
}

// Detaches a worker's discovered list.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveListTake(slot: UInt64): UInt64 {
    return atomicExchangeU64(zU64ToU64Ptr(slot), 0u64)
}

// Prepends a keep list to the pending list. Returns the old head, which the caller links behind `tail`. Only the
// worker that found the pending list empty records the pending tail.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLivePendingPublish(pending: UInt64, pendingTail: UInt64, head: UInt64, tail: UInt64): UInt64 {
    let old = atomicExchangeU64(zU64ToU64Ptr(pending), head)
    if (old == 0u64) {
        zSt(pendingTail, tail)
    }
    return old
}

// Per-worker counter rows: ZROOTS_TYPE_COUNT words each, `stride` bytes apart.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveCountersReset(rows: UInt64, stride: UInt64, workers: UInt64): UInt64 {
    var row = rows
    var worker = 0u64
    while (worker < workers) {
        var kind = 0u64
        while (kind < ZROOTS_TYPE_COUNT) {
            zSt(row + kind * 8u64, 0u64)
            kind += 1u64
        }
        row += stride
        worker += 1u64
    }
    return workers
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveCountersSum(rows: UInt64, stride: UInt64, workers: UInt64, kind: UInt64): UInt64 {
    var cell = rows + kind * 8u64
    var sum = 0u64
    var worker = 0u64
    while (worker < workers) {
        sum += zLd(cell)
        cell += stride
        worker += 1u64
    }
    return sum
}

// --- FinalizerProcessor ------------------------------------------------------

// HandlerState: Waiting 0, Bound 1, Unavailable 2 (zReferenceProcessor.hpp).
const ZROOTS_HANDLER_WAITING: UInt64 = 0u64
const ZROOTS_HANDLER_BOUND: UInt64 = 1u64

const ZROOTS_GATE_WAIT: UInt64 = 0u64
const ZROOTS_GATE_SERVE: UInt64 = 1u64
const ZROOTS_GATE_UNAVAILABLE: UInt64 = 2u64
const ZROOTS_GATE_EXIT: UInt64 = 3u64

// Next step of a service thread, evaluated under the heap monitor. The reference handler serves once a reference is
// pending and the managed methods are published, and gives up when the runtime stops first. The finalizer follows the
// handler's outcome.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveWorkerGate(handler: UInt64, running: UInt64, ready: UInt64, state: UInt64): UInt64 {
    if (handler != 0u64) {
        if (ready != 0u64) {
            return ZROOTS_GATE_SERVE
        }
        return if (running != 0u64) { ZROOTS_GATE_WAIT } else { ZROOTS_GATE_UNAVAILABLE }
    }
    if (state == ZROOTS_HANDLER_WAITING) {
        return ZROOTS_GATE_WAIT
    }
    return if (state == ZROOTS_HANDLER_BOUND) { ZROOTS_GATE_SERVE } else { ZROOTS_GATE_EXIT }
}

// Whether the pending root still holds an object: is_null_any ignores the colour bits (zAddress.inline.hpp).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLivePendingPresent(word: UInt64, metadataMask: UInt64): UInt64 {
    return if ((word & !metadataMask) != 0u64) { 1u64 } else { 0u64 }
}

// --- ZStackWatermark ---------------------------------------------------------

// ZColorWatermark is {color, watermark}. A zero watermark covers the whole stack.
const ZROOTS_MARK_BYTES: UInt64 = 16u64
const ZROOTS_MARKS_MAX: UInt64 = 3u64
const ZROOTS_NO_COLOR: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveWatermarkReset(marks: UInt64, storeBad: UInt64): UInt64 {
    var i = 0u64
    while (i < ZROOTS_MARKS_MAX * 2u64) {
        zSt(marks + i * 8u64, 0u64)
        i += 1u64
    }
    zSt(marks, storeBad)
    zSt(marks + 8u64, 1u64)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zRootsCovers(watermark: UInt64, other: UInt64): Bool {
    if (watermark == 0u64) {
        return true
    }
    if (other == 0u64) {
        return false
    }
    return watermark >= other
}

// prev_frame_color: newest interval first. Returns ZROOTS_NO_COLOR when no interval holds the frame.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveWatermarkColor(marks: UInt64, newest: UInt64, sp: UInt64): UInt64 {
    var i = newest + 1u64
    while (i > 0u64) {
        i -= 1u64
        let mark = marks + i * ZROOTS_MARK_BYTES
        let watermark = zLd(mark + 8u64)
        if (watermark == 0u64 || sp <= watermark) {
            return zLd(mark)
        }
    }
    return ZROOTS_NO_COLOR
}

// save_old_watermark: replaces the first interval the new one covers, else appends. Returns the new newest index.
// ZROOTS_MARKS_MAX means there was no room and nothing was written.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveWatermarkSave(marks: UInt64, newest: UInt64, color: UInt64, watermark: UInt64): UInt64 {
    var index = 0u64
    while (index <= newest && !zRootsCovers(watermark, zLd(marks + index * ZROOTS_MARK_BYTES + 8u64))) {
        index += 1u64
    }
    if (index >= ZROOTS_MARKS_MAX) {
        return ZROOTS_MARKS_MAX
    }
    let mark = marks + index * ZROOTS_MARK_BYTES
    zSt(mark, color)
    zSt(mark + 8u64, watermark)
    return index
}

// Moves the recorded stack positions after the stack moved. 0 and 1 are markers, not addresses.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveWatermarkShift(marks: UInt64, newest: UInt64, offset: UInt64): UInt64 {
    var shifted = 0u64
    var i = 0u64
    while (i <= newest) {
        let slot = marks + i * ZROOTS_MARK_BYTES + 8u64
        let watermark = zLd(slot)
        if (watermark > 1u64) {
            zSt(slot, watermark + offset)
            shifted += 1u64
        }
        i += 1u64
    }
    return shifted
}

// --- ZThreadLocalData --------------------------------------------------------

// Installs the published masks: load good, load bad, mark bad, store good, store bad.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zRootsLiveInstallMasks(data: UInt64, masks: UInt64): UInt64 {
    zSt(data, zLd(masks))
    zSt(data + 8u64, zLd(masks + 8u64))
    zSt(data + 16u64, zLd(masks + 16u64))
    zSt(data + 24u64, zLd(masks + 24u64))
    let storeBad = zLd(masks + 32u64)
    zSt(data + 32u64, storeBad)
    return storeBad
}

// --- Standalone ZStackWatermark ---------------------------------------------
// An entire Mcall image is the unit of processing. Unlike a JavaThread it
// cannot unwind a single frame without passing through MN_DISPATCH first.
// Epochs are even. The low bit reserves the image through the last slot
// access, including register spills. Completion is a release publication.
const Z_STACK_NONE = 0u64
const Z_STACK_MARK = 1u64
const Z_STACK_REPIN = 2u64 // + generation

// rt_sched/sched_live.cj and standalone.cj layout, relative to CJT_BASE
// (state immediately after the architecture-dependent context). The last
// word before the exception wrapper is unused task TLS padding. It belongs
// to the task, unlike the worker-owned fields rebound by rtWorkerHook.
// cjthreadInitFields clears it under CJT_OFF_ROOT_LOCK on every reuse.
const Z_TASK_WATERMARK = 504u64
const Z_TASK_EXCEPTION = 512u64 + 8u64
const Z_CJT_TLS = 368u64 + COARGS_SIZE_MAX
const Z_CJT_ALL = 24u64
const Z_CJT_TOP = 56u64
const Z_CJT_BASE = 72u64
const Z_CJT_ARGS = 144u64
const Z_CJT_ROOT_LOCK = 184u64
@When[arch == "x86_64" && os != "Windows"]
const Z_CTX_SIZE = 72u64
@When[arch == "x86_64" && os == "Windows"]
const Z_CTX_SIZE = 272u64
@When[arch == "aarch64"]
const Z_CTX_SIZE = 192u64
@When[arch == "x86_64"]
const Z_CTX_SP = 0u64
@When[arch == "x86_64"]
const Z_CTX_FP = 8u64
@When[arch == "aarch64"]
const Z_CTX_SP = 0x70u64
@When[arch == "aarch64"]
const Z_CTX_FP = 0x58u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zClaimStack(word: UInt64, epoch: UInt64): Bool {
    while (true) {
        let seen = zLdAcq(word)
        if (seen == epoch) { return false }
        if ((seen & 1u64) != 0u64) {
            cpuPause()
            continue
        }
        if (atomicCasValU64(zU64ToU64Ptr(word), seen, epoch | 1u64) == seen) { return true }
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zStartStackEpoch(h: UInt64, action: UInt64): Unit {
    zSt(h + ZH_STACK_ACTION, action)
    let _ = atomicFetchAddU64(zU64ToU64Ptr(h + ZH_STACK_WATERMARK_EPOCH), 2u64)
    zVisitCarriers(h, Z_JOB_CARRIERS)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zTaskArgs(task: UInt64): UInt64 {
    let state = task - Z_CJT_TLS
    if (zLd32(state + 4u64) != LWT_DATA_BYTES) { return 0u64 }
    return zLd(state + Z_CJT_ARGS)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRepinTaskHead(h: UInt64, task: UInt64, old: UInt64): Unit {
    if (task == 0u64) { return }
    let args = zTaskArgs(task)
    if (args != 0u64) { zRepinWords(h, args, args + LWT_DATA_BYTES, old) }
    let ex = task + Z_TASK_EXCEPTION
    zRepinWords(h, ex, ex + 8u64, old)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zTaskHead(h: UInt64, task: UInt64, action: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    if (action == Z_STACK_MARK) {
        let args = zTaskArgs(task)
        if (args != 0u64) { zScanWords(h, args, args + LWT_DATA_BYTES, pair, stats) }
        let ex = task + Z_TASK_EXCEPTION
        zScanWords(h, ex, ex + 8u64, pair, stats)
    } else if (action >= Z_STACK_REPIN) {
        zRepinTaskHead(h, task, action - Z_STACK_REPIN)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zProcessCarrier(h: UInt64, m: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    let epoch = zLdAcq(h + ZH_STACK_WATERMARK_EPOCH)
    if (!zClaimStack(m + ZM_STACK_WATERMARK, epoch)) { return }
    let action = zLd(h + ZH_STACK_ACTION)
    let task = zLd(m + ZM_TASK)
    if (task != 0u64) {
        // A running task has no valid Mcall image. Its frames and spills
        // are in the carrier snapshot. Only the head lives in task TLS.
        zTaskHead(h, task, action, pair, stats)
    }
    if (action == Z_STACK_MARK) {
        zMarkCarrierStack(h, m, pair, stats)
        var r = 0u64
        while (r < zLd(m + ZM_ROOT_COUNT)) {
            let _ = zMarkField(h, zRootSlot(m, r), pair, stats)
            r += 1u64
        }
    } else if (action >= Z_STACK_REPIN) {
        zPinOneCarrierStack(h, m, action - Z_STACK_REPIN)
    }
    if (task != 0u64) { zStRel(task + Z_TASK_WATERMARK, epoch) }
    zStRel(m + ZM_STACK_WATERMARK, epoch)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zProcessSavedStack(h: UInt64, task: UInt64, action: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    let state = task - Z_CJT_TLS
    let ctx = state - Z_CTX_SIZE
    let sp = zLd(ctx + Z_CTX_SP)
    let high = zLd(state + Z_CJT_BASE)
    if (sp < zLd(state + Z_CJT_TOP) || sp >= high) { return }
    let fp = zLd(ctx + Z_CTX_FP)
    if (action == Z_STACK_MARK) {
        zScanWords(h, ctx, state, pair, stats)
        zScanStack(h, sp, high, fp, pair, stats)
    } else {
        let old = action - Z_STACK_REPIN
        zRepinWords(h, ctx, state, old)
        zRepinStack(h, sp, high, fp, old)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zProcessTask(h: UInt64, task: UInt64, epoch: UInt64, pair: UInt64, stats: CPointer<ZMarkStats>): Unit {
    if (!zClaimStack(task + Z_TASK_WATERMARK, epoch)) { return }
    let action = zLd(h + ZH_STACK_ACTION)
    if (action != Z_STACK_NONE) {
        zTaskHead(h, task, action, pair, stats)
        zProcessSavedStack(h, task, action, pair, stats)
        // Only dispatch uses its mutator TLS with no worker accumulator.
        if (stats.isNull()) {
            zAdd(h + (if (action == Z_STACK_MARK) { ZH_STAT_STACK_MARK_RESUMES } else { ZH_STAT_STACK_REPIN_RESUMES }), 1u64)
        }
    }
    zStRel(task + Z_TASK_WATERMARK, epoch)
}

// The intrusive list itself is the snapshot. Acquire the scheduler's list
// lock only after disarming. It excludes unlink/unmap, not dispatch, park,
// wake or descriptor reuse. No pointer survives the worker join. A task
// removed before this walk necessarily crossed the dispatch barrier first.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zHasTaskStacks(h: UInt64): Bool {
    return h == zRuntimeBoundHeap() && g_frameLookup != 0u64 && g_schedMgrPtr != 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zSweepStacks(h: UInt64): Unit {
    if (!zHasTaskStacks(h)) { return }
    zStRel(h + ZH_STACK_CURSOR, 0u64)
    zDispatchRoots(h, Z_JOB_STACKS, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zStackWorker(h: UInt64, pair: UInt64): Unit {
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) { return }
    let epoch = zLdAcq(h + ZH_STACK_WATERMARK_EPOCH)
    var stats = ZMarkStats()
    let counts = unsafe { CPointer<ZMarkStats>(inout stats) }
    while (true) {
        let idx = atomicFetchAddU64(zU64ToU64Ptr(h + ZH_STACK_CURSOR), 1u64)
        if (idx >= CJT_SHARDS) { break }
        let shard = mgr + MGR_SHARDS_BASE + idx * MGR_SHARD_STRIDE
        zRtLock(shard, 0u64)
        let head = shard + SHARD_LIST
        var node = zLd(head + 8u64)
        while (node != head) {
            let next = zLd(node + 8u64)
            let state = node - Z_CJT_ALL
            // Serialize with the TLS clear on reuse. Check every non-idle
            // descriptor: a direct handoff can set RUNNING before MN_DISPATCH.
            // Actually executing tasks already published this epoch, either
            // as part of their carrier snapshot or in the dispatch barrier.
            zRtLock(state, Z_CJT_ROOT_LOCK)
            let status = atomicLoadAcquireU32(zU32Ptr(state))
            if (status != CJTHREAD_STATE_IDLE) {
                zProcessTask(h, state + Z_CJT_TLS, epoch, pair, counts)
            }
            zRtUnlock(state, Z_CJT_ROOT_LOCK)
            node = next
        }
        zRtUnlock(shard, 0u64)
    }
    stats.flush()
}

// The standalone scheduler has no C++ hook provider. Install before the
// first CJThreadNew, preserving the null-table result for all other ops.
// When the table is non-null the trampoline calls its slots unconditionally.
@FastNative
foreign func cj_sched_set_hooks(table: UInt64): Unit
var g_stackHooks = VArray<UInt64, $30>(repeat: 0u64)

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zUnusedSchedHook(_: UInt64, _: UInt64, _: UInt64, _: UInt64): UInt64 { return 0u64 }

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zConstructTask(cjt: UInt64, _: UInt64, _: UInt64, _: UInt64): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) { return 0u64 }
    let task = cjt + 24u64 + Z_CTX_SIZE + Z_CJT_TLS
    let epoch = zLdAcq(h + ZH_STACK_WATERMARK_EPOCH)
    let action = zLd(h + ZH_STACK_ACTION)
    // Called on the creating mutator before READY. The new stack is empty.
    // During mark the creator's snapshot/SATB covers old arguments and
    // new allocations are implicitly live. During repin even a new task
    // may publish a raw argument pointing into an evacuation candidate.
    if (action >= Z_STACK_REPIN) { zRepinTaskHead(h, task, action - Z_STACK_REPIN) }
    zStRel(task + Z_TASK_WATERMARK, epoch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zInstallTaskWatermarks(enable: Bool): Unit {
    if (!enable) {
        unsafe { cj_sched_set_hooks(0u64) }
        return
    }
    let table = UInt64(unsafe { CPointer<UInt64>(inout g_stackHooks).toUIntNative() })
    let noop: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64> = zUnusedSchedHook
    let create: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64> = zConstructTask
    var i = 0u64
    while (i < UInt64(g_stackHooks.size)) {
        zSt(table + i * 8u64, UInt64(CPointer<Unit>(noop).toUIntNative()))
        i += 1u64
    }
    zSt(table + SCHED_HOOK_CONSTRUCT_MUTATOR * 8u64, UInt64(CPointer<Unit>(create).toUIntNative()))
    unsafe { cj_sched_set_hooks(table) }
}
