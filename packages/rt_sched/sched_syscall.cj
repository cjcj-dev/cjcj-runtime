// Releasing and reacquiring processors across blocking calls.

package rt_sched

import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicStoreU64 as memStU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSyscallEnter(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    if (thr == 0u64) { return 0u64 }
    let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (proc == 0u64) { return 0u64 }
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_SYSCALL, MEMORY_ORDER_RELEASE)
    memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
    rawWriteU64(thr + THR_OFF_OLD_PROC, proc)
    rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
    memStU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_SYSCALL, MEMORY_ORDER_RELEASE)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSyscallExit0(cjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(cjt)
    returnFromTask(cjt)
    let thr = curThread()
    let mutatorPtr = rawReadU64(cjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(cjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(cjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_READY, MEMORY_ORDER_RELEASE)
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let boundThr = rawReadU64(cjt + CJT_OFF_BOUND_THR)
    let proc = procAlloc(sch, 0u64)
    if (boundThr != 0u64) {
        let tls = schedGetTls()
        if (proc != 0u64) {
            rawWriteU64(thr + THR_OFF_PROCESSOR, proc)
            memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), thr, MEMORY_ORDER_RELEASE)
        } else {
            rawWriteU64(thr + THR_OFF_CJTHREAD, rawReadU64(thr + THR_OFF_CJTHREAD0))
            rawWriteU64(cjt + CJT_OFF_THREAD, 0u64)
            let _ = schGlobalQueuePushOne(sch, cjt)
            let _ = schedLiveProcessorWake(sch, 0u64)
            // Never push a bound carrier onto the unbound idle list via threadStop(sch).
            threadSleepLoop(thr)
        }
        let flg = rawReadU32(cjt + CJT_OFF_FLAGS)
        rawWriteU32(cjt + CJT_OFF_FLAGS, flg & (!CJT_FLAG_AWAITING_FIRST))
        if (g_workerHook == 0u64) { memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED) }
        rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(cjt))
        if (mutatorPtr != 0u64) {
            let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
            let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
        }
        unsafe {
            CJThreadExecute(u64ToUnitPtr(cjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, cjt))))
        }
        return 0u64
    }
    if (proc == 0u64) {
        rawWriteU64(thr + THR_OFF_CJTHREAD, rawReadU64(thr + THR_OFF_CJTHREAD0))
        rawWriteU64(cjt + CJT_OFF_THREAD, 0u64)
        let _ = schGlobalQueuePushOne(sch, cjt)
        let _ = schedLiveProcessorWake(sch, 0u64)
        threadStop(sch)
    } else {
        rawWriteU64(thr + THR_OFF_PROCESSOR, proc)
        memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), thr, MEMORY_ORDER_RELEASE)
        let enq = procEnqueue(proc, cjt, false)
        if (enq >= 0i32) { wakeAfterEnqueue(sch) }
    }
    processorScheduleLoop()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSyscallExit(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let savedErrno = rtHook(SCHED_HOOK_READ_ERRNO, 0u64, 0u64, 0u64, 0u64)
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    let oldP = rawReadU64(thr + THR_OFF_OLD_PROC)
    rawWriteU64(thr + THR_OFF_OLD_PROC, 0u64)
    if (oldP != 0u64 && memCasU32(u64ToU32Ptr(oldP + PROC_OFF_STATE), PROC_STATE_SYSCALL, PROC_STATE_RUNNING) == PROC_STATE_SYSCALL) {
        rawWriteU64(thr + THR_OFF_PROCESSOR, oldP)
        memStU64(u64ToU64Ptr(oldP + PROC_OFF_THREAD), thr, MEMORY_ORDER_RELEASE)
        memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
        let _ = rtHook(SCHED_HOOK_WRITE_ERRNO, savedErrno, 0u64, 0u64, 0u64)
        return 0u64
    }
    let exit0Fn: CFunc<(UInt64) -> UInt64> = schedTrampSyscallExit0
    let depth = workerCall(MN_SUSPEND_SAFE, 0u64, 0u64)
    unsafe {
        CJThreadMcall(CPointer<Unit>(exit0Fn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    let _ = workerCall(MN_RESTORE_SAFE, depth, 0u64)
    let _ = rtHook(SCHED_HOOK_WRITE_ERRNO, savedErrno, 0u64, 0u64, 0u64)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWakeIdleBeforeBlock(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    if (sch == 0u64 || rawReadU64(cjt + CJT_OFF_THREAD) == 0u64) { return 0u64 }
    wakeAfterEnqueue(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveEnterTaskResultWait(): Bool {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return false }
    if (memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE) != CJTHREAD_STATE_RUNNING) {
        return false
    }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    if (thr == 0u64 || rawReadU64(thr + THR_OFF_PROCESSOR) == 0u64) {
        return false
    }
    let _ = schedLiveWakeIdleBeforeBlock()
    let _ = schedLiveSyscallEnter()
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExitTaskResultWait(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    if (memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE) != CJTHREAD_STATE_SYSCALL) {
        return 0u64
    }
    return schedLiveSyscallExit()
}
