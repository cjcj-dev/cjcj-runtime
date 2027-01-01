// Standalone bridge. rt_sync and rt_zgc_cycle both depend on rt_sched.
// Install the reverse calls once, before publishing the first worker.
package rt_sched

import rt_asm.asmCallFn3
import rt_mem.{rawMemCopy, rawReadU32, rawWriteU32, rawReadU64, rawWriteU64, atomicLoadAcquireU32, atomicFetchAddU64, atomicStoreReleaseU64}

public const MN_DISPATCH = 1u64
public const MN_RETURN = 2u64
public const MN_ENTER_SAFE = 3u64
public const MN_LEAVE_SAFE = 4u64
public const MN_SUSPEND_SAFE = 5u64
public const MN_RESTORE_SAFE = 6u64
public const MN_RUN_TASK = 7u64
public const MN_POLL = 8u64
public const MN_JOIN = 9u64
public const MN_SELF = 10u64
public const MN_RETAIN = 11u64
public const MN_RELEASE = 12u64
public const MN_TASK_EXIT = 13u64
var g_workerHook = 0u64
var g_createWorker = 0u64

// Managed frames can spill their TLS register across a context switch.
// Keep its address stable and rebind the worker-owned fields on dispatch.
public const CJT_TLS = CJT_OFF_ARG_BUF + COARGS_SIZE_MAX
// Last TLS word belongs to the task across worker migrations. The exception
// object is the second word of the following ExceptionWrapper.
const TASK_TLS_SIZE = 512u64
public const TASK_WATERMARK = TASK_TLS_SIZE - 8u64
public const TASK_EXCEPTION = TASK_TLS_SIZE + 8u64
const TASK_EH_INIT_RETURN = TASK_TLS_SIZE + 80u64
const TASK_TLS_BYTES = TASK_TLS_SIZE + 896u64 // ThreadLocalData, unwind context, exception wrapper

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedInstallWorkers(hook: UInt64, create: UInt64): Unit {
    g_workerHook = hook
    g_createWorker = create
    tlsSetCJThread(0u64)
    tlsSetSchedule(0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func workerCall(op: UInt64, a: UInt64, b: UInt64): UInt64 {
    if (g_workerHook == 0u64) { return 0u64 }
    return asmCallFn3(g_workerHook, op, a, b)
}

@When[arch == "x86_64"]
public const CJT_SP = CJT_OFF_CONTEXT
@When[arch == "aarch64"]
public const CJT_SP = CJT_OFF_CONTEXT + 0x70u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjtEffectiveGuard(cjt: UInt64): UInt64 {
    let guard = rawReadU64(cjt + CJT_OFF_STK_GUARD)
    if (guard == 0u64) { return 0u64 }
    // Keep the guard disarmed across a park while StackOverflowError is being constructed.
    if (g_workerHook != 0u64 &&
        rawReadU64(cjt + CJT_TLS + UInt64(TLD_PROTECT_ADDR_OFFSET)) == 0u64 &&
        rawReadU64(cjt + CJT_TLS + TASK_EH_INIT_RETURN) != 0u64) {
        return 0u64
    }
    let sp = rawReadU64(cjt + CJT_SP)
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (sp >= top && sp <= guard) { return 0u64 }
    return guard
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dispatchSlot(tls: UInt64, cjt: UInt64): UInt64 {
    if (g_workerHook == 0u64) { return tls + UInt64(TLD_CJTHREAD_OFFSET) }
    let task = cjt + CJT_TLS
    rawWriteU64(task + UInt64(TLD_CJTHREAD_OFFSET), rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET)))
    rawWriteU64(task + UInt64(TLD_SCHEDULE_OFFSET), rawReadU64(cjt + CJT_OFF_SCHEDULE))
    atomicStoreReleaseU64(u64ToU64Ptr(task + UInt64(TLD_PREEMPT_FLAG_OFFSET)), 0u64)
    let guard = rawReadU64(cjt + CJT_OFF_STK_GUARD)
    if (guard != 0u64) { rawWriteU64(task + 464u64, guard) }
    rawWriteU64(task + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(cjt))
    let _ = workerCall(MN_DISPATCH, task, rawReadU64(cjt + CJT_OFF_STK_BASE))
    // Redirect schmon preemption writes from the worker TLD to the active task's TLD.
    // `cjt->thread` is still 0 until CJThreadExecute rebinds it; read `thr` from `cjt0`.
    let cjt0 = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
    let thr = if (cjt0 != 0u64) { rawReadU64(cjt0 + CJT_OFF_THREAD) } else { 0u64 }
    if (thr != 0u64) {
        atomicStoreReleaseU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_FLAG), task + UInt64(TLD_PREEMPT_FLAG_OFFSET))
        atomicStoreReleaseU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_REQ), task + 48u64)
    }
    rawWriteU32(cjt + CJT_OFF_STATE, CJTHREAD_STATE_RUNNING)
    return task + UInt64(TLD_CJTHREAD_OFFSET)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func returnFromTask(_: UInt64): Unit {
    if (g_workerHook == 0u64) { return }
    // CJThreadMcall has already cleared `cjt->thread` and rebound `cjt0->thread = thr`.
    let thr = curThread()
    if (thr != 0u64) {
        atomicStoreReleaseU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_FLAG), 0u64)
        atomicStoreReleaseU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_REQ), 0u64)
    }
    let _ = workerCall(MN_RETURN, 0u64, 0u64)
    if (thr != 0u64) {
        let tls = schedGetTls()
        atomicStoreReleaseU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_FLAG), tls + UInt64(TLD_PREEMPT_FLAG_OFFSET))
        atomicStoreReleaseU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_REQ), tls + 48u64)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedOnWorker(): Bool {
    return g_workerHook != 0u64 && tlsGetSchedule() != 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedIsMonitor(entry: UInt64): Bool {
    let fn: CFunc<(UInt64) -> UInt64> = schedTrampSchmonEntry
    return entry == UInt64(CPointer<Unit>(fn).toUIntNative())
}

// Called only with the mutators stopped. Active stacks use the worker's
// captured SP and register set. Ready and pending stacks use Mcall's image.
// Cached descriptors have no live stack, including after stack decommit.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedVisitOneStopped(cjt: UInt64, visit: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64>, ctx: UInt64): Unit {
    let state = atomicLoadAcquireU32(u64ToU32Ptr(cjt + CJT_OFF_STATE))
    if (state == CJTHREAD_STATE_IDLE) { return }
    let args = rawReadU64(cjt + CJT_OFF_ARG_START)
    if (args != 0u64 && UInt64(rawReadU32(cjt + CJT_OFF_ARG_SIZE)) == LWT_DATA_BYTES) {
        let _ = unsafe { visit(ctx, args, args + LWT_DATA_BYTES, 0u64) }
    }
    let ex = cjt + CJT_TLS + TASK_EXCEPTION
    let _ = unsafe { visit(ctx, ex, ex + 8u64, 0u64) }
    if (state == CJTHREAD_STATE_PENDING || state == CJTHREAD_STATE_READY) {
        let sp = rawReadU64(cjt + CJT_SP)
        let high = rawReadU64(cjt + CJT_OFF_STK_BASE)
        if (sp >= rawReadU64(cjt + CJT_OFF_STK_TOP) && sp < high) {
            let _ = unsafe { visit(ctx, cjt + CJT_OFF_CONTEXT, cjt + CJT_BASE, 0u64) }
            let _ = unsafe { visit(ctx, sp, high, rawReadU64(cjt + CJT_CTX_FP_OFF)) }
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func visitStoppedShard(shard: UInt64, visit: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64>, ctx: UInt64): Unit {
    let head = shard + SHARD_LIST
    var nd = rawReadU64(head + 8u64)
    while (nd != head) {
        let cjt = nd - CJT_OFF_ALL_PREV
        nd = rawReadU64(nd + 8u64)
        schedVisitOneStopped(cjt, visit, ctx)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedVisitStoppedStacks(visit: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64>, ctx: UInt64): Unit {
    let mgr = g_schedMgrPtr
    if (g_workerHook == 0u64 || mgr == 0u64) { return }
    var i = 0u64
    while (i < CJT_SHARDS) {
        let shard = inventoryShard(mgr, i)
        spinLockAddr(shard)
        visitStoppedShard(shard, visit, ctx)
        spinUnlockAddr(shard)
        i += 1u64
    }
}

// Must be a literal matching CJT_SHARDS so `--freestanding` keeps it in `.data`.
var g_stoppedCursor: UInt64 = 64u64

// Lock in increasing order until End. The lists themselves are the snapshot,
// so Begin is independent of task count and cannot fail to allocate. The
// dispatch work estimate includes cached descriptors, skipped by the visitor.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedStoppedStacksBegin(): UInt64 {
    let mgr = g_schedMgrPtr
    if (g_workerHook == 0u64 || mgr == 0u64) { return 0u64 }
    var count = 0u64
    var i = 0u64
    while (i < CJT_SHARDS) {
        let shard = inventoryShard(mgr, i)
        spinLockAddr(shard)
        count += rawReadU64(shard + SHARD_COUNT)
        i += 1u64
    }
    g_stoppedCursor = 0u64
    if (count == 0u64) { schedStoppedStacksEnd() }
    return count
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedVisitStoppedChunk(visit: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64>, ctx: UInt64): Unit {
    let cursor = unsafe { CPointer<UInt64>(inout g_stoppedCursor) }
    while (true) {
        let i = atomicFetchAddU64(cursor, 1u64)
        if (i >= CJT_SHARDS) { break }
        visitStoppedShard(inventoryShard(g_schedMgrPtr, i), visit, ctx)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedStoppedStacksEnd(): Unit {
    g_stoppedCursor = CJT_SHARDS
    var i = CJT_SHARDS
    while (i > 0u64) {
        i -= 1u64
        spinUnlockAddr(inventoryShard(g_schedMgrPtr, i))
    }
}

public const WORKER_IO_POLL = 0u64
public const WORKER_IO_IDLE = 1u64
public const WORKER_IO_EXIT = 2u64

// Install the reverse call lazily, on the worker's first socket wait.
// Exclusive, bound and foreign callers keep the ordinary poll path.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedWorkerIOState(): UInt64 {
    if (!schedOnWorker()) { return 0u64 }
    let thr = curThread()
    if (thr == 0u64 || rawReadU64(thr + THR_OFF_BOUND_CJT) != 0u64 ||
        Int32(rawReadU32(tlsGetSchedule() + SCH_OFF_TYPE)) != SCHD_TYPE_DEFAULT) { return 0u64 }
    return thr + THR_IO_STATE
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedInstallWorkerIO(state: UInt64, hook: CFunc<(UInt64, UInt64) -> UInt64>): Unit {
    let thr = curThread()
    rawWriteU64(thr + THR_IO_STATE, state)
    rawWriteU64(thr + THR_IO_FN, UInt64(CPointer<Unit>(hook).toUIntNative()))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func workerIO(thr: UInt64, mode: UInt64): Bool {
    let hook = rawReadU64(thr + THR_IO_FN)
    if (hook == 0u64) { return false }
    let state = rawReadU64(thr + THR_IO_STATE)
    if (mode == WORKER_IO_EXIT) {
        rawWriteU64(thr + THR_IO_FN, 0u64)
        rawWriteU64(thr + THR_IO_STATE, 0u64)
    }
    return asmCallFn3(hook, state, mode, 0u64) != 0u64
}

// A latency hint only. Never hold up a runnable peer or the last worker.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedCanBrieflyPoll(): Bool {
    if (!schedOnWorker()) { return false }
    let sch = tlsGetSchedule()
    let free = atomicLoadAcquireU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM))
    return free != 0u32 && UInt64(free) + 2u64 >= UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM)) && !scheduleHasAnyWork(sch)
}

// Called only while all mutators are stopped. Keep the records, names and
// return PCs in one native allocation so no descriptor escapes the pause.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedCollectStoppedSnapshots(activeFp: CFunc<(UInt64) -> UInt64>): (UInt64, UInt64) {
    let capacity = schedLiveMccGetCJThreadNumber() + 1u64
    let depth = 64i64
    let data = schedCalloc(capacity * (TSNAP_BYTES + CJTHREAD_NAME_SIZE + UInt64(depth) * 8u64))
    if (data == 0u64) { return (0u64, 0u64) }
    let count = schedLiveMccGetAllThreadSnapshot(data, capacity, 0u64, 0)
    var name = data + count * TSNAP_BYTES
    var pcs = name + count * CJTHREAD_NAME_SIZE
    var i = 0u64
    while (i < count) {
        let record = data + i * TSNAP_BYTES
        let cjt = rawReadU64(record + TSNAP_OFF_CJT_HANDLE)
        if (cjt != 0u64) {
            rawMemCopy(name, cjt + CJT_OFF_NAME, CJTHREAD_NAME_SIZE)
            rawWriteU64(record + TSNAP_OFF_NAME_PTR, name)
            let state = rawReadU64(record + TSNAP_OFF_STATE)
            let low = rawReadU64(cjt + CJT_OFF_STK_TOP)
            let high = rawReadU64(cjt + CJT_OFF_STK_BASE)
            var fp = 0u64
            if (state == UInt64(CJTHREAD_STATE_PENDING) || state == UInt64(CJTHREAD_STATE_READY)) {
                let sp = rawReadU64(cjt + CJT_SP)
                if (sp >= low && sp < high) {
                    fp = rawReadU64(cjt + CJT_CTX_FP_OFF)
                    if (fp < sp) { fp = 0u64 }
                }
            } else {
                fp = unsafe { activeFp(cjt + CJT_TLS) }
            }
            if (low != 0u64 && fp >= low && fp < high) {
                let n = schedCaptureStackPcs(fp, pcs, depth, high)
                rawWriteU64(record + TSNAP_OFF_FRAME_COUNT, UInt64(n))
                rawWriteU64(record + TSNAP_OFF_PCS_ADDR, pcs)
            }
            rawWriteU64(record + TSNAP_OFF_CJT_HANDLE, 0u64)
        }
        name += CJTHREAD_NAME_SIZE
        pcs += UInt64(depth) * 8u64
        i += 1u64
    }
    return (data, count)
}
