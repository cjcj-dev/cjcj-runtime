// Parking, wakeups, batch injection and cooperative rescheduling.

package rt_sched

import rt_asm.asmCallFn3
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicLoadU64 as memLdU64,
    atomicFetchAddU64 as memAddU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadParkInForeign(cjt: UInt64, cbFn: UInt64, arg: UInt64): Int32 {
    unsafe { CJThreadContextGet(u64ToUnitPtr(cjt + CJT_OFF_CONTEXT)) }
    let mutatorPtr = rawReadU64(cjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(cjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(cjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_PRE_SLEEP, MEMORY_ORDER_SEQ_CST)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_PENDING, MEMORY_ORDER_RELEASE)
    if (cbFn != 0u64) {
        let err = Int32(asmCallFn3(cbFn, arg, cjt, 0u64))
        if (err != 0i32) {
            memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED)
            rawWriteU32(cjt + CJT_OFF_RESULT, UInt32(err))
            memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
            let tls = schedGetTls()
            if (mutatorPtr != 0u64) {
                let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
                let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
            }
            return err
        }
    }
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_SLEEP, MEMORY_ORDER_SEQ_CST)
    futexSemWait(thr + THR_OFF_SEM)
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED)
    let tls = schedGetTls()
    if (mutatorPtr != 0u64) {
        let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadPark(cbFn: UInt64, traceEv: UInt32, arg: UInt64): Int32 {
    let _ = traceEv
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return ERRNO_SCHD_CJTHREAD_NULL }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        return schedLiveCJThreadParkInForeign(cjt, cbFn, arg)
    }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    let cjt0 = rawReadU64(thr + THR_OFF_CJTHREAD0)
    rawWriteU64(cjt0 + CJT_OFF_FUNC, cbFn)
    rawWriteU64(cjt0 + CJT_OFF_ARG_START, arg)
    rawWriteU32(cjt + CJT_OFF_RESULT, 0u32)
    rawWriteU64(cjt + CJT_OFF_POLL_OWNER, rawReadU64(thr + THR_OFF_PROCESSOR))
    let mparkFn: CFunc<(UInt64) -> UInt64> = schedTrampMpark
    let depth = workerCall(MN_SUSPEND_SAFE, 0u64, 0u64)
    unsafe {
        CJThreadMcall(CPointer<Unit>(mparkFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    let _ = workerCall(MN_RESTORE_SAFE, depth, 0u64)
    rawWriteU64(cjt + CJT_OFF_POLL_OWNER, 0u64)
    return Int32(rawReadU32(cjt + CJT_OFF_RESULT))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadReadyForBroadcast(cjt: UInt64, deferWakeSch: UInt64): Bool {
    if (cjt == 0u64) { return false }
    let stPtr = u64ToU32Ptr(cjt + CJT_OFF_STATE)
    if (memCasU32(stPtr, CJTHREAD_STATE_PENDING, CJTHREAD_STATE_READY) != CJTHREAD_STATE_PENDING) {
        return false
    }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        let _ = schedLiveProcessorWake(sch, 0u64)
        return false
    }
    let local = ownedProcessor(sch)
    if (local != 0u64) {
        let enq = procEnqueue(local, cjt, false)
        if (enq < 0i32) { return false }
        // Only a P owner can dispatch a single completion itself. A detached
        // ring issuer still has scheduler TLS but must wake a dispatcher.
        if (sch == deferWakeSch) { return true }
    } else {
        let _ = schGlobalQueuePushOne(sch, cjt)
    }
    wakeAfterEnqueue(sch)
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadReady(cjt: UInt64): UInt64 {
    let _ = schedLiveCJThreadReadyForBroadcast(cjt, 0u64)
    return 0u64
}

// One speculative wake. A failed locked idle lookup records need without
// advertising a searcher. At lock boundaries need implies S == F == 0.
const ELECT_STOP = 0u32
const ELECT_NEED = 1u32
const ELECT_RETRY = 2u32
const ELECT_COVERED = 3u32
const ELECT_STARTED = 4u32
const ELECT_OWNED = 5u32

const BATCH_WAKE_LIMIT: UInt32 = 4u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAddBatch(listPtr: UInt64, num: UInt32): Int32 {
    if (listPtr != 0u64 && num != 0u32) { injectRuns(listPtr, UInt64(num), curProcessor()) }
    return 0i32
}

// Identify each homogeneous run before publishing any pointer in it.
// Poll readiness already owns the PENDING -> READY transition.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func injectRuns(base: UInt64, count: UInt64, owner: UInt64): Unit {
    var i = 0u64
    while (i < count) {
        let start = i
        let first = rawReadU64(base + i * 8u64)
        i++
        if (first == 0u64) { continue }
        let sch = rawReadU64(first + CJT_OFF_SCHEDULE)
        while (i < count) {
            let task = rawReadU64(base + i * 8u64)
            if (task == 0u64 || rawReadU64(task + CJT_OFF_SCHEDULE) != sch) { break }
            i++
        }
        inject(sch, owner, base + start * 8u64, i - start)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func inject(sch: UInt64, owner: UInt64, base: UInt64, n: UInt64): Unit {
    let kind = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (kind == SCHD_TYPE_FOREIGN) { wakeAfterEnqueue(sch); return }
    let idle = UInt64(memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE))
    var prefix = n
    if (owner != 0u64 && owner == ownedProcessor(sch)) {
        var half = if (kind == SCHD_TYPE_DEFAULT) { (n + 1u64) / 2u64 } else { 0u64 }
        if (half > PROC_RUNQ_CAP / 2u64) { half = PROC_RUNQ_CAP / 2u64 }
        prefix = if (n - half < idle) { n - half } else { idle }
    }
    if (prefix != 0u64) { let _ = schGlobalQueuePushList(sch, base, UInt32(prefix)) }
    var copied = 0u64
    if (prefix < n) {
        let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(owner + PROC_OFF_DEQUE))
        copied = runqPutBatch(dq, u64ToU64Ptr(base + prefix * 8u64), n - prefix)
        if (prefix + copied < n) {
            let _ = schGlobalQueuePushList(sch, base + (prefix + copied) * 8u64, UInt32(n - prefix - copied))
        }
    }
    atomicFence(MEMORY_ORDER_SEQ_CST)
    let burst = n - copied >= 4u64 && 3u64 * idle > 2u64 * UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let _ = wakeProcessors(sch, owner, if (burst) { BATCH_WAKE_LIMIT } else { 1u32 })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveResched(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0i32 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        return 0i32
    }
    if (rawReadU64(cjt + CJT_OFF_BOUND_THR) != 0u64) {
        return 0i32
    }
    let mreschedFn: CFunc<(UInt64) -> UInt64> = schedTrampMresched
    let depth = workerCall(MN_SUSPEND_SAFE, 0u64, 0u64)
    unsafe {
        CJThreadMcall(CPointer<Unit>(mreschedFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    let _ = workerCall(MN_RESTORE_SAFE, depth, 0u64)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTryResched(): Int32 {
    let p = curProcessor()
    if (p == 0u64) { return 0i32 }
    let overload = memLdU64(u64ToU64Ptr(p + PROC_OFF_SCHED_CNT), MEMORY_ORDER_RELAXED) - memLdU64(u64ToU64Ptr(p + PROC_OFF_LAST_SCHED_CNT), MEMORY_ORDER_RELAXED)
    if (overload > 100u64 && (overload % 100u64) != 0u64) {
        return 1i32
    }
    return schedLiveResched()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLivePreemptResched(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64 || (rawReadU32(cjt + CJT_OFF_FLAGS) & CJT_FLAG_THREAD0) != 0u32) { return 0u64 }
    if (tlsGetPreemptFlag() != PREEMPT_DO_FLAG) { return 0u64 }
    tlsSetPreemptFlag(0u64)
    if (rawReadU32(cjt + CJT_OFF_PREEMPT_OFF) != 0u32) { return 0u64 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let _ = memAddU64(u64ToU64Ptr(sch + SCH_OFF_PREEMPT_CNT), 1u64)
    let _ = schedLiveResched()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadWait(): UInt64 {
    let _ = schedLiveCJThreadPark(0u64, 0u32, 0u64)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadResumeAndWait(readyCjt: UInt64): UInt64 {
    let thr = curThread()
    if (thr == 0u64) { return 0u64 }
    let cjt0 = rawReadU64(thr + THR_OFF_CJTHREAD0)
    rawWriteU64(cjt0 + CJT_OFF_ARG_START, readyCjt)
    let mrawFn: CFunc<(UInt64) -> UInt64> = schedTrampMraw
    let depth = workerCall(MN_SUSPEND_SAFE, 0u64, 0u64)
    unsafe {
        CJThreadMcall(CPointer<Unit>(mrawFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    let _ = workerCall(MN_RESTORE_SAFE, depth, 0u64)
    return 0u64
}
