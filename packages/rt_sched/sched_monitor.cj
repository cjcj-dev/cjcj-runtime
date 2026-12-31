// Scheduler monitor for timer polling, width control and preemption.

package rt_sched

import rt_asm.asmCallFn3
import rt_sys.{sysFutexWaitRelNanos, sysFutexWakeAddr}
import rt_mem.{
    rawReadU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicFetchAddU32 as memAddU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicFetchAddU64 as memAddU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeSchmon(sch: UInt64): Unit {
    let waiting = u64ToU32Ptr(sch + SCH_MON_WAIT)
    if (memLdU32(waiting, MEMORY_ORDER_SEQ_CST) != 0u32 &&
        memCasU32(waiting, 1u32, 0u32) == 1u32) {
        signalSchmon()
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalSchmon(): Unit {
    let _ = memAddU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, 1u32)
    let _ = sysFutexWakeAddr(UInt64(unsafe { CPointer<UInt8>(inout g_schmonSleepWord).toUIntNative() }), 1i32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonDelay(sch: UInt64, delay: UInt64): UInt64 {
    let st0 = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (st0 == SCHD_STATE_EXITING || st0 == SCHD_STATE_EXITED) { return 1u64 }
    let idle = u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM)
    let count = rawReadU32(sch + SCH_OFF_PROC_NUM)
    if (memLdU32(idle, MEMORY_ORDER_ACQUIRE) != count) {
        return if (memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32) { 1_000_000u64 } else { delay }
    }
    // Dekker arm/park: publish SCH_MON_WAIT=1 with SEQ_CST before rechecking all
    // activity, queued work, netpoll waiters, extra schedules, and timer deadlines.
    // Returning 0u64 disarms schmon cleanly on futex (0% idle CPU) until woken.
    let monWait = u64ToU32Ptr(sch + SCH_MON_WAIT)
    memStU32(monWait, 1u32, MEMORY_ORDER_SEQ_CST)
    atomicFence(MEMORY_ORDER_SEQ_CST)
    let st1 = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_SEQ_CST)
    if (st1 == SCHD_STATE_EXITING || st1 == SCHD_STATE_EXITED) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return 1u64
    }
    if (memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return 1_000_000u64
    }
    if (memLdU32(idle, MEMORY_ORDER_SEQ_CST) != count) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return delay
    }
    if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_SEQ_CST) != 0u64 ||
        memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_SEQ_CST) != 0u64) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return delay
    }
    if (netpollAnyWaiters(sch)) {
        let np = memLdU64(u64ToU64Ptr(sch + SCH_OFF_NP_FD), MEMORY_ORDER_ACQUIRE)
        if (np == 0u64 || memLdU32(u64ToU32Ptr(np + NP_CONSUMER), MEMORY_ORDER_ACQUIRE) != NP_BLOCKING) {
            memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
            return delay
        }
    }
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return delay
    }
    spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
    let head = mgr + MGR_OFF_ALL_SCH_PREV
    let single = rawReadU64(head + 8u64) == sch + SCH_OFF_ALL_PREV && rawReadU64(head) == sch + SCH_OFF_ALL_PREV
    spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
    if (!single) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return delay
    }
    let until = timerEarliest(sch)
    if (until != 0u64) {
        let now = UInt64(schedMonotonicNanos())
        if (until <= now) {
            memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
            return delay
        }
        return until - now
    }
    // All workers idle, zero queued work, zero pending timers: disarm indefinitely.
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonPublishWidthDecision(
    sch: UInt64,
    ctl: CPointer<WidthController>,
    dec: WidthCtlDecision,
    pnum: UInt32,
    now: UInt64
): UInt64 {
    let applied = if (dec.appliedTarget == 0u32) { 1u32 } else if (dec.appliedTarget > pnum) { pnum } else { dec.appliedTarget }
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_LIMIT), applied, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_RECOMMENDED), dec.recommendedTarget, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_PEFF), dec.pEffInt, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_REASON), dec.reason, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_PHASE), dec.phase, MEMORY_ORDER_RELEASE)
    memStU64(u64ToU64Ptr(sch + SCH_WIDTH_STEPS), unsafe { ctl.read().steps }, MEMORY_ORDER_RELEASE)
    return if (dec.nextEpochNs > !0u64 - now) { !0u64 } else { now + dec.nextEpochNs }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonReadWidthObs(sch: UInt64, pnum: UInt32): WidthCtlObs {
    let free = memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE)
    var obs = WidthCtlObs()
    obs.hasBacklog = memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) != 0u64 ||
        memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_ACQUIRE) != 0u64
    obs.busySlots = if (pnum > free) { pnum - free } else { 0u32 }
    obs.totalSlots = pnum
    return obs
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonStepWidthController(
    sch: UInt64,
    ctl: CPointer<WidthController>,
    now: UInt64
): UInt64 {
    let pnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    let snap = widthSampleHost(now, pnum)
    let obs = schmonReadWidthObs(sch, pnum)
    let dec = widthCtlStep(ctl, snap, obs)
    return schmonPublishWidthDecision(sch, ctl, dec, pnum, now)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonStepWidthControllerOnIdleWake(
    sch: UInt64,
    ctl: CPointer<WidthController>,
    now: UInt64,
    idleDurationNs: UInt64
): UInt64 {
    let pnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    let snap = widthSampleHost(now, pnum)
    let obs = schmonReadWidthObs(sch, pnum)
    let dec = widthCtlOnIdleWake(ctl, snap, obs, idleDurationNs)
    return schmonPublishWidthDecision(sch, ctl, dec, pnum, now)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSchmonEntry(sch: UInt64): UInt64 {
    var pollBuf = VArray<UInt64, $512>(repeat: 0u64)
    var delay = 20_000u64
    var idle = 0u32
    var lastPoll = 0u64
    let initPnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    let bootNow = UInt64(schedMonotonicNanos())
    var widthCtl = widthCtlInit(widthCtlDefaultConfig(initPnum), bootNow ^ sch)
    var nextCtlNs = 0u64
    while (true) {
        let curW = memLdU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, MEMORY_ORDER_ACQUIRE)
        let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
            break
        }
        if (idle == 0u32) { delay = 20_000u64 }
        else if (idle > 50u32 && delay < 10_000_000u64) {
            delay = if (delay > 5_000_000u64) { 10_000_000u64 } else { delay * 2u64 }
        }
        let sleep = schmonDelay(sch, delay)
        let stPre = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (stPre == SCHD_STATE_EXITING || stPre == SCHD_STATE_EXITED) {
            memStU32(u64ToU32Ptr(sch + SCH_MON_WAIT), 0u32, MEMORY_ORDER_RELEASE)
            break
        }
        let disarmed = sleep == 0u64 || sleep > 10_000_000u64
        let disarmStartNs = if (disarmed) { UInt64(schedMonotonicNanos()) } else { 0u64 }
        let token = workerCall(MN_ENTER_SAFE, 0u64, 0u64)
        let _ = sysFutexWaitRelNanos(UInt64(unsafe { CPointer<UInt8>(inout g_schmonSleepWord).toUIntNative() }), curW, sleep)
        memStU32(u64ToU32Ptr(sch + SCH_MON_WAIT), 0u32, MEMORY_ORDER_RELEASE)
        idle += 1u32
        if (memLdU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, MEMORY_ORDER_ACQUIRE) != curW) {
            idle = 0u32
        }
        let _ = workerCall(MN_LEAVE_SAFE, token, 0u64)
        let st2 = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (st2 == SCHD_STATE_EXITING || st2 == SCHD_STATE_EXITED) {
            break
        }
        let now = UInt64(schedMonotonicNanos())
        let idleDuration = if (disarmed && now > disarmStartNs) { now - disarmStartNs } else { 0u64 }
        let warmRestoreThreshold = widthCtlWarmRestoreThresholdNs(unsafe { CPointer<WidthController>(inout widthCtl) })
        // Adaptive cgroup v2 / PSI width control on jittered 230ms +- 10% epochs.
        // Only runs when schmon is active (never wakes an idle-disarmed monitor),
        // and reconciles idle-elapsed cooldown / warm-floor width restore upon
        // waking from a disarmed idle period (`idleDuration >= warmRestoreThreshold`).
        if (idleDuration >= warmRestoreThreshold) {
            nextCtlNs = schmonStepWidthControllerOnIdleWake(
                sch, unsafe { CPointer<WidthController>(inout widthCtl) }, now, idleDuration
            )
        } else if (nextCtlNs == 0u64 || now >= nextCtlNs) {
            nextCtlNs = schmonStepWidthController(sch, unsafe { CPointer<WidthController>(inout widthCtl) }, now)
        }
        schmonRescueWork(sch)
        // 1. Poll netpoll (non-blocking) and dispatch ready cjthreads
        if (netpollAnyWaiters(sch) && now >= lastPoll + 10_000_000u64) {
            lastPoll = now
            let nReady = schedLiveSchdpollAcquire(sch, UInt64(unsafe { CPointer<UInt8>(inout pollBuf).toUIntNative() }), POLL_READY_MAX, 0i32)
            if (nReady > 0i32) {
                idle = 0u32
                let _ = schedLiveCJThreadAddBatch(UInt64(unsafe { CPointer<UInt8>(inout pollBuf).toUIntNative() }), UInt32(nReady))
            }
        }
        // 2. Check all schedules' processors for timers, syscall retake, and cooperative preemption
        let mgr = g_schedMgrPtr
        if (mgr != 0u64) {
            spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
            let head = mgr + MGR_OFF_ALL_SCH_PREV
            var nd = rawReadU64(head + 8u64)
            while (nd != head) {
                let s = nd - SCH_OFF_ALL_PREV
                let sType = Int32(rawReadU32(s + SCH_OFF_TYPE))
                let pnum = UInt64(rawReadU32(s + SCH_OFF_PROC_NUM))
                var i: UInt64 = 0u64
                while (i < pnum) {
                    let p = procAt(s, i)
                    if (maskHas(s, i, TIMER_MASK)) { timerSchmonCheckProc(p, now) }
                    if (sType == SCHD_TYPE_DEFAULT) {
                        if (schmonCheckProcPreempt(p, now, s)) { idle = 0u32 }
                    }
                    i = i + 1u64
                }
                nd = rawReadU64(nd + 8u64)
            }
            spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
        }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonRescueWork(sch: UInt64): Unit {
    if (memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32 ||
        memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) != 0u64) {
        wakeAfterEnqueue(sch)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonCheckProcPreempt(proc: UInt64, now: UInt64, sch: UInt64): Bool {
    let pState = memLdU32(u64ToU32Ptr(proc + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (pState == PROC_STATE_IDLE || pState == PROC_STATE_EXITING) { return false }
    let sc = memLdU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), MEMORY_ORDER_RELAXED)
    let lastSc = memLdU64(u64ToU64Ptr(proc + PROC_OFF_LAST_SCHED_CNT), MEMORY_ORDER_RELAXED)
    if (sc != lastSc) {
        memStU64(u64ToU64Ptr(proc + PROC_OFF_LAST_SCHED_CNT), sc, MEMORY_ORDER_RELAXED)
        rawWriteU64(proc + PROC_OFF_LAST_TIME, now)
        return false
    }
    let lastT = rawReadU64(proc + PROC_OFF_LAST_TIME)
    if (now < lastT + 10_000_000u64) { return false }
    if (pState == PROC_STATE_SYSCALL) {
        if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE) == 0u32) {
            if (scheduleHasAnyWork(sch) ||
                (maskHas(sch, UInt64(rawReadU32(proc + PROC_OFF_INDEX)), TIMER_MASK) && timerCheckReadyProc(proc, now))) {
                if (!admitDonation(sch)) { return false }
                if (memCasU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_SYSCALL, PROC_STATE_RUNNING) == PROC_STATE_SYSCALL) {
                    if (!threadAllocBindProcessor(proc, false)) { return false }
                    let _ = memAddU64(u64ToU64Ptr(sch + SCH_OFF_PREEMPT_SYS_CNT), 1u64)
                    return true
                }
                finishStart(sch)
            }
        }
        return false
    }
    if (pState == PROC_STATE_RUNNING) {
        let thr = memLdU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE)
        if (thr == 0u64) { return false }
        let pFlagAddr = memLdU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_FLAG), MEMORY_ORDER_ACQUIRE)
        if (pFlagAddr != 0u64) {
            memStU64(u64ToU64Ptr(pFlagAddr), PREEMPT_DO_FLAG, MEMORY_ORDER_RELEASE)
        }
        let mgr = g_schedMgrPtr
        let pReqAddr = memLdU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_REQ), MEMORY_ORDER_ACQUIRE)
        if (pReqAddr != 0u64) {
            let preFn = if (mgr != 0u64) {
                rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_PREEMPT_REQ) * 8u64)
            } else { 0u64 }
            if (preFn != 0u64) {
                let req = asmCallFn3(preFn, 0u64, 0u64, 0u64)
                memStU64(u64ToU64Ptr(pReqAddr), req, MEMORY_ORDER_RELEASE)
            } else if (g_workerHook != 0u64) {
                memStU64(u64ToU64Ptr(pReqAddr), 1u64, MEMORY_ORDER_RELEASE)
            }
        }
    }
    return false
}
