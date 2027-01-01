// CJThread lifetime and GC root inventory.

package rt_sched

import rt_asm.asmCallFn3
import rt_sys.sysMadvise
@When[os != "macOS" && os != "iOS"]
import rt_sys.VMEM_MADV_DONTNEED as STACK_DISCARD
@When[os == "macOS" || os == "iOS"]
import rt_sys.VMEM_MADV_FREE as STACK_DISCARD
@When[os == "Windows"]
import rt_asm.asmTlsBase
import rt_mem.{
    rawReadU8,
    rawWriteU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    rawMemCopy,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicFetchAddU64 as memAddU64,
    atomicFetchSubU64 as memSubU64
}

// All-CJThread Inventory & ZGC Root Visit Barrier

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allCJThreadAdd(cjt: UInt64): Unit {
    let mgr = ensureMgr()
    // A slot's address is stable across reuse (its thread ID is not).
    let shard = inventoryShard(mgr, (cjt / SLOT_BYTES) % CJT_SHARDS)
    spinLockAddr(shard)
    dlPushTail(shard + SHARD_LIST, cjt + CJT_OFF_ALL_PREV)
    rawWriteU64(shard + SHARD_COUNT, rawReadU64(shard + SHARD_COUNT) + 1u64)
    spinUnlockAddr(shard)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allCJThreadRemove(cjt: UInt64): Unit {
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) { return }
    let shard = inventoryShard(mgr, (cjt / SLOT_BYTES) % CJT_SHARDS)
    spinLockAddr(shard)
    let node = cjt + CJT_OFF_ALL_PREV
    if (!dlIsEmpty(node)) {
        dlRemove(node)
        rawWriteU64(shard + SHARD_COUNT, rawReadU64(shard + SHARD_COUNT) - 1u64)
    }
    spinUnlockAddr(shard)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadRootsAreArmed(cjt: UInt64, expectedColor: UInt64): Bool {
    if (cjt == 0u64) { return false }
    let saved = memLdU64(u64ToU64Ptr(cjt + CJT_OFF_ROOT_COLOR), MEMORY_ORDER_ACQUIRE)
    return saved != 0u64 && saved != expectedColor
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadVisitRoots(cjt: UInt64, visitorFn: UInt64, handle: UInt64): UInt64 {
    if (cjt == 0u64 || visitorFn == 0u64) { return 0u64 }
    spinLockAddr(cjt + CJT_OFF_ROOT_LOCK)
    let argStart = rawReadU64(cjt + CJT_OFF_ARG_START)
    let color = memLdU64(u64ToU64Ptr(cjt + CJT_OFF_ROOT_COLOR), MEMORY_ORDER_ACQUIRE)
    if (argStart != 0u64 && color != 0u64) {
        let prev = rtHook(SCHED_HOOK_BIND_UNCOLORED_COLOR, cjt + CJT_OFF_ROOT_COLOR, 0u64, 0u64, 0u64)
        let _ = asmCallFn3(visitorFn, argStart, handle, 0u64)
        let _ = rtHook(SCHED_HOOK_BIND_UNCOLORED_COLOR, prev, 0u64, 0u64, 0u64)
    }
    spinUnlockAddr(cjt + CJT_OFF_ROOT_LOCK)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleAllCJThreadVisit(visitorFn: UInt64, handle: UInt64): UInt64 {
    let mgr = g_schedMgrPtr
    if (mgr == 0u64 || visitorFn == 0u64) { return 0u64 }
    var i = 0u64
    while (i < CJT_SHARDS) {
        let shard = inventoryShard(mgr, i)
        spinLockAddr(shard)
        let head = shard + SHARD_LIST
        var nd = rawReadU64(head + 8u64)
        while (nd != head) {
            let next = rawReadU64(nd + 8u64)
            let cjt = nd - CJT_OFF_ALL_PREV
            let _ = schedLiveCJThreadVisitRoots(cjt, visitorFn, handle)
            nd = next
        }
        spinUnlockAddr(shard)
        i += 1u64
    }
    return 0u64
}

// CJThread allocation, creation, entry and exit

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func nextThreadId(): UInt64 {
    let mgr = ensureMgr()
    let proc = curProcessor()
    if (proc == 0u64) {
        return memAddU64(u64ToU64Ptr(mgr + MGR_OFF_CJT_ID_GEN), 1u64)
    }
    let nextId = rawReadU64(proc + PROC_OFF_NEXT_TID)
    let endId = rawReadU64(proc + PROC_OFF_END_TID)
    if (nextId == endId) {
        let base = memAddU64(u64ToU64Ptr(mgr + MGR_OFF_CJT_ID_GEN), 64u64)
        rawWriteU64(proc + PROC_OFF_NEXT_TID, base + 1u64)
        rawWriteU64(proc + PROC_OFF_END_TID, base + 64u64)
        return base
    }
    rawWriteU64(proc + PROC_OFF_NEXT_TID, nextId + 1u64)
    return nextId
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadMemFree(cjt: UInt64): Unit {
    let mgr = g_schedMgrPtr
    let dtorFn = if (mgr != 0u64) { rawReadU64(mgr + MGR_OFF_DESTRUCTOR_FN) } else { 0u64 }
    let parkedMut = rawReadU64(cjt + CJT_OFF_PARKED_MUT)
    if (parkedMut != 0u64) {
        rawWriteU64(cjt + CJT_OFF_PARKED_MUT, 0u64)
        if (dtorFn != 0u64) {
            let _ = asmCallFn3(dtorFn, parkedMut, 0u64, 0u64)
        }
    }
    let slab = rawReadU64(cjt + CJT_OFF_STK_SLAB)
    if (slab != 0u64) {
        // A long-lived sibling can keep the arena mapped. Discard the
        // exceptional deep frames even if this slot is never reused.
        let size = rawReadU64(cjt + CJT_OFF_STK_SIZE)
        if (size > STABLE_STACK_RETAIN_LIMIT) {
            let _ = sysMadvise(rawReadU64(cjt + CJT_OFF_STK_TOP), size, STACK_DISCARD)
        }
        freeSlabTask(cjt, slab)
    } else {
        freeCJThreadStack(cjt)
        schedFree(cjt)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadFree(cjt: UInt64, reuse: Bool): Unit {
    let mgr = g_schedMgrPtr
    let dtorFn = if (mgr != 0u64) { rawReadU64(mgr + MGR_OFF_DESTRUCTOR_FN) } else { 0u64 }
    let mutatorPtr = rawReadU64(cjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64 && dtorFn != 0u64) {
        rawWriteU64(cjt + CJT_OFF_MUTATOR, 0u64)
        let _ = asmCallFn3(dtorFn, mutatorPtr, 0u64, 0u64)
    }
    let targetSch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let defSize = if (targetSch != 0u64) { rawReadU64(targetSch + SCH_OFF_STK_SIZE) } else { 0u64 }
    let initSize = rawReadU64(cjt + CJT_OFF_STK_INIT_SZ)
    if (reuse && targetSch != 0u64 && initSize == defSize &&
        Int32(rawReadU32(targetSch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT &&
        (rawReadU32(cjt + CJT_OFF_FLAGS) & CJT_FLAG_THREAD0) == 0u32 &&
        rawReadU64(cjt + CJT_OFF_POLL_OWNER) == 0u64 &&
        memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE) == CJTHREAD_STATE_IDLE &&
        memLdU32(u64ToU32Ptr(targetSch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) == SCHD_STATE_RUNNING) {
        let p = ownedProcessor(targetSch)
        if (p != 0u64 || rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64) {
            procFreelistPut(p, cjt)
            return
        }
    }
    allCJThreadRemove(cjt)
    cjthreadMemFree(cjt)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadMemAlloc(sch: UInt64, stackSizeAlign: UInt64, stackGrow: Bool): UInt64 {
    let pooled = stackGrow && g_workerHook != 0u64 && stackSizeAlign <= SLOT_LIMIT &&
        CJT_TOTAL_ALLOC + TASK_TLS_BYTES <= SLOT_BYTES &&
        rawReadU32(sch + SCH_OFF_STK_PROTECT) == 0u32 &&
        Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT
    let cjt = if (pooled) { allocSlabTask(sch) } else { schedCalloc(CJT_TOTAL_ALLOC + TASK_TLS_BYTES) }
    if (cjt == 0u64) { return 0u64 }
    rawWriteU64(cjt + CJT_OFF_SCHEDULE, sch)
    if (!allocCJThreadStack(sch, cjt, stackSizeAlign, stackGrow)) {
        cjthreadMemFree(cjt)
        return 0u64
    }
    dlInit(cjt + CJT_OFF_SCHD_PREV)
    dlInit(cjt + CJT_OFF_ALL_PREV)
    dlInit(cjt + CJT_OFF_SINGLE_PREV)
    return cjt
}

// Standalone unit tests need a growable CJThread without enqueueing executable
// work onto a live processor. Runtime callers use schedLiveCJThreadNewCore;
// this helper is deliberately unbound from the C++ ABI.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTestStackCJThreadNew(sch: UInt64): UInt64 {
    if (sch == 0u64) { return 0u64 }
    let size = rawReadU64(sch + SCH_OFF_STK_SIZE)
    let cjt = cjthreadMemAlloc(sch, alignUpU64(size, g_pageSize), true)
    if (cjt != 0u64) { allCJThreadAdd(cjt) }
    return cjt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadInitFields(cjt: UInt64, argStart: UInt64, argSize: UInt32, rootColor: UInt64): Unit {
    spinLockAddr(cjt + CJT_OFF_ROOT_LOCK)
    rawMemZero(cjt + CJT_TLS, TASK_TLS_BYTES)
    if (g_schedPoisonSlab != 0u64) {
        // Fill unused TASK_TLS padding [120..352) and [472..504), preserving
        // ThreadLocalData + TASK_WORKER [0..120), CARRIER_CONTEXT / CARRIER_GROW_REQUEST /
        // OHOS UI stack head / CARRIER_STACK_GUARD [352..472),
        // TASK_WATERMARK [504..512), and ExceptionWrapper/unwind [512..1408).
        schedPoisonRange(cjt + CJT_TLS + 120u64, 232u64)
        schedPoisonRange(cjt + CJT_TLS + 472u64, 32u64)
    }
    rawWriteU64(cjt + CJT_OFF_THREAD, 0u64)
    rawMemZero(cjt + CJT_OFF_LOCAL_DATA, UInt64(CJTHREAD_KEYS_MAX) * 8u64)
    rawMemZero(cjt + CJT_OFF_ARG_BUF, COARGS_SIZE_MAX)
    rawWriteU32(cjt + CJT_OFF_ARG_SIZE, argSize)
    if (argStart != 0u64 && argSize > 0u32) {
        let copySz = if (UInt64(argSize) > COARGS_SIZE_MAX) { COARGS_SIZE_MAX } else { UInt64(argSize) }
        rawMemCopy(cjt + CJT_OFF_ARG_BUF, argStart, copySz)
        rawWriteU64(cjt + CJT_OFF_ARG_START, cjt + CJT_OFF_ARG_BUF)
    } else {
        rawWriteU64(cjt + CJT_OFF_ARG_START, 0u64)
    }
    rawWriteU64(cjt + CJT_OFF_BOUND_THR, 0u64)
    rawWriteU64(cjt + CJT_OFF_POLL_OWNER, 0u64)
    rawWriteU32(cjt + CJT_OFF_PREEMPT_OFF, 0u32)
    rawWriteU32(cjt + CJT_OFF_RESULT, 0u32)
    rawWriteU32(cjt + CJT_OFF_CO_ERRNO, 0u32)
    rawWriteU32(cjt + CJT_OFF_FLAGS, CJT_FLAG_AWAITING_FIRST)
    rawWriteU8(cjt + CJT_OFF_NAME, 0u8)
    dlInit(cjt + CJT_OFF_SCHD_PREV)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_IDLE, MEMORY_ORDER_RELAXED)
    memStU64(u64ToU64Ptr(cjt + CJT_OFF_ROOT_COLOR), rootColor, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(cjt + CJT_OFF_ROOT_LOCK)
}

// Trampoline `@C` functions for CJThreadMcall / CJThreadMcallNosave / CJThreadContextInit:

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampMexit(delCjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(delCjt)
    let _ = workerCall(MN_TASK_EXIT, delCjt, 0u64)
    returnFromTask(delCjt)
    let sch = rawReadU64(delCjt + CJT_OFF_SCHEDULE)
    spinLockAddr(delCjt + CJT_OFF_ROOT_LOCK)
    rawWriteU64(delCjt + CJT_OFF_ARG_START, 0u64)
    memStU64(u64ToU64Ptr(delCjt + CJT_OFF_ROOT_COLOR), 0u64, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(delCjt + CJT_OFF_ROOT_LOCK)
    memStU32(u64ToU32Ptr(delCjt + CJT_OFF_STATE), CJTHREAD_STATE_IDLE, MEMORY_ORDER_RELAXED)
    if (rawReadU64(delCjt + CJT_OFF_BOUND_THR) != 0u64) { unbindWorker(delCjt) }
    cleanCJThreadKeys(delCjt)
    cjthreadFree(delCjt, true)
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) != SCHD_TYPE_DEFAULT) {
        let _ = memSubU64(u64ToU64Ptr(sch + SCH_OFF_CJT_NUM), 1u64)
    }
    processorScheduleLoop()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampEntry(cjt: UInt64): UInt64 {
    let fnPtr = rawReadU64(cjt + CJT_OFF_FUNC)
    let arg = rawReadU64(cjt + CJT_OFF_ARG_START)
    let argSz = UInt64(rawReadU32(cjt + CJT_OFF_ARG_SIZE))
    if (fnPtr != 0u64) {
        let _ = asmCallFn3(fnPtr, arg, argSz, 0u64)
    }
    cleanCJThreadKeys(cjt)
    let mexitFn: CFunc<(UInt64) -> UInt64> = schedTrampMexit
    unsafe {
        CJThreadMcallNosave(CPointer<Unit>(mexitFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampEntryInitMutator(cjt: UInt64): UInt64 {
    let mgr = g_schedMgrPtr
    if (mgr != 0u64) {
        let createMut = rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_CREATE_MUTATOR) * 8u64)
        if (createMut != 0u64) {
            let _ = asmCallFn3(createMut, 0u64, 0u64, 0u64)
        }
    }
    let fnPtr = rawReadU64(cjt + CJT_OFF_FUNC)
    let arg = rawReadU64(cjt + CJT_OFF_ARG_START)
    let argSz = UInt64(rawReadU32(cjt + CJT_OFF_ARG_SIZE))
    if (fnPtr != 0u64) {
        let _ = asmCallFn3(fnPtr, arg, argSz, 0u64)
    }
    cleanCJThreadKeys(cjt)
    if (mgr != 0u64) {
        let destroyMut = rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_DESTROY_MUTATOR) * 8u64)
        if (destroyMut != 0u64) {
            let _ = asmCallFn3(destroyMut, 0u64, 0u64, 0u64)
        }
    }
    let mexitFn: CFunc<(UInt64) -> UInt64> = schedTrampMexit
    unsafe {
        CJThreadMcallNosave(CPointer<Unit>(mexitFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampMpark(parkCjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(parkCjt)
    returnFromTask(parkCjt)
    let sch = rawReadU64(parkCjt + CJT_OFF_SCHEDULE)
    let mutatorPtr = rawReadU64(parkCjt + CJT_OFF_MUTATOR)
    let tls = schedGetTls()
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_UI) {
        let _ = rtHook(SCHED_HOOK_SET_MUTATOR, tls, 0u64, 0u64, 0u64)
    }
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(parkCjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(parkCjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    memStU32(u64ToU32Ptr(parkCjt + CJT_OFF_STATE), CJTHREAD_STATE_PENDING, MEMORY_ORDER_RELEASE)
    let cjt0 = tlsGetCJThread()
    let cbFn = rawReadU64(cjt0 + CJT_OFF_FUNC)
    let cbArg = rawReadU64(cjt0 + CJT_OFF_ARG_START)
    if (cbFn != 0u64) {
        let err = Int32(asmCallFn3(cbFn, cbArg, parkCjt, 0u64))
        if (err != 0i32) {
            // Rollback park: resume parkCjt immediately
            if (g_workerHook == 0u64) { memStU32(u64ToU32Ptr(parkCjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED) }
            rawWriteU32(parkCjt + CJT_OFF_RESULT, UInt32(err))
            if (mutatorPtr != 0u64) {
                let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
                let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
            }
            unsafe {
                CJThreadExecute(u64ToUnitPtr(parkCjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, parkCjt))))
            }
            return 0u64
        }
    }
    processorScheduleLoop()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampMresched(reCjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(reCjt)
    returnFromTask(reCjt)
    let sch = rawReadU64(reCjt + CJT_OFF_SCHEDULE)
    let mutatorPtr = rawReadU64(reCjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(reCjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(reCjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    memStU32(u64ToU32Ptr(reCjt + CJT_OFF_STATE), CJTHREAD_STATE_READY, MEMORY_ORDER_RELEASE)
    let _ = schGlobalQueuePushOne(sch, reCjt)
    wakeAfterEnqueue(sch)
    processorScheduleLoop()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampMraw(parkCjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(parkCjt)
    returnFromTask(parkCjt)
    let mutatorPtr = rawReadU64(parkCjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(parkCjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(parkCjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    memStU32(u64ToU32Ptr(parkCjt + CJT_OFF_STATE), CJTHREAD_STATE_PENDING, MEMORY_ORDER_RELEASE)
    let cjt0 = tlsGetCJThread()
    let nextCjt = rawReadU64(cjt0 + CJT_OFF_ARG_START)
    let thr = curThread()
    let nextBoundThr = rawReadU64(nextCjt + CJT_OFF_BOUND_THR)
    let curBoundCjt = if (thr != 0u64) { rawReadU64(thr + THR_OFF_BOUND_CJT) } else { 0u64 }
    if ((nextBoundThr != 0u64 && nextBoundThr != thr) ||
        (curBoundCjt != 0u64 && curBoundCjt != nextCjt)) {
        // Respect OS-thread binding: hand off `nextCjt` via the normal scheduler path.
        let sch = rawReadU64(nextCjt + CJT_OFF_SCHEDULE)
        memStU32(u64ToU32Ptr(nextCjt + CJT_OFF_STATE), CJTHREAD_STATE_READY, MEMORY_ORDER_RELEASE)
        let _ = schGlobalQueuePushOne(sch, nextCjt)
        wakeAfterEnqueue(sch)
        processorScheduleLoop()
        return 0u64
    }
    let flg = rawReadU32(nextCjt + CJT_OFF_FLAGS)
    rawWriteU32(nextCjt + CJT_OFF_FLAGS, flg & (!CJT_FLAG_AWAITING_FIRST))
    memStU32(u64ToU32Ptr(nextCjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED)
    let tls = schedGetTls()
    rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(nextCjt))
    let nextMut = rawReadU64(nextCjt + CJT_OFF_MUTATOR)
    if (nextMut != 0u64) {
        let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, nextMut, 0u64, 0u64)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, nextMut, tls, 0u64, 0u64)
    }
    unsafe {
        CJThreadExecute(u64ToUnitPtr(nextCjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, nextCjt))))
    }
    return 0u64
}

// WinCjCtxResume loads these three fields even on first dispatch.
// StackLimit describes accessible memory, independent of the compiler guard.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winInitBounds(cjt: UInt64): Unit {
    let ctx = cjt + CJT_OFF_CONTEXT
    let res = rawReadU64(cjt + CJT_OFF_STK_RESV)
    let pooled = rawReadU64(cjt + CJT_OFF_STK_SLAB) != 0u64
    let low = if (pooled) { res - SLOT_MARGIN } else { rawReadU64(cjt + CJT_OFF_STK_TOP) }
    rawWriteU64(ctx + 0xf8u64, low)
    rawWriteU64(ctx + 0x100u64, rawReadU64(cjt + CJT_OFF_STK_BASE))
    let guard = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    let allocation = if (pooled) { low } else if (res != 0u64) { res } else if (guard != 0u64) { guard } else { low }
    rawWriteU64(ctx + 0x108u64, allocation)
}

// Guarded stacks open pages explicitly. Slab bounds remain constant.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSetStackLimit(cjt: UInt64, low: UInt64): Unit {
    if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64) {
        rawWriteU64(cjt + CJT_OFF_CONTEXT + 0xf8u64, low)
        if (tlsGetCJThread() == cjt) { rawWriteU64(asmTlsBase() + 16u64, low) }
    }
}

// Mcall and McallNosave reset SP without going through WinCjCtxResume.
// Rebind the TEB on entry, before calling any worker or managed hooks.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winEnterScheduler(task: UInt64): Unit {
    // Mcall just rebound the task's TLS slot to cjthread0. Read it
    // directly so even TlsGetValue runs with the correct stack bounds.
    let cjt0 = if (g_workerHook != 0u64) {
        rawReadU64(task + CJT_TLS + UInt64(TLD_CJTHREAD_OFFSET))
    } else { tlsGetCJThread() }
    let ctx = cjt0 + CJT_OFF_CONTEXT
    let teb = asmTlsBase()
    rawWriteU64(teb + 8u64, rawReadU64(ctx + 0x100u64))
    rawWriteU64(teb + 16u64, rawReadU64(ctx + 0xf8u64))
    rawWriteU64(teb + 0x1478u64, rawReadU64(ctx + 0x108u64))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadMake(cjt: UInt64, fnPtr: UInt64, cjFromC: Bool): Unit {
    let _ = rtHook(SCHED_HOOK_CONSTRUCT_MUTATOR, cjt, 0u64, 0u64, 0u64)
    rawWriteU64(cjt + CJT_OFF_FUNC, fnPtr)
    rawMemZero(cjt + CJT_OFF_CONTEXT, CJT_CTX_SIZE)
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        return
    }
    @When[os == "Windows"]
    let _ = winInitBounds(cjt)
    let stackBase = rawReadU64(cjt + CJT_OFF_STK_CJBASE)
    if (cjFromC) {
        let eFn: CFunc<(UInt64) -> UInt64> = schedTrampEntryInitMutator
        unsafe { CJThreadContextInit(u64ToUnitPtr(cjt + CJT_OFF_CONTEXT), CPointer<Unit>(eFn), u64ToU8Ptr(stackBase)) }
    } else {
        let eFn: CFunc<(UInt64) -> UInt64> = schedTrampEntry
        unsafe { CJThreadContextInit(u64ToUnitPtr(cjt + CJT_OFF_CONTEXT), CPointer<Unit>(eFn), u64ToU8Ptr(stackBase)) }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthread0Make(cjt0: UInt64): Unit {
    let sch = rawReadU64(cjt0 + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    rawWriteU64(cjt0 + CJT_OFF_ID, 0u64)
    rawWriteU32(cjt0 + CJT_OFF_FLAGS, CJT_FLAG_THREAD0)
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        return
    }
    @When[os == "Windows"]
    let _ = winInitBounds(cjt0)
    let stackBase = rawReadU64(cjt0 + CJT_OFF_STK_CJBASE)
    unsafe { CJThreadContextInit(u64ToUnitPtr(cjt0 + CJT_OFF_CONTEXT), CPointer<Unit>(), u64ToU8Ptr(stackBase)) }
}

// `CJThreadAttrInner` layout (120B, matching `cjthread.h:126-133`):
// stackSize@0 (8B), cjFromC@8 (1B), named@9 (1B), name@10 (32B), hasSpecificData@42 (1B), pad, specificData@48 (72B)
const ATTR_OFF_STK_SIZE: UInt64 = 0u64
const ATTR_OFF_CJ_FROM_C: UInt64 = 8u64
const ATTR_OFF_NAMED: UInt64 = 9u64
const ATTR_OFF_NAME: UInt64 = 10u64
const ATTR_OFF_HAS_SPEC: UInt64 = 42u64
const ATTR_OFF_SPEC_DATA: UInt64 = 48u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrInit(attr: UInt64): UInt64 {
    if (attr != 0u64) {
        rawMemZero(attr, 120u64)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrNameSet(attr: UInt64, namePtr: UInt64): Int32 {
    if (attr == 0u64 || namePtr == 0u64) { return ERRNO_SCHD_CJTHREAD_ARG_INVALID }
    var i: UInt64 = 0u64
    while (i < CJTHREAD_NAME_SIZE - 1u64) {
        let ch = rawReadU8(namePtr + i)
        rawWriteU8(attr + ATTR_OFF_NAME + i, ch)
        if (ch == 0u8) { break }
        i = i + 1u64
    }
    rawWriteU8(attr + ATTR_OFF_NAME + i, 0u8)
    rawWriteU8(attr + ATTR_OFF_NAMED, 1u8)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrStackSizeSet(attr: UInt64, sz: UInt32): UInt64 {
    if (attr != 0u64) { rawWriteU64(attr + ATTR_OFF_STK_SIZE, UInt64(sz)) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrCjFromCSet(attr: UInt64, flag: Bool): UInt64 {
    if (attr != 0u64) { rawWriteU8(attr + ATTR_OFF_CJ_FROM_C, if (flag) { 1u8 } else { 0u8 }) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrSpecificSet(attr: UInt64, num: UInt32, dataPtr: UInt64): Int32 {
    if (num > CJTHREAD_KEYS_MAX) { return ERRNO_SCHD_CJTHREAD_ARG_INVALID }
    if (num == 0u32) { return 0i32 }
    if (attr == 0u64 || dataPtr == 0u64) { return ERRNO_SCHD_CJTHREAD_ARG_INVALID }
    let cnt = memLdU32(unsafe { CPointer<UInt32>(inout g_cjthreadKeysAbi) }, MEMORY_ORDER_ACQUIRE)
    rawMemZero(attr + ATTR_OFF_SPEC_DATA, UInt64(CJTHREAD_KEYS_MAX) * 8u64)
    // Each CJThreadSpecificDataInner is { key: u32 (0), pad (4), value: void* (8) } = 16 bytes
    var i: UInt32 = 0u32
    while (i < num) {
        let key = rawReadU32(dataPtr + UInt64(i) * 16u64)
        let val = rawReadU64(dataPtr + UInt64(i) * 16u64 + 8u64)
        if (key >= CJTHREAD_KEYS_MAX || key >= cnt) {
            rawMemZero(attr + ATTR_OFF_SPEC_DATA, UInt64(CJTHREAD_KEYS_MAX) * 8u64)
            rawWriteU8(attr + ATTR_OFF_HAS_SPEC, 0u8)
            return ERRNO_SCHD_CJTHREAD_KEY_INVALID
        }
        rawWriteU64(attr + ATTR_OFF_SPEC_DATA + UInt64(key) * 8u64, val)
        i = i + 1u32
    }
    rawWriteU8(attr + ATTR_OFF_HAS_SPEC, 1u8)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeAfterEnqueue(sch: UInt64): Unit {
    let _ = schedLiveProcessorWake(sch, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadNewCore(
    sch: UInt64,
    attr: UInt64,
    fnPtr: UInt64,
    argStart: UInt64,
    argSize: UInt32,
    rootColor: UInt64,
    creatorPc: UInt64,
    creatorFd: UInt64,
    creatorLn: UInt64,
    creatorFlg: UInt64
): UInt64 {
    if (sch == 0u64 || fnPtr == 0u64) { return 0u64 }
    let defStkSize = rawReadU64(sch + SCH_OFF_STK_SIZE)
    let reqStk = if (attr != 0u64) { rawReadU64(attr + ATTR_OFF_STK_SIZE) } else { 0u64 }
    var stkAlign = if (reqStk == 0u64) { defStkSize } else { alignUpU64(reqStk, g_pageSize) }
    let stkGrow = rawReadU32(sch + SCH_OFF_STK_GROW) != 0u32
    if (stkGrow && stkAlign < 8192u64) { stkAlign = alignUpU64(8192u64, g_pageSize) }
    let cjFromC = attr != 0u64 && rawReadU8(attr + ATTR_OFF_CJ_FROM_C) != 0u8
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))

    let cid = nextThreadId()
    var cjt = 0u64
    if (stkAlign == defStkSize && schType == SCHD_TYPE_DEFAULT) {
        let p = ownedProcessor(sch)
        cjt = if (p != 0u64) { procFreelistGet(p) } else { schGfreelistGet(sch) }
        if (cjt != 0u64 && !resetCachedStack(cjt)) {
            allCJThreadRemove(cjt)
            cjthreadMemFree(cjt)
            cjt = 0u64
        }
    }
    var newlyCreated = false
    if (cjt == 0u64) {
        cjt = cjthreadMemAlloc(sch, stkAlign, stkGrow)
        if (cjt == 0u64) { return 0u64 }
        newlyCreated = true
    }
    rawWriteU64(cjt + CJT_OFF_SCHEDULE, sch)
    cjthreadInitFields(cjt, argStart, argSize, rootColor)
    if (attr != 0u64) {
        if (rawReadU8(attr + ATTR_OFF_NAMED) != 0u8) {
            rawMemCopy(cjt + CJT_OFF_NAME, attr + ATTR_OFF_NAME, CJTHREAD_NAME_SIZE)
        }
        if (rawReadU8(attr + ATTR_OFF_HAS_SPEC) != 0u8) {
            rawMemCopy(cjt + CJT_OFF_LOCAL_DATA, attr + ATTR_OFF_SPEC_DATA, UInt64(CJTHREAD_KEYS_MAX) * 8u64)
        }
    }
    rawWriteU64(cjt + CJT_OFF_ID, cid)
    rawWriteU64(cjt + CJT_OFF_CREATOR_PC, creatorPc)
    rawWriteU64(cjt + CJT_OFF_CREATOR_FD, creatorFd)
    rawWriteU64(cjt + CJT_OFF_CREATOR_LN, creatorLn)
    rawWriteU64(cjt + CJT_OFF_CREATOR_FLG, creatorFlg)
    if (newlyCreated) {
        allCJThreadAdd(cjt)
    }
    cjthreadMake(cjt, fnPtr, cjFromC)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_READY, MEMORY_ORDER_RELEASE)
    if (schType != SCHD_TYPE_DEFAULT) {
        let _ = memAddU64(u64ToU64Ptr(sch + SCH_OFF_CJT_NUM), 1u64)
    }
    if (schType == SCHD_TYPE_EXCLUSIVE) {
        return cjt
    }
    // Enqueue onto local processor if on same schedule, else global queue
    let localProc = ownedProcessor(sch)
    if (localProc != 0u64) {
        let _ = procEnqueue(localProc, cjt, false)
    } else {
        let _ = schGlobalQueuePushOne(sch, cjt)
    }
    // Match C++ CJThreadNew: every publication reaches WakeAfterEnqueue.  The
    // helper suppresses only when a real searcher is already reserved.
    wakeAfterEnqueue(sch)
    return cjt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadNew(
    sch: UInt64,
    attr: UInt64,
    fnPtr: UInt64,
    argStart: UInt64,
    argSize: UInt32,
    createSource: UInt32,
    rootColor: UInt64
): UInt64 {
    let _ = createSource
    return schedLiveCJThreadNewCore(sch, attr, fnPtr, argStart, argSize, rootColor, 0u64, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadNewWithCreator(
    sch: UInt64,
    attr: UInt64,
    fnPtr: UInt64,
    argStart: UInt64,
    argSize: UInt32,
    createSource: UInt32,
    rootColor: UInt64,
    creatorPtr: UInt64
): UInt64 {
    let _ = createSource
    var ip = 0u64
    var funcStart = 0u64
    var funcDesc = 0u64
    if (creatorPtr != 0u64) {
        ip = rawReadU64(creatorPtr + 0u64)
        funcStart = rawReadU64(creatorPtr + 8u64)
        funcDesc = rawReadU64(creatorPtr + 16u64)
    }
    return schedLiveCJThreadNewCore(sch, attr, fnPtr, argStart, argSize, rootColor, ip, funcStart, funcDesc, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadNewToDefault(attr: UInt64, fnPtr: UInt64, argStart: UInt64, argSize: UInt32): UInt64 {
    let defSch = g_schedManagerAbi.words[1]
    return schedLiveCJThreadNewCore(defSch, attr, fnPtr, argStart, argSize, 0u64, 0u64, 0u64, 0u64, 0u64)
}
