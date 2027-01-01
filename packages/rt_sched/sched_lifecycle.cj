// Schedule creation, startup, suspension and shutdown.

package rt_sched

import rt_asm.asmCallFn3
import rt_sys.{sysGetTid, sysFutexWaitRelNanos, sysFutexWakeAddr}
import rt_mem.{
    rawReadU8,
    rawWriteU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicFetchAddU32 as memAddU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicExchangeU64 as memXchgU64,
    atomicFetchSubU64 as memSubU64
}

// `ScheduleAttrInner` layout (24B): thstackSize@0, costackSize@8, stackProtect@16, stackGrow@17, processorNum@20
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleAttrInit(attr: UInt64): Int32 {
    if (attr == 0u64) { return ERRNO_SCHD_ATTR_INVALID }
    rawWriteU64(attr + 0u64, 128u64 * 1024u64)
    rawWriteU64(attr + 8u64, if (g_workerHook == 0u64) { COSTACK_SIZE_DEFAULT_LINUX_X64 } else { 16384u64 })
    rawWriteU8(attr + 16u64, 0u8)
    rawWriteU8(attr + 17u64, 1u8)
    let nprocs = rtHook(SCHED_HOOK_GET_NPROCS, 0u64, 0u64, 0u64, 0u64)
    rawWriteU32(attr + 20u64, if (nprocs > 0u64) { UInt32(nprocs) } else { 8u32 })
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleAttrInitWithParams(
    attr: UInt64,
    thStackKB: UInt64,
    coStackKB: UInt64,
    procNum: UInt32,
    stackProtect: Bool,
    stackGrow: Bool
): Int32 {
    if (attr == 0u64) { return ERRNO_SCHD_ATTR_INVALID }
    rawWriteU64(attr + 0u64, thStackKB * 1024u64)
    rawWriteU64(attr + 8u64, coStackKB * 1024u64)
    rawWriteU8(attr + 16u64, if (stackProtect) { 1u8 } else { 0u8 })
    rawWriteU8(attr + 17u64, if (stackGrow) { 1u8 } else { 0u8 })
    rawWriteU32(attr + 20u64, procNum)
    return 0i32
}

// The mask tail gives each 32-processor group two 128-byte cache lines
// (`IDLE_MASK` @ +0, `TIMER_MASK` @ +128). Both the tail and group sizes
// fit UInt64 for any admitted UInt32 count.
// Align to 128 bytes so all 128-byte-padded hot Schedule fields land on
// distinct cache lines on Apple Silicon and x86 spatial prefetchers.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocScheduleStorage(n: UInt32): UInt64 {
    if (n == 0u32 || n == !0u32) { return 0u64 }
    let bytes = SCH_MASKS + ((UInt64(n) + 31u64) / 32u64) * SCH_MASK_STRIDE
    let (sch, base) = schedCallocAligned(bytes, 128u64)
    if (sch != 0u64) { rawWriteU64(sch + SCH_ALLOC_BASE, base) }
    return sch
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func freeScheduleStorage(sch: UInt64): Unit {
    if (sch != 0u64) { schedFree(rawReadU64(sch + SCH_ALLOC_BASE)) }
}

// Free a schedule that schedLiveScheduleNew has not published yet.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func freeUnpublishedSchedule(sch: UInt64): Unit {
    let bootstrap = rawReadU64(sch + SCH_OFF_THREAD0)
    if (bootstrap != 0u64) {
        cjthreadMemFree(rawReadU64(bootstrap + THR_OFF_CJTHREAD0))
        schedFree(bootstrap)
    }
    freeScheduleStorage(sch)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleNew(schType: Int32, attr: UInt64): UInt64 {
    let mgr = ensureMgr()
    if (mgr == 0u64) { return 0u64 }
    if (schType != SCHD_TYPE_FOREIGN && schType != SCHD_TYPE_EXCLUSIVE && tlsGetCJThread() != 0u64) {
        return 0u64
    }
    var thStk: UInt64 = 1024u64 * 1024u64
    var coStk = if (g_workerHook == 0u64) { COSTACK_SIZE_DEFAULT_LINUX_X64 } else { 16384u64 }
    var stkProt: Bool = false
    var stkGrow: Bool = true
    var pnum: UInt32 = 0u32
    if (attr != 0u64) {
        thStk = rawReadU64(attr + 0u64)
        coStk = rawReadU64(attr + 8u64)
        stkProt = rawReadU8(attr + 16u64) != 0u8
        stkGrow = rawReadU8(attr + 17u64) != 0u8
        pnum = rawReadU32(attr + 20u64)
    }
    if (thStk < 128u64 * 1024u64) { thStk = 128u64 * 1024u64 }
    if (!stkGrow) { stkProt = true }
    if (stkGrow && !stkProt) {
        if (coStk == 0u64) { coStk = 16u64 * 1024u64 }
        if (coStk < 8192u64) { coStk = 8192u64 }
    } else if (coStk < 64u64 * 1024u64) {
        coStk = COSTACK_SIZE_DEFAULT_LINUX_X64
    }
    if (pnum == 0u32) {
        let np = rtHook(SCHED_HOOK_GET_NPROCS, 0u64, 0u64, 0u64, 0u64)
        pnum = if (np > 0u64) { UInt32(np) } else { 8u32 }
    }
    if (schType != SCHD_TYPE_DEFAULT) { pnum = 1u32 }

    let sch = allocScheduleStorage(pnum)
    if (sch == 0u64) { return 0u64 }
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_INIT, MEMORY_ORDER_RELAXED)
    rawWriteU32(sch + SCH_OFF_TYPE, UInt32(schType))
    dlInit(sch + SCH_OFF_ALL_PREV)
    dlInit(sch + SCH_OFF_RUNQ_PREV)
    dlInit(sch + SCH_OFF_GFREE_PREV)
    dlInit(sch + SCH_OFF_THR_HEAD_PREV)
    dlInit(sch + SCH_OFF_ALLTHR_PREV)
    rawWriteU64(sch + SCH_OFF_STK_SIZE, alignUpU64(coStk, g_pageSize))
    rawWriteU32(sch + SCH_OFF_STK_PROTECT, if (stkProt) { 1u32 } else { 0u32 })
    rawWriteU32(sch + SCH_OFF_STK_GROW, if (stkGrow) { 1u32 } else { 0u32 })
    rawWriteU64(sch + SCH_OFF_THR_STK_SIZE, thStk)

    // Init thread0 & cjthread0 (except exclusive schedule)
    if (schType != SCHD_TYPE_EXCLUSIVE) {
        let cjt0 = allocSchedulerStack(sch)
        if (cjt0 == 0u64) {
            freeScheduleStorage(sch)
            return 0u64
        }
        cjthread0Make(cjt0)
        let thr0 = schedCalloc(THR_TOTAL_ALLOC)
        if (thr0 == 0u64) {
            cjthreadMemFree(cjt0)
            freeScheduleStorage(sch)
            return 0u64
        }
        dlInit(thr0 + THR_OFF_LINK_PREV)
        dlInit(thr0 + THR_OFF_ALL_PREV)
        rawWriteU32(thr0 + THR_OFF_STATE, THR_STATE_INIT)
        rawWriteU64(thr0 + THR_OFF_CJTHREAD0, cjt0)
        rawWriteU64(thr0 + THR_OFF_CJTHREAD, cjt0)
        rawWriteU64(cjt0 + CJT_OFF_THREAD, thr0)
        rawWriteU64(thr0 + THR_OFF_OS_THREAD, rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64))
        rawWriteU64(thr0 + THR_OFF_TID, UInt64(sysGetTid()))
        rawWriteU64(sch + SCH_OFF_THREAD0, thr0)
        dlPushTail(sch + SCH_OFF_ALLTHR_PREV, thr0 + THR_OFF_ALL_PREV)
    }

    // Init processor group
    let (pGroup, pGroupBase) = schedCallocAligned(UInt64(pnum) * PROC_TOTAL_SIZE, 128u64)
    if (pGroup == 0u64) {
        freeUnpublishedSchedule(sch)
        return 0u64
    }
    // Nothing below this can fail, so an error leaves no trace of the schedule.
    if (schType == SCHD_TYPE_DEFAULT && rawReadU64(mgr + MGR_OFF_SCHDFD_MGR) == 0u64) {
        let sfdMgr = schedLiveSchdfdManagerInit()
        if (sfdMgr == 0u64) {
            schedFree(pGroupBase)
            freeUnpublishedSchedule(sch)
            return 0u64
        }
        rawWriteU64(mgr + MGR_OFF_SCHDFD_MGR, sfdMgr)
        g_schedManagerAbi.words[52] = sfdMgr
    }
    rawWriteU32(sch + SCH_OFF_UNBOUND_WORKERS, 1u32)
    rawWriteU32(sch + SCH_OFF_PROC_NUM, pnum)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_LIMIT), pnum, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_RECOMMENDED), pnum, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_PEFF), pnum, MEMORY_ORDER_RELEASE)
    rawWriteU64(sch + SCH_OFF_PROC_GROUP, pGroup)
    rawWriteU64(sch + SCH_OFF_PROC_GROUP_BASE, pGroupBase)
    var i: UInt32 = 0u32
    while (i < pnum) {
        let p = pGroup + UInt64(i) * PROC_TOTAL_SIZE
        let pid = memAddU32(u64ToU32Ptr(mgr + MGR_OFF_PROC_ID_GEN), 1u32)
        rawWriteU32(p + PROC_OFF_ID, pid)
        rawWriteU32(p + PROC_OFF_INDEX, i)
        if (i != 0u32) { idlePush(sch, p) }
        memStU32(u64ToU32Ptr(p + PROC_OFF_STATE), PROC_STATE_IDLE, MEMORY_ORDER_RELAXED)
        rawWriteU64(p + PROC_OFF_SCHEDULE, sch)
        dlInit(p + PROC_OFF_FHEAD_PREV)
        dlInit(p + PROC_OFF_SLAB_LIST)
        let _ = dequeInit(
            CPointer<WorkStealDeque>(u64ToU8Ptr(p + PROC_OFF_DEQUE)),
            u64ToU64Ptr(p + PROC_OFF_DEQUE_BUF),
            PROC_RUNQ_CAP
        )
        i = i + 1u32
    }
    let thr0 = if (schType == SCHD_TYPE_EXCLUSIVE) { curThread() } else { rawReadU64(sch + SCH_OFF_THREAD0) }
    if (schType == SCHD_TYPE_EXCLUSIVE) {
        rawWriteU64(sch + SCH_OFF_THREAD0, thr0)
    } else if (thr0 != 0u64) {
        rawWriteU64(thr0 + THR_OFF_PROCESSOR, pGroup)
        tlsSetCJThread(rawReadU64(thr0 + THR_OFF_CJTHREAD0))
        let tls = schedGetTls()
        tlsSetPreemptFlag(0u64)
        rawWriteU64(thr0 + THR_OFF_PREEMPT_FLAG, tls + UInt64(TLD_PREEMPT_FLAG_OFFSET))
        rawWriteU64(thr0 + THR_OFF_PREEMPT_REQ, tls + 48u64)
    }
    memStU64(u64ToU64Ptr(pGroup + PROC_OFF_THREAD), thr0, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(pGroup + PROC_OFF_STATE), PROC_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), pnum - 1u32, MEMORY_ORDER_RELEASE)

    if (schType == SCHD_TYPE_DEFAULT) {
        rawWriteU64(mgr + MGR_OFF_DEFAULT_SCH, sch)
        rawWriteU32(mgr + MGR_OFF_INIT, 1u32)
        // Mirror into ABI-exact CJ_GScheduleManager (defaultSchedule @ +8)
        g_schedManagerAbi.words[0] = 1u64
        g_schedManagerAbi.words[1] = sch
    }
    tlsSetSchedule(sch)

    spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
    dlPushTail(mgr + MGR_OFF_ALL_SCH_PREV, sch + SCH_OFF_ALL_PREV)
    let defSch = rawReadU64(mgr + MGR_OFF_DEFAULT_SCH)
    if (defSch != 0u64 && sch != defSch) { wakeSchmon(defSch) }
    spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
    return sch
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func probeStartup(sch: UInt64): Unit {
    atomicFence(MEMORY_ORDER_SEQ_CST)
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) != SCHD_TYPE_DEFAULT) { return }
    if (netpollAnyWaiters(sch) || timerAnyExistenceInSchedule(sch) || scheduleHasAnyWork(sch)) {
        let _ = elect(sch, 0u64)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStart(): Int32 {
    return schedLiveScheduleStartWithNotify(0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStartWithNotify(onReady: UInt64, arg: UInt64): Int32 {
    let sch = tlsGetSchedule()
    if (sch == 0u64) { return ERRNO_SCHD_UNINITED }
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) != SCHD_STATE_INIT) {
        return ERRNO_SCHD_IS_RUNNING
    }
    // Win INIT -> RUNNING before creating the monitor, so a losing starter creates
    // nothing. closeAdmission needs this lock to publish EXITING, so a concurrent
    // stop always sees the monitor's thread id and joins it.
    spinLockAddr(sch + SCH_IDLE_LOCK)
    if (memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_INIT, SCHD_STATE_RUNNING) != SCHD_STATE_INIT) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return ERRNO_SCHD_IS_RUNNING
    }
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT) {
        let smFn: CFunc<(UInt64) -> UInt64> = schedTrampSchmonEntry
        let err = rtHook(
            SCHED_HOOK_PTHREAD_CREATE,
            UInt64(unsafe { CPointer<UInt8>(inout g_schmonThreadId).toUIntNative() }),
            128u64 * 1024u64,
            UInt64(CPointer<Unit>(smFn).toUIntNative()),
            sch
        )
        if (err != 0u64) {
            let _ = memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_RUNNING, SCHD_STATE_INIT)
            spinUnlockAddr(sch + SCH_IDLE_LOCK)
            return ERRNO_SCHD_INIT_FAILED
        }
    }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    let _ = rtHook(SCHED_HOOK_NOTIFY_READY, sch, 0u64, 0u64, 0u64)
    g_tryExitFlag = 0u64
    probeStartup(sch)
    let thr0 = curThread()
    unsafe { CJThreadContextGet(u64ToUnitPtr(thr0 + THR_OFF_CONTEXT)) }
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (g_tryExitFlag != 0u64 || st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
        if (g_tryExitFlag == 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT) {
            procRelease(rawReadU64(thr0 + THR_OFF_PROCESSOR))
        }
        return 0i32
    }
    // Fire the readiness notification only after thr0's exit context is saved,
    // so an immediate external stop can unwind cleanly through CJThreadContextSet.
    if (onReady != 0u64) {
        let _ = asmCallFn3(onReady, arg, 0u64, 0u64)
    }
    processorScheduleLoop()
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStartNoWait(timeoutMs: UInt64): Int32 {
    let sch = tlsGetSchedule()
    if (sch == 0u64 || Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT ||
        memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) != SCHD_STATE_INIT) {
        return ERRNO_SCHD_ATTR_INVALID
    }
    if (!scheduleHasAnyWork(sch) && !timerAnyReadyInSchedule(sch)) {
        return 0i32
    }
    if (memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_INIT, SCHD_STATE_RUNNING) != SCHD_STATE_INIT) {
        return ERRNO_SCHD_IS_RUNNING
    }
    let thr0 = curThread()
    unsafe { CJThreadContextGet(u64ToUnitPtr(thr0 + THR_OFF_CONTEXT)) }
    if (rawReadU32(sch + SCH_OFF_NOWAIT_FLAG) != 0u32) {
        let _ = memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_RUNNING, SCHD_STATE_INIT)
        rawWriteU32(sch + SCH_OFF_NOWAIT_FLAG, 0u32)
        return 0i32
    }
    rawWriteU32(sch + SCH_OFF_NOWAIT_FLAG, 1u32)
    rawWriteU64(sch + SCH_OFF_NOWAIT_TIMEOUT, timeoutMs * 1_000_000u64)
    rawWriteU64(sch + SCH_OFF_NOWAIT_START, UInt64(schedMonotonicNanos()))
    processorScheduleLoop()
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonPreemptProcessor(proc: UInt64): Unit {
    let thr = memLdU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE)
    if (thr == 0u64) { return }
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

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleProcessorsExitFrom(sch: UInt64, curP: UInt64): Unit {
    // Admission is closed and all binders have finished. No further
    // live list operations are possible.
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        let p = procAt(sch, i)
        if (p != curP) {
            let ps = memLdU32(u64ToU32Ptr(p + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE)
            if (ps == PROC_STATE_IDLE || ps == PROC_STATE_SYSCALL) {
                let _ = memCasU32(u64ToU32Ptr(p + PROC_OFF_STATE), ps, PROC_STATE_EXITING)
            } else if (ps == PROC_STATE_RUNNING) {
                schmonPreemptProcessor(p)
            }
        }
        i = i + 1u64
    }
    // Wait briefly for running processors to park cleanly before FiniAndDelete.
    var spins: UInt32 = 0u32
    while (spins < 2000u32) {
        var allParked = true
        var j: UInt64 = 0u64
        while (j < pnum) {
            let p = procAt(sch, j)
            if (p != curP) {
                let ps = memLdU32(u64ToU32Ptr(p + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE)
                if (ps == PROC_STATE_IDLE || ps == PROC_STATE_SYSCALL) {
                    let _ = memCasU32(u64ToU32Ptr(p + PROC_OFF_STATE), ps, PROC_STATE_EXITING)
                } else if (ps == PROC_STATE_RUNNING) {
                    schmonPreemptProcessor(p)
                    allParked = false
                } else if (ps != PROC_STATE_EXITING || memLdU64(u64ToU64Ptr(p + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE) != 0u64) {
                    allParked = false
                }
            }
            j = j + 1u64
        }
        if (allParked) { break }
        let ep = memLdU32(unsafe { CPointer<UInt32>(inout g_schedExitEpoch) }, MEMORY_ORDER_ACQUIRE)
        let _ = sysFutexWaitRelNanos(UInt64(unsafe { CPointer<UInt8>(inout g_schedExitEpoch).toUIntNative() }), ep, 1_000_000u64)
        spins = spins + 1u32
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleProcessorsExit(sch: UInt64): Unit {
    var curP = if (tlsGetCJThread() != 0u64) { curProcessor() } else { 0u64 }
    if (curP == 0u64) {
        let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
        let bootstrapThr = rawReadU64(sch + SCH_OFF_THREAD0)
        if (bootstrapThr != 0u64 && rawReadU64(bootstrapThr + THR_OFF_OS_THREAD) == selfTid) {
            curP = rawReadU64(bootstrapThr + THR_OFF_PROCESSOR)
        }
    }
    scheduleProcessorsExitFrom(sch, curP)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleStopMode(sch: UInt64, threadExit: UInt32): Int32 {
    if (sch == 0u64) { return ERRNO_SCHD_INVALID }
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_DEFAULT) {
        memStU32(unsafe { CPointer<UInt32>(inout g_schedThreadExit) }, threadExit, MEMORY_ORDER_RELEASE)
        // Stop the GC threads before EXITING is visible (C++ ScheduleExitMode):
        // carriers leave as soon as they see it, and a finalizer may still wait
        // on a lock held by a parked cjthread.
        let mgr = g_schedMgrPtr
        if (mgr != 0u64) {
            let stopGcFn = rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_STOP) * 8u64)
            if (stopGcFn != 0u64) {
                let _ = asmCallFn3(stopGcFn, 0u64, 0u64, 0u64)
            }
        }
        closeAdmission(sch)
        if (tlsGetSchedule() == sch && curThread() != 0u64) {
            let _ = workerIO(curThread(), WORKER_IO_EXIT)
        }
        schedLiveNetpollBreak(sch)
        // Wake and join schmon
        let _ = memAddU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, 1u32)
        let _ = sysFutexWakeAddr(UInt64(unsafe { CPointer<UInt8>(inout g_schmonSleepWord).toUIntNative() }), 0x7FFF_FFFFi32)
        if (g_schmonThreadId != 0u64) {
            let _ = rtHook(SCHED_HOOK_PTHREAD_JOIN, g_schmonThreadId, 0u64, 0u64, 0u64)
            g_schmonThreadId = 0u64
        }
        scheduleWakeThreads(sch, curThread())
        scheduleProcessorsExit(sch)
    } else {
        memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_EXITING, MEMORY_ORDER_RELEASE)
        let thr0 = rawReadU64(sch + SCH_OFF_THREAD0)
        if (thr0 != 0u64) {
            futexSemPost(thr0 + THR_OFF_SEM)
            let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
            let osTid = rawReadU64(thr0 + THR_OFF_OS_THREAD)
            if (osTid != 0u64 && osTid != selfTid) {
                let _ = rtHook(SCHED_HOOK_PTHREAD_JOIN, osTid, 0u64, 0u64, 0u64)
                rawWriteU64(thr0 + THR_OFF_OS_THREAD, 0u64)
            }
        }
    }
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_EXITED, MEMORY_ORDER_RELEASE)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStop(sch: UInt64): Int32 {
    return scheduleStopMode(sch, 0u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStopOutside(sch: UInt64): Int32 {
    return scheduleStopMode(sch, 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleSuspend(): Int32 {
    let sch = g_schedManagerAbi.words[1]
    if (sch == 0u64) { return ERRNO_SCHD_UNINITED }
    if (memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_RUNNING, SCHD_STATE_SUSPENDING) != SCHD_STATE_RUNNING) {
        return ERRNO_SCHD_INVALID
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleResume(): Int32 {
    let sch = g_schedManagerAbi.words[1]
    if (sch == 0u64) { return ERRNO_SCHD_UNINITED }
    if (memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_SUSPENDING, SCHD_STATE_RUNNING) != SCHD_STATE_SUSPENDING) {
        return ERRNO_SCHD_INVALID
    }
    let _ = schedLiveProcessorWake(sch, 0u64)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleNonDefaultFree(sch: UInt64): UInt64 {
    if (sch == 0u64) { return 0u64 }
    let mgr = g_schedMgrPtr
    if (mgr != 0u64) {
        spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
        dlRemove(sch + SCH_OFF_ALL_PREV)
        spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
    }
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        releaseSpareSlab(procAt(sch, i))
        scheduleTimerExitProc(procAt(sch, i))
        i = i + 1u64
    }
    let pGroupBase = rawReadU64(sch + SCH_OFF_PROC_GROUP_BASE)
    let pGroup = rawReadU64(sch + SCH_OFF_PROC_GROUP)
    if (pGroupBase != 0u64) { schedFree(pGroupBase) }
    else if (pGroup != 0u64) { schedFree(pGroup) }
    let thr0 = rawReadU64(sch + SCH_OFF_THREAD0)
    if (thr0 != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) != SCHD_TYPE_EXCLUSIVE) {
        let cjt0 = rawReadU64(thr0 + THR_OFF_CJTHREAD0)
        if (cjt0 != 0u64) { cjthreadMemFree(cjt0) }
        schedFree(thr0)
    }
    freeScheduleStorage(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleTimerExitProc(proc: UInt64): Unit {
    let heap = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), 0u64)
    if (heap == 0u64) { return }
    let buf = rawReadU64(heap + TH_OFF_BUF)
    let num = rawReadU64(heap + TH_OFF_NUM)
    var i = 0u64
    while (i < num) {
        let node = rawReadU64(buf + i * TW_SIZE)
        if (rawReadU32(node + TN_OFF_AUTO_REL) == TN_EMBEDDED) {
            rawMemZero(node, TN_SIZE)
        } else {
            schedFree(node)
            let _ = memSubU64(unsafe { CPointer<UInt64>(inout g_timerActiveCount) }, 1u64)
        }
        i += 1u64
    }
    timerBufferFree(buf)
    timerHeapFree(heap)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleWakeThreads(sch: UInt64, currentThr: UInt64): Unit {
    let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
    spinLockAddr(sch + SCH_OFF_ALLTHR_LOCK)
    let head = sch + SCH_OFF_ALLTHR_PREV
    var nd = rawReadU64(head + 8u64)
    while (nd != head) {
        let thr = nd - THR_OFF_ALL_PREV
        if (thr != currentThr && rawReadU64(thr + THR_OFF_OS_THREAD) != selfTid) {
            futexSemPost(thr + THR_OFF_SEM)
        }
        nd = rawReadU64(nd + 8u64)
    }
    spinUnlockAddr(sch + SCH_OFF_ALLTHR_LOCK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleJoinAndFreeThreads(sch: UInt64, currentThr: UInt64): Unit {
    let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
    let head = sch + SCH_OFF_ALLTHR_PREV
    while (true) {
        spinLockAddr(sch + SCH_OFF_ALLTHR_LOCK)
        var nd = rawReadU64(head + 8u64)
        var thr = 0u64
        while (nd != head) {
            let candidate = nd - THR_OFF_ALL_PREV
            if (candidate != currentThr) {
                thr = candidate
                dlRemove(nd)
                break
            }
            nd = rawReadU64(nd + 8u64)
        }
        spinUnlockAddr(sch + SCH_OFF_ALLTHR_LOCK)
        if (thr == 0u64) { break }

        let osTid = rawReadU64(thr + THR_OFF_OS_THREAD)
        if (osTid != 0u64 && osTid != selfTid) {
            let _ = rtHook(SCHED_HOOK_PTHREAD_JOIN, osTid, 0u64, 0u64, 0u64)
        }
        let cjt0 = rawReadU64(thr + THR_OFF_CJTHREAD0)
        if (cjt0 != 0u64) {
            allCJThreadRemove(cjt0)
            cjthreadMemFree(cjt0)
        }
        schedFree(thr)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleDrainCJThreads(sch: UInt64, currentCjt: UInt64): Unit {
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) { return }
    var i = 0u64
    while (i < CJT_SHARDS) {
        let shard = inventoryShard(mgr, i)
        let head = shard + SHARD_LIST
        var retired = 0u64
        spinLockAddr(shard)
        var nd = rawReadU64(head + 8u64)
        while (nd != head) {
            let cjt = nd - CJT_OFF_ALL_PREV
            nd = rawReadU64(nd + 8u64)
            if (cjt != currentCjt && rawReadU64(cjt + CJT_OFF_SCHEDULE) == sch) {
                dlRemove(cjt + CJT_OFF_ALL_PREV)
                rawWriteU64(shard + SHARD_COUNT, rawReadU64(shard + SHARD_COUNT) - 1u64)
                rawWriteU64(cjt + CJT_OFF_ALL_NEXT, retired)
                retired = cjt
            }
        }
        spinUnlockAddr(shard)
        // Run destructors outside the lock without rescanning unrelated tasks.
        while (retired != 0u64) {
            let cjt = retired
            retired = rawReadU64(cjt + CJT_OFF_ALL_NEXT)
            cjthreadMemFree(cjt)
        }
        i += 1u64
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleExitMode(sch: UInt64): UInt64 {
    if (sch == 0u64) { return 0u64 }

    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    let currentCjt = tlsGetCJThread()
    let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
    let bootstrapThr = rawReadU64(sch + SCH_OFF_THREAD0)
    let tlsThr = curThread()
    let currentThr = if (tlsThr != 0u64) {
        tlsThr
    } else if (bootstrapThr != 0u64 && rawReadU64(bootstrapThr + THR_OFF_OS_THREAD) == selfTid) {
        // ScheduleNew can be called from a standalone/native thread before a
        // CJThread TLS slot is installed. Treat its bootstrap carrier as the
        // current processor so shutdown does not try to preempt itself.
        bootstrapThr
    } else {
        0u64
    }
    let currentBelongs = currentCjt != 0u64 && rawReadU64(currentCjt + CJT_OFF_SCHEDULE) == sch
    let currentProc = if (currentBelongs) { curProcessor() } else { 0u64 }
    let currentProcFallback = if (!currentBelongs && currentThr != 0u64) {
        rawReadU64(currentThr + THR_OFF_PROCESSOR)
    } else {
        0u64
    }
    let exitProc = if (currentProc != 0u64) { currentProc } else { currentProcFallback }
    let retainedCjt = if (currentBelongs) {
        currentCjt
    } else if (currentThr == bootstrapThr && currentThr != 0u64) {
        rawReadU64(currentThr + THR_OFF_CJTHREAD0)
    } else {
        0u64
    }

    // Match the legacy ordering: stop GC before publishing EXITING, otherwise
    // a GC worker can self-terminate while parked scheduler work still owns a
    // runtime lock needed by the finalizer.
    if (schType == SCHD_TYPE_DEFAULT && g_schedMgrPtr != 0u64) {
        let stopGcFn = rawReadU64(g_schedMgrPtr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_STOP) * 8u64)
        if (stopGcFn != 0u64) {
            let _ = asmCallFn3(stopGcFn, 0u64, 0u64, 0u64)
        }
    }

    if (schType == SCHD_TYPE_DEFAULT) {
        memStU32(unsafe { CPointer<UInt32>(inout g_schedThreadExit) }, 1u32, MEMORY_ORDER_RELEASE)
        let _ = sysFutexWakeAddr(UInt64(unsafe { CPointer<UInt8>(inout g_schedThreadExit).toUIntNative() }), 0x7FFF_FFFFi32)
    }
    closeAdmission(sch)

    if (schType == SCHD_TYPE_DEFAULT) {
        schedLiveNetpollBreak(sch)
        let _ = memAddU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, 1u32)
        let _ = sysFutexWakeAddr(
            UInt64(unsafe { CPointer<UInt8>(inout g_schmonSleepWord).toUIntNative() }),
            0x7FFF_FFFFi32
        )
        if (g_schmonThreadId != 0u64) {
            let _ = rtHook(SCHED_HOOK_PTHREAD_JOIN, g_schmonThreadId, 0u64, 0u64, 0u64)
            g_schmonThreadId = 0u64
        }
    }

    scheduleWakeThreads(sch, currentThr)
    scheduleProcessorsExitFrom(sch, exitProc)
    if (exitProc != 0u64) {
        memStU32(u64ToU32Ptr(exitProc + PROC_OFF_STATE), PROC_STATE_EXITING, MEMORY_ORDER_RELEASE)
    }
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_EXITED, MEMORY_ORDER_RELEASE)

    // All non-current carrier threads have returned after processor exit. Join
    // them before touching their CJThread0 stacks or scheduler-owned storage.
    scheduleJoinAndFreeThreads(sch, currentThr)

    // No worker can touch netpoll after the processor barrier. Free closing
    // descriptors before closing the epoll instance itself.
    schdpollFreeClosingPds(sch)
    let npfd = rawReadU64(sch + SCH_OFF_NP_FD)
    if (npfd != 0u64) {
        let _ = schedLiveNetpollExit(npfd)
        rawWriteU64(sch + SCH_OFF_NP_FD, 0u64)
    }

    // Drain timer nodes as well as their per-processor heaps. The old helper
    // only released the heap backing store and leaked queued timer objects.
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        releaseSpareSlab(procAt(sch, i))
        scheduleTimerExitProc(procAt(sch, i))
        i = i + 1u64
    }

    // Descriptor disposal belongs exclusively to the inventory walk.
    dlInit(sch + SCH_OFF_GFREE_PREV)
    memStU32(u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM), 0u32, MEMORY_ORDER_RELEASE)
    i = 0u64
    while (i < pnum) {
        let p = procAt(sch, i)
        dlInit(p + PROC_OFF_FHEAD_PREV)
        rawWriteU32(p + PROC_OFF_FNUM, 0u32)
        i++
    }
    scheduleDrainCJThreads(sch, retainedCjt)

    let mgr = g_schedMgrPtr
    if (mgr != 0u64) {
        spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
        dlRemove(sch + SCH_OFF_ALL_PREV)
        spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
        if (rawReadU64(mgr + MGR_OFF_DEFAULT_SCH) == sch) {
            rawWriteU64(mgr + MGR_OFF_DEFAULT_SCH, 0u64)
            g_schedManagerAbi.words[0] = 0u64
            g_schedManagerAbi.words[1] = 0u64
        }
    }

    // ScheduleTryExit returns through the current CJThread context after this
    // call, so retaining the current schedule/thread/CJThread is mandatory.
    // External teardown has no current CJThread and can release the complete
    // processor group and bootstrap objects here.
    if (!currentBelongs) {
        let pGroupBase = rawReadU64(sch + SCH_OFF_PROC_GROUP_BASE)
        let pGroup = rawReadU64(sch + SCH_OFF_PROC_GROUP)
        if (pGroupBase != 0u64) { schedFree(pGroupBase) }
        else if (pGroup != 0u64) { schedFree(pGroup) }
        if (currentThr != 0u64 && currentThr == bootstrapThr) {
            let cjt0 = rawReadU64(currentThr + THR_OFF_CJTHREAD0)
            if (cjt0 != 0u64) {
                allCJThreadRemove(cjt0)
                cjthreadMemFree(cjt0)
            }
            schedFree(currentThr)
        }
        if (tlsGetSchedule() == sch) { tlsSetSchedule(0u64) }
        freeScheduleStorage(sch)
    }
    return 0u64
}
