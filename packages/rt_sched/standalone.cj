// Standalone bridge. rt_sync and rt_zgc_cycle both depend on rt_sched.
// Install the reverse calls once, before publishing the first worker.
package rt_sched

import rt_asm.asmCallFn3
import rt_mem.{rawReadU32, rawWriteU32, rawReadU64, rawWriteU64, rawMemCopy, atomicLoadAcquireU32, atomicFetchAddU64}
import rt_sys.{vmemCommitAnon, vmemRelease}

public const MN_DISPATCH = 1u64
public const MN_RETURN = 2u64
public const MN_ENTER_SAFE = 3u64
public const MN_LEAVE_SAFE = 4u64
public const MN_SUSPEND_SAFE = 5u64
public const MN_RESTORE_SAFE = 6u64
public const MN_RUN_TASK = 7u64
public const MN_POLL = 8u64
var g_workerHook = 0u64
var g_createWorker = 0u64

// Managed frames can spill their TLS register across a context switch.
// Keep its address stable and rebind the worker-owned fields on dispatch.
const CJT_TLS = CJT_OFF_ARG_BUF + COARGS_SIZE_MAX
const TASK_TLS_BYTES = 512u64 + 896u64 // ThreadLocalData, unwind context, exception wrapper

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

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dispatchSlot(tls: UInt64, cjt: UInt64): UInt64 {
    if (g_workerHook == 0u64) { return tls + UInt64(TLD_CJTHREAD_OFFSET) }
    let task = cjt + CJT_TLS
    rawWriteU64(task + UInt64(TLD_CJTHREAD_OFFSET), rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET)))
    rawWriteU64(task + UInt64(TLD_SCHEDULE_OFFSET), rawReadU64(cjt + CJT_OFF_SCHEDULE))
    rawWriteU64(task + UInt64(TLD_PROTECT_ADDR_OFFSET), rawReadU64(cjt + CJT_OFF_STK_GUARD))
    let _ = workerCall(MN_DISPATCH, task, rawReadU64(cjt + CJT_OFF_STK_BASE))
    rawWriteU32(cjt + CJT_OFF_STATE, CJTHREAD_STATE_RUNNING)
    return task + UInt64(TLD_CJTHREAD_OFFSET)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedOnWorker(): Bool {
    return g_workerHook != 0u64 && tlsGetSchedule() != 0u64
}

@When[arch == "x86_64"]
const CJT_SP = CJT_OFF_CONTEXT
@When[arch == "aarch64"]
const CJT_SP = CJT_OFF_CONTEXT + 0x70u64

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
    let ex = cjt + CJT_TLS + 512u64 + 8u64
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
public func schedVisitStoppedStacks(visit: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64>, ctx: UInt64): Unit {
    let mgr = g_schedMgrPtr
    if (g_workerHook == 0u64 || mgr == 0u64) { return }
    spinLockAddr(mgr + MGR_OFF_CJT_LOCK)
    let head = mgr + MGR_OFF_ALL_CJT_PREV
    var nd = rawReadU64(head + 8u64)
    while (nd != head) {
        let cjt = nd - CJT_OFF_ALL_PREV
        nd = rawReadU64(nd + 8u64)
        schedVisitOneStopped(cjt, visit, ctx)
    }
    spinUnlockAddr(mgr + MGR_OFF_CJT_LOCK)
}

var g_stoppedBuf = 0u64
var g_stoppedCap = 0u64
var g_stoppedCount = 0u64
var g_stoppedCursor = 0u64

// Snapshots non-idle CJThreads into a reusable off-heap array while holding
// MGR_OFF_CJT_LOCK so GC helper workers can claim chunks atomically in parallel.
// Returns count (0 if none, lock released), or !0u64 on snapshot alloc failure
// (lock released; caller falls back to schedVisitStoppedStacks).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedStoppedStacksBegin(): UInt64 {
    let mgr = g_schedMgrPtr
    if (g_workerHook == 0u64 || mgr == 0u64) { return 0u64 }
    spinLockAddr(mgr + MGR_OFF_CJT_LOCK)
    let head = mgr + MGR_OFF_ALL_CJT_PREV
    var count = 0u64
    var nd = rawReadU64(head + 8u64)
    while (nd != head) {
        let cjt = nd - CJT_OFF_ALL_PREV
        nd = rawReadU64(nd + 8u64)
        if (atomicLoadAcquireU32(u64ToU32Ptr(cjt + CJT_OFF_STATE)) == CJTHREAD_STATE_IDLE) { continue }
        if (count == g_stoppedCap) {
            let nextCap = if (g_stoppedCap == 0u64) { 1024u64 } else { g_stoppedCap << 1u64 }
            let nextBuf = vmemCommitAnon(nextCap << 3u64)
            if (nextBuf == 0u64) {
                g_stoppedCount = 0u64
                spinUnlockAddr(mgr + MGR_OFF_CJT_LOCK)
                return 0xFFFF_FFFF_FFFF_FFFFu64
            }
            if (g_stoppedBuf != 0u64) {
                rawMemCopy(nextBuf, g_stoppedBuf, count << 3u64)
                let _ = vmemRelease(g_stoppedBuf, g_stoppedCap << 3u64)
            }
            g_stoppedBuf = nextBuf
            g_stoppedCap = nextCap
        }
        rawWriteU64(g_stoppedBuf + (count << 3u64), cjt)
        count += 1u64
    }
    if (count == 0u64) {
        g_stoppedCount = 0u64
        spinUnlockAddr(mgr + MGR_OFF_CJT_LOCK)
        return 0u64
    }
    g_stoppedCount = count
    g_stoppedCursor = 0u64
    return count
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedVisitStoppedChunk(visit: CFunc<(UInt64, UInt64, UInt64, UInt64) -> UInt64>, ctx: UInt64): Unit {
    let count = g_stoppedCount
    let buf = g_stoppedBuf
    if (count == 0u64 || buf == 0u64) { return }
    let chunk = if (count >= 256u64) { 16u64 } else { 4u64 }
    let cursorPtr = unsafe { CPointer<UInt64>(inout g_stoppedCursor) }
    while (true) {
        let start = atomicFetchAddU64(cursorPtr, chunk)
        if (start >= count) { break }
        let limit = start + chunk
        let end = if (limit < count) { limit } else { count }
        var i = start
        while (i < end) {
            schedVisitOneStopped(rawReadU64(buf + (i << 3u64)), visit, ctx)
            i += 1u64
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedStoppedStacksEnd(): Unit {
    g_stoppedCount = 0u64
    let mgr = g_schedMgrPtr
    if (mgr != 0u64) { spinUnlockAddr(mgr + MGR_OFF_CJT_LOCK) }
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
    return free != 0u32 && free + 2u32 >= rawReadU32(sch + SCH_OFF_PROC_NUM) && !scheduleHasAnyWork(sch)
}
