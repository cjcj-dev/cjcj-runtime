// Live runtime layer for `CJMutex`, `CJFuture`, `CJMonitor`, `CJWaitQueue`,
// `CJMultiConditionMonitor` and `Sleep`.
//
// `sync_primitives.cj` blocks the calling OS thread on a futex and uses the OS
// thread id as lock owner. Neither is valid under the M:N cjthread scheduler: a
// cjthread migrates between OS threads, and blocking an OS thread removes a
// processor from the scheduler. The functions here keep the lock, wait and
// notify algorithms in Cangjie and reach the scheduler and the moving GC only
// through `rt_sched`, `sync_store.cj` and the hook table installed with
// `cj_sync_set_hooks`.
//
// Address rule: a managed address is stale after any hook that can park. Those
// hooks return the re-resolved address, or the caller resolves it again from a
// native wait node before the next field access.
//
// ABI rule: these entries are bound to C symbol names. A `Unit` result takes a
// hidden result pointer in the first argument register, so entries that replace
// a C `void` function return `UInt64` 0 instead.
package rt_sync

import rt_asm.cjTrap
import rt_mem.{
    atomicLoadAcquireU32,
    atomicLoadAcquireU64,
    atomicStoreU32,
    atomicStoreReleaseU32,
    atomicStoreReleaseU64,
    atomicCasValU32,
    atomicCasValU64,
    atomicFetchAddU64,
    atomicFetchSubU64,
    atomicFenceSeqCst,
    cpuPause,
    rawReadU8,
    rawWriteU8,
    rawReadU64,
    rawWriteU64,
    MEMORY_ORDER_SEQ_CST
}
import rt_sched.{
    WAIT_QUEUE_TIMEOUT_ERR,
    schedLiveIsActive,
    schedLiveThreadId,
    schedLiveCanSpin,
    schedMonotonicNanos,
    schedLiveSemaAcquire,
    schedLiveSemaRelease,
    schedLiveWaitqueuePark,
    schedLiveWaitqueueWakeOne,
    schedLiveWaitqueueWakeAll,
    schedLiveWaitqueueGetWaitNum,
    schedLiveTimerSleep,
    schedLiveTryResched
}

@FastNative
foreign func cj_sync_hook_call(op: UInt64, arg0: UInt64, arg1: UInt64, arg2: UInt64): UInt64

// Standalone POSIX carriers use the OS-thread primitives. Both the CJ_MCC
// aliases and direct compiler calls to syncLive* must see the same owner.
var g_nativeCarriers: Bool = false

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncUseNativeCarriers(enabled: Bool): Unit {
    g_nativeCarriers = enabled
}

// Hook indexes. `Sync.cpp` and `SyncGcGlue.cpp` build `g_syncHooks` in the same
// order.
const HOOK_THREAD_ID: UInt64 = 0u64
const HOOK_CAN_SPIN: UInt64 = 1u64
const HOOK_MUTEX_WAIT: UInt64 = 2u64
const HOOK_SEM_ACQUIRE: UInt64 = 3u64
const HOOK_SEM_RELEASE: UInt64 = 4u64
const HOOK_WAIT_SET_OWNER: UInt64 = 5u64
const HOOK_MICROS: UInt64 = 6u64
const HOOK_WAIT_SET_BUSY_ADD: UInt64 = 7u64
const HOOK_WAIT_SET_BORROW: UInt64 = 8u64
const HOOK_WAIT_SET_ALLOC: UInt64 = 9u64
const HOOK_WAIT_SET_RETURN: UInt64 = 10u64
const HOOK_FUTURE_PARK: UInt64 = 11u64
const HOOK_MONITOR_PARK: UInt64 = 12u64
const HOOK_WAKE_ONE: UInt64 = 13u64
const HOOK_WAKE_ALL: UInt64 = 14u64
const HOOK_WAITERS: UInt64 = 15u64
const HOOK_LOAD_REF: UInt64 = 16u64
const HOOK_PIN_MUTEX: UInt64 = 17u64
const HOOK_PINNED_MUTEX: UInt64 = 18u64
const HOOK_UNPIN_MUTEX: UInt64 = 19u64
const HOOK_SLEEP: UInt64 = 20u64
const HOOK_RESCHED: UInt64 = 21u64
const HOOK_REPORT: UInt64 = 22u64

const REPORT_BAD_MUTEX_STATE: UInt64 = 0u64
const REPORT_FUTURE_QUEUE: UInt64 = 1u64
const REPORT_MONITOR_QUEUE: UInt64 = 2u64

// Object layouts (`Sync.h`).
const LF_COMPLETE: UInt64 = 40u64
const LF_QUEUE_STATE: UInt64 = 44u64
const LF_WAIT_NATIVE: UInt64 = 48u64
const LM_OWNER: UInt64 = 8u64
const LM_COUNT: UInt64 = 16u64
const LM_STATE: UInt64 = 24u64
const LM_SEMA_INIT: UInt64 = 32u64
const LM_WAIT_NATIVE: UInt64 = 40u64
const LN_MUTEX: UInt64 = 8u64
const LN_DEDICATED: UInt64 = 16u64
const LN_WAIT_NATIVE: UInt64 = 24u64
const LQ_INIT: UInt64 = 8u64
const LQ_WAIT_NATIVE: UInt64 = 16u64

const LIVE_NO_OWNER: UInt64 = 0xFFFFFFFFFFFFFFFFu64
const LIVE_SPINNING: UInt64 = 1u64
const LIVE_STARVING: UInt64 = 2u64
const LIVE_LOCKED: UInt64 = 4u64
const LIVE_WAITER_SHIFT: UInt64 = 3u64
const LIVE_WAITER_UNIT: UInt64 = 8u64
const LIVE_STARVING_MICROS: UInt64 = 1000u64
const LIVE_SPIN_TRIES: Int64 = 4
const LIVE_SPIN_PAUSES: Int64 = 16
const LIVE_QUEUE_LOCKED: UInt32 = 0xFFFFFFFFu32
const LIVE_FUTURE_TRIES: Int64 = 33
const LIVE_FUTURE_POLL_NANOS: Int64 = 1_000_000

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveHook(op: UInt64, arg0: UInt64, arg1: UInt64, arg2: UInt64): UInt64 {
    return unsafe { cj_sync_hook_call(op, arg0, arg1, arg2) }
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func syncLiveFutureNodeIsCompleteCb(node: UInt64): Bool {
    return syncLiveFutureNodeIsComplete(node)
}

@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func syncLiveMutexFullyUnlockCb(mutex: UInt64): Bool {
    return syncLiveMutexFullyUnlock(mutex)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveThreadId(): UInt64 {
    if (schedLiveIsActive()) {
        return schedLiveThreadId()
    }
    return liveHook(HOOK_THREAD_ID, 0u64, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveCanSpin(): Bool {
    if (schedLiveIsActive()) {
        return schedLiveCanSpin()
    }
    return liveHook(HOOK_CAN_SPIN, 0u64, 0u64, 0u64) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveMicros(): UInt64 {
    if (schedLiveIsActive()) {
        return UInt64(schedMonotonicNanos()) / 1000u64
    }
    return liveHook(HOOK_MICROS, 0u64, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveSemAcquireAndResolve(node: UInt64, toHead: UInt64): UInt64 {
    if (schedLiveIsActive()) {
        let _ = liveNodeBusyAdd(node, 1u64)
        let _ = schedLiveSemaAcquire(node, toHead != 0u64)
        let mutex = nodeLoadOwner(node)
        let _ = liveNodeBusyAdd(node, LIVE_NO_OWNER)
        return mutex
    }
    return liveHook(HOOK_SEM_ACQUIRE, node, toHead, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveSemRelease(node: UInt64): Unit {
    if (schedLiveIsActive()) {
        let _ = schedLiveSemaRelease(node)
        return
    }
    let _ = liveHook(HOOK_SEM_RELEASE, node, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveFuturePark(node: UInt64, timeoutNs: Int64): Unit {
    if (schedLiveIsActive()) {
        let cbFn = UInt64(unsafe { CPointer<Unit>(syncLiveFutureNodeIsCompleteCb).toUIntNative() })
        let _ = schedLiveWaitqueuePark(node, timeoutNs, cbFn, node, false)
        return
    }
    let _ = liveHook(HOOK_FUTURE_PARK, node, UInt64(timeoutNs), 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveMonitorPark(node: UInt64, timeoutNs: Int64, mutex: UInt64): Bool {
    if (schedLiveIsActive()) {
        let cbFn = UInt64(unsafe { CPointer<Unit>(syncLiveMutexFullyUnlockCb).toUIntNative() })
        let err = schedLiveWaitqueuePark(node, timeoutNs, cbFn, mutex, false)
        return err != WAIT_QUEUE_TIMEOUT_ERR
    }
    return liveHook(HOOK_MONITOR_PARK, node, UInt64(timeoutNs), mutex) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveWakeOne(node: UInt64): Unit {
    if (schedLiveIsActive()) {
        let _ = schedLiveWaitqueueWakeOne(node, 0u64, 0u64)
        return
    }
    let _ = liveHook(HOOK_WAKE_ONE, node, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveWakeAll(node: UInt64, callbackObj: UInt64): Unit {
    if (schedLiveIsActive()) {
        let _ = schedLiveWaitqueueWakeAll(node, 0u64, callbackObj)
        return
    }
    let _ = liveHook(HOOK_WAKE_ALL, node, callbackObj, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveWaiters(node: UInt64): UInt64 {
    if (schedLiveIsActive()) {
        return UInt64(schedLiveWaitqueueGetWaitNum(node))
    }
    return liveHook(HOOK_WAITERS, node, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveLoad64(addr: UInt64): UInt64 {
    return atomicLoadAcquireU64(syncAddrToU64Ptr(addr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveStore64(addr: UInt64, value: UInt64): Unit {
    atomicStoreReleaseU64(syncAddrToU64Ptr(addr), value)
}

// ---------------------------------------------------------------------------
// Mutex
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func syncLiveMutexInitImpl(mutex: UInt64): Int32 {
    if (mutex == 0u64) {
        return -1i32
    }
    if (g_nativeCarriers) {
        return syncMutexInit(mutex)
    }
    rawWriteU64(mutex + LM_WAIT_NATIVE, 0u64)
    rawWriteU8(mutex + LM_SEMA_INIT, 1u8)
    rawWriteU64(mutex + LM_OWNER, LIVE_NO_OWNER)
    rawWriteU64(mutex + LM_COUNT, 0u64)
    liveStore64(mutex + LM_STATE, 0u64)
    return 0i32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMutexInit(mutex: UInt64): Int32 {
    return syncLiveMutexInitImpl(mutex)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveMutexTake(mutex: UInt64, owner: UInt64, count: UInt64): Unit {
    rawWriteU64(mutex + LM_COUNT, count)
    liveStore64(mutex + LM_OWNER, owner)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveMutexLockSlow(mutexAddr: UInt64, count: UInt64): Bool {
    var mutex = mutexAddr
    let self = liveThreadId()
    if (liveLoad64(mutex + LM_OWNER) == self) {
        rawWriteU64(mutex + LM_COUNT, rawReadU64(mutex + LM_COUNT) + count)
        return true
    }
    if (syncLockdepEnabled()) { syncLockdepBeforeLock(self, liveMutexWaitNode(mutex), mutex) }
    var spinFlag = false
    var starved = false
    var firstWait = 0u64
    var tries: Int64 = 0
    while (true) {
        let cur = liveLoad64(mutex + LM_STATE)
        let locked = (cur & LIVE_LOCKED) != 0u64
        let starving = (cur & LIVE_STARVING) != 0u64
        // One short unreserved probe on a fresh collision. A woken
        // waiter already owns SPINNING. Everyone else must reserve it
        // before spending any more cycles on the current owner.
        if (!starving && locked && tries < LIVE_SPIN_TRIES &&
            (spinFlag || (cur & LIVE_SPINNING) == 0u64) && liveCanSpin()) {
            let probe = !spinFlag && tries == 0 && (cur >> LIVE_WAITER_SHIFT) == 0u64
            if (!probe && !spinFlag) {
                if (atomicCasValU64(syncAddrToU64Ptr(mutex + LM_STATE), cur, cur | LIVE_SPINNING) != cur) {
                    tries++
                    cpuPause()
                    continue
                }
                spinFlag = true
            }
            let limit = if (probe) { 4i64 } else { LIVE_SPIN_PAUSES }
            var pauses: Int64 = 0
            while (pauses < limit) { cpuPause(); pauses++ }
            tries++
            continue
        }
        var next = cur
        if (!starving) {
            next = next | LIVE_LOCKED
        }
        if (starving || locked) {
            if (next > !0u64 - LIVE_WAITER_UNIT) { cjTrap() }
            next = next + LIVE_WAITER_UNIT
        }
        if (starved && locked) {
            next = next | LIVE_STARVING
        }
        // Consume the reservation in the same CAS that acquires or queues.
        if (spinFlag) {
            next = next & (!LIVE_SPINNING)
        }
        // The node must exist before the waiter count is visible to an unlocker.
        var node = 0u64
        if (locked || starving) {
            node = liveMutexWaitNode(mutex)
        }
        if (atomicCasValU64(syncAddrToU64Ptr(mutex + LM_STATE), cur, next) != cur) {
            continue
        }
        if (!locked && !starving) {
            liveMutexTake(mutex, self, count)
            if (syncLockdepEnabled()) { syncLockdepAfterAcquire(self, liveMutexWaitNode(mutex), mutex) }
            return true
        }
        let toHead = if (firstWait != 0u64) { 1u64 } else { 0u64 }
        if (firstWait == 0u64) {
            firstWait = liveMicros()
        }
        // Parks this cjthread. The collector may move the mutex, so only the
        // address returned here is valid afterwards.
        mutex = liveSemAcquireAndResolve(node, toHead)
        if (!starved) {
            starved = liveMicros() - firstWait > LIVE_STARVING_MICROS
        }
        let woken = liveLoad64(mutex + LM_STATE)
        if ((woken & LIVE_STARVING) == 0u64) {
            tries = 0
            spinFlag = true
            continue
        }
        let waiters = woken >> LIVE_WAITER_SHIFT
        if ((woken & (LIVE_LOCKED | LIVE_SPINNING)) != 0u64 || waiters == 0u64) {
            let _ = liveHook(HOOK_REPORT, REPORT_BAD_MUTEX_STATE, 0u64, 0u64)
            return false
        }
        // Starvation mode hands the mutex directly to the woken waiter.
        var delta = LIVE_LOCKED - LIVE_WAITER_UNIT
        if (!starved || waiters == 1u64) {
            delta = delta - LIVE_STARVING
        }
        let _ = atomicFetchAddU64(syncAddrToU64Ptr(mutex + LM_STATE), delta)
        liveMutexTake(mutex, self, count)
        if (syncLockdepEnabled()) { syncLockdepAfterAcquire(self, liveMutexWaitNode(mutex), mutex) }
        return true
    }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveMutexLock(mutex: UInt64, count: UInt64, knownOwner: UInt64): Bool {
    if (atomicCasValU64(syncAddrToU64Ptr(mutex + LM_STATE), 0u64, LIVE_LOCKED) == 0u64) {
        var owner = knownOwner
        if (owner == LIVE_NO_OWNER) {
            owner = liveThreadId()
        }
        liveMutexTake(mutex, owner, rawReadU64(mutex + LM_COUNT) + count)
        if (syncLockdepEnabled()) { syncLockdepCheckAndAcquire(owner, liveMutexWaitNode(mutex), mutex) }
        return true
    }
    return liveMutexLockSlow(mutex, count)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMutexLock(mutex: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncMutexLock(mutex)
        return 0u64
    }
    let _ = liveMutexLock(mutex, 1u64, LIVE_NO_OWNER)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMutexLockSlowPath(mutex: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncMutexLockSlowPath(mutex)
        return 0u64
    }
    let _ = liveMutexLockSlow(mutex, 1u64)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMutexTryLock(mutex: UInt64): Bool {
    if (g_nativeCarriers) {
        return syncMutexTryLock(mutex)
    }
    let self = liveThreadId()
    let owner = liveLoad64(mutex + LM_OWNER)
    if (owner == self) {
        rawWriteU64(mutex + LM_COUNT, rawReadU64(mutex + LM_COUNT) + 1u64)
        return true
    }
    if (owner != LIVE_NO_OWNER) {
        return false
    }
    let cur = liveLoad64(mutex + LM_STATE)
    if ((cur & (LIVE_LOCKED | LIVE_STARVING)) != 0u64) {
        return false
    }
    if (atomicCasValU64(syncAddrToU64Ptr(mutex + LM_STATE), cur, cur | LIVE_LOCKED) != cur) {
        return false
    }
    liveMutexTake(mutex, self, rawReadU64(mutex + LM_COUNT) + 1u64)
    if (syncLockdepEnabled()) { syncLockdepAfterAcquire(self, liveMutexWaitNode(mutex), mutex) }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMutexCheckStatus(mutex: UInt64): Bool {
    if (g_nativeCarriers) {
        return syncMutexCheckStatus(mutex)
    }
    return liveLoad64(mutex + LM_OWNER) == liveThreadId()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveMutexUnlockWake(mutex: UInt64, initial: UInt64): Unit {
    var cur = initial
    if ((cur & LIVE_STARVING) != 0u64) {
        liveSemRelease(liveLoad64(mutex + LM_WAIT_NATIVE))
        return
    }
    while ((cur >> LIVE_WAITER_SHIFT) != 0u64 &&
        (cur & (LIVE_LOCKED | LIVE_SPINNING | LIVE_STARVING)) == 0u64) {
        let next = (cur - LIVE_WAITER_UNIT) | LIVE_SPINNING
        if (atomicCasValU64(syncAddrToU64Ptr(mutex + LM_STATE), cur, next) == cur) {
            liveSemRelease(liveLoad64(mutex + LM_WAIT_NATIVE))
            return
        }
        cur = liveLoad64(mutex + LM_STATE)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveMutexUnlock(mutex: UInt64, count: UInt64): Unit {
    let held = rawReadU64(mutex + LM_COUNT)
    rawWriteU64(mutex + LM_COUNT, held - count)
    if (held > count) {
        return
    }
    if (syncLockdepEnabled()) { syncLockdepOnRelease(liveThreadId(), liveLoad64(mutex + LM_WAIT_NATIVE)) }
    liveStore64(mutex + LM_OWNER, LIVE_NO_OWNER)
    let cur = atomicFetchSubU64(syncAddrToU64Ptr(mutex + LM_STATE), LIVE_LOCKED) - LIVE_LOCKED
    if (cur == 0u64) {
        return
    }
    liveMutexUnlockWake(mutex, cur)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMutexUnlock(mutex: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncMutexUnlock(mutex)
        return 0u64
    }
    let held = rawReadU64(mutex + LM_COUNT)
    if (held == 1u64 && !syncLockdepEnabled()) {
        rawWriteU64(mutex + LM_COUNT, 0u64)
        liveStore64(mutex + LM_OWNER, LIVE_NO_OWNER)
        let cur = atomicFetchSubU64(syncAddrToU64Ptr(mutex + LM_STATE), LIVE_LOCKED) - LIVE_LOCKED
        if (cur != 0u64) {
            liveMutexUnlockWake(mutex, cur)
        }
        return 0u64
    }
    liveMutexUnlock(mutex, 1u64)
    return 0u64
}

// Park callback: releases every recursion level. `false` lets the park proceed.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMutexFullyUnlock(mutex: UInt64): Bool {
    let depth = rawReadU64(mutex + LM_COUNT)
    if (g_nativeCarriers) {
        syncMutexUnlockCount(mutex, depth)
    } else {
        liveMutexUnlock(mutex, depth)
    }
    return false
}

// ---------------------------------------------------------------------------
// Future
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveFutureInit(future: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncFutureInit(future)
        return 0u64
    }
    atomicStoreReleaseU32(syncAddrToU32Ptr(future + LF_COMPLETE), 0u32)
    atomicStoreReleaseU32(syncAddrToU32Ptr(future + LF_QUEUE_STATE), 0u32)
    liveStore64(future + LF_WAIT_NATIVE, 0u64)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveFutureIsComplete(future: UInt64): Bool {
    if (g_nativeCarriers) {
        return syncFutureIsComplete(future)
    }
    return (atomicLoadAcquireU32(syncAddrToU32Ptr(future + LF_COMPLETE)) & 0xFFu32) != 0u32
}

// Park callback: `true` cancels the park. A dead future has no result to wait for.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveFutureNodeIsComplete(node: UInt64): Bool {
    let future = liveNodeOwner(node)
    return future == 0u64 || syncLiveFutureIsComplete(future)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveFutureQueueLock(future: UInt64): Unit {
    let ptr = syncAddrToU32Ptr(future + LF_QUEUE_STATE)
    while (true) {
        let cur = atomicLoadAcquireU32(ptr)
        if (cur != LIVE_QUEUE_LOCKED && atomicCasValU32(ptr, cur, LIVE_QUEUE_LOCKED) == cur) {
            return
        }
        cpuPause()
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveFutureQueueRelease(node: UInt64): Unit {
    let future = liveNodeOwner(node)
    if (future != 0u64) {
        liveFutureQueueLock(future)
    }
    let last = liveNodeBusyAdd(node, LIVE_NO_OWNER) == 1u64
    if (future != 0u64) {
        if (last) {
            rawWriteU64(future + LF_WAIT_NATIVE, 0u64)
        }
        atomicStoreReleaseU32(syncAddrToU32Ptr(future + LF_QUEUE_STATE), if (last) { 0u32 } else { 1u32 })
    }
    if (last) {
        liveNodeReturn(node)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveFutureWait(future: UInt64, timeoutNs: Int64): UInt64 {
    if (g_nativeCarriers) {
        syncFutureWait(future, timeoutNs)
        return 0u64
    }
    let deadline = futureDeadline(timeoutNs)
    var remaining = timeoutNs
    var node = 0u64
    var tries: Int64 = 0
    while (node == 0u64) {
        if (syncLiveFutureIsComplete(future)) {
            return 0u64
        }
        liveFutureQueueLock(future)
        node = rawReadU64(future + LF_WAIT_NATIVE)
        if (node == 0u64 && !syncLiveFutureIsComplete(future)) {
            node = liveNodeBorrow(future)
            rawWriteU64(future + LF_WAIT_NATIVE, node)
        }
        if (node != 0u64) {
            let _ = liveNodeBusyAdd(node, 1u64)
        }
        // Pairs with the sequentially consistent completion store in NotifyAll.
        atomicStoreU32(syncAddrToU32Ptr(future + LF_QUEUE_STATE), if (node != 0u64) { 1u32 } else { 0u32 },
            MEMORY_ORDER_SEQ_CST)
        atomicFenceSeqCst()
        if (node == 0u64) {
            // Future.get() reads the result after this returns, so keep polling.
            tries = tries + 1
            if (tries == LIVE_FUTURE_TRIES) {
                let _ = liveHook(HOOK_REPORT, REPORT_FUTURE_QUEUE, 0u64, 0u64)
            }
            let now = syncMonotonicNanos()
            if (now >= deadline) { return 0u64 }
            if (timeoutNs > 0) { remaining = Int64(deadline - now) }
            let _ = syncLiveSleep(if (tries < LIVE_FUTURE_TRIES) { 0 } else { LIVE_FUTURE_POLL_NANOS })
        }
    }
    liveFuturePark(node, remaining)
    liveFutureQueueRelease(node)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveFutureNotifyAll(future: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncFutureNotifyAll(future)
        return 0u64
    }
    atomicStoreU32(syncAddrToU32Ptr(future + LF_COMPLETE), 1u32, MEMORY_ORDER_SEQ_CST)
    atomicFenceSeqCst()
    if (atomicLoadAcquireU32(syncAddrToU32Ptr(future + LF_QUEUE_STATE)) == 0u32) {
        return 0u64
    }
    liveFutureQueueLock(future)
    let node = rawReadU64(future + LF_WAIT_NATIVE)
    if (node != 0u64) {
        let _ = liveNodeBusyAdd(node, 1u64)
    }
    atomicStoreReleaseU32(syncAddrToU32Ptr(future + LF_QUEUE_STATE), if (node != 0u64) { 1u32 } else { 0u32 })
    if (node != 0u64) {
        liveWakeAll(node, node)
        liveFutureQueueRelease(node)
    }
    return 0u64
}

// ---------------------------------------------------------------------------
// Monitor, wait queue and multi-condition monitor
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveWaitQueueForMonitorInit(monitor: UInt64): Int32 {
    rawWriteU64(monitor + LN_WAIT_NATIVE, 0u64)
    rawWriteU8(monitor + LN_DEDICATED, 0u8)
    return 0i32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveWaitQueueInit(queue: UInt64): Int32 {
    if (g_nativeCarriers) {
        return syncWaitQueueInit(queue)
    }
    let node = liveNodeAlloc(queue)
    rawWriteU64(queue + LQ_WAIT_NATIVE, node)
    if (node == 0u64) {
        rawWriteU8(queue + LQ_INIT, 0u8)
        return -1i32
    }
    rawWriteU8(queue + LQ_INIT, 1u8)
    return 0i32
}

// Releases `mutex`, parks on `node`, then reacquires with the saved depth.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMonitorPark(mutex: UInt64, node: UInt64, timeoutNs: Int64): Bool {
    if (g_nativeCarriers) {
        return condWaitOnNode(mutex, node, timeoutNs)
    }
    if (mutex == 0u64 || timeoutNs <= 0 || (node == 0u64 && rawReadU64(mutex + LM_COUNT) == 0u64)) {
        return false
    }
    let pin = livePinMutex(mutex)
    let owner = liveLoad64(mutex + LM_OWNER)
    let depth = rawReadU64(mutex + LM_COUNT)
    if (node == 0u64) {
        let nanos = condNoNodeNanos(timeoutNs)
        let _ = syncLiveMutexFullyUnlock(mutex)
        let _ = syncLiveSleep(nanos)
        let _ = liveMutexLock(livePinnedMutex(pin), depth, owner)
        liveUnpinMutex(pin)
        // A spurious wakeup, unless the whole timeout has passed.
        return nanos < timeoutNs
    }
    let _ = liveNodeBusyAdd(node, 1u64)
    let notified = liveMonitorPark(node, timeoutNs, mutex)
    let _ = liveMutexLock(livePinnedMutex(pin), depth, owner)
    let _ = liveNodeBusyAdd(node, LIVE_NO_OWNER)
    liveUnpinMutex(pin)
    return notified
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMonitorWait(monitor: UInt64, timeoutNs: Int64): Bool {
    if (g_nativeCarriers) {
        return syncMonitorWait(monitor, timeoutNs)
    }
    if (timeoutNs <= 0) {
        return false
    }
    let borrowed = rawReadU8(monitor + LN_DEDICATED) == 0u8
    var node = liveLoad64(monitor + LN_WAIT_NATIVE)
    if (node == 0u64) {
        node = if (borrowed) { liveNodeBorrow(monitor) } else { liveNodeAlloc(monitor) }
        if (node == 0u64) {
            let _ = liveHook(HOOK_REPORT, REPORT_MONITOR_QUEUE, 0u64, 0u64)
            return syncLiveMonitorPark(liveHook(HOOK_LOAD_REF, monitor + LN_MUTEX, 0u64, 0u64), 0u64, timeoutNs)
        }
        liveStore64(monitor + LN_WAIT_NATIVE, node)
    }
    let mutex = liveHook(HOOK_LOAD_REF, monitor + LN_MUTEX, 0u64, 0u64)
    let notified = syncLiveMonitorPark(mutex, node, timeoutNs)
    // The mutex is held again, so no new waiter can join a node that reads idle.
    if (borrowed && liveNodeBusyAdd(node, 0u64) == 0u64) {
        let moved = liveNodeOwner(node)
        if (moved != 0u64) {
            rawWriteU8(moved + LN_DEDICATED, 1u8)
            liveStore64(moved + LN_WAIT_NATIVE, 0u64)
        }
        liveNodeReturn(node)
    }
    return notified
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMonitorNotify(monitor: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncMonitorNotify(monitor)
        return 0u64
    }
    let node = liveLoad64(monitor + LN_WAIT_NATIVE)
    if (node != 0u64 && liveWaiters(node) != 0u64) {
        liveWakeOne(node)
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMonitorNotifyAll(monitor: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncMonitorNotifyAll(monitor)
        return 0u64
    }
    let node = liveLoad64(monitor + LN_WAIT_NATIVE)
    if (node != 0u64 && liveWaiters(node) != 0u64) {
        liveWakeAll(node, 0u64)
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMultiMonitorWait(monitor: UInt64, queue: UInt64, timeoutNs: Int64): Bool {
    if (g_nativeCarriers) {
        return syncMultiConditionMonitorWait(monitor, queue, timeoutNs)
    }
    if (monitor == 0u64 || queue == 0u64) {
        return false
    }
    let node = rawReadU64(queue + LQ_WAIT_NATIVE)
    let mutex = liveHook(HOOK_LOAD_REF, monitor + LN_MUTEX, 0u64, 0u64)
    return syncLiveMonitorPark(mutex, node, timeoutNs)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMultiMonitorNotify(_: UInt64, queue: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncMultiConditionMonitorNotify(0u64, queue)
        return 0u64
    }
    if (queue == 0u64) {
        return 0u64
    }
    let node = rawReadU64(queue + LQ_WAIT_NATIVE)
    if (node != 0u64) {
        liveWakeOne(node)
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveMultiMonitorNotifyAll(_: UInt64, queue: UInt64): UInt64 {
    if (g_nativeCarriers) {
        syncMultiConditionMonitorNotifyAll(0u64, queue)
        return 0u64
    }
    if (queue == 0u64) {
        return 0u64
    }
    let node = rawReadU64(queue + LQ_WAIT_NATIVE)
    if (node != 0u64) {
        liveWakeAll(node, 0u64)
    }
    return 0u64
}

// ---------------------------------------------------------------------------
// Sleep
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveSleep(ns: Int64): UInt64 {
    if (g_nativeCarriers) {
        syncSleepNanos(ns)
        return 0u64
    }
    if (ns <= 0) {
        if (schedLiveIsActive()) {
            let _ = schedLiveTryResched()
            return 0u64
        }
        let _ = liveHook(HOOK_RESCHED, 0u64, 0u64, 0u64)
        return 0u64
    }
    if (schedLiveIsActive()) {
        let _ = schedLiveTimerSleep(ns)
        return 0u64
    }
    let _ = liveHook(HOOK_SLEEP, UInt64(ns), 0u64, 0u64)
    return 0u64
}
