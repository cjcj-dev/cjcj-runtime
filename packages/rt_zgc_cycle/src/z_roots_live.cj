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
// Barriers, reference-field links, locks, monitors and frame walking stay in C++. Every entry returns UInt64: a Unit
// result would take a hidden sret pointer.

package rt_zgc_cycle

import rt_mem.{atomicExchangeU64}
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
