// cjthread accessors behind the `MRT_*` / `CJ_MCC_*` thread entries of
// `std.core` and `std.sync`. Entries that replace a C `void` function return
// `UInt64` 0; see the ABI rule in `sync_live.cj`.
package rt_sync

import rt_sched.{
    WAIT_QUEUE_TIMEOUT_ERR,
    schedLiveCJThreadGetHandle,
    schedLiveCJThreadGetId,
    schedLiveCJThreadGetState,
    schedLiveCJThreadSetName,
    schedLiveCJThreadReady,
    schedLiveCJThreadResumeAndWait,
    schedLiveCJThreadWait,
    schedLiveMccGetCurrentCJThreadObject,
    schedLiveMccSetCurrentCJThreadObject,
    schedLiveMccIsThreadObjectInited,
    schedLiveMccReferenceNanoTime,
    schedLiveWaitqueueNew,
    schedLiveWaitqueuePark,
    schedLiveWaitqueueWakeOne,
    schedLiveWaitqueueWakeAll,
    schedLiveSemaNew,
    schedLiveSemaAcquire,
    schedLiveSemaRelease,
    schedLiveThreadId
}

const THREAD_STATE_IDLE: Int32 = 0
const THREAD_STATE_RUNNING: Int32 = 2
const THREAD_STATE_SYSCALL: Int32 = 4

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveSetThreadName(thread: UInt64, name: UInt64, len: UInt64): UInt64 {
    let _ = schedLiveCJThreadSetName(thread, name, len)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveGetThreadId(thread: UInt64): Int64 {
    return Int64(schedLiveCJThreadGetId(thread))
}

// Idle reads as -1, and a thread in a system call as running.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveGetThreadState(thread: UInt64): Int64 {
    let state = schedLiveCJThreadGetState(thread)
    if (state == THREAD_STATE_IDLE) {
        return -1
    }
    if (state == THREAD_STATE_SYSCALL) {
        return Int64(THREAD_STATE_RUNNING)
    }
    return Int64(state)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveCurrentThread(): UInt64 {
    return schedLiveCJThreadGetHandle()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveThreadWait(): UInt64 {
    let _ = schedLiveCJThreadWait()
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveThreadResumeAndWait(thread: UInt64): UInt64 {
    let _ = schedLiveCJThreadResumeAndWait(thread)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveThreadReady(thread: UInt64): UInt64 {
    let _ = schedLiveCJThreadReady(thread)
    return 0u64
}

// `CJ_MCC_GetCurrentCJThreadObject` / `MRT_GetCurrentCJThreadObject` (`Sync/SyncGcGlue.cpp:219`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveGetCurrentThreadObject(): UInt64 {
    return schedLiveMccGetCurrentCJThreadObject()
}

// `CJ_MCC_SetCurrentCJThreadObject` / `MCC_SetCurrentCJThreadObject` (`Sync/SyncGcGlue.cpp:234`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveSetCurrentThreadObject(objPtr: UInt64): UInt64 {
    return schedLiveMccSetCurrentCJThreadObject(objPtr)
}

// `CJ_MCC_IsThreadObjectInited` / `MCC_IsThreadObjectInited` (`Sync/SyncGcGlue.cpp:214`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveIsThreadObjectInited(): Bool {
    return schedLiveMccIsThreadObjectInited()
}

// `CJ_MCC_ReferenceNanoTime` (`Heap/z/zReferenceProcessor.cpp:786`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveReferenceNanoTime(): Int64 {
    return schedLiveMccReferenceNanoTime()
}

// `MRT_NewWaitQueue` (`CjScheduler.cpp:786`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveNewWaitQueue(wq: UInt64): Int32 {
    return schedLiveWaitqueueNew(wq)
}

// `MRT_SuspendWithTimeout` (`CjScheduler.cpp:824`): returns true on timeout.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveSuspendWithTimeout(wq: UInt64, cbFn: UInt64, cbObj: UInt64, timeoutNs: Int64): Bool {
    let err = schedLiveWaitqueuePark(wq, timeoutNs, cbFn, cbObj, false)
    return err == WAIT_QUEUE_TIMEOUT_ERR
}

// `MRT_ResumeOne` (`CjScheduler.cpp:830`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveResumeOne(wq: UInt64, cbFn: UInt64, cbObj: UInt64): UInt64 {
    let _ = schedLiveWaitqueueWakeOne(wq, cbFn, cbObj)
    return 0u64
}

// `MRT_ResumeAll` (`CjScheduler.cpp:836`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveResumeAll(wq: UInt64, cbFn: UInt64, cbObj: UInt64): UInt64 {
    let _ = schedLiveWaitqueueWakeAll(wq, cbFn, cbObj)
    return 0u64
}

// `MRT_NewSem` (`CjScheduler.cpp:842`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveNewSem(sem: UInt64): Int32 {
    return schedLiveSemaNew(sem, 0u32)
}

// `MRT_SemAcquire` (`CjScheduler.cpp:844`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveSemAcquire(sem: UInt64, toHead: Bool): UInt64 {
    let _ = schedLiveSemaAcquire(sem, toHead)
    return 0u64
}

// `MRT_SemRelease` (`CjScheduler.cpp:850`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveSemRelease(sem: UInt64): UInt64 {
    let _ = schedLiveSemaRelease(sem)
    return 0u64
}

// `MRT_GetCurrentThreadID` (`CjScheduler.cpp:856`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveGetCurrentThreadID(): Int64 {
    return Int64(schedLiveThreadId())
}
