// Layer 3b (`rt_sync`) — Pure-Cangjie Futex-Backed Mutex, Future, Monitor, WaitQueue &
// MultiConditionMonitor matching `runtime/src/Sync/Sync.h` and `Sync.cpp` 64-bit ABI.
//
// C++ ABI anchors:
//   - `Sync/Sync.h:45-96` (`CJFuture`, `CJMutex`, `CJMonitor`, `CJWaitQueue`, `CJMultiConditionMonitor`)
//   - `Sync/Sync.cpp:365-469` (`MCC_Future*`, `MCC_MutexInit`, `SPINNING`/`STARVING`/`LOCKED=4`)
//   - `Sync/Sync.cpp:697-814` (`MCC_MutexLock`/`TryLock`/`CheckStatus`/`Unlock`)
//   - `Sync/Sync.cpp:834-980` (`MCC_WaitQueue*`, `MCC_Monitor*`, `MCC_MultiConditionMonitor*`)
//
// Zero managed heap allocation, zero libc, 100% `@NoHeapAlloc` & `--freestanding`-clean.

package rt_sync

import rt_sys.{
    osAddrWait32,
    osAddrWaitTimed32,
    osAddrWakeOne32,
    osAddrWakeAll32,
    sysClockMonotonicNanos,
    sysNanosleep,
    sysCarrierTid,
    sysSchedYield,
    SYS_ETIMEDOUT
}
import rt_mem.{
    cpuPause,
    atomicLoadU32,
    atomicStoreU32,
    atomicStoreReleaseU32,
    atomicFenceSeqCst,
    atomicCasValU32,
    atomicFetchAddU32,
    atomicFetchSubU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasBoolU64,
    atomicFetchSubU64,
    rawWriteU8,
    rawReadU64,
    rawWriteU64,
    MEMORY_ORDER_RELAXED,
    MEMORY_ORDER_ACQUIRE,
    MEMORY_ORDER_SEQ_CST
}

// ---------------------------------------------------------------------------
// 1. Byte-Exact 64-bit Struct Offsets (`Sync/Sync.h:45-96`)
// ---------------------------------------------------------------------------

public const SYNC_INVALID_THREAD_ID: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64 // -1i64

// `CJFuture` (64-bit): klass@0, data[4]@8..39, completeFlag@40, isWaitQueueInit@44, waitNative@48
public const CJ_FUTURE_OFF_COMPLETE: UInt64 = 40u64
public const CJ_FUTURE_OFF_WQ_INIT: UInt64 = 44u64
public const CJ_FUTURE_OFF_WAIT_NATIVE: UInt64 = 48u64
public const CJ_FUTURE_MIN_BYTES: UInt64 = 56u64

// `CJMutex` (64-bit): klass@0, ownerThreadId@8, ownCount@16, state@24, isSemaInit@32, waitNative@40
public const CJ_MUTEX_OFF_OWNER: UInt64 = 8u64
public const CJ_MUTEX_OFF_OWN_COUNT: UInt64 = 16u64
public const CJ_MUTEX_OFF_STATE: UInt64 = 24u64
public const CJ_MUTEX_OFF_IS_SEMA_INIT: UInt64 = 32u64
public const CJ_MUTEX_OFF_WAIT_NATIVE: UInt64 = 40u64
public const CJ_MUTEX_BYTES: UInt64 = 48u64

// `CJMutex::state` bit layout (`Sync.cpp:463-468`: LLVM mutex opt relies on LOCKED == 4!).
public const MUTEX_STATE_SPINNING: UInt64 = 0x1u64
public const MUTEX_STATE_STARVING: UInt64 = 0x2u64
public const MUTEX_STATE_LOCKED: UInt64 = 0x4u64
public const MUTEX_STATE_WAITER_UNIT: UInt64 = 0x8u64
const MUTEX_SPIN_BUDGET: UInt32 = 32u32

// `CJMonitor` (64-bit): klass@0, mutexPtr@8, useDedicatedQueue@16, waitNative@24
public const CJ_MONITOR_OFF_MUTEX_PTR: UInt64 = 8u64
public const CJ_MONITOR_OFF_USE_DEDICATED: UInt64 = 16u64
public const CJ_MONITOR_OFF_WAIT_NATIVE: UInt64 = 24u64
public const CJ_MONITOR_BYTES: UInt64 = 32u64

// `CJWaitQueue` (64-bit): klass@0, isWaitQueueInit@8, waitNative@16
public const CJ_WQ_OFF_INIT: UInt64 = 8u64
public const CJ_WQ_OFF_WAIT_NATIVE: UInt64 = 16u64
public const CJ_WQ_BYTES: UInt64 = 24u64

// `CJMultiConditionMonitor` (64-bit): klass@0, mutexPtr@8
public const CJ_MCM_OFF_MUTEX_PTR: UInt64 = 8u64
public const CJ_MCM_BYTES: UInt64 = 16u64

// ---------------------------------------------------------------------------
// 2. Internal Futex Semaphore & Timed Wait Helpers
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func currentTidU64(): UInt64 {
    return UInt64(Int64(sysCarrierTid()))
}

// Acquires 1 permit from a futex semaphore stored at `node + SYNC_NODE_OFF_FUTEX`.
// Enters GC saferegion for the blocking `osAddrWait32` syscall and leaves saferegion
// before returning so callers never stall ZGC STW handshakes or touch moved heap state.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func semAcquire(node: UInt64): Unit {
    let semPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS)
    while (true) {
        let cur = atomicLoadU32(semPtr, MEMORY_ORDER_ACQUIRE)
        if (cur > 0u32) {
            if (atomicCasValU32(semPtr, cur, cur - 1u32) == cur) {
                return
            }
            continue
        }
        let _ = atomicFetchAddU32(wPtr, 1u32)
        // Re-check before entering saferegion & sleeping to avoid missed wakeup.
        if (atomicLoadU32(semPtr, MEMORY_ORDER_ACQUIRE) == 0u32) {
            let srTok = syncEnterSaferegion()
            let _ = osAddrWait32(semPtr, 0u32, 0u64)
            syncLeaveSaferegion(srTok)
        }
        let _ = atomicFetchSubU32(wPtr, 1u32)
    }
}

// Releases 1 permit to a futex semaphore stored at `node + SYNC_NODE_OFF_FUTEX`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func semRelease(node: UInt64): Unit {
    let semPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS)
    let _ = atomicFetchAddU32(semPtr, 1u32)
    if (atomicLoadU32(wPtr, MEMORY_ORDER_ACQUIRE) > 0u32) {
        let _ = osAddrWakeOne32(semPtr)
    }
}

// Waits on off-heap `uaddr` while `*uaddr == expected` with relative timeout `timeoutNs`
// (`<= 0` = infinite). Allocates/frees off-heap timespec scratch OUTSIDE saferegion (never
// holding `poolLock` across a GC pause), enters saferegion for the entire blocking futex
// syscall, and leaves saferegion before returning.
// Returns `true` if woken (or value already changed), `false` if timed out (`-ETIMEDOUT`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func futexWaitMaybeTimed(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: Int64): Bool {
    if (timeoutNs <= 0) {
        let srTok = syncEnterSaferegion()
        let _ = osAddrWait32(uaddr, expected, 0u64)
        syncLeaveSaferegion(srTok)
        return true
    }
    // Borrow a per-waiter off-heap scratch node for the KernelTimespec (zero contention).
    let scratch = syncNodeAlloc()
    if (scratch == 0u64) {
        let srTok = syncEnterSaferegion()
        let _ = osAddrWait32(uaddr, expected, 0u64)
        syncLeaveSaferegion(srTok)
        return true
    }
    let tsPtr = syncAddrToTsPtr(scratch + SYNC_NODE_OFF_TS)
    let ns = UInt64(timeoutNs)
    rawWriteU64(scratch + SYNC_NODE_OFF_TS, ns / 1000000000u64)
    rawWriteU64(scratch + SYNC_NODE_OFF_TS + 8u64, ns % 1000000000u64)
    let srTok = syncEnterSaferegion()
    let rc = osAddrWaitTimed32(uaddr, expected, tsPtr)
    syncLeaveSaferegion(srTok)
    syncNodeFree(scratch)
    return rc != -SYS_ETIMEDOUT
}

// Monotonic clock reading using a borrowed off-heap scratch slot (zero stack-address hacks).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMonotonicNanos(): UInt64 {
    let scratch = syncNodeAlloc()
    if (scratch == 0u64) {
        return 0u64
    }
    let ns = sysClockMonotonicNanos(syncAddrToTsPtr(scratch + SYNC_NODE_OFF_NOW))
    syncNodeFree(scratch)
    return ns
}

// Nanosecond sleep (`CJ_MRT_Sleep`) with full GC saferegion transition around the blocking
// kernel `nanosleep`/`sched_yield` syscall so ZGC STW handshakes never stall on sleepers.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncSleepNanos(nanos: Int64): Unit {
    if (nanos <= 0) {
        let srTok = syncEnterSaferegion()
        sysSchedYield()
        syncLeaveSaferegion(srTok)
        return
    }
    let scratch = syncNodeAlloc()
    if (scratch == 0u64) {
        let srTok = syncEnterSaferegion()
        sysSchedYield()
        syncLeaveSaferegion(srTok)
        return
    }
    let ns = UInt64(nanos)
    rawWriteU64(scratch + SYNC_NODE_OFF_TS, ns / 1000000000u64)
    rawWriteU64(scratch + SYNC_NODE_OFF_TS + 8u64, ns % 1000000000u64)
    let reqPtr = syncAddrToTsPtr(scratch + SYNC_NODE_OFF_TS)
    let remPtr = syncAddrToTsPtr(scratch + SYNC_NODE_OFF_NOW)
    let srTok = syncEnterSaferegion()
    let _ = sysNanosleep(reqPtr, remPtr)
    syncLeaveSaferegion(srTok)
    syncNodeFree(scratch)
}

// Explicit saferegion-annotated sleep entrypoint (alias of saferegion-safe `syncSleepNanos`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncSleepNanosSaferegion(nanos: Int64): Unit {
    syncSleepNanos(nanos)
}

// ---------------------------------------------------------------------------
// 3. `CJMutex` (`Sync.cpp:452-814`)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexInit(mutexAddr: UInt64): Int32 {
    if (mutexAddr == 0u64) {
        return -1i32
    }
    atomicStoreReleaseU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER), SYNC_INVALID_THREAD_ID)
    rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_STATE), 0u64)
    rawWriteU8(mutexAddr + CJ_MUTEX_OFF_IS_SEMA_INIT, 1u8)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_WAIT_NATIVE), 0u64)
    return 0i32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexCheckStatus(mutexAddr: UInt64): Bool {
    if (mutexAddr == 0u64) {
        return false
    }
    let owner = atomicLoadAcquireU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER))
    return owner == currentTidU64()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexTryLock(mutexAddr: UInt64): Bool {
    if (mutexAddr == 0u64) {
        return false
    }
    let tid = currentTidU64()
    let ownerPtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER)
    let curOwner = atomicLoadAcquireU64(ownerPtr)
    if (curOwner == tid) {
        rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT) + 1u64)
        return true
    }
    if (curOwner != SYNC_INVALID_THREAD_ID) {
        return false
    }
    let statePtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_STATE)
    let curState = atomicLoadAcquireU64(statePtr)
    if ((curState & (MUTEX_STATE_LOCKED | MUTEX_STATE_STARVING)) != 0u64) {
        return false
    }
    if (atomicCasBoolU64(statePtr, curState, curState | MUTEX_STATE_LOCKED)) {
        rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT) + 1u64)
        atomicStoreReleaseU64(ownerPtr, tid)
        return true
    }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLockCount(mutexAddr: UInt64, count: UInt64): Unit {
    if (mutexAddr == 0u64 || count == 0u64) {
        return
    }
    let tid = currentTidU64()
    let ownerPtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER)
    if (atomicLoadAcquireU64(ownerPtr) == tid) {
        rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT) + count)
        return
    }
    let statePtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_STATE)
    // Fast uncontended acquire: 0 -> LOCKED (4)
    if (atomicCasBoolU64(statePtr, 0u64, MUTEX_STATE_LOCKED)) {
        rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, count)
        atomicStoreReleaseU64(ownerPtr, tid)
        return
    }
    syncMutexLockSlowCount(mutexAddr, count, tid)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLockSlowCount(mutexAddr: UInt64, count: UInt64, tid: UInt64): Unit {
    let statePtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_STATE)
    let ownerPtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER)
    var spins = 0u32
    var queued = false
    while (true) {
        let cur = atomicLoadAcquireU64(statePtr)
        // Brief adaptive spin while locked without starvation
        if ((cur & MUTEX_STATE_LOCKED) != 0u64 && (cur & MUTEX_STATE_STARVING) == 0u64 && spins < MUTEX_SPIN_BUDGET) {
            cpuPause()
            spins = spins + 1u32
            continue
        }
        // Try to acquire if unlocked
        if ((cur & MUTEX_STATE_LOCKED) == 0u64) {
            var desired = cur | MUTEX_STATE_LOCKED
            if (queued && cur >= MUTEX_STATE_WAITER_UNIT) {
                desired = desired - MUTEX_STATE_WAITER_UNIT
            }
            if (atomicCasBoolU64(statePtr, cur, desired)) {
                rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, count)
                atomicStoreReleaseU64(ownerPtr, tid)
                return
            }
            continue
        }
        // Publish waitNode BEFORE incrementing MUTEX_STATE_WAITER_UNIT so a concurrent
        // `syncMutexUnlockCount` seeing `rem >= MUTEX_STATE_WAITER_UNIT` can never observe
        // `waitNative == 0` and drop the wakeup.
        let waitNode = syncGetOrAllocNode(mutexAddr + CJ_MUTEX_OFF_WAIT_NATIVE)
        if (waitNode == 0u64) {
            let srTok = syncEnterSaferegion()
            sysSchedYield()
            syncLeaveSaferegion(srTok)
            continue
        }
        if (!queued) {
            if (!atomicCasBoolU64(statePtr, cur, cur + MUTEX_STATE_WAITER_UNIT)) {
                continue
            }
            queued = true
        }
        let busyPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_BUSY)
        let _ = atomicFetchAddU32(busyPtr, 1u32)
        semAcquire(waitNode)
        let _ = atomicFetchSubU32(busyPtr, 1u32)
        spins = 0u32
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLock(mutexAddr: UInt64): Unit {
    syncMutexLockCount(mutexAddr, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLockSlowPath(mutexAddr: UInt64): Unit {
    if (mutexAddr == 0u64) {
        return
    }
    syncMutexLockCount(mutexAddr, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexUnlockCount(mutexAddr: UInt64, count: UInt64): Unit {
    if (mutexAddr == 0u64 || count == 0u64) {
        return
    }
    let oldCount = rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT)
    if (oldCount > count) {
        rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, oldCount - count)
        return
    }
    rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER), SYNC_INVALID_THREAD_ID)
    let statePtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_STATE)
    let prev = atomicFetchSubU64(statePtr, MUTEX_STATE_LOCKED)
    let rem = prev - MUTEX_STATE_LOCKED
    if (rem == 0u64) {
        return
    }
    // At least one waiter is registered -> release a semaphore permit if waitNative exists
    if (rem >= MUTEX_STATE_WAITER_UNIT) {
        let waitNode = atomicLoadAcquireU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_WAIT_NATIVE))
        if (waitNode != 0u64) {
            semRelease(waitNode)
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexUnlock(mutexAddr: UInt64): Unit {
    syncMutexUnlockCount(mutexAddr, 1u64)
}

// ---------------------------------------------------------------------------
// 4. `CJFuture` (`Sync.cpp:365-450`)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncFutureInit(futureAddr: UInt64): Unit {
    if (futureAddr == 0u64) {
        return
    }
    rawWriteU8(futureAddr + CJ_FUTURE_OFF_COMPLETE, 0u8)
    atomicStoreReleaseU32(syncAddrToU32Ptr(futureAddr + CJ_FUTURE_OFF_WQ_INIT), 0u32)
    atomicStoreReleaseU64(syncAddrToU64Ptr(futureAddr + CJ_FUTURE_OFF_WAIT_NATIVE), 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncFutureIsComplete(futureAddr: UInt64): Bool {
    if (futureAddr == 0u64) {
        return true
    }
    let word = atomicLoadU32(syncAddrToU32Ptr(futureAddr + CJ_FUTURE_OFF_COMPLETE), MEMORY_ORDER_ACQUIRE)
    return (word & 0xFFu32) != 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncFutureWait(futureAddr: UInt64, timeoutNs: Int64): Unit {
    if (futureAddr == 0u64 || syncFutureIsComplete(futureAddr)) {
        return
    }
    let node = syncGetOrAllocNode(futureAddr + CJ_FUTURE_OFF_WAIT_NATIVE)
    if (node == 0u64) {
        return
    }
    // Dekker StoreLoad protocol: SeqCst store + fence on WQ_INIT before re-checking COMPLETE
    // pairs with SeqCst store + fence on COMPLETE before reading WQ_INIT in `syncFutureNotifyAll`.
    atomicStoreU32(syncAddrToU32Ptr(futureAddr + CJ_FUTURE_OFF_WQ_INIT), 1u32, MEMORY_ORDER_SEQ_CST)
    atomicFenceSeqCst()
    let seqPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS)
    let busyPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_BUSY)
    let deadline = if (timeoutNs > 0) { syncMonotonicNanos() + UInt64(timeoutNs) } else { 0u64 }
    let _ = atomicFetchAddU32(busyPtr, 1u32)
    while (!syncFutureIsComplete(futureAddr)) {
        let seq = atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE)
        if (syncFutureIsComplete(futureAddr)) {
            break
        }
        var rem = timeoutNs
        if (timeoutNs > 0) {
            let now = syncMonotonicNanos()
            if (now >= deadline) {
                break
            }
            rem = Int64(deadline - now)
        }
        let _ = atomicFetchAddU32(wPtr, 1u32)
        let ok = futexWaitMaybeTimed(seqPtr, seq, rem)
        let _ = atomicFetchSubU32(wPtr, 1u32)
        if (!ok) {
            break
        }
    }
    let _ = atomicFetchSubU32(busyPtr, 1u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncFutureNotifyAll(futureAddr: UInt64): Unit {
    if (futureAddr == 0u64) {
        return
    }
    atomicStoreU32(syncAddrToU32Ptr(futureAddr + CJ_FUTURE_OFF_COMPLETE), 1u32, MEMORY_ORDER_SEQ_CST)
    atomicFenceSeqCst()
    if (atomicLoadU32(syncAddrToU32Ptr(futureAddr + CJ_FUTURE_OFF_WQ_INIT), MEMORY_ORDER_ACQUIRE) == 0u32) {
        return
    }
    let node = atomicLoadAcquireU64(syncAddrToU64Ptr(futureAddr + CJ_FUTURE_OFF_WAIT_NATIVE))
    if (node != 0u64) {
        let seqPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
        let _ = atomicFetchAddU32(seqPtr, 1u32)
        let _ = osAddrWakeAll32(seqPtr)
    }
}

// ---------------------------------------------------------------------------
// 5. `CJMonitor` / `CJWaitQueue` / `CJMultiConditionMonitor` (`Sync.cpp:834-985`)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncWaitQueueForMonitorInit(monitorAddr: UInt64): Int32 {
    if (monitorAddr == 0u64) {
        return -1i32
    }
    rawWriteU8(monitorAddr + CJ_MONITOR_OFF_USE_DEDICATED, 0u8)
    atomicStoreReleaseU64(syncAddrToU64Ptr(monitorAddr + CJ_MONITOR_OFF_WAIT_NATIVE), 0u64)
    return 0i32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncWaitQueueInit(wqAddr: UInt64): Int32 {
    if (wqAddr == 0u64) {
        return -1i32
    }
    let node = syncNodeAlloc()
    if (node == 0u64) {
        rawWriteU8(wqAddr + CJ_WQ_OFF_INIT, 0u8)
        atomicStoreReleaseU64(syncAddrToU64Ptr(wqAddr + CJ_WQ_OFF_WAIT_NATIVE), 0u64)
        return -1i32
    }
    atomicStoreReleaseU64(syncAddrToU64Ptr(wqAddr + CJ_WQ_OFF_WAIT_NATIVE), node)
    rawWriteU8(wqAddr + CJ_WQ_OFF_INIT, 1u8)
    return 0i32
}

// Shared condvar wait: releases `mutexAddr` completely, waits on `waitNode`'s generation counter
// up to `timeoutNs` (`<= 0` => returns `false` immediately, matching `Sync.cpp:858`), then
// re-acquires `mutexAddr` with the exact saved `ownCount`.
// Returns `true` if notified (generation advanced), `false` if timed out.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func condWaitOnNode(mutexAddr: UInt64, waitNode: UInt64, timeoutNs: Int64): Bool {
    if (mutexAddr == 0u64 || waitNode == 0u64 || timeoutNs <= 0) {
        return false
    }
    let savedCount = rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT)
    if (savedCount == 0u64) {
        return false
    }
    let seqPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_WAITERS)
    let busyPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_BUSY)
    let _ = atomicFetchAddU32(busyPtr, 1u32)
    let seqBefore = atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE)
    let _ = atomicFetchAddU32(wPtr, 1u32)

    // Release mutex completely before parking
    syncMutexUnlockCount(mutexAddr, savedCount)

    let woken = futexWaitMaybeTimed(seqPtr, seqBefore, timeoutNs)
    let _ = atomicFetchSubU32(wPtr, 1u32)

    // Re-acquire mutex with original reentrant depth before returning
    syncMutexLockCount(mutexAddr, savedCount)
    let _ = atomicFetchSubU32(busyPtr, 1u32)
    if (!woken) {
        return false
    }
    return atomicLoadU32(seqPtr, MEMORY_ORDER_RELAXED) != seqBefore
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func condNotifyNode(waitNode: UInt64, wakeAll: Bool): Unit {
    if (waitNode == 0u64) {
        return
    }
    let seqPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_WAITERS)
    let _ = atomicFetchAddU32(seqPtr, 1u32)
    if (atomicLoadU32(wPtr, MEMORY_ORDER_ACQUIRE) > 0u32) {
        if (wakeAll) {
            let _ = osAddrWakeAll32(seqPtr)
        } else {
            let _ = osAddrWakeOne32(seqPtr)
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMonitorWait(monitorAddr: UInt64, timeoutNs: Int64): Bool {
    if (monitorAddr == 0u64 || timeoutNs <= 0) {
        return false
    }
    let mutexAddr = syncResolveObjHandle(monitorAddr + CJ_MONITOR_OFF_MUTEX_PTR)
    let node = syncGetOrAllocNode(monitorAddr + CJ_MONITOR_OFF_WAIT_NATIVE)
    return condWaitOnNode(mutexAddr, node, timeoutNs)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMonitorNotify(monitorAddr: UInt64): Unit {
    if (monitorAddr == 0u64) {
        return
    }
    let node = atomicLoadAcquireU64(syncAddrToU64Ptr(monitorAddr + CJ_MONITOR_OFF_WAIT_NATIVE))
    condNotifyNode(node, false)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMonitorNotifyAll(monitorAddr: UInt64): Unit {
    if (monitorAddr == 0u64) {
        return
    }
    let node = atomicLoadAcquireU64(syncAddrToU64Ptr(monitorAddr + CJ_MONITOR_OFF_WAIT_NATIVE))
    condNotifyNode(node, true)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMultiConditionMonitorWait(mcmAddr: UInt64, wqAddr: UInt64, timeoutNs: Int64): Bool {
    if (mcmAddr == 0u64 || wqAddr == 0u64 || timeoutNs <= 0) {
        return false
    }
    let mutexAddr = syncResolveObjHandle(mcmAddr + CJ_MCM_OFF_MUTEX_PTR)
    let node = syncGetOrAllocNode(wqAddr + CJ_WQ_OFF_WAIT_NATIVE)
    return condWaitOnNode(mutexAddr, node, timeoutNs)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMultiConditionMonitorNotify(mcmAddr: UInt64, wqAddr: UInt64): Unit {
    let _ = mcmAddr
    if (wqAddr == 0u64) {
        return
    }
    let node = atomicLoadAcquireU64(syncAddrToU64Ptr(wqAddr + CJ_WQ_OFF_WAIT_NATIVE))
    condNotifyNode(node, false)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMultiConditionMonitorNotifyAll(mcmAddr: UInt64, wqAddr: UInt64): Unit {
    let _ = mcmAddr
    if (wqAddr == 0u64) {
        return
    }
    let node = atomicLoadAcquireU64(syncAddrToU64Ptr(wqAddr + CJ_WQ_OFF_WAIT_NATIVE))
    condNotifyNode(node, true)
}

// ---------------------------------------------------------------------------
// 6. Moving-GC-Safe Reference Handle Entrypoints (`Sync.cpp:387-432, 612-615, 856-968`)
//
// Invariant:
//   - Every blocking slow path copies/allocates its off-heap `SyncWaitNode` pointer
//     and pins `busy` BEFORE entering saferegion.
//   - While in saferegion (blocked in Linux `futex`), ONLY off-heap `SyncWaitNode`
//     memory is accessed; ZERO movable managed heap addresses are held or read.
//   - After leaving saferegion (which waits for any active GC STW pause / handshake),
//     the live managed object address is ALWAYS re-resolved via `syncResolveObjHandle`
//     before reading or writing any managed field.
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func resolveMutexTarget(handleSlot: UInt64, ownerFieldOffset: UInt64): UInt64 {
    let base = syncResolveObjHandle(handleSlot)
    if (base == 0u64) {
        return 0u64
    }
    if (ownerFieldOffset == 0u64) {
        return base
    }
    return syncResolveObjHandle(base + ownerFieldOffset)
}

// Moving-GC-safe mutex slow path: re-resolves the live `CJMutex` address from
// `handleSlot` (and optional `ownerFieldOffset`, e.g., `CJMonitor::mutexPtr`) on
// EVERY iteration and after EVERY saferegion park (`Sync.cpp:612-615`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func mutexLockSlowResolved(handleSlot: UInt64, ownerFieldOffset: UInt64, count: UInt64, tid: UInt64): Unit {
    if (handleSlot == 0u64 || count == 0u64) {
        return
    }
    var spins = 0u32
    var queued = false
    while (true) {
        let mutexAddr = resolveMutexTarget(handleSlot, ownerFieldOffset)
        if (mutexAddr == 0u64) {
            return
        }
        let ownerPtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER)
        if (!queued && atomicLoadAcquireU64(ownerPtr) == tid) {
            rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT) + count)
            return
        }
        let statePtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_STATE)
        let cur = atomicLoadAcquireU64(statePtr)
        if ((cur & MUTEX_STATE_LOCKED) != 0u64 && (cur & MUTEX_STATE_STARVING) == 0u64 && spins < MUTEX_SPIN_BUDGET) {
            cpuPause()
            spins = spins + 1u32
            continue
        }
        if ((cur & MUTEX_STATE_LOCKED) == 0u64) {
            var desired = cur | MUTEX_STATE_LOCKED
            if (queued && cur >= MUTEX_STATE_WAITER_UNIT) {
                desired = desired - MUTEX_STATE_WAITER_UNIT
            }
            if (atomicCasBoolU64(statePtr, cur, desired)) {
                rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, count)
                atomicStoreReleaseU64(ownerPtr, tid)
                return
            }
            continue
        }
        // Copy/allocate off-heap waitNode pointer BEFORE entering saferegion.
        let waitNode = syncGetOrAllocNode(mutexAddr + CJ_MUTEX_OFF_WAIT_NATIVE)
        if (waitNode == 0u64) {
            let srTok = syncEnterSaferegion()
            sysSchedYield()
            syncLeaveSaferegion(srTok)
            continue
        }
        if (!queued) {
            if (!atomicCasBoolU64(statePtr, cur, cur + MUTEX_STATE_WAITER_UNIT)) {
                continue
            }
            queued = true
        }
        let busyPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_BUSY)
        let _ = atomicFetchAddU32(busyPtr, 1u32)
        // Only off-heap `waitNode` is touched in saferegion; `mutexAddr` is dead past here.
        semAcquire(waitNode)
        let _ = atomicFetchSubU32(busyPtr, 1u32)
        spins = 0u32
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func mutexLockCountResolved(handleSlot: UInt64, ownerFieldOffset: UInt64, count: UInt64): Unit {
    if (handleSlot == 0u64 || count == 0u64) {
        return
    }
    let mutexAddr = resolveMutexTarget(handleSlot, ownerFieldOffset)
    if (mutexAddr == 0u64) {
        return
    }
    let tid = currentTidU64()
    let ownerPtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER)
    if (atomicLoadAcquireU64(ownerPtr) == tid) {
        rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT) + count)
        return
    }
    let statePtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_STATE)
    if (atomicCasBoolU64(statePtr, 0u64, MUTEX_STATE_LOCKED)) {
        rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, count)
        atomicStoreReleaseU64(ownerPtr, tid)
        return
    }
    mutexLockSlowResolved(handleSlot, ownerFieldOffset, count, tid)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexCheckStatusSafe(mutexHandleSlot: UInt64): Bool {
    return syncMutexCheckStatus(syncResolveObjHandle(mutexHandleSlot))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexTryLockSafe(mutexHandleSlot: UInt64): Bool {
    return syncMutexTryLock(syncResolveObjHandle(mutexHandleSlot))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLockCountSafe(mutexHandleSlot: UInt64, count: UInt64): Unit {
    mutexLockCountResolved(mutexHandleSlot, 0u64, count)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLockSlowCountSafe(mutexHandleSlot: UInt64, count: UInt64, tid: UInt64): Unit {
    mutexLockSlowResolved(mutexHandleSlot, 0u64, count, tid)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLockSafe(mutexHandleSlot: UInt64): Unit {
    mutexLockCountResolved(mutexHandleSlot, 0u64, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLockSlowPathSafe(mutexHandleSlot: UInt64): Unit {
    if (mutexHandleSlot == 0u64) {
        return
    }
    mutexLockSlowResolved(mutexHandleSlot, 0u64, 1u64, currentTidU64())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexUnlockCountSafe(mutexHandleSlot: UInt64, count: UInt64): Unit {
    syncMutexUnlockCount(syncResolveObjHandle(mutexHandleSlot), count)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexUnlockSafe(mutexHandleSlot: UInt64): Unit {
    syncMutexUnlockCount(syncResolveObjHandle(mutexHandleSlot), 1u64)
}

// Moving-GC-safe `CJFuture` operations (`Sync.cpp:387-450`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncFutureIsCompleteSafe(futureHandleSlot: UInt64): Bool {
    return syncFutureIsComplete(syncResolveObjHandle(futureHandleSlot))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncFutureWaitSafe(futureHandleSlot: UInt64, timeoutNs: Int64): Unit {
    if (futureHandleSlot == 0u64) {
        return
    }
    var futureAddr = syncResolveObjHandle(futureHandleSlot)
    if (futureAddr == 0u64 || syncFutureIsComplete(futureAddr)) {
        return
    }
    // Copy/allocate off-heap waitNode pointer BEFORE entering saferegion.
    let node = syncGetOrAllocNode(futureAddr + CJ_FUTURE_OFF_WAIT_NATIVE)
    if (node == 0u64) {
        return
    }
    atomicStoreU32(syncAddrToU32Ptr(futureAddr + CJ_FUTURE_OFF_WQ_INIT), 1u32, MEMORY_ORDER_SEQ_CST)
    atomicFenceSeqCst()
    let seqPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS)
    let busyPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_BUSY)
    let deadline = if (timeoutNs > 0) { syncMonotonicNanos() + UInt64(timeoutNs) } else { 0u64 }
    let _ = atomicFetchAddU32(busyPtr, 1u32)
    while (true) {
        // Re-resolve live `CJFuture` address after every saferegion transition.
        futureAddr = syncResolveObjHandle(futureHandleSlot)
        if (futureAddr == 0u64 || syncFutureIsComplete(futureAddr)) {
            break
        }
        let seq = atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE)
        if (syncFutureIsComplete(futureAddr)) {
            break
        }
        var rem = timeoutNs
        if (timeoutNs > 0) {
            let now = syncMonotonicNanos()
            if (now >= deadline) {
                break
            }
            rem = Int64(deadline - now)
        }
        let _ = atomicFetchAddU32(wPtr, 1u32)
        // Only off-heap `seqPtr` / scratch timespec are touched while in saferegion.
        let ok = futexWaitMaybeTimed(seqPtr, seq, rem)
        let _ = atomicFetchSubU32(wPtr, 1u32)
        if (!ok) {
            break
        }
    }
    let _ = atomicFetchSubU32(busyPtr, 1u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncFutureNotifyAllSafe(futureHandleSlot: UInt64): Unit {
    syncFutureNotifyAll(syncResolveObjHandle(futureHandleSlot))
}

// Shared moving-GC-safe condvar wait (`Sync.cpp:856-886`):
// Unlocks the currently resolved mutex, parks inside saferegion on off-heap `waitNode`,
// leaves saferegion, then re-acquires the mutex by re-resolving `ownerHandleSlot`
// (+ optional `ownerFieldOffset`) so relocation during condvar wait OR during mutex
// re-acquisition never touches a stale managed address.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func condWaitResolved(
    ownerHandleSlot: UInt64,
    ownerFieldOffset: UInt64,
    waitNode: UInt64,
    timeoutNs: Int64
): Bool {
    if (ownerHandleSlot == 0u64 || waitNode == 0u64 || timeoutNs <= 0) {
        return false
    }
    let mutexAddrBefore = resolveMutexTarget(ownerHandleSlot, ownerFieldOffset)
    if (mutexAddrBefore == 0u64) {
        return false
    }
    let savedCount = rawReadU64(mutexAddrBefore + CJ_MUTEX_OFF_OWN_COUNT)
    if (savedCount == 0u64) {
        return false
    }
    let seqPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_WAITERS)
    let busyPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_BUSY)
    let _ = atomicFetchAddU32(busyPtr, 1u32)
    let seqBefore = atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE)
    let _ = atomicFetchAddU32(wPtr, 1u32)

    // Fully release mutex BEFORE entering saferegion.
    syncMutexUnlockCount(mutexAddrBefore, savedCount)

    // Park strictly on off-heap `waitNode` inside saferegion.
    let woken = futexWaitMaybeTimed(seqPtr, seqBefore, timeoutNs)
    let _ = atomicFetchSubU32(wPtr, 1u32)

    // Re-acquire mutex via live handle resolution (safe across multiple relocations!).
    mutexLockCountResolved(ownerHandleSlot, ownerFieldOffset, savedCount)
    let _ = atomicFetchSubU32(busyPtr, 1u32)
    if (!woken) {
        return false
    }
    return atomicLoadU32(seqPtr, MEMORY_ORDER_RELAXED) != seqBefore
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncCondWaitOnNodeSafe(mutexHandleSlot: UInt64, waitNode: UInt64, timeoutNs: Int64): Bool {
    return condWaitResolved(mutexHandleSlot, 0u64, waitNode, timeoutNs)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMonitorWaitSafe(monitorHandleSlot: UInt64, timeoutNs: Int64): Bool {
    if (monitorHandleSlot == 0u64 || timeoutNs <= 0) {
        return false
    }
    let monitorAddr = syncResolveObjHandle(monitorHandleSlot)
    if (monitorAddr == 0u64) {
        return false
    }
    // Copy/allocate off-heap waitNode pointer BEFORE entering saferegion.
    let node = syncGetOrAllocNode(monitorAddr + CJ_MONITOR_OFF_WAIT_NATIVE)
    return condWaitResolved(monitorHandleSlot, CJ_MONITOR_OFF_MUTEX_PTR, node, timeoutNs)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMonitorNotifySafe(monitorHandleSlot: UInt64): Unit {
    syncMonitorNotify(syncResolveObjHandle(monitorHandleSlot))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMonitorNotifyAllSafe(monitorHandleSlot: UInt64): Unit {
    syncMonitorNotifyAll(syncResolveObjHandle(monitorHandleSlot))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMultiConditionMonitorWaitSafe(
    mcmHandleSlot: UInt64,
    wqHandleSlot: UInt64,
    timeoutNs: Int64
): Bool {
    if (mcmHandleSlot == 0u64 || wqHandleSlot == 0u64 || timeoutNs <= 0) {
        return false
    }
    let wqAddr = syncResolveObjHandle(wqHandleSlot)
    if (wqAddr == 0u64) {
        return false
    }
    // Copy/allocate off-heap waitNode pointer BEFORE entering saferegion.
    let node = syncGetOrAllocNode(wqAddr + CJ_WQ_OFF_WAIT_NATIVE)
    return condWaitResolved(mcmHandleSlot, CJ_MCM_OFF_MUTEX_PTR, node, timeoutNs)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMultiConditionMonitorNotifySafe(mcmHandleSlot: UInt64, wqHandleSlot: UInt64): Unit {
    syncMultiConditionMonitorNotify(syncResolveObjHandle(mcmHandleSlot), syncResolveObjHandle(wqHandleSlot))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMultiConditionMonitorNotifyAllSafe(mcmHandleSlot: UInt64, wqHandleSlot: UInt64): Unit {
    syncMultiConditionMonitorNotifyAll(syncResolveObjHandle(mcmHandleSlot), syncResolveObjHandle(wqHandleSlot))
}
