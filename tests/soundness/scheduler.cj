package rt_sched

import rt_mem.{rawReadU32, rawReadU64, rawWriteU32, rawWriteU64}
import rt_sys.{sysEventfd2, sysClose, EPOLLIN}

var testTls = VArray<UInt64, $128>(repeat: 0u64)

@C
func getTestTls(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return UInt64(unsafe { CPointer<UInt64>(inout testTls).toUIntNative() })
}

// Record the real handoff without starting an OS thread.
@C
func testHook(_: UInt64, _: UInt64, _: UInt64): UInt64 { return 0u64 }

public func testSchedule(): UInt64 {
    let get: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = getTestTls
    g_getTlsFunc = UInt64(CPointer<Unit>(get).toUIntNative())
    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = testHook
    let addr = UInt64(CPointer<Unit>(hook).toUIntNative())
    schedInstallWorkers(addr, addr)
    var attr = VArray<UInt64, $16>(repeat: 0u64)
    let ptr = UInt64(unsafe { CPointer<UInt64>(inout attr).toUIntNative() })
    let _ = schedLiveScheduleAttrInitWithParams(ptr, 128u64, 64u64, 1u32, true, false)
    let sch = schedLiveScheduleNew(SCHD_TYPE_DEFAULT, ptr)
    rawWriteU32(sch + SCH_OFF_STATE, SCHD_STATE_RUNNING)
    return sch
}

@C
func workerCap(): Int32 {
    let sch = testSchedule()
    let np = ensureSchNetpoll(sch)
    if (np == 0u64 || threadAlloc(sch) == 0u64) { return 1i32 }
    procRelease(curProcessor())
    rawWriteU32(np + NP_CONSUMER, NP_BLOCKING)
    let _ = schGlobalQueuePushOne(sch, tlsGetCJThread())
    wakeAfterEnqueue(sch)
    if (rawReadU32(np + NP_BREAK_PENDING) != 1u32) { return 2i32 }
    if (rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 1u32) { return 3i32 }
    if (rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 0u32) { return 4i32 }
    return 0i32
}

// Put the retiring worker on the list after threadAlloc's initial probe,
// then force the same rollback as a cap rejection.
@C
func retireDuringCreate(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let sch = tlsGetSchedule()
    dlPushHead(sch + SCH_OFF_THR_HEAD_PREV, curThread() + THR_OFF_LINK_PREV)
    rawWriteU32(sch + SCH_OFF_THR_FREE_NUM, 1u32)
    return 1u64
}

@C
func idleHandoff(): Int32 {
    let sch = testSchedule()
    let p = curProcessor()
    procRelease(p)
    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = retireDuringCreate
    g_createWorker = UInt64(CPointer<Unit>(hook).toUIntNative())
    let _ = schGlobalQueuePushOne(sch, tlsGetCJThread())
    wakeAfterEnqueue(sch)
    if (curProcessor() != p || rawReadU32(curThread() + THR_OFF_SEM) != 1u32) { return 1i32 }
    if (rawReadU32(curThread() + THR_OFF_SEARCHING) != 1u32 ||
        rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 1u32) { return 2i32 }
    return 0i32
}

@C
func boundCarriers(): Int32 {
    let sch = testSchedule()
    let p = curProcessor()
    let work = schedCalloc(CJT_TOTAL_ALLOC)
    let _ = procEnqueue(p, work, false)
    var i = 0i32
    while (i < 2i32) {
        if (schedLiveBindOSThread() != 0i32) { return 1i32 }
        rawWriteU64(curThread() + THR_OFF_PROCESSOR, 0u64)
        rawWriteU64(p + PROC_OFF_THREAD, 0u64)
        if (!threadAllocBindProcessor(p, false)) { return 2i32 }
        let thr = rawReadU64(p + PROC_OFF_THREAD)
        let task = rawReadU64(thr + THR_OFF_CJTHREAD0)
        rawWriteU64(task + CJT_OFF_THREAD, thr)
        tlsSetCJThread(task)
        i++
    }
    if (curProcessor() != p || rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 0u32) { return 3i32 }
    if (nextRunnable(p) != work) { return 4i32 }
    if (schedLiveBindOSThread() != 0i32 || schedLiveUnbindOSThread() != 0i32) { return 5i32 }
    // One more unbound poller fits, but another dispatcher does not.
    if (threadAlloc(sch) == 0u64 || threadAlloc(sch) != 0u64) { return 6i32 }
    return 0i32
}

@C
func detachedCompletion(): Int32 {
    let sch = testSchedule()
    let task = schedCalloc(CJT_TOTAL_ALLOC)
    rawWriteU64(task + CJT_OFF_SCHEDULE, sch)
    rawWriteU32(task + CJT_OFF_STATE, CJTHREAD_STATE_PENDING)
    procRelease(curProcessor())
    // Like the ring issuer, still on the scheduler but unable to run the task.
    if (schedLiveCJThreadReadyForBroadcast(task, sch)) { return 1i32 }
    if (rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 1u64 ||
        rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 0u32) { return 2i32 }
    return 0i32
}

public func checkCallback(sch: UInt64): (UInt64, UInt64) {
    let fd = sysEventfd2(0u32, 0i32).valI32()
    let pd = schedLiveSchdpollNotifyAdd(fd, Int32(EPOLLIN), 1u64, 0u64)
    if (pd == 0u64) { return (0u64, 0u64) }
    let info = rawReadU64(pd + PD_OFF_CB_ARG)
    if (schedLiveSchdpollNotifyDel(fd, pd) != 0i32) { return (0u64, 0u64) }
    let _ = sysClose(fd)
    return (pd, info)
}

public func reapCallback(sch: UInt64): Unit {
    var buf = VArray<UInt64, $2>(repeat: 0u64)
    let out = UInt64(unsafe { CPointer<UInt64>(inout buf).toUIntNative() })
    let _ = schedLiveSchdpollAcquire(sch, out, 2u32, 0i32)
}

public func exchangePermits(incoming: UInt64, outgoing: UInt64): Unit {
    var i = 0u32
    while (i < 10000u32) {
        futexSemWait(incoming)
        futexSemWait(incoming)
        futexSemPost(outgoing)
        futexSemPost(outgoing)
        i++
    }
}
