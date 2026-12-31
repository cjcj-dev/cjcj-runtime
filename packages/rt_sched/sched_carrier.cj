// Binding OS threads to scheduler processors.

package rt_sched

import rt_asm.cjTrap
import rt_sys.{sysGetTid, sysFutexWaitRelNanos, sysFutexWakeAddr}
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicFetchOrU32,
    atomicFetchAndU32,
    atomicFetchAddU32 as memAddU32,
    atomicFetchSubU32 as memSubU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicExchangeU64 as memXchgU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procRelease(proc: UInt64): Unit {
    if (proc == 0u64) { return }
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    ackDirect(proc)
    let thr = memLdU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE)
    memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
    if (thr != 0u64) {
        rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
    }
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
        memStU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_EXITING, MEMORY_ORDER_RELEASE)
        notifyExitWaiters()
    } else {
        spinLockAddr(sch + SCH_IDLE_LOCK)
        procFreeBack(sch, proc)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func maskWord(sch: UInt64, index: UInt64, kind: UInt64): CPointer<UInt32> {
    return u64ToU32Ptr(sch + SCH_MASKS + (index >> 5u64) * SCH_MASK_STRIDE + kind)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func maskHas(sch: UInt64, index: UInt64, kind: UInt64): Bool {
    let word = memLdU32(maskWord(sch, index, kind), MEMORY_ORDER_ACQUIRE)
    return (word & (1u32 << UInt32(index & 31u64))) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func maskSet(sch: UInt64, proc: UInt64, kind: UInt64, value: Bool): Unit {
    let index = UInt64(rawReadU32(proc + PROC_OFF_INDEX))
    let bit = 1u32 << UInt32(index & 31u64)
    let word = maskWord(sch, index, kind)
    if (value) { let _ = atomicFetchOrU32(word, bit) }
    else { let _ = atomicFetchAndU32(word, !bit) }
}

// Caller holds SCH_IDLE_LOCK or is initializing the group.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func idlePush(sch: UInt64, proc: UInt64): Unit {
    rawWriteU64(proc + PROC_OFF_IDLE_NEXT, rawReadU64(sch + SCH_IDLE_HEAD))
    rawWriteU64(sch + SCH_IDLE_HEAD, proc)
    maskSet(sch, proc, IDLE_MASK, true)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleLive(sch: UInt64): Bool {
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    return st == SCHD_STATE_RUNNING || st == SCHD_STATE_SUSPENDING
}

// SCH_IDLE_LOCK serializes list membership, all increases of the search
// count, and the decision to release a P. Never post or create under it.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func popLocked(sch: UInt64): UInt64 {
    let p = rawReadU64(sch + SCH_IDLE_HEAD)
    if (p == 0u64) { return 0u64 }
    if (memCasU32(u64ToU32Ptr(p + PROC_OFF_STATE), PROC_STATE_IDLE, PROC_STATE_RUNNING) != PROC_STATE_IDLE) {
        cjTrap()
    }
    rawWriteU64(sch + SCH_IDLE_HEAD, rawReadU64(p + PROC_OFF_IDLE_NEXT))
    rawWriteU64(p + PROC_OFF_IDLE_NEXT, 0u64)
    maskSet(sch, p, IDLE_MASK, false)
    let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), 1u32)
    return p
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procAlloc(sch: UInt64, _: UInt64): UInt64 {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    let p = if (scheduleLive(sch)) { popLocked(sch) } else { 0u64 }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    if (p != 0u64) { wakeSchmon(sch) }
    return p
}

// Caller holds SCH_IDLE_LOCK and has discharged any outstanding need.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procFreeBack(sch: UInt64, proc: UInt64): Unit {
    idlePush(sch, proc)
    memStU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_IDLE, MEMORY_ORDER_RELEASE)
    let _ = memAddU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func installProcessor(thr: UInt64, proc: UInt64): Unit {
    rawWriteU64(thr + THR_OFF_PROCESSOR, proc)
    memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), thr, MEMORY_ORDER_RELEASE)
}

// Only consume after acquiring the post. A detached I/O issuer may still
// be running completion callbacks between assignment and that acquire.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func consumeAssignment(thr: UInt64): Unit {
    let p = rawReadU64(thr + THR_OFF_NEXT_PROC)
    if (p == 0u64) { return }
    rawWriteU64(thr + THR_OFF_NEXT_PROC, 0u64)
    installProcessor(thr, p)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dropSearch(sch: UInt64, thr: UInt64): Unit {
    rawWriteU32(thr + THR_OFF_SEARCHING, 0u32)
    let _ = dropSearch(sch)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dropSearch(sch: UInt64): Bool {
    let old = memSubU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), 1u32)
    if (old == 0u32) { cjTrap() }
    atomicFence(MEMORY_ORDER_SEQ_CST)
    return old == 1u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func resetSpinning(sch: UInt64, thr: UInt64): Unit {
    dropSearch(sch, thr)
    let _ = elect(sch, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procThreadExit(): Unit {
    let thr = curThread()
    if (thr == 0u64) { return }
    let sch = tlsGetSchedule()
    let _ = workerIO(thr, WORKER_IO_EXIT)
    // ScheduleStop runs on a cjthread that still has to finalize the runtime. If
    // the bootstrap carrier returned here, `main` would call exit() and destroy
    // static state underneath it, so carriers of the default schedule park.
    let park = sch != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT &&
        memLdU32(unsafe { CPointer<UInt32>(inout g_schedThreadExit) }, MEMORY_ORDER_ACQUIRE) == 0u32
    if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) {
        dropSearch(sch, thr)
    }
    // Releasing the processor lets the stopper continue: no schedule access after it.
    let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (proc != 0u64) {
        procRelease(proc)
    }
    while (park && memLdU32(unsafe { CPointer<UInt32>(inout g_schedThreadExit) }, MEMORY_ORDER_ACQUIRE) == 0u32) {
        let _ = sysFutexWaitRelNanos(UInt64(unsafe { CPointer<UInt8>(inout g_schedThreadExit).toUIntNative() }), 0u32, 10_000_000_000u64)
    }
    unsafe { CJThreadContextSet(u64ToUnitPtr(thr + THR_OFF_CONTEXT)) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampThreadEntry(thr: UInt64): UInt64 {
    let _ = rtHook(SCHED_HOOK_SET_CJ_PROC_FLAG, 1u64, 0u64, 0u64, 0u64)
    let _ = rtHook(SCHED_HOOK_INSTALL_ALT_STACK, 0u64, 0u64, 0u64, 0u64)
    futexSemWait(thr + THR_OFF_SEM)
    consumeAssignment(thr)
    let cjt0 = rawReadU64(thr + THR_OFF_CJTHREAD0)
    if (cjt0 == 0u64) { return 0u64 }
    let sch = rawReadU64(cjt0 + CJT_OFF_SCHEDULE)
    tlsSetSchedule(sch)
    if (rawReadU64(thr + THR_OFF_PROCESSOR) == 0u64) { return 0u64 }
    rawWriteU64(cjt0 + CJT_OFF_THREAD, thr)
    rawWriteU64(thr + THR_OFF_CJTHREAD, cjt0)
    rawWriteU64(thr + THR_OFF_TID, UInt64(sysGetTid()))
    tlsSetCJThread(cjt0)
    let tls = schedGetTls()
    tlsSetPreemptFlag(0u64)
    rawWriteU64(thr + THR_OFF_PREEMPT_FLAG, tls + UInt64(TLD_PREEMPT_FLAG_OFFSET))
    rawWriteU64(thr + THR_OFF_PREEMPT_REQ, tls + 48u64) // offsetof(ThreadLocalData, pollingWord)
    unsafe { CJThreadContextGet(u64ToUnitPtr(thr + THR_OFF_CONTEXT)) }
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (st == SCHD_STATE_RUNNING || st == SCHD_STATE_SUSPENDING) {
        processorScheduleLoop()
    }
    if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) {
        dropSearch(sch, thr)
    }
    procRelease(rawReadU64(thr + THR_OFF_PROCESSOR))
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocSchedulerStack(sch: UInt64): UInt64 {
    // Scheduler frames never grow and run timer, netpoll and worker hooks.
    let size = rawReadU64(sch + SCH_OFF_STK_SIZE)
    return cjthreadMemAlloc(sch, if (size < 131072u64) { 131072u64 } else { size }, false)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadCreate(sch: UInt64): UInt64 {
    let thr = schedCalloc(THR_TOTAL_ALLOC)
    if (thr == 0u64) { return 0u64 }
    let cjt0 = allocSchedulerStack(sch)
    if (cjt0 == 0u64) {
        schedFree(thr)
        return 0u64
    }
    cjthread0Make(cjt0)
    dlInit(thr + THR_OFF_LINK_PREV)
    dlInit(thr + THR_OFF_ALL_PREV)
    rawWriteU32(thr + THR_OFF_STATE, THR_STATE_INIT)
    rawWriteU64(thr + THR_OFF_CJTHREAD0, cjt0)
    rawWriteU32(thr + THR_OFF_SEM, 0u32)
    let thrStk = rawReadU64(sch + SCH_OFF_THR_STK_SIZE)
    let entryFn: CFunc<(UInt64) -> UInt64> = schedTrampThreadEntry
    let err = rtHook(SCHED_HOOK_PTHREAD_CREATE, thr + THR_OFF_OS_THREAD, thrStk, UInt64(CPointer<Unit>(entryFn).toUIntNative()), thr)
    if (err != 0u64) {
        cjthreadMemFree(cjt0)
        schedFree(thr)
        return 0u64
    }
    spinLockAddr(sch + SCH_OFF_ALLTHR_LOCK)
    dlPushTail(sch + SCH_OFF_ALLTHR_PREV, thr + THR_OFF_ALL_PREV)
    spinUnlockAddr(sch + SCH_OFF_ALLTHR_LOCK)
    return thr
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func takeIdleThreadLocked(sch: UInt64): UInt64 {
    if (dlIsEmpty(sch + SCH_OFF_THR_HEAD_PREV)) { return 0u64 }
    let nd = rawReadU64(sch + SCH_OFF_THR_HEAD_NEXT)
    dlRemove(nd)
    let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_THR_FREE_NUM), 1u32)
    return nd - THR_OFF_LINK_PREV
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadAlloc(sch: UInt64): UInt64 {
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_THR_FREE_NUM), MEMORY_ORDER_ACQUIRE) > 0u32) {
        spinLockAddr(sch + SCH_OFF_THR_LOCK)
        let idle = takeIdleThreadLocked(sch)
        spinUnlockAddr(sch + SCH_OFF_THR_LOCK)
        if (idle != 0u64) { return idle }
    }
    if (g_workerHook == 0u64) { return threadCreate(sch) }
    // procRelease can precede publication to the idle list. Reserve a
    // worker separately so this gap cannot grow the pool. Bound workers
    // cannot dispatch other tasks and are excluded until they unbind.
    let count = u64ToU32Ptr(sch + SCH_OFF_UNBOUND_WORKERS)
    // One additional M can be blocked in epoll without a P.
    let limit = rawReadU32(sch + SCH_OFF_PROC_NUM) + 1u32
    if (memAddU32(count, 1u32) >= limit) {
        let _ = memSubU32(count, 1u32)
        return 0u64
    }
    let created = threadCreate(sch)
    if (created == 0u64) { let _ = memSubU32(count, 1u32) }
    return created
}

// A bound carrier or syscall retake can give up a P with local work.
// Publish that work before the idle mask hides it from thieves.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func publishLocalWork(sch: UInt64, proc: UInt64): Unit {
    let next = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), 0u64)
    if (next != 0u64) { let _ = schGlobalQueuePushOne(sch, next) }
    let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
    var buf = VArray<UInt64, $32>(repeat: 0u64)
    let ptr = unsafe { CPointer<UInt64>(inout buf) }
    while (true) {
        let n = runqGrab(dq, ptr, 32u64)
        if (n == 0u64) { return }
        let _ = schGlobalQueuePushList(sch, UInt64(ptr.toUIntNative()), UInt32(n))
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func notifyExitWaiters(): Unit {
    let _ = memAddU32(unsafe { CPointer<UInt32>(inout g_schedExitEpoch) }, 1u32)
    let _ = sysFutexWakeAddr(UInt64(unsafe { CPointer<UInt8>(inout g_schedExitEpoch).toUIntNative() }), 0x7FFF_FFFFi32)
}

const BIND_SEARCH = 1u32
const BIND_BURST = 2u32
const BIND_DONATE = 3u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func startLocked(sch: UInt64): Unit {
    rawWriteU32(sch + SCH_STARTING, rawReadU32(sch + SCH_STARTING) + 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func admitDonation(sch: UInt64): Bool {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    let live = scheduleLive(sch)
    if (live) { startLocked(sch) }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    return live
}

// Last schedule access for the binder. The receiver may already have
// dispatched, retired or transferred this P to yet another M.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func finishStart(sch: UInt64): Unit {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    let left = rawReadU32(sch + SCH_STARTING) - 1u32
    rawWriteU32(sch + SCH_STARTING, left)
    let notify = left == 0u32 && !scheduleLive(sch)
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    if (notify) { notifyExitWaiters() }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func closeAdmission(sch: UInt64): Unit {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_EXITING, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_NEED_SPINNING), 0u32, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_RETRY), 0u32, MEMORY_ORDER_RELEASE)
    while (rawReadU32(sch + SCH_STARTING) != 0u32) {
        let epoch = memLdU32(unsafe { CPointer<UInt32>(inout g_schedExitEpoch) }, MEMORY_ORDER_ACQUIRE)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        let _ = sysFutexWaitRelNanos(UInt64(unsafe { CPointer<UInt8>(inout g_schedExitEpoch).toUIntNative() }), epoch, 1_000_000u64)
        spinLockAddr(sch + SCH_IDLE_LOCK)
    }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    atomicFence(MEMORY_ORDER_SEQ_CST)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ackDirectLocked(sch: UInt64, proc: UInt64): Unit {
    rawWriteU32(proc + PROC_DIRECT, 0u32)
    rawWriteU32(sch + SCH_DIRECT, rawReadU32(sch + SCH_DIRECT) - 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ackDirect(proc: UInt64): Unit {
    if (rawReadU32(proc + PROC_DIRECT) == 0u32) { return }
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    spinLockAddr(sch + SCH_IDLE_LOCK)
    ackDirectLocked(sch, proc)
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
}

// T -> L is the sole nested acquisition. A registering carrier either
// appears in our second probe or observes the durable retry after T.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func bindReserved(sch: UInt64, proc: UInt64, reason: UInt32): Bool {
    var thr = threadAlloc(sch)
    let drained = thr == 0u64 && reason == BIND_DONATE
    if (thr == 0u64) {
        if (drained) { publishLocalWork(sch, proc) }
        spinLockAddr(sch + SCH_OFF_THR_LOCK)
        thr = takeIdleThreadLocked(sch)
        if (thr == 0u64) {
            spinLockAddr(sch + SCH_IDLE_LOCK)
            let live = scheduleLive(sch)
            let retry = u64ToU32Ptr(sch + SCH_RETRY)
            let notify = live && memLdU32(retry, MEMORY_ORDER_ACQUIRE) == 0u32
            if (live) {
                memStU32(retry, 1u32, MEMORY_ORDER_RELEASE)
                memStU32(u64ToU32Ptr(sch + SCH_NEED_SPINNING), 0u32, MEMORY_ORDER_RELEASE)
            }
            if (reason == BIND_SEARCH) { let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), 1u32) }
            if (reason == BIND_BURST) { ackDirectLocked(sch, proc) }
            if (live) { procFreeBack(sch, proc) }
            else { memStU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_EXITING, MEMORY_ORDER_RELEASE) }
            spinUnlockAddr(sch + SCH_IDLE_LOCK)
            spinUnlockAddr(sch + SCH_OFF_THR_LOCK)
            atomicFence(MEMORY_ORDER_SEQ_CST)
            if (live) { schedLiveNetpollBreak(sch) }
            if (notify) { signalSchmon() }
            finishStart(sch)
            return false
        }
        spinUnlockAddr(sch + SCH_OFF_THR_LOCK)
    }
    rawWriteU64(thr + THR_OFF_NEXT_PROC, proc)
    rawWriteU32(thr + THR_OFF_SEARCHING, if (reason == BIND_SEARCH) { 1u32 } else { 0u32 })
    futexSemPost(thr + THR_OFF_SEM)
    if (drained) { wakeAfterEnqueue(sch) }
    finishStart(sch)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadSleepLoop(thr: UInt64): Unit {
    let sch = tlsGetSchedule()
    while (true) {
        // A bound task or syscall retake can detach this thread from its
        // processor while it still owns completions for other tasks.
        if (memLdU32(u64ToU32Ptr(thr + THR_OFF_SEM), MEMORY_ORDER_ACQUIRE) == 0u32 &&
            workerIO(thr, WORKER_IO_IDLE)) { continue }
        futexSemWait(thr + THR_OFF_SEM)
        consumeAssignment(thr)
        let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
            procThreadExit()
        }
        if (rawReadU64(thr + THR_OFF_PROCESSOR) != 0u64) {
            return
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadStop(sch: UInt64): Unit {
    let thr = curThread()
    if (thr == 0u64) { return }
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_INIT, MEMORY_ORDER_RELAXED)
    spinLockAddr(sch + SCH_OFF_THR_LOCK)
    dlPushHead(sch + SCH_OFF_THR_HEAD_PREV, thr + THR_OFF_LINK_PREV)
    let _ = memAddU32(u64ToU32Ptr(sch + SCH_OFF_THR_FREE_NUM), 1u32)
    spinUnlockAddr(sch + SCH_OFF_THR_LOCK)
    atomicFence(MEMORY_ORDER_SEQ_CST)
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT && probeDemand(sch)) {
        let _ = elect(sch, 0u64)
    }
    threadSleepLoop(thr)
}
