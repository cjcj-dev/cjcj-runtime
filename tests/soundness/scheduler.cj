package rt_sched

import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64, atomicLoadAcquireU32, atomicStoreReleaseU32}
import rt_sys.{sysEventfd2, sysClose, EPOLLIN, KernelTimespec, sysNanosleep, vmemCommitAnon, vmemRelease}

@FastNative
foreign func pthread_join(id: UInt64, result: CPointer<UInt64>): Int32

var testTls = VArray<UInt64, $128>(repeat: 0u64)

@C
func getTestTls(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return UInt64(unsafe { CPointer<UInt64>(inout testTls).toUIntNative() })
}

// Record the real handoff without starting an OS thread.
@C
func testHook(_: UInt64, _: UInt64, _: UInt64): UInt64 { return 0u64 }

public func testSchedule(): UInt64 { return makeTestSchedule(1u32) }

func makeTestSchedule(processors: UInt32): UInt64 {
    let get: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = getTestTls
    g_getTlsFunc = UInt64(CPointer<Unit>(get).toUIntNative())
    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = testHook
    let addr = UInt64(CPointer<Unit>(hook).toUIntNative())
    schedInstallWorkers(addr, addr)
    var attr = VArray<UInt64, $16>(repeat: 0u64)
    let ptr = UInt64(unsafe { CPointer<UInt64>(inout attr).toUIntNative() })
    let _ = schedLiveScheduleAttrInitWithParams(ptr, 128u64, 64u64, processors, true, false)
    let sch = schedLiveScheduleNew(SCHD_TYPE_DEFAULT, ptr)
    if (sch != 0u64) { rawWriteU32(sch + SCH_OFF_STATE, SCHD_STATE_RUNNING) }
    return sch
}

@C
func batchWakeLimit(): Int32 {
    let sch = makeTestSchedule(16u32)
    let ptr = testTasks(sch, 16u64)
    let _ = schedLiveCJThreadAddBatch(ptr, 8u32)
    if (rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 1u32 || rawReadU32(sch + SCH_DIRECT) != 3u32 ||
        rawReadU32(sch + SCH_STARTING) != 0u32 || rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 11u32 ||
        rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 4u64) { return 1i32 }
    let _ = schedLiveCJThreadAddBatch(ptr + 64u64, 8u32)
    if (rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 11u32 || rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 8u64 ||
        dequeApproxLen(CPointer<WorkStealDeque>(u64ToU8Ptr(curProcessor() + PROC_OFF_DEQUE))) != 8u64) { return 2i32 }
    let direct = procAt(sch, 12u64)
    if (rawReadU32(direct + PROC_DIRECT) != 1u32) { return 3i32 }
    ackDirect(direct)
    ackDirect(direct)
    if (rawReadU32(sch + SCH_DIRECT) != 2u32) { return 4i32 }
    return 0i32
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
    if (curProcessor() != 0u64 || rawReadU64(curThread() + THR_OFF_NEXT_PROC) != p ||
        rawReadU32(curThread() + THR_OFF_SEM) != 1u32) { return 1i32 }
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
        if (!admitDonation(sch) || !bindReserved(sch, p, BIND_DONATE)) { return 2i32 }
        let thr = rawReadU64(sch + SCH_OFF_ALLTHR_PREV) - THR_OFF_ALL_PREV
        if (rawReadU64(p + PROC_OFF_THREAD) != 0u64 || rawReadU64(thr + THR_OFF_NEXT_PROC) != p ||
            rawReadU32(thr + THR_OFF_SEM) != 1u32) { return 7i32 }
        futexSemWait(thr + THR_OFF_SEM)
        consumeAssignment(thr)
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

func registerIdleCarrier(sch: UInt64): Unit {
    dlPushHead(sch + SCH_OFF_THR_HEAD_PREV, curThread() + THR_OFF_LINK_PREV)
    rawWriteU32(sch + SCH_OFF_THR_FREE_NUM, 1u32)
}

func checkDispatch(sch: UInt64, task: UInt64): Bool {
    let thr = curThread()
    if (curProcessor() != 0u64 || rawReadU64(thr + THR_OFF_NEXT_PROC) == 0u64 ||
        rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 0u32 ||
        rawReadU32(sch + SCH_OFF_THR_FREE_NUM) != 0u32 || rawReadU32(thr + THR_OFF_SEM) != 1u32 ||
        rawReadU32(thr + THR_OFF_SEARCHING) != 1u32) { return false }
    futexSemWait(thr + THR_OFF_SEM)
    consumeAssignment(thr)
    if (nextRunnable(curProcessor()) != task || scheduleHasAnyWork(sch)) { return false }
    dropSearch(sch, thr)
    return rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) == 0u32 && rawReadU32(thr + THR_OFF_SEM) == 0u32
}

public func checkSearchRollback(sch: UInt64, batch: Bool, early: Bool): Bool {
    let p = curProcessor()
    let thr = curThread()
    if (!early) {
        if (!tryRetire(sch, p, thr)) { return false }
        registerIdleCarrier(sch)
    }
    let saved = tlsGetCJThread()
    tlsSetCJThread(0u64)
    var task = schedCalloc(CJT_TOTAL_ALLOC)
    rawWriteU64(task + CJT_OFF_SCHEDULE, sch)
    if (batch) {
        rawWriteU32(task + CJT_OFF_STATE, CJTHREAD_STATE_READY)
        let _ = schedLiveCJThreadAddBatch(UInt64(unsafe { CPointer<UInt64>(inout task).toUIntNative() }), 1u32)
    } else {
        rawWriteU32(task + CJT_OFF_STATE, CJTHREAD_STATE_PENDING)
        let _ = schedLiveCJThreadReady(task)
    }
    tlsSetCJThread(saved)
    if (rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 1u64) { return false }
    if (!early) { return checkDispatch(sch, task) }
    // Coalesced locked misses leave no phantom searcher. Even with N=1
    // the prospective retiree consumes need without surrendering its P.
    wakeAfterEnqueue(sch)
    if (rawReadU32(sch + SCH_NEED_SPINNING) != 1u32 || rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 0u32 ||
        tryRetire(sch, p, thr) || rawReadU32(sch + SCH_NEED_SPINNING) != 0u32 ||
        rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 1u32 || curProcessor() != p) { return false }
    if (nextRunnable(p) != task || scheduleHasAnyWork(sch)) { return false }
    dropSearch(sch, thr)
    return true
}

public func checkMonitorRescue(sch: UInt64): Bool {
    // Exhaust the worker quota and fail a handoff with both runnext and
    // deque work. Neither task may disappear behind the idle mask.
    if (threadAlloc(sch) == 0u64) { return false }
    let p = curProcessor()
    let task = schedCalloc(CJT_TOTAL_ALLOC)
    let other = schedCalloc(CJT_TOTAL_ALLOC)
    let _ = procEnqueue(p, task, false)
    let _ = procEnqueue(p, other, false)
    rawWriteU64(curThread() + THR_OFF_PROCESSOR, 0u64)
    rawWriteU64(p + PROC_OFF_THREAD, 0u64)
    if (!admitDonation(sch) || bindReserved(sch, p, BIND_DONATE) || rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 2u64) { return false }
    // Bounded search retries must return the P and the last reservation.
    wakeAfterEnqueue(sch)
    if (rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 0u32 ||
        rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 1u32) { return false }
    // Make one carrier available without another producer or timer.
    registerIdleCarrier(sch)
    schmonRescueWork(sch)
    if (curProcessor() != 0u64 || rawReadU64(curThread() + THR_OFF_NEXT_PROC) != p) { return false }
    let first = procGlobalRead(sch, p, false)
    if (first != task && first != other) { return false }
    return checkDispatch(sch, if (first == task) { other } else { task })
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

func testTasks(sch: UInt64, n: UInt64): UInt64 {
    let buf = schedCalloc(8u64 * n)
    var i = 0u64
    while (i < n) {
        let task = schedCalloc(CJT_TOTAL_ALLOC)
        rawWriteU64(task + CJT_OFF_SCHEDULE, sch)
        rawWriteU32(task + CJT_OFF_STATE, CJTHREAD_STATE_READY)
        rawWriteU64(buf + 8u64 * i, task)
        i++
    }
    return buf
}

public func checkScheduleStorage(n: UInt32): Bool {
    let sch = makeTestSchedule(n)
    if (sch == 0u64) { return false }
    let base = rawReadU64(sch + SCH_ALLOC_BASE)
    if (base == 0u64 || sch % 128u64 != 0u64 || sch < base || sch - base >= 128u64) { return false }
    let mgr = ensureMgr()
    if (mgr == 0u64 || mgr % 128u64 != 0u64) { return false }
    var i = 0u64
    while (i < UInt64(n)) {
        let p = procAt(sch, i)
        if (p % 128u64 != 0u64 || p != procAt(sch, 0u64) + i * PROC_TOTAL_SIZE ||
            (p + PROC_OFF_DEQUE) % 128u64 != 0u64 ||
            (p + PROC_OFF_DEQUE + UInt64(DEQUE_TOP_BYTE_OFFSET)) % 128u64 != 0u64 ||
            (p + PROC_OFF_DEQUE + UInt64(DEQUE_BOTTOM_BYTE_OFFSET)) % 128u64 != 0u64 ||
            rawReadU64(p + PROC_OFF_DEQUE) != p + PROC_OFF_DEQUE + 8u64 ||
            rawReadU64(p + PROC_OFF_DEQUE + 8u64) != p + PROC_OFF_DEQUE_BUF ||
            rawReadU64(p + PROC_OFF_DEQUE + 16u64) != 511u64 ||
            rawReadU64(p + PROC_OFF_DEQUE + 24u64) != 512u64) { return false }
        let idleAddr = UInt64(maskWord(sch, i, IDLE_MASK).toUIntNative())
        let timerAddr = UInt64(maskWord(sch, i, TIMER_MASK).toUIntNative())
        if (idleAddr % 128u64 != 0u64 || timerAddr % 128u64 != 0u64 || timerAddr - idleAddr != 128u64) {
            return false
        }
        if (maskHas(sch, i, IDLE_MASK) != (i != 0u64) || maskHas(sch, i, TIMER_MASK)) { return false }
        maskSet(sch, p, TIMER_MASK, true)
        if (!maskHas(sch, i, TIMER_MASK) || maskHas(sch, i, IDLE_MASK) != (i != 0u64)) { return false }
        i++
    }
    while (i > 0u64) {
        i--
        if (!maskHas(sch, i, TIMER_MASK)) { return false }
        maskSet(sch, procAt(sch, i), TIMER_MASK, false)
    }
    tlsSetCJThread(0u64)
    tlsSetSchedule(0u64)
    let _ = schedLiveScheduleNonDefaultFree(sch)
    return true
}

public func checkFailedSchedule(): Bool {
    let previous = g_schedManagerAbi.words[1]
    return makeTestSchedule(33u32) == 0u64 && tlsGetCJThread() == 0u64 &&
        tlsGetSchedule() == 0u64 && g_schedManagerAbi.words[1] == previous
}

@C
func remoteRetry(): Int32 {
    let sch = makeTestSchedule(2u32)
    let p = curProcessor()
    if (threadAlloc(sch) == 0u64 || threadAlloc(sch) == 0u64) { return 1i32 }
    let task = rawReadU64(testTasks(sch, 1u64))
    let _ = schedLiveProcessorLocalWrite(task, false)
    if (rawReadU32(sch + SCH_RETRY) != 1u32 || rawReadU32(sch + SCH_STARTING) != 0u32 ||
        rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 0u32 || rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 1u32 ||
        rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 0u64 || schmonDelay(sch, 10000000u64) != 1000000u64) { return 2i32 }
    schmonRescueWork(sch)
    if (rawReadU32(sch + SCH_RETRY) == 0u32) { return 3i32 }
    let thr = rawReadU64(sch + SCH_OFF_ALLTHR_PREV) - THR_OFF_ALL_PREV
    dlPushHead(sch + SCH_OFF_THR_HEAD_PREV, thr + THR_OFF_LINK_PREV)
    rawWriteU32(sch + SCH_OFF_THR_FREE_NUM, 1u32)
    schmonRescueWork(sch)
    if (rawReadU32(sch + SCH_RETRY) != 0u32 || rawReadU64(thr + THR_OFF_PROCESSOR) != 0u64 ||
        rawReadU32(thr + THR_OFF_SEM) != 1u32) { return 4i32 }
    futexSemWait(thr + THR_OFF_SEM)
    consumeAssignment(thr)
    let other = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (other == 0u64 || procStealFrom(other, p, false, thr + THR_POLL_READY) != 0u64 ||
        procStealFrom(other, p, true, thr + THR_POLL_READY) != task || scheduleHasAnyWork(sch)) { return 5i32 }
    dropSearch(sch, thr)
    return 0i32
}

@C
func retireProbe(): Int32 {
    let sch = makeTestSchedule(2u32)
    let p = curProcessor()
    let thr = curThread()
    let remote = procAlloc(sch, 0u64)
    let tasks = testTasks(sch, 2u64)
    if (!beginSearch(sch, thr)) { return 1i32 }
    // Publish after the last steal. S suppresses both producer wakes.
    let _ = procEnqueue(remote, rawReadU64(tasks), false)
    wakeAfterEnqueue(sch)
    let _ = procEnqueue(remote, rawReadU64(tasks + 8u64), false)
    wakeAfterEnqueue(sch)
    if (!tryRetire(sch, p, thr) || !probeDemand(sch) || elect(sch, thr) != ELECT_OWNED) { return 2i32 }
    if (nextRunnable(curProcessor()) != rawReadU64(tasks) ||
        nextRunnable(curProcessor()) != rawReadU64(tasks + 8u64) || scheduleHasAnyWork(sch)) { return 3i32 }
    if (!tryRetire(sch, curProcessor(), thr) || probeDemand(sch)) { return 4i32 }
    return 0i32
}

@C
func batchFairness(): Int32 {
    let sch = testSchedule()
    let p = curProcessor()
    let tasks = testTasks(sch, 518u64)
    let next = rawReadU64(tasks)
    let _ = procEnqueue(p, next, false)
    // Hole, 512 FIFO entries and 4 global overflow entries.
    rawWriteU64(tasks + 8u64, 0u64)
    let _ = schedLiveCJThreadAddBatch(tasks + 8u64, 517u32)
    if (rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 4u64 || nextRunnable(p) != rawReadU64(tasks + 514u64 * 8u64)) { return 1i32 }
    rawWriteU64(p + PROC_OFF_SCHED_CNT, 31u64)
    if (nextRunnable(p) != rawReadU64(tasks + 16u64) || rawReadU64(p + PROC_OFF_SCHED_CNT) != 32u64 ||
        nextRunnable(p) != next) { return 2i32 }
    let _ = schedLiveCJThreadAddBatch(tasks + 16u64, 1u32)
    let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(p + PROC_OFF_DEQUE))
    var item = 0u64
    var i = 3u64
    while (i <= 514u64) {
        let idx = if (i == 514u64) { 2u64 } else { i }
        if (runqGrab(dq, unsafe { CPointer<UInt64>(inout item) }, 1u64) != 1u64 ||
            item != rawReadU64(tasks + idx * 8u64)) { return 3i32 }
        i++
    }
    while (i < 518u64) {
        if (procGlobalRead(sch, p, false) != rawReadU64(tasks + i * 8u64)) { return 4i32 }
        i++
    }
    return if (scheduleHasAnyWork(sch)) { 5i32 } else { 0i32 }
}

@C
func globalSplice(): Int32 {
    let sch = testSchedule()
    let p = curProcessor()
    let tasks = testTasks(sch, 76u64)
    let head = sch + SCH_OFF_RUNQ_PREV
    // Holes at the start, in the middle and at the end never reach the list.
    rawWriteU64(tasks, 0u64)
    rawWriteU64(tasks + 32u64, 0u64)
    rawWriteU64(tasks + 72u64, 0u64)
    let _ = schGlobalQueuePushList(sch, tasks, 10u32)
    let _ = schGlobalQueuePushList(sch, tasks, 1u32)
    if (rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 7u64 || !checkLinks(head, 7u32)) { return 1i32 }
    let _ = schGlobalQueuePushList(sch, tasks + 80u64, 66u32)
    if (rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 73u64 || !checkLinks(head, 73u32)) { return 2i32 }
    // One task is returned, 63 move to the local queue and 9 stay global, all in FIFO order.
    if (procGlobalRead(sch, p, true) != rawReadU64(tasks + 8u64)) { return 3i32 }
    if (rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 9u64 || !checkLinks(head, 9u32)) { return 4i32 }
    let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(p + PROC_OFF_DEQUE))
    var item = 0u64
    var i = 2u64
    while (i < 76u64) {
        let want = rawReadU64(tasks + i * 8u64)
        if (want != 0u64) {
            if (i >= 67u64) {
                item = procGlobalRead(sch, p, false)
            } else if (runqGrab(dq, unsafe { CPointer<UInt64>(inout item) }, 1u64) != 1u64) {
                return 5i32
            }
            if (item != want) { return 6i32 }
        }
        i++
    }
    return if (scheduleHasAnyWork(sch) || !checkLinks(head, 0u32)) { 7i32 } else { 0i32 }
}

func checkLinks(head: UInt64, count: UInt32): Bool {
    var node = head
    var i = 0u32
    while (i <= count) {
        let next = rawReadU64(node + 8u64)
        if (next == 0u64 || rawReadU64(next) != node || (next == head) != (i == count)) { return false }
        node = next
        i++
    }
    return true
}

@C
func freeSplice(): Int32 {
    let sch = testSchedule()
    let p = curProcessor()
    let tasks = testTasks(sch, 64u64)
    var i = 0u32
    while (i < 64u32) {
        let task = rawReadU64(tasks + UInt64(i) * 8u64)
        rawWriteU32(task + CJT_OFF_STATE, CJTHREAD_STATE_IDLE)
        procFreelistPut(p, task)
        i++
        let local = if (i == 64u32) { 32u32 } else { i }
        if (rawReadU32(p + PROC_OFF_FNUM) != local || !checkLinks(p + PROC_OFF_FHEAD_PREV, local) ||
            rawReadU32(sch + SCH_OFF_GFREE_NUM) != i - local || !checkLinks(sch + SCH_OFF_GFREE_PREV, i - local)) { return 1i32 }
    }
    while (i != 0u32) {
        i--
        let idx = if (i >= 32u32) { i } else { 31u32 - i }
        if (procFreelistGet(p) != rawReadU64(tasks + UInt64(idx) * 8u64) ||
            !checkLinks(p + PROC_OFF_FHEAD_PREV, i % 32u32)) { return 2i32 }
    }
    return if (procFreelistGet(p) != 0u64 || !checkLinks(sch + SCH_OFF_GFREE_PREV, 0u32)) { 3i32 } else { 0i32 }
}

@C
func deadlineReset(): Int32 {
    let sch = testSchedule()
    let np = ensureSchNetpoll(sch)
    let node = schedCalloc(TN_SIZE)
    let fn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = testHook
    let callback = UInt64(CPointer<Unit>(fn).toUIntNative())
    let ddl = UInt64(schedMonotonicNanos()) + 50000000u64
    rawWriteU32(np + NP_CONSUMER, NP_BLOCKING)
    rawWriteU64(np + NP_POLL_UNTIL, ddl)
    if (!schedArmDeadlineAt(node, ddl + 1000u64, callback, node) ||
        rawReadU32(np + NP_BREAK_PENDING) != 0u32 || timerEarliest(sch) != ddl + 1000u64) { return 1i32 }
    schedDrainDeadline(node)
    if (!schedArmDeadlineAt(node, ddl - 1000u64, callback, node) ||
        rawReadU32(np + NP_BREAK_PENDING) != 1u32 || timerEarliest(sch) != ddl - 1000u64) { return 2i32 }
    schedDrainDeadline(node)
    rawWriteU32(np + NP_CONSUMER, 0u32)
    let _ = schedLiveSchdpollAcquire(sch, curThread() + THR_POLL_READY, POLL_READY_MAX, 0i32)
    if (rawReadU32(np + NP_BREAK_PENDING) != 0u32) { return 3i32 }
    return 0i32
}

@C
func twoSearchers(): Int32 {
    let sch = makeTestSchedule(3u32)
    let thr = curThread()
    let p = curProcessor()
    let other = threadAlloc(sch)
    let p2 = procAlloc(sch, 0u64)
    installProcessor(other, p2)
    let remote = procAlloc(sch, 0u64)
    if (!beginSearch(sch, thr) || !beginSearch(sch, other)) { return 1i32 }
    if (!tryRetire(sch, p, thr) || rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 1u32) { return 2i32 }
    // Work appears between the first retirement and the last dispatch.
    let task = rawReadU64(testTasks(sch, 1u64))
    let _ = procEnqueue(remote, task, true)
    wakeAfterEnqueue(sch)
    registerIdleCarrier(sch)
    resetSpinning(sch, other)
    if (rawReadU64(thr + THR_OFF_NEXT_PROC) != p || rawReadU32(thr + THR_OFF_SEM) != 1u32 ||
        rawReadU64(p + PROC_OFF_THREAD) != 0u64) { return 3i32 }
    // Detached completion in the interval between the post and wait.
    let pending = rawReadU64(testTasks(sch, 1u64))
    rawWriteU32(pending + CJT_OFF_STATE, CJTHREAD_STATE_PENDING)
    if (schedLiveCJThreadReadyForBroadcast(pending, sch) || localWork(p) ||
        rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 1u64) { return 4i32 }
    futexSemWait(thr + THR_OFF_SEM)
    consumeAssignment(thr)
    if (nextRunnable(p) != pending || nextRunnable(p) != task || scheduleHasAnyWork(sch)) { return 5i32 }
    dropSearch(sch, thr)
    return 0i32
}

@C
func burstBoundary(): Int32 {
    let sch = makeTestSchedule(12u32)
    let tasks = testTasks(sch, 16u64)
    let _ = schedLiveCJThreadAddBatch(tasks, 4u32)
    let _ = schedLiveCJThreadAddBatch(tasks + 32u64, 4u32)
    if (rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 1u32 || rawReadU32(sch + SCH_DIRECT) != 0u32 ||
        rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 4u64 || rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 10u32) { return 1i32 }
    let _ = procAlloc(sch, 0u64)
    let _ = procAlloc(sch, 0u64)
    let _ = schedLiveCJThreadAddBatch(tasks + 64u64, 8u32)
    if (rawReadU32(sch + SCH_DIRECT) != 0u32 || rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 8u32 ||
        rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 8u64) { return 2i32 }
    return 0i32
}

@C
func burstRollback(): Int32 {
    let sch = makeTestSchedule(16u32)
    rawWriteU32(sch + SCH_OFF_UNBOUND_WORKERS, 16u32)
    let _ = schedLiveCJThreadAddBatch(testTasks(sch, 8u64), 8u32)
    if (rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 1u32 || rawReadU32(sch + SCH_DIRECT) != 0u32 ||
        rawReadU32(sch + SCH_STARTING) != 0u32 || rawReadU32(sch + SCH_OFF_PROC_FREE_NUM) != 14u32 ||
        rawReadU32(sch + SCH_RETRY) != 1u32 || rawReadU64(sch + SCH_OFF_RUNQ_NUM) != 4u64) { return 1i32 }
    closeAdmission(sch)
    if (elect(sch, 0u64) != ELECT_STOP || rawReadU32(sch + SCH_RETRY) != 0u32) { return 2i32 }
    let worker = rawReadU64(sch + SCH_OFF_ALLTHR_PREV) - THR_OFF_ALL_PREV
    futexSemWait(worker + THR_OFF_SEM)
    consumeAssignment(worker)
    dropSearch(sch, worker)
    procRelease(rawReadU64(worker + THR_OFF_PROCESSOR))
    return if (rawReadU32(sch + SCH_OFF_THR_SEARCH_NUM) != 0u32) { 3i32 } else { 0i32 }
}

@C
func countDeadline(arg: UInt64, _: UInt64, _: UInt64): UInt64 {
    rawWriteU64(arg, rawReadU64(arg) + 1u64)
    return 0u64
}

@C
func expiredDeadline(): Int32 {
    let sch = testSchedule()
    let node = schedCalloc(TN_SIZE)
    let fn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = countDeadline
    let callback = UInt64(CPointer<Unit>(fn).toUIntNative())
    var calls = 0u64
    let arg = UInt64(unsafe { CPointer<UInt64>(inout calls).toUIntNative() })
    var now = UInt64(schedMonotonicNanos())
    let clock = UInt64(unsafe { CPointer<UInt64>(inout now).toUIntNative() })
    if (timerCalcDeadline(now, !0u64) != !0u64 || timerCalcDeadline(!0u64 - 2u64, 1u64) != !0u64 - 1u64) { return 1 }
    if (!schedArmDeadline(node, !0u64, callback, arg) || timerEarliest(sch) != !0u64) { return 2 }
    schedDrainDeadline(node)
    // Reset a stopped, still heaped node, then reuse it after removal.
    if (!schedArmDeadlineAt(node, now - 1u64, callback, arg)) { return 3 }
    timerTriggerProc(curProcessor(), clock)
    if (calls != 1u64 || timerEarliest(sch) != 0u64) { return 4 }
    if (!schedArmDeadlineAt(node, now, callback, arg)) { return 5 }
    timerTriggerProc(curProcessor(), clock)
    if (calls != 2u64) { return 6 }
    if (!schedArmDeadlineAt(node, 0u64, callback, arg)) { return 7 }
    timerTriggerProc(curProcessor(), clock)
    if (calls != 3u64 || timerEarliest(sch) != 0u64) { return 8 }
    return 0
}

// Regression test: cjthreadInitFields slab poisoning must
// restrict to [120..352) and keep CARRIER_CONTEXT..CARRIER_STACK_GUARD [352..472) zero.
@C
func poisonPreservesCarrierContext(): Int32 {
    let sch = testSchedule()
    if (sch == 0u64) { return 1i32 }
    g_schedPoisonSlab = 1u64
    let cjt = schedLiveTestStackCJThreadNew(sch)
    if (cjt == 0u64) { return 2i32 }
    cjthreadInitFields(cjt, 0u64, 0u32, 0u64)
    // Padding at +120 must be poisoned (non-zero).
    if (rawReadU64(cjt + CJT_TLS + 120u64) == 0u64) { return 3i32 }
    // CARRIER_CONTEXT (+352), CARRIER_GROW_REQUEST (+448), OHOS UI stack (+456),
    // and CARRIER_STACK_GUARD (+464) must remain zero-initialized.
    var off = 352u64
    while (off < 472u64) {
        if (rawReadU64(cjt + CJT_TLS + off) != 0u64) { return 4i32 }
        off += 8u64
    }
    return 0i32
}

// Regression test: schedLiveWaitqueuePark with null CJThread returns
// ERRNO_SCHD_CJTHREAD_NULL without locking or deadlocking the waitqueue.
@C
func waitqueueParkNoCjthread(): Int32 {
    let get: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = getTestTls
    g_getTlsFunc = UInt64(CPointer<Unit>(get).toUIntNative())
    tlsSetCJThread(0u64)

    var wqBuf = VArray<UInt64, $8>(repeat: 0u64)
    let wq = UInt64(unsafe { CPointer<UInt64>(inout wqBuf).toUIntNative() })
    if (schedLiveWaitqueueNew(wq) != 0i32) { return 1i32 }

    // Untimed park without CJThread must fail immediately and leave wq unlocked & empty.
    if (schedLiveWaitqueuePark(wq, LLONG_MAX_I64, 0u64, 0u64, false) != ERRNO_SCHD_CJTHREAD_NULL) {
        return 2i32
    }
    if (rawReadU32(wq + WQ_OFF_LOCK) != 0u32 || rawReadU32(wq + WQ_OFF_NWAIT) != 0u32 ||
        rawReadU64(wq + WQ_OFF_HEAD_NEXT) != 0u64) {
        return 3i32
    }

    // Timed park without CJThread must also fail immediately without locking wq.
    if (schedLiveWaitqueuePark(wq, 1_000_000i64, 0u64, 0u64, true) != ERRNO_SCHD_CJTHREAD_NULL) {
        return 4i32
    }
    if (rawReadU32(wq + WQ_OFF_LOCK) != 0u32 || rawReadU32(wq + WQ_OFF_NWAIT) != 0u32) {
        return 5i32
    }

    // Must be able to acquire wq lock cleanly via WakeAll (no deadlock).
    if (schedLiveWaitqueueWakeAll(wq, 0u64, 0u64) != 0i32) { return 6i32 }
    return 0i32
}

// Regression test: SIG_MAX_HANDLERS raised to 64 and overflow returns explicit error.
@C
func signalHandlerCapError(): Int32 {
    var sa = VArray<UInt64, $20>(repeat: 0u64)
    let saAddr = UInt64(unsafe { CPointer<UInt64>(inout sa).toUIntNative() })
    let testSig = 10i32 // SIGUSR1
    var i: UInt32 = 0u32
    while (i < 64u32) {
        rawWriteU64(saAddr, 0x1000u64 + UInt64(i) * 8u64)
        if (schedLiveSignalAddHandler(testSig, saAddr) != 0u64) { return 1i32 }
        i = i + 1u32
    }
    if (schedLiveSignalHandlerCount(testSig) != 64u32) { return 2i32 }
    // 65th registration must fail with explicit non-zero error code.
    rawWriteU64(saAddr, 0x9000u64)
    if (schedLiveSignalAddHandler(testSig, saAddr) == 0u64) { return 3i32 }
    if (schedLiveSignalHandlerCount(testSig) != 64u32) { return 4i32 }
    // Remove all 64 handlers and verify count returns to 0.
    i = 0u32
    while (i < 64u32) {
        let _ = schedLiveSignalRemoveHandler(testSig, 0x1000u64 + UInt64(i) * 8u64)
        i = i + 1u32
    }
    if (schedLiveSignalHandlerCount(testSig) != 0u32) { return 5i32 }
    return 0i32
}

// Regression test: the kernel refuses an action for SIGKILL. The registration
// must report that and leave no handler behind.
@C
func signalActionRejected(): Int32 {
    var sa = VArray<UInt64, $20>(repeat: 0u64)
    let saAddr = UInt64(unsafe { CPointer<UInt64>(inout sa).toUIntNative() })
    rawWriteU64(saAddr, 0x1000u64)
    if (schedLiveSignalAddHandler(9i32, saAddr) == 0u64) { return 1i32 }
    if (schedLiveSignalHandlerCount(9i32) != 0u32) { return 2i32 }
    if (schedLiveSignalMarkSig(9i32) == 0u64) { return 3i32 }
    // The failure above must not have marked the signal as installed.
    if (schedLiveSignalAddHandler(9i32, saAddr) == 0u64) { return 4i32 }
    return 0i32
}

var g_perTimerHandle: UInt64 = 0u64
var g_perTimerCalls: UInt64 = 0u64
var g_perTimerStopRc: Int32 = -99i32

@C
func periodicSelfStopCb(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_perTimerCalls = g_perTimerCalls + 1u64
    g_perTimerStopRc = schedLiveTimerStop(g_perTimerHandle)
    return 0u64
}

var g_movingNode: UInt64 = 0u64

@C
func finishMovingWorker(_: UInt64): UInt64 {
    var ts = KernelTimespec.fromNanos(5_000_000u64)
    var rem = KernelTimespec()
    let _ = unsafe { sysNanosleep(CPointer<KernelTimespec>(inout ts), CPointer<KernelTimespec>(inout rem)) }
    atomicStoreReleaseU32(u64ToU32Ptr(g_movingNode + TN_OFF_STATUS), TIMER_WAITING)
    return 0u64
}

// Regression test for periodic timer self-stop during callback and
// timerResetAt waiting out transient TIMER_MOVING state.
var g_holOtherFired: UInt64 = 0u64
var g_holProc: UInt64 = 0u64
var g_holClock: UInt64 = 0u64
var g_holPerHandle: UInt64 = 0u64

@C
func holOtherCb(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_holOtherFired += 1u64
    return 0u64
}

@C
func holPeriodicCb(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    // While this periodic timer is running (and its next tick is already <= now2),
    // another trigger pass on the same proc must fire the second due timer instead of HoL blocking.
    timerTriggerProc(g_holProc, g_holClock)
    let _ = schedLiveTimerStop(g_holPerHandle)
    return 0u64
}

@C
func timerPeriodicStopAndResetMoving(): Int32 {
    let sch = testSchedule()
    if (sch == 0u64) { return 1i32 }
    let proc = curProcessor()

    // Periodic timer stopped from inside its running callback must return 0
    // and transition to TIMER_STOPPED so subsequent ticks never fire it again.
    g_perTimerCalls = 0u64
    g_perTimerStopRc = -99i32
    let cb: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = periodicSelfStopCb
    let cbAddr = UInt64(CPointer<Unit>(cb).toUIntNative())
    let h = schedLiveTimerNew(1u64, 1_000_000u64, cbAddr, 0u64)
    if (h == 0u64) { return 2i32 }
    g_perTimerHandle = h

    var now = UInt64(schedMonotonicNanos()) + 10_000_000u64
    let clock = UInt64(unsafe { CPointer<UInt64>(inout now).toUIntNative() })
    timerTriggerProc(proc, clock)
    // The 1ms periodic timer must fire once, stop cleanly (rc == 0), and topAdjust
    // immediately pops it to REMOVED rather than firing repeatedly across the +10ms window.
    if (g_perTimerCalls != 1u64 || g_perTimerStopRc != 0i32) { return 3i32 }
    if (atomicLoadAcquireU32(u64ToU32Ptr(h + TN_OFF_STATUS)) != TIMER_REMOVED) { return 4i32 }
    // Second stop must fail (already removed).
    if (schedLiveTimerStop(h) != ERROR_TIMER_STOP_FAILED) { return 5i32 }

    // Advance clock well past multiple periods: timer must NEVER fire again.
    now = now + 50_000_000u64
    timerTriggerProc(proc, clock)
    if (g_perTimerCalls != 1u64 || timerEarliest(sch) != 0u64) { return 6i32 }
    if (rawReadU64(rawReadU64(h + TN_OFF_HEAP) + TH_OFF_STOPPED) != 0u64) { return 7i32 }
    let _ = schedLiveTimerRelease(h)

    // schedLiveTimerReset meeting transient TIMER_MOVING must wait it out and succeed.
    let h2 = schedLiveTimerNew(100_000_000u64, 0u64, cbAddr, 0u64)
    if (h2 == 0u64) { return 8i32 }
    g_movingNode = h2
    atomicStoreReleaseU32(u64ToU32Ptr(h2 + TN_OFF_STATUS), TIMER_MOVING)
    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, finishMovingWorker, 0u64) } != 0i32) {
        return 9i32
    }
    let resetRc = schedLiveTimerReset(h2, 200_000_000u64, 0u64, 0u64, 0u64)
    let _ = unsafe { pthread_join(tid, CPointer<UInt64>()) }
    if (resetRc != 0i32) { return 10i32 }
    let _ = schedLiveTimerStop(h2)
    let _ = schedLiveTimerRelease(h2)

    // A running periodic timer whose next deadline is already <= now must
    // NOT head-of-line block another due timer in the same heap.
    g_holOtherFired = 0u64
    g_holProc = proc
    let perCb: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = holPeriodicCb
    let othCb: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = holOtherCb
    let hPer = schedLiveTimerNew(1u64, 1_000_000u64, UInt64(CPointer<Unit>(perCb).toUIntNative()), 0u64)
    let hOth = schedLiveTimerNew(2u64, 0u64, UInt64(CPointer<Unit>(othCb).toUIntNative()), 0u64)
    if (hPer == 0u64 || hOth == 0u64) { return 11i32 }
    g_holPerHandle = hPer
    var now2 = UInt64(schedMonotonicNanos()) + 10_000_000u64
    g_holClock = UInt64(unsafe { CPointer<UInt64>(inout now2).toUIntNative() })
    timerTriggerProc(proc, g_holClock)
    let _ = schedLiveTimerRelease(hPer)
    let _ = schedLiveTimerRelease(hOth)
    if (g_holOtherFired != 1u64) { return 12i32 }
    return 0i32
}

// Regression test: dispatchSlot/returnFromTask redirect THR_OFF_PREEMPT_*
// to active task TLD and schmon arms pollingWord, while cjtEffectiveGuard does not re-arm
// while StackOverflowError is being constructed.
@C
func standalonePreemptAndGuardConstruct(): Int32 {
    let sch = testSchedule()
    if (sch == 0u64) { return 1i32 }
    let proc = curProcessor()
    let thr = curThread()
    let workerTls = schedGetTls()
    let cjt = schedLiveTestStackCJThreadNew(sch)
    if (cjt == 0u64) { return 2i32 }
    // Mirror real CjRebind state: cjt->thread is 0 before dispatchSlot and after CJThreadMcall.
    rawWriteU64(cjt + CJT_OFF_THREAD, 0u64)
    rawWriteU64(cjt + CJT_OFF_SCHEDULE, sch)

    let task = cjt + CJT_TLS
    let guard = 0x7000_0001_0000u64
    rawWriteU64(cjt + CJT_OFF_STK_TOP, 0x7000_0000_0000u64)
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, guard)
    rawWriteU64(cjt + CJT_SP, guard + 4096u64) // SP above guard (large-frame overflow)

    // Guard disarmed + EH_SLOT_OFF_INIT_RETURN active -> cjtEffectiveGuard stays 0.
    rawWriteU64(task + UInt64(TLD_PROTECT_ADDR_OFFSET), 0u64)
    rawWriteU64(task + TASK_EH_INIT_RETURN, 0x12345678u64)
    if (cjtEffectiveGuard(cjt) != 0u64) { return 3i32 }
    // Once construction finishes (INIT_RETURN == 0), guard re-arms normally.
    rawWriteU64(task + TASK_EH_INIT_RETURN, 0u64)
    if (cjtEffectiveGuard(cjt) != guard) { return 4i32 }

    // dispatchSlot redirects THR_OFF_PREEMPT_FLAG/REQ to task TLD; schmon writes task TLD.
    let _ = dispatchSlot(workerTls, cjt)
    if (rawReadU64(thr + THR_OFF_PREEMPT_FLAG) != task + UInt64(TLD_PREEMPT_FLAG_OFFSET)) { return 5i32 }
    if (rawReadU64(thr + THR_OFF_PREEMPT_REQ) != task + 48u64) { return 6i32 }
    rawWriteU64(task + 48u64, TLS_DISARMED_POLL_WORD)
    schmonPreemptProcessor(proc)
    if (rawReadU64(task + UInt64(TLD_PREEMPT_FLAG_OFFSET)) != PREEMPT_DO_FLAG) { return 7i32 }
    if (rawReadU64(task + 48u64) != 1u64) { return 8i32 }

    // returnFromTask restores THR_OFF_PREEMPT_FLAG/REQ back to worker TLD.
    returnFromTask(cjt)
    if (rawReadU64(thr + THR_OFF_PREEMPT_FLAG) != workerTls + UInt64(TLD_PREEMPT_FLAG_OFFSET)) { return 9i32 }
    if (rawReadU64(thr + THR_OFF_PREEMPT_REQ) != workerTls + 48u64) { return 10i32 }
    return 0i32
}

// Soundness checks for WidthController determinism, cgroup v2 / PSI parsers,
// sustained CFS-throttle & PSI shedding/recovery, and schmon idle-disarm.
@C
func widthControllerAndDisarm(): Int32 {
    // 1. Parser checks: cgroup v2 cpu.max, cpu.stat, and PSI some avg10.
    var maxTxt: VArray<UInt8, $14> = [50u8, 53u8, 48u8, 48u8, 48u8, 48u8, 32u8, 49u8, 48u8, 48u8, 48u8, 48u8, 48u8, 10u8] // "250000 100000\n"
    let (q1, p1) = widthParseCgroupCpuMax(UInt64(unsafe { CPointer<UInt8>(inout maxTxt).toUIntNative() }), 14u64)
    if (q1 != 250_000u64 || p1 != 100_000u64) { return 1i32 }

    var unlimTxt: VArray<UInt8, $11> = [109u8, 97u8, 120u8, 32u8, 49u8, 48u8, 48u8, 48u8, 48u8, 48u8, 10u8] // "max 100000\n"
    let (q2, p2) = widthParseCgroupCpuMax(UInt64(unsafe { CPointer<UInt8>(inout unlimTxt).toUIntNative() }), 11u64)
    if (q2 != 0u64 || p2 != 100_000u64) { return 2i32 }

    // "nr_periods 42\nnr_throttled 7\nthrottled_usec 123456\n"
    var statTxt: VArray<UInt8, $51> = [
        110u8, 114u8, 95u8, 112u8, 101u8, 114u8, 105u8, 111u8, 100u8, 115u8, 32u8, 52u8, 50u8, 10u8,
        110u8, 114u8, 95u8, 116u8, 104u8, 114u8, 111u8, 116u8, 116u8, 108u8, 101u8, 100u8, 32u8, 55u8, 10u8,
        116u8, 104u8, 114u8, 111u8, 116u8, 116u8, 108u8, 101u8, 100u8, 95u8, 117u8, 115u8, 101u8, 99u8, 32u8, 49u8, 50u8, 51u8, 52u8, 53u8, 54u8, 10u8
    ]
    let (nrPer, nrThr, thrUs) = widthParseCgroupCpuStat(UInt64(unsafe { CPointer<UInt8>(inout statTxt).toUIntNative() }), 51u64)
    if (nrPer != 42u64 || nrThr != 7u64 || thrUs != 123_456u64) { return 3i32 }

    // "some avg10=23.45 avg60=10.00 avg300=1.20 total=999\n"
    var psiTxt: VArray<UInt8, $51> = [
        115u8, 111u8, 109u8, 101u8, 32u8, 97u8, 118u8, 103u8, 49u8, 48u8, 61u8, 50u8, 51u8, 46u8, 52u8, 53u8,
        32u8, 97u8, 118u8, 103u8, 54u8, 48u8, 61u8, 49u8, 48u8, 46u8, 48u8, 48u8, 32u8, 97u8, 118u8, 103u8,
        51u8, 48u8, 48u8, 61u8, 49u8, 46u8, 50u8, 48u8, 32u8, 116u8, 111u8, 116u8, 97u8, 108u8, 61u8, 57u8, 57u8, 57u8, 10u8
    ]
    if (widthParsePsiSomeAvg10Bp(UInt64(unsafe { CPointer<UInt8>(inout psiTxt).toUIntNative() }), 51u64) != 2345u32) {
        return 4i32
    }

    // 2. Determinism & 230ms +- 10% non-harmonic epoch jitter check.
    let cfg = widthCtlDefaultConfig(8u32)
    var ctlA = widthCtlInit(cfg, 0x1234_5678u64)
    var ctlB = widthCtlInit(cfg, 0x1234_5678u64)
    var ctlC = widthCtlInit(cfg, 0x8765_4321u64)
    var snap = WidthTelemetrySnapshot()
    snap.logicalCpus = 8u32
    snap.nowNs = 1_000_000_000u64
    var obs = WidthCtlObs()
    obs.hasBacklog = true
    obs.busySlots = 8u32
    obs.totalSlots = 8u32
    var sawDiffC = false
    var i = 0u32
    while (i < 8u32) {
        snap.nowNs += 230_000_000u64
        let dA = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlA) }, snap, obs)
        let dB = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlB) }, snap, obs)
        let dC = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlC) }, snap, obs)
        if (dA.nextEpochNs != dB.nextEpochNs || dA.appliedTarget != dB.appliedTarget) { return 5i32 }
        if (dA.nextEpochNs < 207_000_000u64 || dA.nextEpochNs > 253_000_000u64) { return 6i32 }
        if (dA.nextEpochNs != dC.nextEpochNs) { sawDiffC = true }
        i += 1u32
    }
    if (!sawDiffC) { return 7i32 }

    // 3. Sustained CFS throttle shedding (sustain=2) + cooldown + recovery probe + warm floor.
    var ctl = widthCtlInit(cfg, 42u64)
    var s = WidthTelemetrySnapshot()
    s.logicalCpus = 8u32
    s.quotaUs = 800_000u64
    s.periodUs = 100_000u64
    s.nowNs = 1_000_000_000u64
    let d0 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
    if (d0.appliedTarget != 8u32 || d0.reason != CTL_REASON_INIT) { return 8i32 }

    // 1st throttled epoch: strike 1/2 -> must NOT shed yet.
    s.nowNs += d0.nextEpochNs
    s.nrPeriods += 2u64
    s.throttledUs += 400_000u64 // 400ms / (2 * 100ms) / 8 = 250 pm > 100 pm excess
    let d1 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
    if (d1.appliedTarget != 8u32 || d1.reason != CTL_REASON_CFS_THROTTLE || d1.resized) { return 9i32 }

    // 2nd consecutive throttled epoch: strike 2/2 -> sheds 8 -> 6 (25% drop, Drain phase).
    s.nowNs += d1.nextEpochNs
    s.nrPeriods += 2u64
    s.throttledUs += 400_000u64
    let d2 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
    if (d2.appliedTarget != 6u32 || d2.reason != CTL_REASON_CFS_THROTTLE || !d2.resized || d2.phase != CTL_PHASE_DRAIN) {
        return 10i32
    }

    // Wait out 3 clean cooldown epochs -> target stays 6 during Drain, returns to Cruise.
    var cd = 0u32
    while (cd < 3u32) {
        s.nowNs += 230_000_000u64
        s.nrPeriods += 2u64
        let dc = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
        if (dc.appliedTarget != 6u32) { return 11i32 }
        cd += 1u32
    }

    // High memory pressure must block probe growth.
    s.nowNs += 230_000_000u64
    s.nrPeriods += 2u64
    s.memPressureHigh = true
    let dMem = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
    if (dMem.appliedTarget != 6u32 || dMem.reason != CTL_REASON_MEM_PRESSURE) { return 12i32 }
    s.memPressureHigh = false

    // Clean epoch with backlog -> ProbeStart (6 -> 7).
    s.nowNs += 230_000_000u64
    s.nrPeriods += 2u64
    let dProbe = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
    if (dProbe.appliedTarget != 7u32 || dProbe.reason != CTL_REASON_PROBE_START || dProbe.phase != CTL_PHASE_PROBE_UP) {
        return 13i32
    }

    // Clean follow-up epoch -> ProbeAccepted at 7, then idle warm-floor restores 7 -> 8!
    s.nowNs += 230_000_000u64
    s.nrPeriods += 2u64
    let dAcc = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
    if (dAcc.appliedTarget != 7u32 || dAcc.reason != CTL_REASON_PROBE_ACCEPTED) { return 14i32 }

    var idleObs = WidthCtlObs()
    idleObs.hasBacklog = false
    idleObs.busySlots = 0u32
    idleObs.totalSlots = 8u32
    s.nowNs += 230_000_000u64
    s.nrPeriods += 2u64
    let dWarm = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, idleObs)
    if (dWarm.appliedTarget != 8u32 || dWarm.reason != CTL_REASON_IDLE_HOLD) { return 15i32 }

    // 4. PSI CPU pressure sustained shedding (sustain=2, half-entitlement floor respected).
    s.nowNs += 230_000_000u64
    s.psiCpuSomeAvg10Bp = 2500u32 // 25% > 15% threshold
    let dPsi1 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
    if (dPsi1.appliedTarget != 8u32 || dPsi1.reason != CTL_REASON_PSI_PRESSURE) { return 16i32 }
    s.nowNs += 230_000_000u64
    let dPsi2 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctl) }, s, obs)
    if (dPsi2.appliedTarget != 6u32 || dPsi2.reason != CTL_REASON_PSI_PRESSURE || !dPsi2.resized) { return 17i32 }

    // 5. Schmon idle-disarm check: when all processors are idle, zero queued work,
    // zero timers, single schedule -> schmonDelay returns 0u64 (indefinite futex disarm)
    // and leaves SCH_MON_WAIT == 1u32.
    let sch = makeTestSchedule(2u32)
    if (sch == 0u64) { return 18i32 }
    // Initially P0 is busy (PROC_FREE_NUM == 1 < 2), so schmon stays armed (returns delay).
    if (schmonDelay(sch, 10_000_000u64) != 10_000_000u64) { return 19i32 }
    // Retire P0 so all processors are idle (PROC_FREE_NUM == 2 == PROC_NUM).
    procRelease(curProcessor())
    if (schmonDelay(sch, 10_000_000u64) != 0u64) { return 20i32 }
    if (rawReadU32(sch + SCH_MON_WAIT) != 1u32) { return 21i32 }
    // Enqueuing work in global runq prevents disarm and clears SCH_MON_WAIT.
    let t = rawReadU64(testTasks(sch, 1u64))
    let _ = schGlobalQueuePushOne(sch, t)
    if (schmonDelay(sch, 10_000_000u64) != 10_000_000u64 || rawReadU32(sch + SCH_MON_WAIT) != 0u32) {
        return 22i32
    }

    // 6. Quota growth while held back below half the new entitlement:
    //    must still honor cooldown & memHigh, then recover bounded <=2x/epoch up to
    //    half entitlement before switching to +1 probes.
    let cfg16 = widthCtlDefaultConfig(16u32)
    var ctlGrow = widthCtlInit(cfg16, 0x55AAu64)
    var sg = WidthTelemetrySnapshot()
    sg.logicalCpus = 16u32
    sg.quotaUs = 400_000u64
    sg.periodUs = 100_000u64 // pEff = 4, floor = 2
    sg.nowNs = 1_000_000_000u64
    var og = WidthCtlObs()
    og.hasBacklog = true
    og.busySlots = 4u32
    og.totalSlots = 16u32
    let dg0 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlGrow) }, sg, og)
    if (dg0.appliedTarget != 4u32) { return 23i32 }
    // Shed 4 -> 3 -> 2 via sustained PSI pressure (cooldown = 3).
    sg.psiCpuSomeAvg10Bp = 2500u32
    var k = 0u32
    while (k < 4u32) {
        sg.nowNs += 230_000_000u64
        let _ = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlGrow) }, sg, og)
        k += 1u32
    }
    if (ctlGrow.target != 2u32 || ctlGrow.cooldown != 3u32) { return 24i32 }
    // Grow quota 4 -> 16 (new floor = 8) while clean, but still in cooldown (3 epochs):
    // NoThrash requires target stays at 2 until cooldown reaches 0.
    sg.psiCpuSomeAvg10Bp = 0u32
    sg.quotaUs = 1_600_000u64
    og.busySlots = 2u32
    var cdi = 0u32
    while (cdi < 3u32) {
        sg.nowNs += 230_000_000u64
        let dcd = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlGrow) }, sg, og)
        if (dcd.appliedTarget != 2u32) { return 25i32 }
        cdi += 1u32
    }
    // Memory pressure still blocks catch-up even after cooldown expires.
    sg.nowNs += 230_000_000u64
    sg.memPressureHigh = true
    let dgMem = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlGrow) }, sg, og)
    if (dgMem.appliedTarget != 2u32 || dgMem.reason != CTL_REASON_MEM_PRESSURE) { return 26i32 }
    sg.memPressureHigh = false
    // Bounded 2x catch-up toward floor=8: 2 -> 4 -> 8 (Cruise), then +1 probe 8 -> 9 (ProbeUp).
    sg.nowNs += 230_000_000u64
    let dgUp1 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlGrow) }, sg, og)
    if (dgUp1.appliedTarget != 4u32 || dgUp1.phase != CTL_PHASE_CRUISE || dgUp1.reason != CTL_REASON_ENTITLEMENT_CHANGED) {
        return 27i32
    }
    sg.nowNs += 230_000_000u64
    let dgUp2 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlGrow) }, sg, og)
    if (dgUp2.appliedTarget != 8u32 || dgUp2.phase != CTL_PHASE_CRUISE || dgUp2.reason != CTL_REASON_ENTITLEMENT_CHANGED) {
        return 28i32
    }
    sg.nowNs += 230_000_000u64
    let dgUp3 = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlGrow) }, sg, og)
    if (dgUp3.appliedTarget != 9u32 || dgUp3.phase != CTL_PHASE_PROBE_UP || dgUp3.reason != CTL_REASON_PROBE_START) {
        return 29i32
    }

    // 7. Disarmed idle wakeup reconciliation (`widthCtlOnIdleWake` + `schmonStepWidthControllerOnIdleWake`):
    //    shed 8 -> 6 with cooldown=3, verify short/partial idle respects cooldown, and
    //    idleDuration >= (cooldown + 1) * epochBaseNs restores warm floor even when waking busy.
    var ctlIdle = widthCtlInit(cfg, 0xCAFEu64)
    var si = WidthTelemetrySnapshot()
    si.logicalCpus = 8u32
    si.quotaUs = 800_000u64
    si.periodUs = 100_000u64
    si.nowNs = 2_000_000_000u64
    let _ = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlIdle) }, si, obs)
    si.psiCpuSomeAvg10Bp = 2500u32
    si.nowNs += 230_000_000u64
    let _ = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlIdle) }, si, obs)
    si.nowNs += 230_000_000u64
    let diShed = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlIdle) }, si, obs)
    if (diShed.appliedTarget != 6u32 || ctlIdle.cooldown != 3u32) { return 30i32 }
    // Partial idle wake (2 epochs = 460ms <= cooldown 3): decrements cooldown 3 -> 1, does NOT restore.
    si.psiCpuSomeAvg10Bp = 0u32
    si.nowNs += 460_000_000u64
    let diPart = widthCtlOnIdleWake(unsafe { CPointer<WidthController>(inout ctlIdle) }, si, obs, 460_000_000u64)
    if (diPart.appliedTarget != 6u32 || ctlIdle.cooldown != 1u32) { return 31i32 }
    // Full disarmed idle wake (2 epochs = 460ms > remaining cooldown 1): immediately restores 6 -> 8
    // even though live `obs` is already busy on wakeup!
    si.nowNs += 460_000_000u64
    let diFull = widthCtlOnIdleWake(unsafe { CPointer<WidthController>(inout ctlIdle) }, si, obs, 460_000_000u64)
    if (diFull.appliedTarget != 8u32 || diFull.reason != CTL_REASON_IDLE_HOLD || ctlIdle.cooldown != 0u32) {
        return 32i32
    }
    // High memory pressure still prevents idle-wake restore.
    si.psiCpuSomeAvg10Bp = 2500u32
    si.nowNs += 230_000_000u64
    let _ = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlIdle) }, si, obs)
    si.nowNs += 230_000_000u64
    let _ = widthCtlStep(unsafe { CPointer<WidthController>(inout ctlIdle) }, si, obs)
    if (ctlIdle.target != 6u32) { return 33i32 }
    si.psiCpuSomeAvg10Bp = 0u32
    si.memPressureHigh = true
    si.nowNs += 1_000_000_000u64
    let diMem = widthCtlOnIdleWake(unsafe { CPointer<WidthController>(inout ctlIdle) }, si, obs, 1_000_000_000u64)
    if (diMem.appliedTarget != 6u32 || diMem.reason != CTL_REASON_MEM_PRESSURE) { return 34i32 }
    // Verify an idle-wake restore reaches SCH_WIDTH_LIMIT. Use a pressure-free snapshot:
    // the host's own PSI may legitimately block the restore.
    var ctlLive = widthCtlInit(widthCtlDefaultConfig(2u32), 99u64)
    ctlLive.started = true
    ctlLive.pEff = 2u32
    ctlLive.cEffPm = 2000u32
    ctlLive.target = 1u32
    ctlLive.cooldown = 2u32
    ctlLive.phase = CTL_PHASE_DRAIN
    rawWriteU32(sch + SCH_WIDTH_LIMIT, 1u32)
    let pnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    let liveNow = UInt64(schedMonotonicNanos())
    var sl = WidthTelemetrySnapshot()
    sl.nowNs = liveNow
    sl.logicalCpus = pnum
    let dLive = widthCtlOnIdleWake(
        unsafe { CPointer<WidthController>(inout ctlLive) }, sl, schmonReadWidthObs(sch, pnum), 1_000_000_000u64
    )
    let _ = schmonPublishWidthDecision(sch, unsafe { CPointer<WidthController>(inout ctlLive) }, dLive, pnum, liveNow)
    if (schedLiveWidthTarget(sch) != 2u32) { return 35i32 }
    // The host-sampling wrapper must publish whatever its controller decided.
    ctlLive.target = 1u32
    ctlLive.cooldown = 2u32
    ctlLive.phase = CTL_PHASE_DRAIN
    rawWriteU32(sch + SCH_WIDTH_LIMIT, 0u32)
    let _ = schmonStepWidthControllerOnIdleWake(
        sch, unsafe { CPointer<WidthController>(inout ctlLive) },
        UInt64(schedMonotonicNanos()), 1_000_000_000u64
    )
    if (rawReadU32(sch + SCH_WIDTH_LIMIT) != widthApplied(ctlLive)) { return 36i32 }
    return 0i32
}

// Expose the live dispatcher scan to the shared-table contention test.
public func testTakePendingSignal(): Int32 { return takePendingSignal() }

// Regression test: schedLiveSetCJCommandLineArgs must retain retired
// slabs until runtime teardown so lock-free schedLiveGetCommandLineArgs readers never
// dereference an unmapped region after a concurrent replacement or clear.
@C
func cmdArgsRetainRetiredBuffers(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let s1 = page + 64u64
    let s2 = page + 128u64
    let argv1 = page + 256u64
    let argv2 = page + 320u64
    // "alpha\0"
    rawWriteU8(s1, 97u8); rawWriteU8(s1 + 1u64, 108u8); rawWriteU8(s1 + 2u64, 112u8)
    rawWriteU8(s1 + 3u64, 104u8); rawWriteU8(s1 + 4u64, 97u8); rawWriteU8(s1 + 5u64, 0u8)
    // "gamma\0"
    rawWriteU8(s2, 103u8); rawWriteU8(s2 + 1u64, 97u8); rawWriteU8(s2 + 2u64, 109u8)
    rawWriteU8(s2 + 3u64, 109u8); rawWriteU8(s2 + 4u64, 97u8); rawWriteU8(s2 + 5u64, 0u8)
    rawWriteU64(argv1, s1)
    rawWriteU64(argv2, s2)

    if (schedLiveSetCJCommandLineArgs(1i32, argv1) != SCHED_RT_E_OK) { return 2i32 }
    let p1 = schedLiveGetCommandLineArgs()
    if (p1 == 0u64) { return 3i32 }
    let p1s0 = rawReadU64(p1)
    if (rawReadU8(p1s0) != 97u8) { return 4i32 }

    // Replace active args; prior slab p1 must remain mapped and intact on retired list.
    if (schedLiveSetCJCommandLineArgs(1i32, argv2) != SCHED_RT_E_OK) { return 5i32 }
    let p2 = schedLiveGetCommandLineArgs()
    if (p2 == 0u64 || p2 == p1) { return 6i32 }
    if (g_rtCmdRetiredHead == 0u64) { return 7i32 }
    if (rawReadU8(rawReadU64(p1)) != 97u8 || rawReadU8(rawReadU64(p2)) != 103u8) { return 8i32 }

    // Clearing via argc=0 retires p2 without unmapping p1 or p2.
    if (schedLiveSetCJCommandLineArgs(0i32, 0u64) != SCHED_RT_E_OK) { return 9i32 }
    if (schedLiveGetCommandLineArgs() != 0u64) { return 10i32 }
    if (rawReadU8(rawReadU64(p1)) != 97u8 || rawReadU8(rawReadU64(p2)) != 103u8) { return 11i32 }

    // Teardown reclaims active + all retired slabs cleanly.
    let _ = schedLiveFreeCommandLineArgs()
    if (g_rtCmdRetiredHead != 0u64 || g_rtCmdSlabAddr != 0u64) { return 12i32 }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}

// NUL-padded little-endian text.
func cfgPut(dst: UInt64, a: UInt64, b: UInt64, c: UInt64, d: UInt64): Unit {
    rawWriteU64(dst, a); rawWriteU64(dst + 8u64, b); rawWriteU64(dst + 16u64, c); rawWriteU64(dst + 24u64, d)
}

// Applies one entry over the sentinels (3 processors, 512 KB) and checks the result.
func cfgApply(entry: UInt64, procNum: UInt32, stackKB: UInt64): Bool {
    g_rtProcNum = 3u32
    g_rtCoStackKB = 512u64
    schedApplyConfigV1(entry, 1u64)
    return g_rtProcNum == procNum && g_rtCoStackKB == stackKB
}

// Regression test: config keys must match full names rather than a five-byte prefix,
// and decimal values wrapping past 2^64 must be rejected.
@C
func schedConfigKeysAndDecimalOverflow(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let entry = page
    let key = page + 64u64
    let val = page + 128u64
    rawWriteU64(entry + RT_CFG_V1_OFF_KEY, key)
    rawWriteU64(entry + RT_CFG_V1_OFF_VALUE, val)
    let savedProc = g_rtProcNum
    let savedStack = g_rtCoStackKB
    let savedEntries = g_rtConfigEntries
    let savedCount = g_rtConfigCount
    var rc = 0i32
    // cjProfile=7
    cfgPut(key, 0x6c69666f72506a63u64, 0x0000000000000065u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000000000037u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 2i32 }
    // cjProcessorNumX=7
    cfgPut(key, 0x7365636f72506a63u64, 0x00586d754e726f73u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000000000037u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 3i32 }
    // cjPro=7
    cfgPut(key, 0x0000006f72506a63u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000000000037u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 4i32 }
    // cjStatus=128
    cfgPut(key, 0x7375746174536a63u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000000383231u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 5i32 }
    // cjSta=128
    cfgPut(key, 0x0000006174536a63u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000000383231u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 6i32 }
    // cjProcessorNum=7
    cfgPut(key, 0x7365636f72506a63u64, 0x00006d754e726f73u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000000000037u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 7u32, 512u64)) { rc = 7i32 }
    // cjStackSize=128
    cfgPut(key, 0x536b636174536a63u64, 0x0000000000657a69u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000000383231u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 128u64)) { rc = 8i32 }
    // cjProcessorNum=18446744073709551624
    cfgPut(key, 0x7365636f72506a63u64, 0x00006d754e726f73u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x3434373634343831u64, 0x3535393037333730u64, 0x0000000034323631u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 9i32 }
    // cjProcessorNum=92233720368547758088
    cfgPut(key, 0x7365636f72506a63u64, 0x00006d754e726f73u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x3032373333323239u64, 0x3537373435383633u64, 0x0000000038383038u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 10i32 }
    // cjStackSize=18446744073709551680
    cfgPut(key, 0x536b636174536a63u64, 0x0000000000657a69u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x3434373634343831u64, 0x3535393037333730u64, 0x0000000030383631u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 11i32 }
    // cjProcessorNum=00000000000000000008999
    cfgPut(key, 0x7365636f72506a63u64, 0x00006d754e726f73u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x3030303030303030u64, 0x3030303030303030u64, 0x0039393938303030u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 12i32 }
    // cjProcessorNum=1024
    cfgPut(key, 0x7365636f72506a63u64, 0x00006d754e726f73u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000034323031u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 1024u32, 512u64)) { rc = 13i32 }
    // cjProcessorNum=1025
    cfgPut(key, 0x7365636f72506a63u64, 0x00006d754e726f73u64, 0x0000000000000000u64, 0x0000000000000000u64)
    cfgPut(val, 0x0000000035323031u64, 0x0000000000000000u64, 0x0000000000000000u64, 0x0000000000000000u64)
    if (!cfgApply(entry, 3u32, 512u64)) { rc = 14i32 }
    g_rtProcNum = savedProc
    g_rtCoStackKB = savedStack
    g_rtConfigEntries = savedEntries
    g_rtConfigCount = savedCount
    let _ = vmemRelease(page, 4096u64)
    return rc
}

var g_startRaceCreates: UInt32 = 0u32
var g_startRaceCreateState: UInt32 = 0xFFFF_FFFFu32
var g_startRaceSecondStart: Int32 = -1i32

// Stands in for pthread_create: starts the scheduler again, as a concurrent starter
// would between the two steps, then fails.
@C
func startRaceFailingCreate(_: UInt64, _: UInt64, sch: UInt64): UInt64 {
    g_startRaceCreates += 1u32
    if (g_startRaceCreates == 1u32) {
        g_startRaceCreateState = rawReadU32(sch + SCH_OFF_STATE)
        g_startRaceSecondStart = schedLiveScheduleStart()
    }
    return 11u64
}

// Regression test: INIT -> RUNNING is won before the monitor thread is
// created, a second starter creates nothing, and a failed creation restores INIT.
@C
func schedStartCasBeforeMonitor(): Int32 {
    let sch = testSchedule()
    if (sch == 0u64) { return 1i32 }
    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = startRaceFailingCreate
    g_createWorker = UInt64(CPointer<Unit>(hook).toUIntNative())
    if (schedLiveScheduleStart() != ERRNO_SCHD_IS_RUNNING || g_startRaceCreates != 0u32) { return 2i32 }
    rawWriteU32(sch + SCH_OFF_STATE, SCHD_STATE_INIT)
    if (schedLiveScheduleStart() != ERRNO_SCHD_INIT_FAILED) { return 3i32 }
    if (g_startRaceCreateState != SCHD_STATE_RUNNING) { return 4i32 }
    if (g_startRaceSecondStart != ERRNO_SCHD_IS_RUNNING || g_startRaceCreates != 1u32) { return 5i32 }
    if (rawReadU32(sch + SCH_OFF_STATE) != SCHD_STATE_INIT || rawReadU32(sch + SCH_IDLE_LOCK) != 0u32) { return 6i32 }
    // The restored state lets a later start try again.
    if (schedLiveScheduleStart() != ERRNO_SCHD_INIT_FAILED || g_startRaceCreates != 2u32) { return 7i32 }
    return 0i32
}

// A failed exclusive thread creation must release the sub-schedule it made: nothing stays
// on the manager list, and the calling thread keeps its own schedule.
@C
func exclusiveCreateFailure(): Int32 {
    let sch = testSchedule()
    if (sch == 0u64) { return 1i32 }
    tlsSetSchedule(sch)
    let head = g_schedMgrPtr + MGR_OFF_ALL_SCH_PREV
    let last = rawReadU64(head)
    // A null entry point makes the thread constructor fail after the schedule exists.
    if (schedLiveExclusiveCJThreadNew(0u64, 0u64, 0u32, 0u64) != 0u64) { return 2i32 }
    if (rawReadU64(head) != last || rawReadU64(last + 8u64) != head) { return 3i32 }
    if (tlsGetSchedule() != sch) { return 4i32 }
    return 0i32
}

@FastNative
foreign func getauxval(kind: UInt64): UInt64

// Start from a size that no test host uses, so only a query can correct it.
@C
func hostPageSize(): Int32 {
    g_pageSize = 1024u64
    if (testSchedule() == 0u64) { return 1i32 }
    return if (g_pageSize == unsafe { getauxval(6u64) }) { 0i32 } else { 2i32 }
}

@C
func pageSizeBounds(): Int32 {
    if (checkedPageSize(4096u64, 1u64) != 4096u64 || checkedPageSize(16384u64, 1u64) != 16384u64 ||
        checkedPageSize(65536u64, 1u64) != 65536u64) { return 1i32 }
    if (checkedPageSize(0u64, 4096u64) != 4096u64 || checkedPageSize(2048u64, 4096u64) != 4096u64 ||
        checkedPageSize(12288u64, 4096u64) != 4096u64 || checkedPageSize(131072u64, 4096u64) != 4096u64) { return 2i32 }
    let sch = testSchedule()
    if (sch == 0u64) { return 3i32 }
    // Stacks allocated on a 64 KiB host must start and end on its page boundaries.
    g_pageSize = 65536u64
    let cjt = schedLiveTestStackCJThreadNew(sch)
    if (cjt == 0u64) { return 4i32 }
    let size = rawReadU64(cjt + CJT_OFF_STK_SIZE)
    let offset = rawReadU64(cjt + CJT_OFF_STK_TOP) - rawReadU64(cjt + CJT_OFF_STK_RESV)
    return if (size != 0u64 && size % 65536u64 == 0u64 && offset % 65536u64 == 0u64) { 0i32 } else { 5i32 }
}

@FastNative
foreign func cj_tls_set_carrier(tls: UInt64): Unit

// Verifies schedGetTls reads the native Linux carrier TLS slot directly when
// g_getTlsFunc matches g_nativeCarrierTlsFn, falls back to custom test hooks
// when overridden, and clears g_nativeCarrierTlsFn on unregister.
@C
func schedNativeTlsFastPathAndOverride(): Int32 {
    let sentinelTls: UInt64 = 0x1234_5678u64
    let sentinelFn: UInt64 = 0xDEAD_BEEFu64
    unsafe { cj_tls_set_carrier(sentinelTls) }
    if (schedLiveGetTlsHookRegister(sentinelFn) != 0i32) {
        unsafe { cj_tls_set_carrier(0u64) }
        return 1i32
    }
    schedLiveSetNativeCarrierTlsFn(sentinelFn)
    // Must read the initial-exec TLS slot directly without calling sentinelFn.
    if (schedGetTls() != sentinelTls) {
        let _ = schedLiveGetTlsHookRegister(0u64)
        unsafe { cj_tls_set_carrier(0u64) }
        return 2i32
    }
    // Overriding g_getTlsFunc to a custom getter must bypass the native fast path.
    let get: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = getTestTls
    let customFn = UInt64(CPointer<Unit>(get).toUIntNative())
    g_getTlsFunc = customFn
    let customTls = schedGetTls()
    if (customTls == 0u64 || customTls == sentinelTls) {
        let _ = schedLiveGetTlsHookRegister(0u64)
        unsafe { cj_tls_set_carrier(0u64) }
        return 3i32
    }
    // Unregistering must clear both g_getTlsFunc and g_nativeCarrierTlsFn.
    let _ = schedLiveGetTlsHookRegister(0u64)
    unsafe { cj_tls_set_carrier(0u64) }
    if (g_getTlsFunc != 0u64 || g_nativeCarrierTlsFn != 0u64) {
        return 4i32
    }
    return 0i32
}
