// Compiler entry points for thread creation, object access, statistics and snapshots.

package rt_sched

import rt_asm.{asmCallFn3, asmReadFp}
import rt_sys.sysGetTid
import rt_mem.{
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64
}

// `struct LWTData` (40 bytes == COARGS_SIZE_MAX, `CjScheduler.cpp`)
public const LWT_DATA_OFF_EXECUTE: UInt64 = 0u64
public const LWT_DATA_OFF_FN: UInt64 = 8u64
public const LWT_DATA_OFF_OBJ: UInt64 = 16u64
public const LWT_DATA_OFF_THREAD_OBJ: UInt64 = 24u64
public const LWT_DATA_OFF_FUTURE_TI: UInt64 = 32u64
public const LWT_DATA_BYTES: UInt64 = 40u64

// Off-heap `ThreadSnapshotRecord` layout (48 bytes):
//   namePtr@0, id@8, state@16, frameCount@24, pcsAddr@32, cjtHandle@40
public const TSNAP_OFF_NAME_PTR: UInt64 = 0u64
public const TSNAP_OFF_ID: UInt64 = 8u64
public const TSNAP_OFF_STATE: UInt64 = 16u64
public const TSNAP_OFF_FRAME_COUNT: UInt64 = 24u64
public const TSNAP_OFF_PCS_ADDR: UInt64 = 32u64
public const TSNAP_OFF_CJT_HANDLE: UInt64 = 40u64
public const TSNAP_BYTES: UInt64 = 48u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedTrampMccWrapperTask(argStart: UInt64, argSize: UInt64): UInt64 {
    let _ = argSize
    if (argStart == 0u64) { return 0u64 }
    if (g_workerHook != 0u64) { return workerCall(MN_RUN_TASK, argStart, 0u64) }
    let fnPtr = rawReadU64(argStart + LWT_DATA_OFF_FN)
    let objPtr = rawReadU64(argStart + LWT_DATA_OFF_OBJ)
    let futureTi = rawReadU64(argStart + LWT_DATA_OFF_FUTURE_TI)
    if (fnPtr != 0u64) {
        return asmCallFn3(fnPtr, objPtr, futureTi, 0u64)
    }
    return 0u64
}

// `CJ_MCC_NewCJThread` (`CjScheduler.cpp:372-399`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccNewCJThread(execute: UInt64, future: UInt64, scheduler: UInt64): UInt64 {
    if (execute == 0u64) { return 0u64 }
    let targetSch = if (scheduler != 0u64) { scheduler } else { g_schedManagerAbi.words[1] }
    if (targetSch == 0u64) { return 0u64 }
    var lwt: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
    let lwtAddr = UInt64(unsafe { CPointer<UInt8>(inout lwt).toUIntNative() })
    rawWriteU64(lwtAddr + LWT_DATA_OFF_EXECUTE, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FN, execute)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_OBJ, future)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_THREAD_OBJ, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FUTURE_TI, 0u64)
    let wrapFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampMccWrapperTask
    return schedLiveCJThreadNew(
        targetSch,
        0u64,
        UInt64(CPointer<Unit>(wrapFn).toUIntNative()),
        lwtAddr,
        UInt32(LWT_DATA_BYTES),
        0u32,
        0u64
    )
}

// `CJ_MCC_NewCJThreadNoReturn` (`CjScheduler.cpp:652-667`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccNewCJThreadNoReturn(
    executeClosure: UInt64,
    closurePtr: UInt64,
    scheduler: UInt64,
    futureTi: UInt64
): UInt64 {
    if (executeClosure == 0u64) { return 0u64 }
    let targetSch = if (scheduler != 0u64) { scheduler } else { g_schedManagerAbi.words[1] }
    if (targetSch == 0u64) { return 0u64 }
    var lwt: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
    let lwtAddr = UInt64(unsafe { CPointer<UInt8>(inout lwt).toUIntNative() })
    rawWriteU64(lwtAddr + LWT_DATA_OFF_EXECUTE, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FN, executeClosure)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_OBJ, closurePtr)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_THREAD_OBJ, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FUTURE_TI, futureTi)
    let wrapFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampMccWrapperTask
    return schedLiveCJThreadNew(
        targetSch,
        0u64,
        UInt64(CPointer<Unit>(wrapFn).toUIntNative()),
        lwtAddr,
        UInt32(LWT_DATA_BYTES),
        0u32,
        0u64
    )
}

// `MCC_NewExclusiveCJThread` (`CjScheduler.cpp:516`, called by `ExclusiveScope.S:91`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccNewExclusiveCJThread(
    executeClosure: UInt64,
    closurePtr: UInt64,
    futureTi: UInt64
): UInt64 {
    // The standalone stub executes this synchronous closure on the
    // current stack with its own sret ABI. It is not a Future task.
    if (g_workerHook != 0u64) { return 0u64 }
    if (executeClosure == 0u64) { return 0u64 }
    var lwt: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
    let lwtAddr = UInt64(unsafe { CPointer<UInt8>(inout lwt).toUIntNative() })
    rawWriteU64(lwtAddr + LWT_DATA_OFF_EXECUTE, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FN, executeClosure)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_OBJ, closurePtr)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_THREAD_OBJ, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FUTURE_TI, futureTi)
    let wrapFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampMccWrapperTask
    return schedLiveExclusiveCJThreadNew(
        UInt64(CPointer<Unit>(wrapFn).toUIntNative()),
        lwtAddr,
        UInt32(LWT_DATA_BYTES),
        0u64
    )
}

// `CJ_MCC_GetCurrentCJThreadObject` (`Sync/SyncGcGlue.cpp:219-232`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetCurrentCJThreadObject(): UInt64 {
    let argStart = schedLiveCJThreadGetArg()
    if (argStart != 0u64) {
        return memLdU64(u64ToU64Ptr(argStart + LWT_DATA_OFF_THREAD_OBJ), MEMORY_ORDER_ACQUIRE)
    }
    let slot = ensureFallbackTlsSlot()
    if (slot != 0u64) {
        return memLdU64(u64ToU64Ptr(slot + FALLBACK_TLS_OFF_OBJ), MEMORY_ORDER_ACQUIRE)
    }
    return 0u64
}

// `CJ_MCC_SetCurrentCJThreadObject` (`Sync/SyncGcGlue.cpp:234-241`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccSetCurrentCJThreadObject(objPtr: UInt64): UInt64 {
    let argStart = schedLiveCJThreadGetArg()
    if (argStart != 0u64) {
        memStU64(u64ToU64Ptr(argStart + LWT_DATA_OFF_THREAD_OBJ), objPtr, MEMORY_ORDER_RELEASE)
        return 0u64
    }
    let slot = ensureFallbackTlsSlot()
    if (slot != 0u64) {
        memStU64(u64ToU64Ptr(slot + FALLBACK_TLS_OFF_OBJ), objPtr, MEMORY_ORDER_RELEASE)
    }
    return 0u64
}

// `CJ_MCC_IsThreadObjectInited` (`Sync/SyncGcGlue.cpp:214-217`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccIsThreadObjectInited(): Bool {
    return schedLiveMccGetCurrentCJThreadObject() != 0u64
}

// `CJ_MCC_GetCJThreadNumber` (`CompilerCalls.cpp:741`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetCJThreadNumber(): UInt64 {
    return schedLiveScheduleCJThreadCountPublic(CJTHREAD_PSTATE_ALL)
}

// `CJ_MCC_GetBlockingCJThreadNumber` (`CompilerCalls.cpp:743`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetBlockingCJThreadNumber(): UInt64 {
    return schedLiveScheduleCJThreadCountPublic(CJTHREAD_PSTATE_BLOCKING)
}

// `CJ_MCC_GetNativeThreadNumber` (`CompilerCalls.cpp:745`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetNativeThreadNumber(): UInt64 {
    return schedLiveScheduleRunningOSThreadCount()
}

// `CJ_MCC_ReferenceNanoTime` (`Heap/z/zReferenceProcessor.cpp:786`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccReferenceNanoTime(): Int64 {
    return schedMonotonicNanos()
}

// Captures up to `maxPcs` return PCs via frame-pointer walk (`fp -> [fp+8]`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCaptureStackPcs(startFp: UInt64, outPcs: UInt64, maxPcs: Int64, high: UInt64): Int64 {
    if (outPcs == 0u64 || maxPcs <= 0) { return 0 }
    var fp = startFp
    var count: Int64 = 0
    while (fp != 0u64 && (fp & 7u64) == 0u64 && count < maxPcs) {
        // Native callers can lack a stack bound. M:N tasks supply the high
        // address of their stack, including for the last frame record.
        if (high != 0u64 && (fp >= high || high - fp < 16u64)) { break }
        let nextFp = rawReadU64(fp)
        let retPc = rawReadU64(fp + 8u64)
        if (retPc == 0u64) { break }
        rawWriteU64(outPcs + UInt64(count) * 8u64, retPc)
        count = count + 1
        if (nextFp <= fp || nextFp - fp > 0x0040_0000u64) { break }
        fp = nextFp
    }
    return count
}

// Normalizes CJThread state to `std.core.ThreadState` encoding (4=syscall -> 2=running).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedNormalizeSnapshotState(rawState: Int32): Int64 {
    if (rawState == 4i32) { return 2 }
    return Int64(rawState)
}

// Populates a `ThreadSnapshotRecord` for a given CJThread handle (or current thread if 0).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCaptureThreadSnapshot(
    cjtArg: UInt64,
    outSnap: UInt64,
    pcsBuf: UInt64,
    maxPcs: Int64
): Bool {
    if (outSnap == 0u64) { return false }
    let cjt = if (cjtArg != 0u64) { cjtArg } else { tlsGetCJThread() }
    rawMemZero(outSnap, TSNAP_BYTES)
    if (cjt != 0u64) {
        rawWriteU64(outSnap + TSNAP_OFF_NAME_PTR, schedLiveCJThreadGetName(cjt))
        rawWriteU64(outSnap + TSNAP_OFF_ID, schedLiveCJThreadGetId(cjt))
        let state = schedLiveCJThreadGetState(cjt)
        rawWriteU64(outSnap + TSNAP_OFF_STATE, UInt64(schedNormalizeSnapshotState(state)))
        rawWriteU64(outSnap + TSNAP_OFF_CJT_HANDLE, cjt)
        if (pcsBuf != 0u64 && maxPcs > 0) {
            let n = if (cjt == tlsGetCJThread()) {
                schedCaptureStackPcs(asmReadFp(), pcsBuf, maxPcs, rawReadU64(cjt + CJT_OFF_STK_BASE))
            } else {
                // Running threads can have a stale saved PC. Only sample
                // a complete suspended context, never follow its stack here.
                let savedPc = rawReadU64(cjt + CJT_CTX_PC_OFF)
                if ((state == Int32(CJTHREAD_STATE_PENDING) || state == Int32(CJTHREAD_STATE_READY)) &&
                    savedPc != 0u64 && rawReadU64(cjt + CJT_CTX_FP_OFF) != 0u64) {
                    rawWriteU64(pcsBuf, savedPc)
                    1
                } else {
                    0
                }
            }
            rawWriteU64(outSnap + TSNAP_OFF_FRAME_COUNT, UInt64(n))
            rawWriteU64(outSnap + TSNAP_OFF_PCS_ADDR, pcsBuf)
        }
        return true
    }
    // Current OS thread fallback when not running inside a scheduled CJThread
    rawWriteU64(outSnap + TSNAP_OFF_ID, UInt64(Int64(sysGetTid())))
    rawWriteU64(outSnap + TSNAP_OFF_STATE, 2u64) // Running
    if (pcsBuf != 0u64 && maxPcs > 0) {
        let n = schedCaptureStackPcs(asmReadFp(), pcsBuf, maxPcs, 0u64)
        rawWriteU64(outSnap + TSNAP_OFF_FRAME_COUNT, UInt64(n))
        rawWriteU64(outSnap + TSNAP_OFF_PCS_ADDR, pcsBuf)
    }
    return true
}

// `CJ_MCC_GetCurrentThreadSnapshot` (`CompilerCalls.cpp:1191-1230`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetCurrentThreadSnapshot(
    outSnap: UInt64,
    pcsBuf: UInt64,
    maxPcs: Int64
): UInt64 {
    if (schedLiveCaptureThreadSnapshot(0u64, outSnap, pcsBuf, maxPcs)) {
        return outSnap
    }
    return 0u64
}

// `CJ_MCC_GetAllThreadSnapshot` (`CompilerCalls.cpp:1180-1189`):
// Enumerates all live CJThreads registered on `g_schedMgrPtr.allCJThreadList`
// (or captures current thread snapshot if no scheduler manager is active yet).
// Returns the number of `ThreadSnapshotRecord` entries written into `outBuf`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetAllThreadSnapshot(
    outBuf: UInt64,
    maxSnaps: UInt64,
    pcsPool: UInt64,
    maxPcsPerThread: Int64
): UInt64 {
    if (outBuf == 0u64 || maxSnaps == 0u64) { return 0u64 }
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) {
        if (schedLiveCaptureThreadSnapshot(0u64, outBuf, pcsPool, maxPcsPerThread)) {
            return 1u64
        }
        return 0u64
    }
    var count: UInt64 = 0u64
    var i = 0u64
    while (i < CJT_SHARDS && count < maxSnaps) {
        let shard = inventoryShard(mgr, i)
        spinLockAddr(shard)
        let head = shard + SHARD_LIST
        var node = rawReadU64(head + 8u64) // head.next
        while (node != 0u64 && node != head && count < maxSnaps) {
            let cjt = node - CJT_OFF_ALL_PREV
            node = rawReadU64(node + 8u64)
            // Completed descriptors stay in the inventory for reuse.
            if (schedLiveCJThreadGetState(cjt) == Int32(CJTHREAD_STATE_IDLE)) { continue }
            let snapDst = outBuf + count * TSNAP_BYTES
            let pcsDst = if (pcsPool != 0u64 && maxPcsPerThread > 0) {
                pcsPool + count * UInt64(maxPcsPerThread) * 8u64
            } else {
                0u64
            }
            let _ = schedLiveCaptureThreadSnapshot(cjt, snapDst, pcsDst, maxPcsPerThread)
            count = count + 1u64
        }
        spinUnlockAddr(shard)
        i += 1u64
    }
    if (count == 0u64 && schedLiveCaptureThreadSnapshot(0u64, outBuf, pcsPool, maxPcsPerThread)) {
        return 1u64
    }
    return count
}
