// Runnable queues, stealing and reuse of cached CJThreads.

package rt_sched

import rt_asm.asmCpuPause
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicFetchSubU32 as memSubU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicCasValU64 as memCasU64,
    atomicExchangeU64 as memXchgU64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schGlobalQueuePushList(sch: UInt64, listPtr: UInt64, num: UInt32): Int32 {
    if (sch == 0u64 || num == 0u32) { return 0i32 }
    // The caller owns these tasks, so chain them before taking the lock. The critical
    // section then splices one segment whatever the batch size.
    var first = 0u64
    var last = 0u64
    var linked = 0u64
    var i: UInt32 = 0u32
    while (i < num) {
        let cjt = rawReadU64(listPtr + UInt64(i) * 8u64)
        if (cjt != 0u64) {
            let node = cjt + CJT_OFF_SCHD_PREV
            if (last == 0u64) {
                first = node
            } else {
                rawWriteU64(last + 8u64, node)
                rawWriteU64(node, last)
            }
            last = node
            linked++
        }
        i = i + 1u32
    }
    if (linked == 0u64) { return 0i32 }
    let head = sch + SCH_OFF_RUNQ_PREV
    rawWriteU64(last + 8u64, head)
    spinLockAddr(sch + SCH_OFF_RUNQ_LOCK)
    let tail = rawReadU64(head)
    rawWriteU64(first, tail)
    rawWriteU64(tail + 8u64, first)
    rawWriteU64(head, last)
    let cur = memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_RELAXED)
    memStU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), cur + linked, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(sch + SCH_OFF_RUNQ_LOCK)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schGlobalQueuePushOne(sch: UInt64, cjt: UInt64): Int32 {
    var one: UInt64 = cjt
    return schGlobalQueuePushList(sch, UInt64(unsafe { CPointer<UInt8>(inout one).toUIntNative() }), 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procGlobalRead(sch: UInt64, proc: UInt64, batch: Bool): UInt64 {
    if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) == 0u64) {
        return 0u64
    }
    // A batch needs a local queue to receive its tail.
    return if (batch && proc != 0u64) { globalTakeBatch(sch, proc) } else { globalTakeOne(sch) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func globalTakeOne(sch: UInt64): UInt64 {
    let head = sch + SCH_OFF_RUNQ_PREV
    spinLockAddr(sch + SCH_OFF_RUNQ_LOCK)
    let queued = memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_RELAXED)
    if (queued == 0u64 || dlIsEmpty(head)) {
        spinUnlockAddr(sch + SCH_OFF_RUNQ_LOCK)
        return 0u64
    }
    let node = rawReadU64(head + 8u64)
    dlRemove(node)
    memStU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), queued - 1u64, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(sch + SCH_OFF_RUNQ_LOCK)
    return node - CJT_OFF_SCHD_PREV
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func globalTakeBatch(sch: UInt64, proc: UInt64): UInt64 {
    // Clearing 512 bytes is cheap, but not while other processors spin on the lock.
    var batchBuf: VArray<UInt64, $64> = VArray<UInt64, $64>(repeat: 0u64)
    let batchBase = UInt64(unsafe { CPointer<UInt8>(inout batchBuf).toUIntNative() })
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let div = if (pnum > 0u64) { pnum } else { 1u64 }
    let head = sch + SCH_OFF_RUNQ_PREV
    spinLockAddr(sch + SCH_OFF_RUNQ_LOCK)
    let queued = memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_RELAXED)
    if (queued == 0u64 || dlIsEmpty(head)) {
        spinUnlockAddr(sch + SCH_OFF_RUNQ_LOCK)
        return 0u64
    }
    var readNum = (queued + div - 1u64) / div
    if (readNum > 64u64) { readNum = 64u64 }
    let firstNode = rawReadU64(head + 8u64)
    dlRemove(firstNode)
    let firstCjt = firstNode - CJT_OFF_SCHD_PREV
    var taken: UInt64 = 1u64
    var extra: UInt64 = 0u64
    while (taken < readNum && !dlIsEmpty(head)) {
        let nd = rawReadU64(head + 8u64)
        dlRemove(nd)
        rawWriteU64(batchBase + extra * 8u64, nd - CJT_OFF_SCHD_PREV)
        extra = extra + 1u64
        taken = taken + 1u64
    }
    memStU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), queued - taken, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(sch + SCH_OFF_RUNQ_LOCK)
    if (extra > 0u64) {
        let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
        let n = runqPutBatch(dq, u64ToU64Ptr(batchBase), extra)
        if (n < extra) { let _ = schGlobalQueuePushList(sch, batchBase + n * 8u64, UInt32(extra - n)) }
        wakeAfterEnqueue(sch)
    }
    return firstCjt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procEnqueue(proc: UInt64, cjt: UInt64, isResched: Bool): Int32 {
    var task = cjt
    var displaced = false
    if (!isResched) {
        task = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_RUNNEXT), cjt)
        if (task == 0u64) { return 0i32 }
        displaced = true
    }
    let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
    if (pushBottom(dq, task)) {
        return if (displaced) { 1i32 } else { 0i32 }
    }
    // Claim a single batch before publishing the overflow task.
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    var spill: VArray<UInt64, $33> = VArray<UInt64, $33>(repeat: 0u64)
    let spillBase = UInt64(unsafe { CPointer<UInt8>(inout spill).toUIntNative() })
    var cnt = runqGrab(dq, u64ToU64Ptr(spillBase), 32u64)
    rawWriteU64(spillBase + cnt * 8u64, task)
    cnt = cnt + 1u64
    let err = schGlobalQueuePushList(sch, spillBase, UInt32(cnt))
    if (err != 0i32) { return -err }
    return 1i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcessorLocalWrite(cjt: UInt64, isResched: Bool): Int32 {
    if (cjt == 0u64) { return 0i32 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let proc = ownedProcessor(sch)
    let rc = if (proc != 0u64) { procEnqueue(proc, cjt, isResched) }
        else { schGlobalQueuePushOne(sch, cjt) }
    if (rc < 0i32) { return -rc }
    wakeAfterEnqueue(sch)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ownedProcessor(sch: UInt64): UInt64 {
    // No suspension between this single TLS snapshot and the owner operation.
    let tls = schedGetTls()
    if (tls == 0u64 || sch == 0u64 || sch == tls + CARRIER_SCHEDULE ||
        rawReadU64(tls + UInt64(TLD_SCHEDULE_OFFSET)) != sch) { return 0u64 }
    let cjt = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
    if (cjt == 0u64) { return 0u64 }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    if (thr == 0u64) { return 0u64 }
    let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (proc == 0u64 || rawReadU64(proc + PROC_OFF_SCHEDULE) != sch ||
        memLdU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE) != thr ||
        memLdU32(u64ToU32Ptr(proc + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE) != PROC_STATE_RUNNING) { return 0u64 }
    return proc
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procStealFrom(localProc: UInt64, victimProc: UInt64, lastPass: Bool, bufBase: UInt64): UInt64 {
    let vdq = CPointer<WorkStealDeque>(u64ToU8Ptr(victimProc + PROC_OFF_DEQUE))
    // Polling and stealing never overlap on this M. Reuse its ready
    // buffer even on an empty probe, without clearing a stack array.
    let n = runqGrab(vdq, u64ToU64Ptr(bufBase), PROC_RUNQ_CAP / 2u64)
    if (n == 0u64) {
        if (!lastPass) { return 0u64 }
        let cand = memLdU64(u64ToU64Ptr(victimProc + PROC_OFF_RUNNEXT), MEMORY_ORDER_ACQUIRE)
        if (cand == 0u64) { return 0u64 }
        if (memLdU32(u64ToU32Ptr(victimProc + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE) == PROC_STATE_RUNNING) {
            // Give the owner a short head start without sleeping per victim.
            var spins = 0u32
            while (spins < 16u32) { asmCpuPause(); spins += 1u32 }
        }
        if (memCasU64(u64ToU64Ptr(victimProc + PROC_OFF_RUNNEXT), cand, 0u64) == cand) {
            return cand
        }
        return 0u64
    }
    let ldq = CPointer<WorkStealDeque>(u64ToU8Ptr(localProc + PROC_OFF_DEQUE))
    let sch = rawReadU64(localProc + PROC_OFF_SCHEDULE)
    let copied = runqPutBatch(ldq, u64ToU64Ptr(bufBase), n - 1u64)
    if (copied < n - 1u64) {
        let _ = schGlobalQueuePushList(sch, bufBase + copied * 8u64, UInt32(n - 1u64 - copied))
    }
    // Stealing requires a search credit. resetSpinning publishes extras.
    return rawReadU64(bufBase + (n - 1u64) * 8u64)
}

const FREE_REFILL = 32u32
const FREE_HIGH = 64u32

// Inclusive endpoints. Never splice a sentinel into the private chain.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func detachRange(first: UInt64, last: UInt64): Unit {
    let before = rawReadU64(first)
    let after = rawReadU64(last + 8u64)
    rawWriteU64(before + 8u64, after)
    rawWriteU64(after, before)
    rawWriteU64(first, 0u64)
    rawWriteU64(last + 8u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func prependRange(head: UInt64, first: UInt64, last: UInt64): Unit {
    let after = rawReadU64(head + 8u64)
    rawWriteU64(first, head)
    rawWriteU64(last + 8u64, after)
    rawWriteU64(after, last)
    rawWriteU64(head + 8u64, first)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cacheGlobal(sch: UInt64, first: UInt64, last: UInt64, count: UInt32): Unit {
    let available = u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM)
    spinLockAddr(sch + SCH_OFF_GFREE_LOCK)
    let total = memLdU32(available, MEMORY_ORDER_RELAXED)
    if (total <= !0u32 - count) {
        prependRange(sch + SCH_OFF_GFREE_PREV, first, last)
        memStU32(available, total + count, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
        return
    }
    spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
    var node = first
    while (node != 0u64) {
        let next = rawReadU64(node + 8u64)
        let cjt = node - CJT_OFF_SCHD_PREV
        allCJThreadRemove(cjt)
        cjthreadMemFree(cjt)
        if (node == last) { break }
        node = next
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procFreelistPut(proc: UInt64, cjt: UInt64): Unit {
    if (proc == 0u64) {
        let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
        let node = cjt + CJT_OFF_SCHD_PREV
        cacheGlobal(sch, node, node, 1u32)
        return
    }
    let slab = rawReadU64(cjt + CJT_OFF_STK_SLAB)
    if (slab != 0u64 && rawReadU32(slab + SLAB_CACHEABLE) == 0u32) {
        allCJThreadRemove(cjt)
        cjthreadMemFree(cjt)
        return
    }
    // Only the P owner touches the local list. Transfer the oldest half
    // under one global lock once the cache reaches 64 entries.
    let head = proc + PROC_OFF_FHEAD_PREV
    dlPushHead(head, cjt + CJT_OFF_SCHD_PREV)
    let count = rawReadU32(proc + PROC_OFF_FNUM) + 1u32
    rawWriteU32(proc + PROC_OFF_FNUM, count)
    if (count < FREE_HIGH) { return }
    let last = rawReadU64(head)
    var first = last
    var k = 1u32
    while (k < FREE_REFILL) { first = rawReadU64(first); k++ }
    detachRange(first, last)
    rawWriteU32(proc + PROC_OFF_FNUM, count - k)
    cacheGlobal(rawReadU64(proc + PROC_OFF_SCHEDULE), first, last, k)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procFreelistGet(proc: UInt64): UInt64 {
    var count = rawReadU32(proc + PROC_OFF_FNUM)
    if (count == 0u32) {
        let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
        let available = u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM)
        if (memLdU32(available, MEMORY_ORDER_ACQUIRE) == 0u32) { return 0u64 }
        spinLockAddr(sch + SCH_OFF_GFREE_LOCK)
        let total = memLdU32(available, MEMORY_ORDER_RELAXED)
        if (total == 0u32) {
            spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
            return 0u64
        }
        count = if (total < FREE_REFILL) { total } else { FREE_REFILL }
        var first = rawReadU64(sch + SCH_OFF_GFREE_NEXT)
        var last = first
        var k = 1u32
        while (k < count) { last = rawReadU64(last + 8u64); k++ }
        detachRange(first, last)
        memStU32(available, total - count, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
        // Preserve refill order. Reverse only after releasing the lock.
        while (first != 0u64) {
            let next = rawReadU64(first + 8u64)
            dlPushHead(proc + PROC_OFF_FHEAD_PREV, first)
            first = next
        }
    }
    let nd = rawReadU64(proc + PROC_OFF_FHEAD_NEXT)
    dlRemove(nd)
    rawWriteU32(proc + PROC_OFF_FNUM, count - 1u32)
    return nd - CJT_OFF_SCHD_PREV
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schGfreelistGet(sch: UInt64): UInt64 {
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM), MEMORY_ORDER_ACQUIRE) == 0u32) {
        return 0u64
    }
    spinLockAddr(sch + SCH_OFF_GFREE_LOCK)
    if (dlIsEmpty(sch + SCH_OFF_GFREE_PREV)) {
        spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
        return 0u64
    }
    let nd = rawReadU64(sch + SCH_OFF_GFREE_NEXT)
    dlRemove(nd)
    let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM), 1u32)
    spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
    return nd - CJT_OFF_SCHD_PREV
}
