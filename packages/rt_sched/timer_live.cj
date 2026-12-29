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
    atomicExchangeU64 as memXchgU64,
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

const ERROR_TIMER_STOP_FAILED: Int32 = -1i32

// TimerNode (72B):
const TN_OFF_DEADLINE: UInt64 = 0u64
const TN_OFF_NEW_DDL: UInt64 = 8u64
const TN_OFF_PERIOD: UInt64 = 16u64
const TN_OFF_FUNC: UInt64 = 24u64
const TN_OFF_ARGS: UInt64 = 32u64
const TN_OFF_HEAP: UInt64 = 40u64
const TN_OFF_STATUS: UInt64 = 48u64      // UInt32 atomic
const TN_OFF_AUTO_REL: UInt64 = 52u64    // UInt32 atomic (1 = caller released)
const TN_SIZE: UInt64 = 64u64

// TimerHeap (64B):
const TH_OFF_LOCK: UInt64 = 0u64         // UInt32 spinlock
const TH_OFF_BUF: UInt64 = 8u64          // TimerNode**
const TH_OFF_NUM: UInt64 = 16u64         // UInt64
const TH_OFF_CAP: UInt64 = 24u64         // UInt64
const TH_OFF_DDL0: UInt64 = 32u64        // UInt64 atomic (earliest deadline or 0)
const TH_OFF_STOPPED: UInt64 = 40u64     // UInt64 atomic
const TH_OFF_ADJUST: UInt64 = 48u64      // UInt64 atomic
const TH_OFF_SCHEDULE = 56u64
const TH_SIZE: UInt64 = 64u64

public var g_timerActiveCount: UInt64 = 0u64

// =============================================================================
// 2. 4-Ary Min-Heap Operations
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func timerCalcDeadline(now: UInt64, dur: UInt64): UInt64 {
    let ddl = now + dur
    return if (ddl < now) { 0xFFFF_FFFF_FFFF_FFFFu64 } else { ddl }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapUpdateDdl0(heap: UInt64): Unit {
    let n = rawReadU64(heap + TH_OFF_NUM)
    if (n == 0u64) {
        memStU64(u64ToU64Ptr(heap + TH_OFF_DDL0), 0u64, MEMORY_ORDER_RELEASE)
    } else {
        let buf = rawReadU64(heap + TH_OFF_BUF)
        let t0 = rawReadU64(buf)
        memStU64(u64ToU64Ptr(heap + TH_OFF_DDL0), rawReadU64(t0 + TN_OFF_DEADLINE), MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerSiftUp(heap: UInt64, idxInit: UInt64): Unit {
    let buf = rawReadU64(heap + TH_OFF_BUF)
    var idx = idxInit
    let node = rawReadU64(buf + idx * 8u64)
    let ddl = rawReadU64(node + TN_OFF_DEADLINE)
    while (idx > 0u64) {
        let parent = (idx - 1u64) / TIMER_FORKS
        let pNode = rawReadU64(buf + parent * 8u64)
        if (ddl >= rawReadU64(pNode + TN_OFF_DEADLINE)) {
            break
        }
        rawWriteU64(buf + idx * 8u64, pNode)
        idx = parent
    }
    rawWriteU64(buf + idx * 8u64, node)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerSiftDown(heap: UInt64, idxInit: UInt64): Unit {
    let buf = rawReadU64(heap + TH_OFF_BUF)
    let len = rawReadU64(heap + TH_OFF_NUM)
    var idx = idxInit
    let node = rawReadU64(buf + idx * 8u64)
    let ddl = rawReadU64(node + TN_OFF_DEADLINE)
    while (true) {
        var minDdl: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64
        var minIdx: UInt64 = 0u64
        var hasChild = false
        var c: UInt64 = 1u64
        while (c <= TIMER_FORKS) {
            let child = idx * TIMER_FORKS + c
            if (child >= len) { break }
            hasChild = true
            let cNode = rawReadU64(buf + child * 8u64)
            let cDdl = rawReadU64(cNode + TN_OFF_DEADLINE)
            if (cDdl < minDdl) {
                minDdl = cDdl
                minIdx = child
            }
            c = c + 1u64
        }
        if (!hasChild || minDdl >= ddl) {
            break
        }
        rawWriteU64(buf + idx * 8u64, rawReadU64(buf + minIdx * 8u64))
        idx = minIdx
    }
    rawWriteU64(buf + idx * 8u64, node)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapDoAdd(heap: UInt64, node: UInt64): Bool {
    let n = rawReadU64(heap + TH_OFF_NUM)
    let cap = rawReadU64(heap + TH_OFF_CAP)
    var buf = rawReadU64(heap + TH_OFF_BUF)
    if (n == cap) {
        let newCap = cap * 2u64
        let newBuf = schedCalloc(newCap * 8u64)
        if (newBuf == 0u64) { return false }
        rawMemCopy(newBuf, buf, n * 8u64)
        schedFree(buf)
        rawWriteU64(heap + TH_OFF_BUF, newBuf)
        rawWriteU64(heap + TH_OFF_CAP, newCap)
        buf = newBuf
    }
    rawWriteU64(buf + n * 8u64, node)
    rawWriteU64(heap + TH_OFF_NUM, n + 1u64)
    timerSiftUp(heap, n)
    timerHeapUpdateDdl0(heap)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapRemoveAt(heap: UInt64, idx: UInt64): Unit {
    let n = rawReadU64(heap + TH_OFF_NUM)
    if (n == 0u64 || idx >= n) { return }
    let buf = rawReadU64(heap + TH_OFF_BUF)
    let last = n - 1u64
    rawWriteU64(heap + TH_OFF_NUM, last)
    if (idx != last) {
        rawWriteU64(buf + idx * 8u64, rawReadU64(buf + last * 8u64))
        if (idx > 0u64) {
            timerSiftUp(heap, idx)
        }
        timerSiftDown(heap, idx)
    }
    if (idx == 0u64) {
        timerHeapUpdateDdl0(heap)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapCreate(): UInt64 {
    let heap = schedCalloc(TH_SIZE)
    if (heap == 0u64) { return 0u64 }
    let buf = schedCalloc(TIMER_INIT_CAP * 8u64)
    if (buf == 0u64) {
        schedFree(heap)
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
    rawWriteU64(fresh + TH_OFF_SCHEDULE, rawReadU64(proc + PROC_OFF_SCHEDULE))
    if (memCasU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), 0u64, fresh) == 0u64) {
        return fresh
    }
    // Lost race: free fresh and use winner
    schedFree(rawReadU64(fresh + TH_OFF_BUF))
    schedFree(fresh)
    return memLdU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerHeapTopAdjust(heap: UInt64): Unit {
    while (rawReadU64(heap + TH_OFF_NUM) > 0u64) {
        let buf = rawReadU64(heap + TH_OFF_BUF)
        let node = rawReadU64(buf)
        let stPtr = u64ToU32Ptr(node + TN_OFF_STATUS)
        let st = memLdU32(stPtr, MEMORY_ORDER_ACQUIRE)
        if (st == TIMER_STOPPED) {
            if (memCasU32(stPtr, TIMER_STOPPED, TIMER_REMOVING) != TIMER_STOPPED) { continue }
            timerHeapRemoveAt(heap, 0u64)
            let _ = memSubU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
            if (memLdU32(u64ToU32Ptr(node + TN_OFF_AUTO_REL), MEMORY_ORDER_ACQUIRE) != 0u32) {
                schedFree(node)
                let _ = memSubU64(unsafe { CPointer<UInt64>(inout g_timerActiveCount) }, 1u64)
            } else {
                memStU32(stPtr, TIMER_REMOVED, MEMORY_ORDER_RELEASE)
            }
        } else if (st == TIMER_MODIFIED_AHEAD || st == TIMER_MODIFIED_DELAYED) {
            if (memCasU32(stPtr, st, TIMER_MOVING) != st) { continue }
            rawWriteU64(node + TN_OFF_DEADLINE, rawReadU64(node + TN_OFF_NEW_DDL))
            timerHeapRemoveAt(heap, 0u64)
            let _ = timerHeapDoAdd(heap, node)
            if (st == TIMER_MODIFIED_AHEAD) {
                let _ = memSubU64(u64ToU64Ptr(heap + TH_OFF_ADJUST), 1u64)
            }
            memStU32(stPtr, TIMER_WAITING, MEMORY_ORDER_RELEASE)
        } else {
            return
        }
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
    rawWriteU64(node + TN_OFF_DEADLINE, timerCalcDeadline(now, dur))
    rawWriteU64(node + TN_OFF_PERIOD, period)
    rawWriteU64(node + TN_OFF_FUNC, fnPtr)
    rawWriteU64(node + TN_OFF_ARGS, args)
    rawWriteU64(node + TN_OFF_HEAP, heap)
    memStU32(u64ToU32Ptr(node + TN_OFF_STATUS), TIMER_WAITING, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(node + TN_OFF_AUTO_REL), 0u32, MEMORY_ORDER_RELEASE)

    spinLockAddr(heap + TH_OFF_LOCK)
    timerHeapTopAdjust(heap)
    let ok = timerHeapDoAdd(heap, node)
    let earliest = ok && rawReadU64(rawReadU64(heap + TH_OFF_BUF)) == node
    spinUnlockAddr(heap + TH_OFF_LOCK)
    if (!ok) {
        schedFree(node)
        return 0u64
    }
    let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_timerActiveCount) }, 1u64)
    if (earliest) { schedLiveNetpollBreak(rawReadU64(proc + PROC_OFF_SCHEDULE)) }
    return node
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerTryStop(handle: UInt64): Int32 {
    if (handle == 0u64) { return ERROR_TIMER_STOP_FAILED }
    let heap = rawReadU64(handle + TN_OFF_HEAP)
    let stPtr = u64ToU32Ptr(handle + TN_OFF_STATUS)
    while (true) {
        let st = memLdU32(stPtr, MEMORY_ORDER_ACQUIRE)
        if (st == TIMER_WAITING) {
            if (memCasU32(stPtr, TIMER_WAITING, TIMER_STOPPED) == TIMER_WAITING) {
                let _ = memAddU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
                return 0i32
            }
        } else if (st == TIMER_MODIFIED_DELAYED) {
            if (memCasU32(stPtr, TIMER_MODIFIED_DELAYED, TIMER_STOPPED) == TIMER_MODIFIED_DELAYED) {
                let _ = memAddU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
                return 0i32
            }
        } else if (st == TIMER_MODIFIED_AHEAD) {
            if (memCasU32(stPtr, TIMER_MODIFIED_AHEAD, TIMER_MODIFYING) == TIMER_MODIFIED_AHEAD) {
                let _ = memSubU64(u64ToU64Ptr(heap + TH_OFF_ADJUST), 1u64)
                memStU32(stPtr, TIMER_STOPPED, MEMORY_ORDER_RELEASE)
                let _ = memAddU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
                return 0i32
            }
        } else if (st == TIMER_MODIFYING || st == TIMER_MOVING) {
            asmCpuPause()
        } else {
            // TIMER_RUNNING / TIMER_STOPPED / TIMER_REMOVING / TIMER_REMOVED
            return ERROR_TIMER_STOP_FAILED
        }
    }
    return ERROR_TIMER_STOP_FAILED
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerStop(handle: UInt64): Int32 {
    return schedLiveTimerTryStop(handle)
}

// Schdfd owns its one-shot timer until release. Wait for an in-flight
// callback before recycling the fd or starting another operation.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedDrainDeadline(handle: UInt64): Unit {
    if (schedLiveTimerTryStop(handle) != 0i32) {
        while (memLdU32(u64ToU32Ptr(handle + TN_OFF_STATUS), MEMORY_ORDER_ACQUIRE) == TIMER_RUNNING) {
            asmCpuPause()
        }
    }
    let _ = schedLiveTimerRelease(handle)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTimerReset(handle: UInt64, dur: UInt64, period: UInt64, fnPtr: UInt64, args: UInt64): Int32 {
    if (handle == 0u64) { return ERROR_TIMER_STOP_FAILED }
    let heap = rawReadU64(handle + TN_OFF_HEAP)
    let stPtr = u64ToU32Ptr(handle + TN_OFF_STATUS)
    let now = UInt64(schedMonotonicNanos())
    let newDdl = timerCalcDeadline(now, dur)
    // A reset may promote a non-root timer ahead of the deadline used
    // by epoll. Publish the new minimum before waking the poller.
    spinLockAddr(heap + TH_OFF_LOCK)
    let st = memLdU32(stPtr, MEMORY_ORDER_ACQUIRE)
    if ((st != TIMER_WAITING && st != TIMER_STOPPED && st != TIMER_REMOVED) ||
        memCasU32(stPtr, st, TIMER_MODIFYING) != st) {
        spinUnlockAddr(heap + TH_OFF_LOCK)
        return ERROR_TIMER_STOP_FAILED
    }
    if (st == TIMER_STOPPED) {
        let _ = memSubU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), 1u64)
    }
    let oldDdl = rawReadU64(handle + TN_OFF_DEADLINE)
    rawWriteU64(handle + TN_OFF_DEADLINE, newDdl)
    rawWriteU64(handle + TN_OFF_PERIOD, period)
    if (fnPtr != 0u64) {
        rawWriteU64(handle + TN_OFF_FUNC, fnPtr)
        rawWriteU64(handle + TN_OFF_ARGS, args)
    }
    if (st == TIMER_REMOVED) {
        if (!timerHeapDoAdd(heap, handle)) {
            memStU32(stPtr, TIMER_REMOVED, MEMORY_ORDER_RELEASE)
            spinUnlockAddr(heap + TH_OFF_LOCK)
            return ERROR_TIMER_STOP_FAILED
        }
    } else {
        let buf = rawReadU64(heap + TH_OFF_BUF)
        var idx = 0u64
        while (idx < rawReadU64(heap + TH_OFF_NUM) && rawReadU64(buf + idx * 8u64) != handle) {
            idx += 1u64
        }
        if (idx < rawReadU64(heap + TH_OFF_NUM)) {
            if (newDdl < oldDdl) { timerSiftUp(heap, idx) } else { timerSiftDown(heap, idx) }
            timerHeapUpdateDdl0(heap)
        }
    }
    memStU32(stPtr, TIMER_WAITING, MEMORY_ORDER_RELEASE)
    let earliest = rawReadU64(rawReadU64(heap + TH_OFF_BUF)) == handle
    spinUnlockAddr(heap + TH_OFF_LOCK)
    if (earliest) { schedLiveNetpollBreak(rawReadU64(heap + TH_OFF_SCHEDULE)) }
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
    let ddl0 = memLdU64(u64ToU64Ptr(heap + TH_OFF_DDL0), MEMORY_ORDER_ACQUIRE)
    let adj = memLdU64(u64ToU64Ptr(heap + TH_OFF_ADJUST), MEMORY_ORDER_ACQUIRE)
    let stp = memLdU64(u64ToU64Ptr(heap + TH_OFF_STOPPED), MEMORY_ORDER_ACQUIRE)
    if (ddl0 == 0u64 && adj == 0u64 && stp == 0u64) { return }
    var now = if (nowOutPtr != 0u64) { rawReadU64(nowOutPtr) } else { 0u64 }
    if (now == 0u64) {
        now = UInt64(schedMonotonicNanos())
        if (nowOutPtr != 0u64) { rawWriteU64(nowOutPtr, now) }
    }
    if (ddl0 > now && adj == 0u64 && stp < 16u64) {
        return
    }
    if (!spinTryLockAddr(heap + TH_OFF_LOCK)) { return }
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
            break
        }
        if (memCasU32(stPtr, TIMER_WAITING, TIMER_RUNNING) != TIMER_WAITING) {
            continue
        }
        let period = rawReadU64(node + TN_OFF_PERIOD)
        let fnPtr = rawReadU64(node + TN_OFF_FUNC)
        let args = rawReadU64(node + TN_OFF_ARGS)
        if (period > 0u64) {
            rawWriteU64(node + TN_OFF_DEADLINE, timerCalcDeadline(ddl, period))
            timerSiftDown(heap, 0u64)
            timerHeapUpdateDdl0(heap)
            spinUnlockAddr(heap + TH_OFF_LOCK)
            let _ = asmCallFn3(fnPtr, args, 0u64, 0u64)
            let _ = memCasU32(stPtr, TIMER_RUNNING, TIMER_WAITING)
            spinLockAddr(heap + TH_OFF_LOCK)
        } else {
            timerHeapRemoveAt(heap, 0u64)
            spinUnlockAddr(heap + TH_OFF_LOCK)
            let _ = asmCallFn3(fnPtr, args, 0u64, 0u64)
            spinLockAddr(heap + TH_OFF_LOCK)
            if (memLdU32(u64ToU32Ptr(node + TN_OFF_AUTO_REL), MEMORY_ORDER_ACQUIRE) != 0u32) {
                schedFree(node)
                let _ = memSubU64(unsafe { CPointer<UInt64>(inout g_timerActiveCount) }, 1u64)
            } else {
                memStU32(stPtr, TIMER_REMOVED, MEMORY_ORDER_RELEASE)
            }
        }
    }
    spinUnlockAddr(heap + TH_OFF_LOCK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerCheckReadyProc(proc: UInt64): Bool {
    let heap = memLdU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
    if (heap == 0u64) { return false }
    let ddl0 = memLdU64(u64ToU64Ptr(heap + TH_OFF_DDL0), MEMORY_ORDER_ACQUIRE)
    if (ddl0 == 0u64) { return false }
    return ddl0 <= UInt64(schedMonotonicNanos())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerAnyReadyInSchedule(sch: UInt64): Bool {
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        if (timerCheckReadyProc(procAt(sch, i))) { return true }
        i = i + 1u64
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerAnyExistenceInSchedule(sch: UInt64): Bool {
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        let heap = memLdU64(u64ToU64Ptr(procAt(sch, i) + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
        if (heap != 0u64 && memLdU64(u64ToU64Ptr(heap + TH_OFF_DDL0), MEMORY_ORDER_ACQUIRE) != 0u64) {
            return true
        }
        i = i + 1u64
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerSchmonCheckProc(proc: UInt64, now: UInt64): Unit {
    let heap = memLdU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
    if (heap == 0u64) { return }
    let ddl0 = memLdU64(u64ToU64Ptr(heap + TH_OFF_DDL0), MEMORY_ORDER_ACQUIRE)
    if (ddl0 == 0u64 || ddl0 > now) { return }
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

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timerExitProc(proc: UInt64): Unit {
    let heap = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), 0u64)
    if (heap == 0u64) { return }
    let buf = rawReadU64(heap + TH_OFF_BUF)
    if (buf != 0u64) { schedFree(buf) }
    schedFree(heap)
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
func timerNextMs(sch: UInt64): Int32 {
    var earliest = 0u64
    var i = 0u64
    while (i < UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))) {
        let heap = memLdU64(u64ToU64Ptr(procAt(sch, i) + PROC_OFF_PARRAY0), MEMORY_ORDER_ACQUIRE)
        if (heap != 0u64) {
            let deadline = memLdU64(u64ToU64Ptr(heap + TH_OFF_DDL0), MEMORY_ORDER_ACQUIRE)
            if (deadline != 0u64 && (earliest == 0u64 || deadline < earliest)) { earliest = deadline }
        }
        i += 1u64
    }
    if (earliest == 0u64) { return -1i32 }
    let now = UInt64(schedMonotonicNanos())
    if (earliest <= now) { return 0i32 }
    let ms = (earliest - now + 999999u64) / 1000000u64
    return if (ms > 2147483647u64) { 2147483647i32 } else { Int32(ms) }
}
