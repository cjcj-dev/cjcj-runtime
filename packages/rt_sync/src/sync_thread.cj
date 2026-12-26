// cjthread accessors behind the `MRT_*` thread entries of `std.core` and
// `std.sync`. Entries that replace a C `void` function return `UInt64` 0; see the
// ABI rule in `sync_live.cj`.
package rt_sync

import rt_sched.{
    schedLiveCJThreadGetHandle,
    schedLiveCJThreadGetId,
    schedLiveCJThreadGetState,
    schedLiveCJThreadSetName,
    schedLiveCJThreadReady,
    schedLiveCJThreadResumeAndWait,
    schedLiveCJThreadWait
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
