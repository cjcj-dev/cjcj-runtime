// Scheduler accessors, hook registration and diagnostics.

package rt_sched

import rt_asm.{asmCallFn3, asmCpuTicks}
import rt_mem.{
    rawWriteU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemCopy,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicLoadU64 as memLdU64,
    atomicCasValU64 as memCasU64,
    atomicExchangeU64 as memXchgU64,
    atomicFetchAddU64 as memAddU64,
    atomicFetchSubU64 as memSubU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveThreadId(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    var id = rawReadU64(cjt + CJT_OFF_ID)
    if (id == CJTHREAD_UNASSIGNED_ID) {
        id = nextThreadId()
        rawWriteU64(cjt + CJT_OFF_ID, id)
    }
    return id
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetId(cjt: UInt64): UInt64 {
    if (cjt == 0u64) { return 0u64 }
    var id = rawReadU64(cjt + CJT_OFF_ID)
    if (id == CJTHREAD_UNASSIGNED_ID) {
        id = nextThreadId()
        rawWriteU64(cjt + CJT_OFF_ID, id)
    }
    return id
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetId(cjt: UInt64, id: UInt64): UInt64 {
    if (cjt != 0u64 && rawReadU64(cjt + CJT_OFF_ID) == CJTHREAD_UNASSIGNED_ID) {
        rawWriteU64(cjt + CJT_OFF_ID, id)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetHandle(): UInt64 { return tlsGetCJThread() }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetArg(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_ARG_START) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetMutator(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_MUTATOR) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetMutator(mutatorPtr: UInt64): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt != 0u64) { rawWriteU64(cjt + CJT_OFF_MUTATOR, mutatorPtr) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetMutatorOf(cjt: UInt64): UInt64 {
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_MUTATOR) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetMutatorOf(cjt: UInt64, mutatorPtr: UInt64): UInt64 {
    if (cjt != 0u64) { rawWriteU64(cjt + CJT_OFF_MUTATOR, mutatorPtr) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetParkedMutator(cjt: UInt64): UInt64 {
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_PARKED_MUT) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetParkedMutator(cjt: UInt64, mutatorPtr: UInt64): UInt64 {
    if (cjt != 0u64) { rawWriteU64(cjt + CJT_OFF_PARKED_MUT, mutatorPtr) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadIsDefaultSchedule(cjt: UInt64): Bool {
    if (cjt == 0u64) { return false }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    return sch != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetCreatorFrame(outPtr: UInt64): UInt64 {
    if (outPtr == 0u64) { return 0u64 }
    let cjt = tlsGetCJThread()
    if (cjt == 0u64 || (rawReadU32(cjt + CJT_OFF_FLAGS) & CJT_FLAG_THREAD0) != 0u32) {
        rawWriteU64(outPtr + 0u64, 0u64)
        rawWriteU64(outPtr + 8u64, 0u64)
        rawWriteU64(outPtr + 16u64, 0u64)
        return 0u64
    }
    rawWriteU64(outPtr + 0u64, rawReadU64(cjt + CJT_OFF_CREATOR_PC))
    rawWriteU64(outPtr + 8u64, rawReadU64(cjt + CJT_OFF_CREATOR_FD))
    rawWriteU64(outPtr + 16u64, rawReadU64(cjt + CJT_OFF_CREATOR_LN))
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCarrierWakeIfNotSearching(cjt: UInt64): UInt64 {
    if (cjt == 0u64) { return 0u64 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    wakeAfterEnqueue(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcClaimNextForTail(donorCjt: UInt64, outProcPtr: UInt64): UInt64 {
    if (donorCjt == 0u64) { return 0u64 }
    let thr = rawReadU64(donorCjt + CJT_OFF_THREAD)
    if (thr == 0u64) { return 0u64 }
    let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (proc == 0u64) { return 0u64 }
    let next = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), 0u64)
    if (next == 0u64) { return 0u64 }
    if (outProcPtr != 0u64) { rawWriteU64(outProcPtr, proc) }
    return next
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAwaitingFirst(cjt: UInt64): Bool {
    if (cjt == 0u64) { return false }
    return (rawReadU32(cjt + CJT_OFF_FLAGS) & CJT_FLAG_AWAITING_FIRST) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcRestoreNextAfterTail(proc: UInt64, nextCjt: UInt64): UInt64 {
    if (proc == 0u64 || nextCjt == 0u64) { return 0u64 }
    let sch = rawReadU64(nextCjt + CJT_OFF_SCHEDULE)
    if (proc != ownedProcessor(sch) || memCasU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), 0u64, nextCjt) != 0u64) {
        let _ = schGlobalQueuePushOne(sch, nextCjt)
    }
    wakeAfterEnqueue(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRunResolveCycle(fnPtr: UInt64): UInt64 {
    let mgr = ensureMgr()
    let postTask = rawReadU64(mgr + MGR_OFF_POST_TASK_FN)
    if (postTask == 0u64 || fnPtr == 0u64) { return 0u64 }
    while (asmCallFn3(postTask, fnPtr, 0u64, 0u64) == 0u64) {}
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetName(cjt: UInt64): UInt64 {
    return if (cjt != 0u64) { cjt + CJT_OFF_NAME } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetName(cjt: UInt64, namePtr: UInt64, len: UInt64): UInt64 {
    if (cjt == 0u64 || namePtr == 0u64) { return 0u64 }
    let n = if (len > CJTHREAD_NAME_SIZE - 1u64) { CJTHREAD_NAME_SIZE - 1u64 } else { len }
    rawMemCopy(cjt + CJT_OFF_NAME, namePtr, n)
    rawWriteU8(cjt + CJT_OFF_NAME + n, 0u8)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetState(cjt: UInt64): Int32 {
    if (cjt == 0u64) { return -1i32 }
    return Int32(memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetState(cjt: UInt64, state: Int32): UInt64 {
    if (cjt != 0u64 && state >= 0i32 && state <= 4i32) {
        memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), UInt32(state), MEMORY_ORDER_RELEASE)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadHasLiveMutator(): Bool {
    let cjt = tlsGetCJThread()
    return cjt != 0u64 && rawReadU64(cjt + CJT_OFF_MUTATOR) != 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLivePreemptOffAdd(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return ERRNO_SCHD_PREEMPT_CNT_INVALID }
    let c = rawReadU32(cjt + CJT_OFF_PREEMPT_OFF)
    if (c == 0xFFFF_FFFFu32) { return ERRNO_SCHD_PREEMPT_CNT_INVALID }
    rawWriteU32(cjt + CJT_OFF_PREEMPT_OFF, c + 1u32)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLivePreemptOffSub(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return ERRNO_SCHD_PREEMPT_CNT_INVALID }
    let c = rawReadU32(cjt + CJT_OFF_PREEMPT_OFF)
    if (c == 0u32) { return ERRNO_SCHD_PREEMPT_CNT_INVALID }
    rawWriteU32(cjt + CJT_OFF_PREEMPT_OFF, c - 1u32)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCanSpin(): Bool {
    let sch = tlsGetSchedule()
    if (sch == 0u64) { return false }
    let pnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    if (pnum <= 1u32) { return false }
    // Match the C++ ProcessorCanSpin policy: spinning is useful only when
    // another processor is actually running.  A free/searching processor can
    // run the owner or the handoff, while spinning on an oversubscribed
    // schedule only delays the scheduler and amplifies contention.
    let freeNum = UInt64(memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE))
    let searchingNum = UInt64(memLdU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), MEMORY_ORDER_ACQUIRE))
    if (UInt64(pnum - 1u32) <= freeNum + searchingNum) { return false }
    let proc = curProcessor()
    if (proc == 0u64) { return false }
    if (memLdU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), MEMORY_ORDER_RELAXED) != 0u64) { return false }
    if (!dequeIsEmpty(CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE)))) { return false }
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMicros(): UInt64 {
    return UInt64(schedMonotonicNanos()) / 1000u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetTlsHookRegister(fnPtr: UInt64): Int32 {
    if (fnPtr != 0u64 && g_getTlsFunc != 0u64) { return ERRNO_SCHD_HOOK_REGISTED }
    g_getTlsFunc = fnPtr
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdHookRegister(fnPtr: UInt64, hookType: UInt32): Int32 {
    if (hookType >= SCHD_HOOK_COUNT) { return ERRNO_SCHD_HOOK_INVALID }
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_HOOK_BASE + UInt64(hookType) * 8u64, fnPtr)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveDestructorHookRegister(fnPtr: UInt64): Int32 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_DESTRUCTOR_FN, fnPtr)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMutatorStatusHookRegister(fnPtr: UInt64): Int32 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_MUT_STATUS_FN, fnPtr)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetCJThreadScheduler(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_SCHEDULE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetSchedulerState(state: Int32): UInt64 {
    let sch = tlsGetSchedule()
    if (sch != 0u64) {
        spinLockAddr(sch + SCH_IDLE_LOCK)
        memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), UInt32(state), MEMORY_ORDER_RELEASE)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        if (UInt32(state) == SCHD_STATE_RUNNING) { probeStartup(sch) }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleSetToCurrentThread(sch: UInt64): UInt64 {
    tlsSetSchedule(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleGetType(sch: UInt64): Int32 {
    if (sch == 0u64) { return SCHD_TYPE_DEFAULT }
    return Int32(rawReadU32(sch + SCH_OFF_TYPE))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleGetProcessorNum(): UInt32 {
    let sch = tlsGetSchedule()
    if (sch != 0u64) { return rawReadU32(sch + SCH_OFF_PROC_NUM) }
    let defSch = g_schedManagerAbi.words[1]
    if (defSch != 0u64) { return rawReadU32(defSch + SCH_OFF_PROC_NUM) }
    return 1u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleAnyCJThreadOrTimer(): Bool {
    let sch = g_schedManagerAbi.words[1]
    if (sch == 0u64) { return false }
    if (scheduleHasAnyWork(sch)) { return true }
    return timerAnyExistenceInSchedule(sch)
}

// `CJTHREAD_PSTATE_*` (`schedule.h`)
public const CJTHREAD_PSTATE_ALL: Int32 = 0i32
public const CJTHREAD_PSTATE_BLOCKING: Int32 = 1i32

// Each native carrier owns one managed thread and one OS thread outside
// the M:N lists. A GC saferegion alone does not imply a blocking wait.
var g_liveCarriers = 0u64
var g_blockedCarriers = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCarrierCount(): UInt64 {
    return memLdU64(unsafe { CPointer<UInt64>(inout g_liveCarriers) }, MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedCarrierWait(blocked: Bool): Unit {
    let tls = schedGetTls()
    if (tls == 0u64 || rawReadU64(tls + UInt64(TLD_SCHEDULE_OFFSET)) != tls + CARRIER_SCHEDULE) { return }
    let cjt = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
    let state = u64ToU32Ptr(cjt + CJT_OFF_STATE)
    let count = unsafe { CPointer<UInt64>(inout g_blockedCarriers) }
    if (blocked) {
        memStU32(state, CJTHREAD_STATE_PENDING, MEMORY_ORDER_RELEASE)
        let _ = memAddU64(count, 1u64)
    } else {
        let _ = memSubU64(count, 1u64)
        memStU32(state, CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedDetachCarrier(): Unit {
    let _ = memSubU64(unsafe { CPointer<UInt64>(inout g_liveCarriers) }, 1u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleCJThreadCountPublic(countType: Int32): UInt64 {
    let mgr = g_schedMgrPtr
    var count = if (countType == CJTHREAD_PSTATE_BLOCKING) {
        memLdU64(unsafe { CPointer<UInt64>(inout g_blockedCarriers) }, MEMORY_ORDER_ACQUIRE)
    } else { schedCarrierCount() }
    if (mgr == 0u64) { return count }
    var i = 0u64
    while (i < CJT_SHARDS) {
        let shard = inventoryShard(mgr, i)
        spinLockAddr(shard)
        let head = shard + SHARD_LIST
        var nd = rawReadU64(head + 8u64)
        while (nd != head) {
            let cjt = nd - CJT_OFF_ALL_PREV
            let st = memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE)
            if (st != CJTHREAD_STATE_IDLE && (countType != CJTHREAD_PSTATE_BLOCKING || st == CJTHREAD_STATE_PENDING)) {
                count += 1u64
            }
            nd = rawReadU64(nd + 8u64)
        }
        spinUnlockAddr(shard)
        i += 1u64
    }
    return count
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleRunningOSThreadCount(): UInt64 {
    let mgr = g_schedMgrPtr
    var total = schedCarrierCount()
    if (mgr == 0u64) { return total }
    spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
    let head = mgr + MGR_OFF_ALL_SCH_PREV
    var nd = rawReadU64(head + 8u64)
    while (nd != head) {
        let s = nd - SCH_OFF_ALL_PREV
        let n = UInt64(rawReadU32(s + SCH_OFF_PROC_NUM))
        var i = 0u64
        while (i < n) {
            if (memLdU32(u64ToU32Ptr(procAt(s, i) + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE) == PROC_STATE_RUNNING) {
                total += 1u64
            }
            i += 1u64
        }
        nd = rawReadU64(nd + 8u64)
    }
    spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
    return total
}

// Logging & Trace Stubs + EventHandler Registration

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLogRegister(logFn: UInt64, enable: Bool, level: Int32): UInt64 {
    g_logFunc = logFn
    g_logEnable = if (enable) { 1u64 } else { 0u64 }
    g_logLevel = UInt64(level)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLogInfoWritable(): Bool {
    return g_logLevel >= 1u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLogWrite(level: Int32, errCode: UInt32, fileName: UInt64, line: UInt16, fmt: UInt64): UInt64 {
    let _ = errCode; let _ = fileName; let _ = line; let _ = fmt
    if (level == 4i32) {
        let _ = rtHook(SCHED_HOOK_ABORT, 0u64, 0u64, 0u64, 0u64)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRegisterEventHandler(postTask: UInt64, higherPrio: UInt64): UInt64 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_POST_TASK_FN, postTask)
    rawWriteU64(mgr + MGR_OFF_HIGHER_PRIO_FN, higherPrio)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRegisterStackInfo(updateFn: UInt64): UInt64 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_UPDATE_STK_FN, updateFn)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRegisterArkVM(vm: UInt64): UInt64 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_ARK_VM, vm)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStartTrace(traceType: UInt16): Bool {
    let _ = traceType
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStopTrace(): Bool { return false }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveDumpTrace(lenOut: UInt64): UInt64 {
    if (lenOut != 0u64) { rawWriteU32(lenOut, 0u32) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleTraceEvent(ev: UInt32, skip: Int32, cjt: UInt64, argNum: Int32): UInt64 {
    let _ = ev
    let _ = skip
    let _ = cjt
    let _ = argNum
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleRecursiveLockCreate(mutexPtr: UInt64): Int32 {
    if (mutexPtr == 0u64) { return -1i32 }
    return Int32(rtHook(SCHED_HOOK_PTHREAD_MUTEX_INIT, mutexPtr, 1u64, 0u64, 0u64))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCurrentNanotimeGet(): UInt64 {
    return UInt64(schedMonotonicNanos())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCurrentCPUTicks(): UInt64 {
    return asmCpuTicks()
}
