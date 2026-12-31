// Live Pure-Cangjie 4-Ary Min-Heap Timer Engine & TimerSleep (`rt_sched/timer_live.cj`).
//
// Replaces C++ `CJThread/src/runtime/timer/src/timer.cpp` and `basetime.cpp` with a
// zero-heap-allocation, per-processor 4-ary min-heap timer wheel wired directly onto
// `rt_sched`'s `schedMonotonicNanos` and `CJThreadPark`/`CJThreadReady`.

package rt_sched

import rt_asm.{asmCallFn3, asmCpuPause}
import rt_mem.{
    rawReadU32,
    rawReadU64,
    rawWriteU64,
    rawMemCopy,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicCasValU64 as memCasU64,
    atomicFetchAddU64 as memAddU64,
    atomicFetchSubU64 as memSubU64
}

// =============================================================================
// 1. Timer Constants & Struct Offsets
// =============================================================================

const TIMER_FORKS: UInt64 = 4u64
const TIMER_INIT_CAP: UInt64 = 256u64

const TIMER_NO_STATUS: UInt32 = 0u32
const TIMER_WAITING: UInt32 = 1u32
const TIMER_RUNNING: UInt32 = 2u32
const TIMER_STOPPED: UInt32 = 3u32
const TIMER_REMOVING: UInt32 = 4u32
const TIMER_REMOVED: UInt32 = 5u32
const TIMER_MODIFYING: UInt32 = 6u32
const TIMER_MODIFIED_AHEAD: UInt32 = 7u32
const TIMER_MODIFIED_DELAYED: UInt32 = 8u32
const TIMER_MOVING: UInt32 = 9u32
const TIMER_RUNNING_STOPPED: UInt32 = 10u32

const ERROR_TIMER_STOP_FAILED: Int32 = -1i32

// TimerNode (64B). Embedded nodes live as long as the stable fd leaf.
const TN_OFF_DEADLINE: UInt64 = 0u64
const TN_OFF_NEW_DDL: UInt64 = 8u64
const TN_OFF_PERIOD: UInt64 = 16u64
const TN_OFF_FUNC: UInt64 = 24u64
const TN_OFF_ARGS: UInt64 = 32u64
const TN_OFF_HEAP: UInt64 = 40u64
const TN_OFF_STATUS: UInt64 = 48u64      // UInt32 atomic
const TN_OFF_AUTO_REL: UInt64 = 52u64    // UInt32 atomic (1 = caller released)
const TN_SIZE: UInt64 = 64u64
const TN_EMBEDDED = 2u32
const TW_SIZE = 16u64
const TW_WHEN = 8u64

// TimerHeap (256B = 2 x 128B cache lines):
//   Line 0 (0..127): lock-protected heap storage metadata
//   Line 1 (128..255): lock-free cross-P peeked deadline / adjust / stopped counters
const TH_OFF_LOCK: UInt64 = 0u64         // UInt32 spinlock
const TH_OFF_BUF: UInt64 = 8u64          // {timer, when}[]
const TH_OFF_NUM: UInt64 = 16u64         // UInt64
const TH_OFF_CAP: UInt64 = 24u64         // UInt64
const TH_OFF_PROC = 32u64
const TH_OFF_ALLOC_BASE: UInt64 = 40u64
const TH_OFF_DDL0: UInt64 = 128u64       // UInt64 atomic (earliest deadline or 0)
const TH_OFF_ADJUST: UInt64 = 136u64     // minWhenModified
const TH_OFF_STOPPED: UInt64 = 144u64    // UInt64 atomic
const TH_SIZE: UInt64 = 256u64

public var g_timerActiveCount: UInt64 = 0u64

// =============================================================================
// 2. 4-Ary Min-Heap Operations
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func timerCalcDeadline(now: UInt64, dur: UInt64): UInt64 {
    return if (dur > !0u64 - now) { !0u64 } else { now + dur }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapUpdateDdl0(heap: UInt64): Unit {
    let n = rawReadU64(heap + TH_OFF_NUM)
    let ddl = if (n == 0u64) { 0u64 } else { rawReadU64(rawReadU64(heap + TH_OFF_BUF) + TW_WHEN) }
    memStU64(u64ToU64Ptr(heap + TH_OFF_DDL0), ddl, MEMORY_ORDER_RELEASE)
    if (n == 0u64) {
        memStU64(u64ToU64Ptr(heap + TH_OFF_ADJUST), 0u64, MEMORY_ORDER_RELEASE)
        let p = rawReadU64(heap + TH_OFF_PROC)
        maskSet(rawReadU64(p + PROC_OFF_SCHEDULE), p, TIMER_MASK, false)
    }
}

// Place slot 1 on a 128-byte cache-line boundary so each group of four
// children stays within one 128B line on Apple Silicon and x86 prefetchers.
// Preserve the allocator base immediately before slot 0.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerBuffer(cap: UInt64): UInt64 {
    let (aligned, base) = schedCallocAligned(cap * TW_SIZE + 112u64, 128u64)
    if (base == 0u64) { return 0u64 }
    rawWriteU64(aligned + 104u64, base)
    return aligned + 112u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerBufferFree(buf: UInt64): Unit {
    if (buf != 0u64) { schedFree(rawReadU64(buf - 8u64)) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerPair(slot: UInt64, node: UInt64, ddl: UInt64): Unit {
    rawWriteU64(slot, node)
    rawWriteU64(slot + TW_WHEN, ddl)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerSiftUp(heap: UInt64, idxInit: UInt64): Unit {
    let buf = rawReadU64(heap + TH_OFF_BUF)
    var idx = idxInit
    let node = rawReadU64(buf + idx * TW_SIZE)
    let ddl = rawReadU64(buf + idx * TW_SIZE + TW_WHEN)
    while (idx > 0u64) {
        let parent = (idx - 1u64) / TIMER_FORKS
        let slot = buf + parent * TW_SIZE
        let when = rawReadU64(slot + TW_WHEN)
        if (ddl >= when) { break }
        timerPair(buf + idx * TW_SIZE, rawReadU64(slot), when)
        idx = parent
    }
    timerPair(buf + idx * TW_SIZE, node, ddl)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerSiftDown(heap: UInt64, idxInit: UInt64): Unit {
    let buf = rawReadU64(heap + TH_OFF_BUF)
    let len = rawReadU64(heap + TH_OFF_NUM)
    var idx = idxInit
    let node = rawReadU64(buf + idx * TW_SIZE)
    let ddl = rawReadU64(buf + idx * TW_SIZE + TW_WHEN)
    while (true) {
        var best = idx
        var minDdl = ddl
        var child = idx * TIMER_FORKS + 1u64
        let end = child + TIMER_FORKS
        while (child < end && child < len) {
            let when = rawReadU64(buf + child * TW_SIZE + TW_WHEN)
            if (when < minDdl) {
                minDdl = when
                best = child
            }
            child += 1u64
        }
        if (best == idx) { break }
        timerPair(buf + idx * TW_SIZE, rawReadU64(buf + best * TW_SIZE), minDdl)
        idx = best
    }
    timerPair(buf + idx * TW_SIZE, node, ddl)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapDoAdd(heap: UInt64, node: UInt64): Bool {
    let n = rawReadU64(heap + TH_OFF_NUM)
    let cap = rawReadU64(heap + TH_OFF_CAP)
    var buf = rawReadU64(heap + TH_OFF_BUF)
    if (n == cap) {
        let newCap = cap * 2u64
        let newBuf = timerBuffer(newCap)
        if (newBuf == 0u64) { return false }
        rawMemCopy(newBuf, buf, n * TW_SIZE)
        timerBufferFree(buf)
        rawWriteU64(heap + TH_OFF_BUF, newBuf)
        rawWriteU64(heap + TH_OFF_CAP, newCap)
        buf = newBuf
    }
    timerPair(buf + n * TW_SIZE, node, rawReadU64(node + TN_OFF_DEADLINE))
    memStU64(u64ToU64Ptr(heap + TH_OFF_NUM), n + 1u64, MEMORY_ORDER_RELEASE)
    timerSiftUp(heap, n)
    timerHeapUpdateDdl0(heap)
    if (n == 0u64) {
        memStU64(u64ToU64Ptr(heap + TH_OFF_ADJUST), 0u64, MEMORY_ORDER_RELEASE)
        let p = rawReadU64(heap + TH_OFF_PROC)
        maskSet(rawReadU64(p + PROC_OFF_SCHEDULE), p, TIMER_MASK, true)
    }
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerPop(heap: UInt64): Unit {
    let last = rawReadU64(heap + TH_OFF_NUM) - 1u64
    let buf = rawReadU64(heap + TH_OFF_BUF)
    memStU64(u64ToU64Ptr(heap + TH_OFF_NUM), last, MEMORY_ORDER_RELEASE)
    if (last != 0u64) {
        let tail = buf + last * TW_SIZE
        timerPair(buf, rawReadU64(tail), rawReadU64(tail + TW_WHEN))
        timerSiftDown(heap, 0u64)
    }
    timerHeapUpdateDdl0(heap)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapFree(heap: UInt64): Unit {
    if (heap != 0u64) { schedFree(rawReadU64(heap + TH_OFF_ALLOC_BASE)) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapCreate(): UInt64 {
    let (heap, base) = schedCallocAligned(TH_SIZE, 128u64)
    if (heap == 0u64) { return 0u64 }
    rawWriteU64(heap + TH_OFF_ALLOC_BASE, base)
    let buf = timerBuffer(TIMER_INIT_CAP)
    if (buf == 0u64) {
        timerHeapFree(heap)
        return 0u64
    }
    rawWriteU64(heap + TH_OFF_BUF, buf)
    rawWriteU64(heap + TH_OFF_CAP, TIMER_INIT_CAP)
    rawWriteU64(heap + TH_OFF_NUM, 0u64)
    memStU64(u64ToU64Ptr(heap + TH_OFF_DDL0), 0u64, MEMORY_ORDER_RELEASE)
    return heap
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func getOrCreateProcTimerHeap(proc: UInt64): UInt64 {
    var heap = memLdU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
    if (heap != 0u64) { return heap }
    let fresh = timerHeapCreate()
    if (fresh == 0u64) { return 0u64 }
    rawWriteU64(fresh + TH_OFF_PROC, proc)
    if (memCasU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), 0u64, fresh) == 0u64) {
        return fresh
    }
    // Lost race: free fresh and use winner
    timerBufferFree(rawReadU64(fresh + TH_OFF_BUF))
    timerHeapFree(fresh)
    return memLdU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerRemoved(node: UInt64): Unit {
    if (memLdU32(u64ToU32Ptr(node + TN_OFF_AUTO_REL), MEMORY_ORDER_ACQUIRE) == 1u32) {
        schedFree(node)
        let _ = memSubU64(unsafe { CPointer<UInt64>(inout g_timerActiveCount) }, 1u64)
    } else {
        memStU32(u64ToU32Ptr(node + TN_OFF_STATUS), TIMER_REMOVED, MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerWakeTime(heap: UInt64): UInt64 {
    // Read modified first. An adjuster clearing it has already published
    // the conservative minimum in DDL0.
    let adjusted = memLdU64(u64ToU64Ptr(heap + TH_OFF_ADJUST), MEMORY_ORDER_ACQUIRE)
    let top = memLdU64(u64ToU64Ptr(heap + TH_OFF_DDL0), MEMORY_ORDER_ACQUIRE)
    return if (top == 0u64 || (adjusted != 0u64 && adjusted < top)) { adjusted } else { top }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerNeedsCompaction(heap: UInt64): Bool {
    let zombies = memLdU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), MEMORY_ORDER_ACQUIRE)
    return zombies != 0u64 && zombies > memLdU64(u64ToU64Ptr(heap + TH_OFF_NUM), MEMORY_ORDER_ACQUIRE) / 4u64
}

// Under the heap lock, compact in a single pass and heapify bottom-up.
// Stop/reset can race this scan. Claim each modified node before reading
// its new deadline and leave concurrent publications in minWhenModified.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapAdjust(heap: UInt64): Unit {
    let modified = u64ToU64Ptr(heap + TH_OFF_ADJUST)
    while (true) {
        let minDdl = memLdU64(modified, MEMORY_ORDER_ACQUIRE)
        if (minDdl == 0u64) { break }
        let root = u64ToU64Ptr(heap + TH_OFF_DDL0)
        let top = memLdU64(root, MEMORY_ORDER_RELAXED)
        if (top == 0u64 || minDdl < top) { memStU64(root, minDdl, MEMORY_ORDER_RELEASE) }
        if (memCasU64(modified, minDdl, 0u64) == minDdl) { break }
    }
    let buf = rawReadU64(heap + TH_OFF_BUF)
    let n = rawReadU64(heap + TH_OFF_NUM)
    var i = 0u64
    var kept = 0u64
    while (i < n) {
        let slot = buf + i * TW_SIZE
        let node = rawReadU64(slot)
        i += 1u64
        let state = u64ToU32Ptr(node + TN_OFF_STATUS)
        let st = memLdU32(state, MEMORY_ORDER_ACQUIRE)
        if (st == TIMER_STOPPED && memCasU32(state, st, TIMER_REMOVING) == st) {
            let _ = memSubU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
            timerRemoved(node)
            continue
        }
        var ddl = rawReadU64(slot + TW_WHEN)
        if ((st == TIMER_MODIFIED_AHEAD || st == TIMER_MODIFIED_DELAYED) && memCasU32(state, st, TIMER_MOVING) == st) {
            ddl = rawReadU64(node + TN_OFF_NEW_DDL)
            rawWriteU64(node + TN_OFF_DEADLINE, ddl)
            memStU32(state, TIMER_WAITING, MEMORY_ORDER_RELEASE)
        }
        timerPair(buf + kept * TW_SIZE, node, ddl)
        kept += 1u64
    }
    memStU64(u64ToU64Ptr(heap + TH_OFF_NUM), kept, MEMORY_ORDER_RELEASE)
    var parent = (kept + 2u64) / TIMER_FORKS
    while (parent != 0u64) {
        parent -= 1u64
        timerSiftDown(heap, parent)
    }
    timerHeapUpdateDdl0(heap)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapTopAdjust(heap: UInt64): Unit {
    while (rawReadU64(heap + TH_OFF_NUM) > 0u64) {
        let buf = rawReadU64(heap + TH_OFF_BUF)
        let node = rawReadU64(buf)
        let state = u64ToU32Ptr(node + TN_OFF_STATUS)
        let st = memLdU32(state, MEMORY_ORDER_ACQUIRE)
        if (st == TIMER_STOPPED) {
            if (memCasU32(state, st, TIMER_REMOVING) != st) { continue }
            timerPop(heap)
            let _ = memSubU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
            timerRemoved(node)
        } else if (st == TIMER_MODIFIED_AHEAD || st == TIMER_MODIFIED_DELAYED) {
            if (memCasU32(state, st, TIMER_MOVING) != st) { continue }
            let ddl = rawReadU64(node + TN_OFF_NEW_DDL)
            rawWriteU64(node + TN_OFF_DEADLINE, ddl)
            rawWriteU64(buf + TW_WHEN, ddl)
            timerSiftDown(heap, 0u64)
            timerHeapUpdateDdl0(heap)
            memStU32(state, TIMER_WAITING, MEMORY_ORDER_RELEASE)
        } else { break }
    }
}

// =============================================================================
// 3. Public Timer API (`TimerNew`, `TimerStop`, `TimerTryStop`, `TimerReset`, `TimerRelease`)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerNew(dur: UInt64, period: UInt64, fnPtr: UInt64, args: UInt64): UInt64 {
    if (fnPtr == 0u64) { return 0u64 }
    var proc = curProcessor()
    if (proc == 0u64) {
        let defSch = g_schedManagerAbi.words[1]
        if (defSch == 0u64) { return 0u64 }
        proc = procAt(defSch, 0u64)
    }
    let heap = getOrCreateProcTimerHeap(proc)
    if (heap == 0u64) { return 0u64 }
    let node = schedCalloc(TN_SIZE)
    if (node == 0u64) { return 0u64 }
    let now = UInt64(schedMonotonicNanos())
    let ddl = timerCalcDeadline(now, dur)
    rawWriteU64(node + TN_OFF_DEADLINE, ddl)
    rawWriteU64(node + TN_OFF_PERIOD, period)
    rawWriteU64(node + TN_OFF_FUNC, fnPtr)
    rawWriteU64(node + TN_OFF_ARGS, args)
    rawWriteU64(node + TN_OFF_HEAP, heap)
    memStU32(u64ToU32Ptr(node + TN_OFF_STATUS), TIMER_WAITING, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(node + TN_OFF_AUTO_REL), 0u32, MEMORY_ORDER_RELEASE)

    spinLockAddr(heap + TH_OFF_LOCK)
    if (timerNeedsCompaction(heap)) { timerHeapAdjust(heap) }
    timerHeapTopAdjust(heap)
    let ok = timerHeapDoAdd(heap, node)
    let earliest = ok && rawReadU64(rawReadU64(heap + TH_OFF_BUF)) == node
    spinUnlockAddr(heap + TH_OFF_LOCK)
    if (!ok) {
        schedFree(node)
        return 0u64
    }
    let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_timerActiveCount) }, 1u64)
    if (earliest) { wakeTimerPoller(rawReadU64(proc + PROC_OFF_SCHEDULE), ddl) }
    return node
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerTryStop(handle: UInt64): Int32 {
    if (handle == 0u64) { return ERROR_TIMER_STOP_FAILED }
    let heap = rawReadU64(handle + TN_OFF_HEAP)
    let stPtr = u64ToU32Ptr(handle + TN_OFF_STATUS)
    while (true) {
        let st = memLdU32(stPtr, MEMORY_ORDER_ACQUIRE)
        if (st == TIMER_WAITING || st == TIMER_MODIFIED_DELAYED || st == TIMER_MODIFIED_AHEAD) {
            if (memCasU32(stPtr, st, TIMER_MODIFYING) == st) {
                let _ = memAddU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
                memStU32(stPtr, TIMER_STOPPED, MEMORY_ORDER_RELEASE)
                return 0i32
            }
        } else if (st == TIMER_RUNNING && rawReadU64(handle + TN_OFF_PERIOD) > 0u64) {
            // Periodic timer is still heaped for its next tick while the callback runs.
            // Transition RUNNING -> RUNNING_STOPPED so the callback tail marks it STOPPED
            // instead of re-arming WAITING (and self-stop from inside callback never deadlocks).
            if (memCasU32(stPtr, TIMER_RUNNING, TIMER_RUNNING_STOPPED) == TIMER_RUNNING) {
                return 0i32
            }
        } else if (st == TIMER_MODIFYING || st == TIMER_MOVING) {
            asmCpuPause()
        } else {
            // one-shot TIMER_RUNNING / TIMER_RUNNING_STOPPED / TIMER_STOPPED / TIMER_REMOVING / TIMER_REMOVED
            return ERROR_TIMER_STOP_FAILED
        }
    }
    return ERROR_TIMER_STOP_FAILED
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerStop(handle: UInt64): Int32 {
    return schedLiveTimerTryStop(handle)
}

// Each fd direction is serialized through its operation lock. Drain the
// callback before dropping that lock and the entry reference. A stopped
// node can stay heaped across operations without a free or a heap lock.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedDrainDeadline(handle: UInt64): Unit {
    if (schedLiveTimerTryStop(handle) != 0i32) {
        while (true) {
            let st = memLdU32(u64ToU32Ptr(handle + TN_OFF_STATUS), MEMORY_ORDER_ACQUIRE)
            if (st != TIMER_RUNNING && st != TIMER_RUNNING_STOPPED) { break }
            asmCpuPause()
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedArmDeadline(node: UInt64, dur: UInt64, fnPtr: UInt64, args: UInt64): Bool {
    return schedArmDeadlineAt(node, timerCalcDeadline(UInt64(schedMonotonicNanos()), dur), fnPtr, args)
}

// Absolute CLOCK_MONOTONIC time. Retries and timer removal races must
// not restart the socket's original budget.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedArmDeadlineAt(node: UInt64, ddl: UInt64, fnPtr: UInt64, args: UInt64): Bool {
    let state = u64ToU32Ptr(node + TN_OFF_STATUS)
    while (true) {
        let st = memLdU32(state, MEMORY_ORDER_ACQUIRE)
        if (st == TIMER_STOPPED) {
            if (timerResetAt(node, ddl, 0u64, fnPtr, args) == 0i32) { return true }
            continue
        }
        if (st == TIMER_REMOVING) { asmCpuPause(); continue }
        if (st != TIMER_NO_STATUS && st != TIMER_REMOVED) { return false }
        let proc = curProcessor()
        if (proc == 0u64) { return false }
        let heap = getOrCreateProcTimerHeap(proc)
        if (heap == 0u64) { return false }
        rawWriteU64(node + TN_OFF_HEAP, heap)
        memStU32(u64ToU32Ptr(node + TN_OFF_AUTO_REL), TN_EMBEDDED, MEMORY_ORDER_RELEASE)
        memStU32(state, TIMER_REMOVED, MEMORY_ORDER_RELEASE)
        return timerResetAt(node, ddl, 0u64, fnPtr, args) == 0i32
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerReset(handle: UInt64, dur: UInt64, period: UInt64, fnPtr: UInt64, args: UInt64): Int32 {
    return timerResetAt(handle, timerCalcDeadline(UInt64(schedMonotonicNanos()), dur), period, fnPtr, args)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerResetAt(handle: UInt64, deadline: UInt64, period: UInt64, fnPtr: UInt64, args: UInt64): Int32 {
    // Zero means "no timer" in both the heap minimum and the adjustment hint.
    // Publish the earliest representable tick for an already due zero deadline.
    let ddl = if (deadline == 0u64) { 1u64 } else { deadline }
    if (handle == 0u64) { return ERROR_TIMER_STOP_FAILED }
    let heap = rawReadU64(handle + TN_OFF_HEAP)
    let state = u64ToU32Ptr(handle + TN_OFF_STATUS)
    var st = TIMER_NO_STATUS
    while (true) {
        st = memLdU32(state, MEMORY_ORDER_ACQUIRE)
        if (st == TIMER_WAITING || st == TIMER_STOPPED || st == TIMER_REMOVED ||
            st == TIMER_MODIFIED_DELAYED || st == TIMER_MODIFIED_AHEAD) {
            if (memCasU32(state, st, TIMER_MODIFYING) == st) { break }
        } else if (st == TIMER_MODIFYING || st == TIMER_MOVING || st == TIMER_REMOVING) {
            asmCpuPause()
        } else {
            return ERROR_TIMER_STOP_FAILED
        }
    }
    let sch = rawReadU64(rawReadU64(heap + TH_OFF_PROC) + PROC_OFF_SCHEDULE)
    rawWriteU64(handle + TN_OFF_PERIOD, period)
    if (fnPtr != 0u64) {
        rawWriteU64(handle + TN_OFF_FUNC, fnPtr)
        rawWriteU64(handle + TN_OFF_ARGS, args)
    }
    if (st == TIMER_REMOVED) {
        rawWriteU64(handle + TN_OFF_DEADLINE, ddl)
        spinLockAddr(heap + TH_OFF_LOCK)
        if (!timerHeapDoAdd(heap, handle)) {
            memStU32(state, TIMER_REMOVED, MEMORY_ORDER_RELEASE)
            spinUnlockAddr(heap + TH_OFF_LOCK)
            return ERROR_TIMER_STOP_FAILED
        }
        let first = rawReadU64(rawReadU64(heap + TH_OFF_BUF)) == handle
        memStU32(state, TIMER_WAITING, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(heap + TH_OFF_LOCK)
        if (first) { wakeTimerPoller(sch, ddl) }
    } else {
        if (st == TIMER_STOPPED) { let _ = memSubU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64) }
        let ahead = ddl < rawReadU64(handle + TN_OFF_DEADLINE)
        rawWriteU64(handle + TN_OFF_NEW_DDL, ddl)
        memStU32(state, if (ahead) { TIMER_MODIFIED_AHEAD } else { TIMER_MODIFIED_DELAYED }, MEMORY_ORDER_RELEASE)
        if (ahead) {
            // Dekker StoreLoad barrier: order state publication before reading
            // TH_OFF_ADJUST so timerHeapAdjust cannot clear TH_OFF_ADJUST and
            // miss TIMER_MODIFIED_AHEAD while we observe the pre-clear value.
            atomicFence(MEMORY_ORDER_SEQ_CST)
            let modified = u64ToU64Ptr(heap + TH_OFF_ADJUST)
            while (true) {
                let old = memLdU64(modified, MEMORY_ORDER_ACQUIRE)
                if (old != 0u64 && old <= ddl) { break }
                if (memCasU64(modified, old, ddl) == old) {
                    wakeTimerPoller(sch, ddl)
                    break
                }
            }
        }
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerRelease(handle: UInt64): Int32 {
    if (handle == 0u64) { return 0i32 }
    let stPtr = u64ToU32Ptr(handle + TN_OFF_STATUS)
    let relPtr = u64ToU32Ptr(handle + TN_OFF_AUTO_REL)
    // Serialize release with the heap dropping its reference. Neither
    // side may inspect a node after the other side has freed it.
    let heap = rawReadU64(handle + TN_OFF_HEAP)
    spinLockAddr(heap + TH_OFF_LOCK)
    memStU32(relPtr, 1u32, MEMORY_ORDER_RELEASE)
    let st = memLdU32(stPtr, MEMORY_ORDER_ACQUIRE)
    if (st == TIMER_REMOVED) {
        if (memCasU32(stPtr, TIMER_REMOVED, TIMER_NO_STATUS) == TIMER_REMOVED) {
            schedFree(handle)
            let _ = memSubU64(unsafe { CPointer<UInt64>(inout g_timerActiveCount) }, 1u64)
        }
    }
    spinUnlockAddr(heap + TH_OFF_LOCK)
    return 0i32
}

// =============================================================================
// 4. Processor & Schmon Timer Triggering & Inspection
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerTriggerProc(proc: UInt64, nowOutPtr: UInt64): Unit {
    let heap = memLdU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
    if (heap == 0u64) { return }
    let ddl0 = timerWakeTime(heap)
    if (ddl0 == 0u64) { return }
    var now = if (nowOutPtr != 0u64) { rawReadU64(nowOutPtr) } else { 0u64 }
    if (now == 0u64) {
        now = UInt64(schedMonotonicNanos())
        if (nowOutPtr != 0u64) { rawWriteU64(nowOutPtr, now) }
    }
    let force = timerNeedsCompaction(heap) && curProcessor() == proc
    if (ddl0 > now && !force) {
        return
    }
    if (!spinTryLockAddr(heap + TH_OFF_LOCK)) { return }
    let adjusted = memLdU64(u64ToU64Ptr(heap + TH_OFF_ADJUST), MEMORY_ORDER_ACQUIRE)
    if (adjusted != 0u64 && adjusted <= now) { timerHeapAdjust(heap) }
    while (true) {
        timerHeapTopAdjust(heap)
        if (rawReadU64(heap + TH_OFF_NUM) == 0u64) { break }
        let buf = rawReadU64(heap + TH_OFF_BUF)
        let node = rawReadU64(buf)
        let ddl = rawReadU64(node + TN_OFF_DEADLINE)
        if (ddl > now) { break }
        let stPtr = u64ToU32Ptr(node + TN_OFF_STATUS)
        let st = memLdU32(stPtr, MEMORY_ORDER_ACQUIRE)
        if (st != TIMER_WAITING) {
            if (st == TIMER_STOPPED || st == TIMER_MODIFIED_AHEAD || st == TIMER_MODIFIED_DELAYED) {
                continue
            }
            if (st == TIMER_MODIFYING || st == TIMER_MOVING) {
                asmCpuPause()
                continue
            }
            break
        }
        if (memCasU32(stPtr, TIMER_WAITING, TIMER_RUNNING) != TIMER_WAITING) {
            continue
        }
        let period = rawReadU64(node + TN_OFF_PERIOD)
        let fnPtr = rawReadU64(node + TN_OFF_FUNC)
        let args = rawReadU64(node + TN_OFF_ARGS)
        if (period > 0u64) {
            let next = timerCalcDeadline(ddl, period)
            // Pop before unlocking so a running periodic timer never head-of-line blocks
            // other due timers in the same heap; re-insert under TH_OFF_LOCK on return.
            timerPop(heap)
            spinUnlockAddr(heap + TH_OFF_LOCK)
            let _ = asmCallFn3(fnPtr, args, 0u64, 0u64)
            spinLockAddr(heap + TH_OFF_LOCK)
            if (memLdU32(stPtr, MEMORY_ORDER_ACQUIRE) == TIMER_RUNNING) {
                rawWriteU64(node + TN_OFF_DEADLINE, next)
                if (timerHeapDoAdd(heap, node)) {
                    if (memCasU32(stPtr, TIMER_RUNNING, TIMER_WAITING) != TIMER_RUNNING) {
                        // Stopped concurrently while we re-added it (TIMER_RUNNING_STOPPED).
                        let _ = memAddU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
                        memStU32(stPtr, TIMER_STOPPED, MEMORY_ORDER_RELEASE)
                    }
                } else {
                    timerRemoved(node)
                }
            } else {
                // Stopped during periodic callback (TIMER_RUNNING_STOPPED): already popped.
                timerRemoved(node)
            }
        } else {
            timerPop(heap)
            spinUnlockAddr(heap + TH_OFF_LOCK)
            let _ = asmCallFn3(fnPtr, args, 0u64, 0u64)
            spinLockAddr(heap + TH_OFF_LOCK)
            timerRemoved(node)
        }
    }
    if (force && timerNeedsCompaction(heap)) { timerHeapAdjust(heap) }
    spinUnlockAddr(heap + TH_OFF_LOCK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerCheckReadyProc(proc: UInt64, now: UInt64): Bool {
    let heap = memLdU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
    if (heap == 0u64) { return false }
    let ddl0 = timerWakeTime(heap)
    if (ddl0 == 0u64) { return false }
    return ddl0 <= now
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerAnyReadyInSchedule(sch: UInt64): Bool {
    // Scan masked heaps first. Read the clock once, only for a live
    // deadline. pollIdle re-scans and samples afresh after claiming the poll.
    let earliest = timerEarliest(sch)
    return earliest != 0u64 && earliest <= UInt64(schedMonotonicNanos())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerAnyExistenceInSchedule(sch: UInt64): Bool {
    var i = 0u64
    while (i < UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))) {
        if (memLdU32(maskWord(sch, i, TIMER_MASK), MEMORY_ORDER_ACQUIRE) != 0u32) { return true }
        i += 32u64
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerSchmonCheckProc(proc: UInt64, now: UInt64): Unit {
    if (!timerCheckReadyProc(proc, now)) { return }
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        var nowLocal = now
        timerTriggerProc(proc, UInt64(unsafe { CPointer<UInt8>(inout nowLocal).toUIntNative() }))
        return
    }
    // Wake processor (or run expired timers directly if all processors busy)
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE) > 0u32) {
        let _ = schedLiveProcessorWake(sch, proc)
    } else {
        var nowLocal = now
        timerTriggerProc(proc, UInt64(unsafe { CPointer<UInt8>(inout nowLocal).toUIntNative() }))
    }
}

// =============================================================================
// 5. `TimerSleep` (Cooperative M:N CJThread Sleep)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSleepReady(cjt: UInt64): UInt64 {
    let _ = schedLiveCJThreadReady(cjt)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSleepPark(durPtr: UInt64, cjt: UInt64): UInt64 {
    let dur = rawReadU64(durPtr)
    let readyFn: CFunc<(UInt64) -> UInt64> = schedTrampSleepReady
    let t = schedLiveTimerNew(dur, 0u64, UInt64(CPointer<Unit>(readyFn).toUIntNative()), cjt)
    if (t == 0u64) {
        return 0xFFFF_FFFF_FFFF_FFFFu64
    }
    let _ = schedLiveTimerRelease(t)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerSleep(durationNs: Int64): Int32 {
    if (durationNs <= 0) {
        return schedLiveResched()
    }
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) {
        schedSleepNanos(durationNs)
        return 0i32
    }
    var dur: UInt64 = UInt64(durationNs)
    let parkFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampSleepPark
    return schedLiveCJThreadPark(
        UInt64(CPointer<Unit>(parkFn).toUIntNative()),
        0u32,
        UInt64(unsafe { CPointer<UInt8>(inout dur).toUIntNative() })
    )
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerEarliest(sch: UInt64): UInt64 {
    var earliest = 0u64
    var i = 0u64
    while (i < UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))) {
        if (!maskHas(sch, i, TIMER_MASK)) { i += 1u64; continue }
        let heap = memLdU64(u64ToU64Ptr(procAt(sch, i) + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
        if (heap != 0u64) {
            let deadline = timerWakeTime(heap)
            if (deadline != 0u64 && (earliest == 0u64 || deadline < earliest)) { earliest = deadline }
        }
        i += 1u64
    }
    return earliest
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerDelayMs(earliest: UInt64): Int32 {
    if (earliest == 0u64) { return -1i32 }
    let now = UInt64(schedMonotonicNanos())
    if (earliest <= now) { return 0i32 }
    let ms = (earliest - now - 1u64) / 1000000u64 + 1u64
    return if (ms > 2147483647u64) { 2147483647i32 } else { Int32(ms) }
}
