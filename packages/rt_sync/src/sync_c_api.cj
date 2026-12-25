// Layer 3b (`rt_sync`) — Unmangled `@C` ABI exports (`CJCJ_MCC_*` / `CJCJ_MRT_*`).
//
// Exact signature parity with `runtime/src/Sync/Sync.h:99-121`.
// Renamed to `CJ_MCC_*` / `CJ_MRT_*` via `objcopy --redefine-sym` at native cutover link.

package rt_sync

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_FutureInit(ptr: UInt64): Unit {
    syncFutureInit(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_FutureIsComplete(ptr: UInt64): Bool {
    return syncFutureIsComplete(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_FutureWait(ptr: UInt64, timeout: Int64): Unit {
    syncFutureWait(ptr, timeout)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_FutureNotifyAll(ptr: UInt64): Unit {
    syncFutureNotifyAll(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MutexInit(ptr: UInt64): Int32 {
    return syncMutexInit(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MutexLock(ptr: UInt64): Unit {
    syncMutexLock(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MutexLockSlowPath(ptr: UInt64): Unit {
    syncMutexLockSlowPath(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MutexTryLock(ptr: UInt64): Bool {
    return syncMutexTryLock(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MutexCheckStatus(ptr: UInt64): Bool {
    return syncMutexCheckStatus(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MutexUnlock(ptr: UInt64): Unit {
    syncMutexUnlock(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_WaitQueueForMonitorInit(ptr: UInt64): Int32 {
    return syncWaitQueueForMonitorInit(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_WaitQueueInit(ptr: UInt64): Int32 {
    return syncWaitQueueInit(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MonitorWait(ptr: UInt64, timeout: Int64): Bool {
    return syncMonitorWait(ptr, timeout)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MonitorNotify(ptr: UInt64): Unit {
    syncMonitorNotify(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MonitorNotifyAll(ptr: UInt64): Unit {
    syncMonitorNotifyAll(ptr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MultiConditionMonitorWait(ptr: UInt64, waitQueuePtr: UInt64, timeout: Int64): Bool {
    return syncMultiConditionMonitorWait(ptr, waitQueuePtr, timeout)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MultiConditionMonitorNotify(ptr: UInt64, waitQueuePtr: UInt64): Unit {
    syncMultiConditionMonitorNotify(ptr, waitQueuePtr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MCC_MultiConditionMonitorNotifyAll(ptr: UInt64, waitQueuePtr: UInt64): Unit {
    syncMultiConditionMonitorNotifyAll(ptr, waitQueuePtr)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJCJ_MRT_Sleep(nanos: Int64): Unit {
    syncSleepNanos(nanos)
}
