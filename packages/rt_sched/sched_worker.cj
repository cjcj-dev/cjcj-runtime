// Worker election, work search, retirement and runnable dispatch.

package rt_sched

import rt_asm.{cjTrap, asmCpuPause, asmCpuTicks}
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicFetchAddU32 as memAddU32,
    atomicFetchSubU32 as memSubU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicCasValU64 as memCasU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleHasAnyWork(sch: UInt64): Bool {
    if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_SEQ_CST) != 0u64) {
        return true
    }
    if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_SEQ_CST) != 0u64) {
        return true
    }
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        if (localWork(procAt(sch, i))) { return true }
        i = i + 1u64
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcessorWake(sch: UInt64, hintProc: UInt64): UInt64 {
    if (sch == 0u64) { return 0u64 }
    // StoreLoad after ALL destinations (including runnext and FIFO).
    // Pairs with dropSearch, tryRetire and idle carrier registration.
    atomicFence(MEMORY_ORDER_SEQ_CST)
    return wakeProcessors(sch, hintProc, 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeProcessors(sch: UInt64, _: UInt64, limit: UInt32): UInt64 {
    if (sch == 0u64) { return 0u64 }
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (st == SCHD_STATE_INIT || st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
        return 0u64
    }
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType != SCHD_TYPE_DEFAULT) {
        let thr0 = rawReadU64(sch + SCH_OFF_THREAD0)
        if (thr0 == 0u64 || thr0 == curThread()) { return 0u64 }
        while (memLdU32(u64ToU32Ptr(thr0 + THR_OFF_STATE), MEMORY_ORDER_ACQUIRE) == THR_STATE_PRE_SLEEP) {
            asmCpuPause()
        }
        if (memLdU32(u64ToU32Ptr(thr0 + THR_OFF_STATE), MEMORY_ORDER_ACQUIRE) == THR_STATE_SLEEP) {
            futexSemPost(thr0 + THR_OFF_SEM)
        }
        return 0u64
    }
    let result = elect(sch, 0u64)
    if (limit == BATCH_WAKE_LIMIT && (result == ELECT_STARTED || result == ELECT_COVERED)) { startBurst(sch) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func acceptSearchLocked(sch: UInt64): Unit {
    memStU32(u64ToU32Ptr(sch + SCH_NEED_SPINNING), 0u32, MEMORY_ORDER_RELEASE)
    let retry = u64ToU32Ptr(sch + SCH_RETRY)
    if (memLdU32(retry, MEMORY_ORDER_RELAXED) != 0u32) { memStU32(retry, 0u32, MEMORY_ORDER_RELEASE) }
}

// Single-searcher election backbone (0 -> 1 searcher).
// Intentionally does NOT gate on `effectiveWidth` (likewise `popLocked`/`procAlloc`):
// 1. Preserves zero single-wake latency regression and single-searcher liveness
//    (`NoLostWakeup` / `WorkServed` / `TimerServed`).
// 2. `schedLiveSyscallEnter` moves a P into `PROC_STATE_SYSCALL` without changing
//    `PROC_FREE_NUM`, and `schmonCheckProcPreempt` only retakes syscall-blocked Ps
//    when `PROC_FREE_NUM == 0`; refusing idle Ps in `elect`/`popLocked`/`procAlloc`
//    while `PROC_FREE_NUM > 0` could deadlock if `effectiveWidth` Ps enter syscalls.
// `SCH_WIDTH_LIMIT` (`effectiveWidth`) is enforced at concurrency fan-out and
// work-stealing amplification gates (`startBurst` and `searchCapacity`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func elect(sch: UInt64, receiver: UInt64): UInt32 {
    if (!scheduleLive(sch)) { return ELECT_STOP }
    let count = u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM)
    let need = u64ToU32Ptr(sch + SCH_NEED_SPINNING)
    if (memLdU32(count, MEMORY_ORDER_ACQUIRE) != 0u32 || memLdU32(need, MEMORY_ORDER_ACQUIRE) != 0u32) {
        return ELECT_COVERED
    }
    spinLockAddr(sch + SCH_IDLE_LOCK)
    if (!scheduleLive(sch)) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return ELECT_STOP
    }
    if (memLdU32(count, MEMORY_ORDER_ACQUIRE) != 0u32) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return ELECT_COVERED
    }
    let p = popLocked(sch)
    if (p == 0u64) {
        memStU32(need, 1u32, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return ELECT_NEED
    }
    if (memCasU32(count, 0u32, 1u32) != 0u32) { cjTrap() }
    acceptSearchLocked(sch)
    if (receiver == 0u64) { startLocked(sch) }
    else {
        installProcessor(receiver, p)
        rawWriteU32(receiver + THR_OFF_SEARCHING, 1u32)
    }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    wakeSchmon(sch)
    if (receiver != 0u64) { return ELECT_OWNED }
    return if (finishSearchWake(sch, p)) { ELECT_STARTED } else { ELECT_RETRY }
}

// Existing native entry points. Admission now covers both the P and
// the start, so a null P carries no credit to roll back.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func finishSearchWake(sch: UInt64, proc: UInt64): Bool {
    if (proc == 0u64) { return elect(sch, 0u64) == ELECT_STARTED }
    return threadAllocBindProcessor(proc, true)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadAllocBindProcessor(proc: UInt64, searching: Bool): Bool {
    return bindReserved(rawReadU64(proc + PROC_OFF_SCHEDULE), proc, if (searching) { BIND_SEARCH } else { BIND_DONATE })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func effectiveWidth(sch: UInt64): UInt64 {
    let total = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let lim = UInt64(memLdU32(u64ToU32Ptr(sch + SCH_WIDTH_LIMIT), MEMORY_ORDER_ACQUIRE))
    if (lim == 0u64 || lim > total) { return total }
    return lim
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWidthTarget(sch: UInt64): UInt32 {
    if (sch == 0u64) { return 0u32 }
    return UInt32(effectiveWidth(sch))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWidthRecommended(sch: UInt64): UInt32 {
    if (sch == 0u64) { return 0u32 }
    let rec = memLdU32(u64ToU32Ptr(sch + SCH_WIDTH_RECOMMENDED), MEMORY_ORDER_ACQUIRE)
    return if (rec == 0u32) { rawReadU32(sch + SCH_OFF_PROC_NUM) } else { rec }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func startBurst(sch: UInt64): Unit {
    let total = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let width = effectiveWidth(sch)
    var budget = BATCH_WAKE_LIMIT - 1u32
    while (budget != 0u32) {
        spinLockAddr(sch + SCH_IDLE_LOCK)
        let direct = rawReadU32(sch + SCH_DIRECT)
        let searching = memLdU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), MEMORY_ORDER_ACQUIRE)
        let free = memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE)
        let active = if (total > UInt64(free)) { total - UInt64(free) } else { 0u64 }
        if (!scheduleLive(sch) || memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32 ||
            searching == 0u32 || direct >= BATCH_WAKE_LIMIT - 1u32 || searching + direct >= BATCH_WAKE_LIMIT ||
            active >= width || 3u64 * UInt64(free) <= 2u64 * total ||
            memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) <= UInt64(direct) + 1u64) {
            spinUnlockAddr(sch + SCH_IDLE_LOCK)
            return
        }
        let proc = popLocked(sch)
        if (proc == 0u64) {
            spinUnlockAddr(sch + SCH_IDLE_LOCK)
            return
        }
        rawWriteU32(proc + PROC_DIRECT, 1u32)
        rawWriteU32(sch + SCH_DIRECT, direct + 1u32)
        startLocked(sch)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        wakeSchmon(sch)
        if (!bindReserved(sch, proc, BIND_BURST)) { return }
        budget--
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func searchCapacity(sch: UInt64): Bool {
    let total = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let width = effectiveWidth(sch)
    let spinning = memLdU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), MEMORY_ORDER_ACQUIRE)
    let free = memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE)
    let active = if (total > UInt64(free)) { total - UInt64(free) } else { 0u64 }
    let cap = if (active < width) { active } else { width }
    return width >= 2u64 && 2u64 * UInt64(spinning) < cap
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func takeSearchLocked(sch: UInt64, thr: UInt64): Unit {
    let _ = memAddU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), 1u32)
    rawWriteU32(thr + THR_OFF_SEARCHING, 1u32)
    acceptSearchLocked(sch)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func beginSearch(sch: UInt64, thr: UInt64): Bool {
    if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) { return true }
    if (!searchCapacity(sch)) { return false }
    spinLockAddr(sch + SCH_IDLE_LOCK)
    let ok = scheduleLive(sch) && searchCapacity(sch)
    if (ok) { takeSearchLocked(sch, thr) }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    return ok
}

// The retiring non-searcher consumes a missed election even for N=1.
// Otherwise publish idle capacity and drop our credit in one transaction.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func tryRetire(sch: UInt64, proc: UInt64, thr: UInt64): Bool {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    if (!scheduleLive(sch)) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return false
    }
    let spinning = rawReadU32(thr + THR_OFF_SEARCHING) != 0u32
    if (!spinning && memLdU32(u64ToU32Ptr(sch + SCH_NEED_SPINNING), MEMORY_ORDER_ACQUIRE) != 0u32) {
        takeSearchLocked(sch, thr)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return false
    }
    if (localWork(proc) || memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) != 0u64 ||
        memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_ACQUIRE) != 0u64) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return false
    }
    memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
    rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
    procFreeBack(sch, proc)
    if (spinning) {
        rawWriteU32(thr + THR_OFF_SEARCHING, 0u32)
        let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), 1u32)
    }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    atomicFence(MEMORY_ORDER_SEQ_CST)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func probeDemand(sch: UInt64): Bool {
    return scheduleHasAnyWork(sch) || timerAnyReadyInSchedule(sch) ||
        memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procStopWithLastCheck(oldProc: UInt64, thr: UInt64, buf: UInt64): UInt64 {
    let sch = rawReadU64(oldProc + PROC_OFF_SCHEDULE)
    if (!tryRetire(sch, oldProc, thr)) { return 0u64 }
    if (!scheduleLive(sch)) { procThreadExit() }
    if (probeDemand(sch)) {
        if (elect(sch, thr) == ELECT_OWNED) { return 0u64 }
    } else if (g_workerHook != 0u64) {
        let n = pollIdle(sch, buf)
        if (n >= 0i32) {
            let p = procAlloc(sch, 0u64)
            if (p != 0u64) {
                installProcessor(thr, p)
                if (n > 0i32) { return dispatchPollBatch(p, buf, n) }
                return 0u64
            }
            if (!scheduleLive(sch)) { procThreadExit() }
            if (n > 0i32) { injectRuns(buf, UInt64(n), 0u64) }
            else if (probeDemand(sch) && elect(sch, thr) == ELECT_OWNED) { return 0u64 }
        }
    }
    if (!scheduleLive(sch)) { procThreadExit() }
    threadStop(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dispatchPollBatch(proc: UInt64, buf: UInt64, n: Int32): UInt64 {
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    let tick = memLdU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), MEMORY_ORDER_RELAXED)
    let first = rawReadU64(buf)
    if (first == 0u64 || rawReadU64(first + CJT_OFF_SCHEDULE) != sch) {
        injectRuns(buf, UInt64(n), proc)
        return 0u64
    }
    if (tick % 61u64 == 0u64) {
        let global = procGlobalRead(sch, proc, false)
        if (global != 0u64) {
            injectRuns(buf, UInt64(n), proc)
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), tick + 1u64, MEMORY_ORDER_RELAXED)
            return global
        }
    }
    if (n > 1i32) { injectRuns(buf + 8u64, UInt64(n - 1i32), proc) }
    memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), tick + 1u64, MEMORY_ORDER_RELAXED)
    return first
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func workerRandom(thr: UInt64): UInt64 {
    var seed = rawReadU64(thr + THR_RAND)
    if (seed == 0u64) { seed = thr ^ asmCpuTicks() }
    seed = seed * 6364136223846793005u64 + 1442695040888963407u64
    rawWriteU64(thr + THR_RAND, seed)
    return seed >> 16u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func stealStride(seed: UInt64, n: UInt64): UInt64 {
    var stride = 1u64 + seed % (n - 1u64)
    while (stride > 1u64) {
        var x = n
        var y = stride
        while (y != 0u64) {
            let rem = x % y
            x = y
            y = rem
        }
        if (x == 1u64) { break }
        stride -= 1u64
    }
    return stride
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func nonDefaultWaitWithLastCheck(sch: UInt64): Unit {
    let thr = curThread()
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_PRE_SLEEP, MEMORY_ORDER_SEQ_CST)
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (scheduleHasAnyWork(sch) || st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
        memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
        return
    }
    if (rawReadU32(sch + SCH_OFF_NOWAIT_FLAG) != 0u32) {
        memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
        unsafe { CJThreadContextSet(u64ToUnitPtr(thr + THR_OFF_CONTEXT)) }
    }
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_SLEEP, MEMORY_ORDER_SEQ_CST)
    futexSemWait(thr + THR_OFF_SEM)
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func nextRunnable(procArg: UInt64): UInt64 {
    var proc = procArg
    var sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    while (true) {
        let thr = curThread()
        let buf = thr + THR_POLL_READY
        proc = rawReadU64(thr + THR_OFF_PROCESSOR)
        sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
        let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
            procThreadExit()
        }
        let _ = workerIO(thr, WORKER_IO_POLL)
        // Check local timers
        var now: UInt64 = 0u64
        timerTriggerProc(proc, UInt64(unsafe { CPointer<UInt8>(inout now).toUIntNative() }))

        let schedCnt = memLdU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), MEMORY_ORDER_RELAXED)
        // Drain readiness even when local handoffs keep this P busy.
        if ((schedCnt & 15u64) == 7u64 && netpollAnyWaiters(sch)) {
            let n = schedLiveSchdpollAcquire(sch, buf, POLL_READY_MAX, 0i32)
            if (n > 0i32) { let _ = schedLiveCJThreadAddBatch(buf, UInt32(n)) }
        }
        // A prime interval avoids synchronizing with short local cycles.
        if (schedCnt % 61u64 == 0u64) {
            let g = procGlobalRead(sch, proc, false)
            if (g != 0u64) {
                memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
                return g
            }
        }
        // A self-replenishing runnext chain must also yield to the FIFO.
        var local = 0u64
        let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
        if (schedCnt % 61u64 == 31u64 && runqGrab(dq, unsafe { CPointer<UInt64>(inout local) }, 1u64) != 0u64) {
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return local
        }
        let next = u64ToU64Ptr(proc + PROC_OFF_RUNNEXT)
        let hit = memLdU64(next, MEMORY_ORDER_ACQUIRE)
        if (hit != 0u64 && memCasU64(next, hit, 0u64) == hit) {
            let h = memLdU64(u64ToU64Ptr(proc + PROC_OFF_HANDOFFS), MEMORY_ORDER_RELAXED)
            memStU64(u64ToU64Ptr(proc + PROC_OFF_HANDOFFS), h + 1u64, MEMORY_ORDER_RELAXED)
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return hit
        }
        if (runqGrab(dq, unsafe { CPointer<UInt64>(inout local) }, 1u64) != 0u64) {
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return local
        }
        // Scheduler `lastCJThread` slot
        let last = memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_ACQUIRE)
        if (last != 0u64 && memCasU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), last, 0u64) == last) {
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return last
        }
        // Global runqueue (batch read)
        let gb = procGlobalRead(sch, proc, true)
        if (gb != 0u64) {
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return gb
        }
        if (netpollAnyWaiters(sch)) {
            let n = schedLiveSchdpollAcquire(sch, buf, POLL_READY_MAX, 0i32)
            if (n > 0i32) {
                let ready = dispatchPollBatch(proc, buf, n)
                if (ready != 0u64) { return ready }
                continue
            }
        }
        let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
        if (schType == SCHD_TYPE_DEFAULT) {
            let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
            ackDirect(proc)
            if (pnum > 1u64 && beginSearch(sch, thr)) {
                var round = 0u32
                while (round < 4u32) {
                    let seed = workerRandom(thr)
                    var index = seed % pnum
                    let stride = stealStride(seed >> 24u64, pnum)
                    var k = 0u64
                    while (k < pnum) {
                        let victim = procAt(sch, index)
                        if (victim != proc) {
                            if (round == 3u32 && maskHas(sch, index, TIMER_MASK)) {
                                timerTriggerProc(victim, UInt64(unsafe { CPointer<UInt8>(inout now).toUIntNative() }))
                            }
                            if (!maskHas(sch, index, IDLE_MASK)) {
                                let stolen = procStealFrom(proc, victim, round == 3u32, buf)
                                if (stolen != 0u64) {
                                    memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
                                    return stolen
                                }
                            }
                        }
                        index += stride
                        if (index >= pnum) { index -= pnum }
                        k += 1u64
                    }
                    round += 1u32
                }
            }
            // Check again after timer stealing may have woken a task
            let g2 = procGlobalRead(sch, proc, false)
            if (g2 != 0u64) {
                memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
                return g2
            }
            if (g_workerHook != 0u64) {
                let _ = workerCall(MN_POLL, 0u64, 0u64)
                // Never park this issuer on a futex or the shared epoll fd
                // with pending operations. Other workers cannot pump it.
                if (rawReadU64(thr + THR_IO_FN) != 0u64) {
                    if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) { dropSearch(sch, thr) }
                    else { atomicFence(MEMORY_ORDER_SEQ_CST) }
                    if (probeDemand(sch)) {
                        let _ = elect(sch, 0u64)
                        continue
                    }
                    if (workerIO(thr, WORKER_IO_IDLE)) { continue }
                }
            }
            // A timer or worker callback may have enqueued locally. An idle
            // P must never carry runnable tasks hidden by its mask bit.
            if (!dequeIsEmpty(dq) || memLdU64(next, MEMORY_ORDER_ACQUIRE) != 0u64) { continue }
            let ready = procStopWithLastCheck(proc, thr, buf)
            if (ready != 0u64) { return ready }
        } else {
            nonDefaultWaitWithLastCheck(sch)
        }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func processorScheduleLoop(): Unit {
    let tls = schedGetTls()
    let _ = workerCall(MN_POLL, 0u64, 0u64)
    let _ = rtHook(SCHED_HOOK_REGISTER_MARK_FLUSH, 0u64, 0u64, 0u64, 0u64)
    while (true) {
        let cjt0 = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
        let thr = rawReadU64(cjt0 + CJT_OFF_THREAD)
        let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
        let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
        let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT && st == SCHD_STATE_EXITING) {
            procThreadExit()
        }
        let boundCjt = rawReadU64(thr + THR_OFF_BOUND_CJT)
        if (boundCjt != 0u64) {
            if (!admitDonation(sch)) { procThreadExit() }
            memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
            rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
            let _ = threadAllocBindProcessor(proc, false)
            threadSleepLoop(thr)
            rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(boundCjt))
            let bmut = rawReadU64(boundCjt + CJT_OFF_MUTATOR)
            if (bmut != 0u64) {
                let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, bmut, 0u64, 0u64)
                let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, bmut, tls, 0u64, 0u64)
            }
            unsafe {
                CJThreadExecute(u64ToUnitPtr(boundCjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, boundCjt))))
            }
            continue
        }
        let nextCjt = nextRunnable(proc)
        ackDirect(rawReadU64(thr + THR_OFF_PROCESSOR))
        if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) {
            resetSpinning(sch, thr)
        } else if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) != 0u64) {
            wakeAfterEnqueue(sch)
        }
        let flg = rawReadU32(nextCjt + CJT_OFF_FLAGS)
        rawWriteU32(nextCjt + CJT_OFF_FLAGS, flg & (!CJT_FLAG_AWAITING_FIRST))
        if (g_workerHook == 0u64) { memStU32(u64ToU32Ptr(nextCjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED) }
        rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(nextCjt))
        let boundThr = rawReadU64(nextCjt + CJT_OFF_BOUND_THR)
        if (boundThr != 0u64) {
            let curP = rawReadU64(thr + THR_OFF_PROCESSOR)
            if (!admitDonation(sch)) { procThreadExit() }
            var useP = procAlloc(sch, 0u64)
            if (useP == 0u64) {
                useP = curP
                rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
                memStU64(u64ToU64Ptr(curP + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
                rawWriteU64(thr + THR_OFF_CJTHREAD, cjt0)
            }
            rawWriteU64(boundThr + THR_OFF_NEXT_PROC, useP)
            futexSemPost(boundThr + THR_OFF_SEM)
            finishStart(sch)
            if (useP == curP) {
                threadStop(sch)
            }
            continue
        }
        let mutatorPtr = rawReadU64(nextCjt + CJT_OFF_MUTATOR)
        if (mutatorPtr != 0u64) {
            let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
            let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
        }
        unsafe {
            CJThreadExecute(u64ToUnitPtr(nextCjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, nextCjt))))
        }
        return
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcessorSchedule(): UInt64 {
    processorScheduleLoop()
    return 0u64
}
