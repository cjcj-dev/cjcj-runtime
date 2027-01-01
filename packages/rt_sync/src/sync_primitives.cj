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

import rt_asm.cjTrap
import rt_sched.{
    schedCarrierWait, schedOnWorker, schedLiveThreadId, schedLiveTimerSleep,
    schedLiveWaitqueuePark, schedLiveWaitqueueWakeOne, schedLiveWaitqueueWakeAll,
    schedLiveIsActive, WAIT_QUEUE_TIMEOUT_ERR
}
import rt_sys.{
    KernelTimespec,
    osAddrWait32,
    osAddrWaitTimed32,
    osAddrWakeOne32,
    osAddrWakeAll32,
    sysClockMonotonicNanos,
    sysNanosleep,
    sysSchedYield,
    sysWrite,
    SYS_EINTR, SYS_ETIMEDOUT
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
const MUTEX_SPIN_TRIES: UInt32 = 4u32
const MUTEX_SPIN_PAUSES: UInt32 = 30u32
const MUTEX_STARVING_NS: UInt64 = 1_000_000u64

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
    if (schedOnWorker()) { return schedLiveThreadId() }
    return syncCurrentTid()
}

// Consumes 1 permit via CAS `cur > 0 -> cur - 1` so permit counts >= 2 never livelock.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func semTryDec(semPtr: CPointer<UInt32>): Bool {
    var cur = atomicLoadU32(semPtr, MEMORY_ORDER_ACQUIRE)
    while (cur > 0u32) {
        let prev = atomicCasValU32(semPtr, cur, cur - 1u32)
        if (prev == cur) { return true }
        cur = prev
    }
    return false
}

// A waiter that loses a permit to a racing waiter stays safe across retries and EINTR.
// When `SYNC_NODE_OFF_FLAGS` tracks pending starved waiters (> 0), non-starved callers
// (`allowStarved == false`) defer taking permits so a new arrival's fast path cannot
// steal a STARVING handoff permit and clear STARVING (SYNC-1).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func semAcquireImpl(node: UInt64, tid: UInt64, allowStarved: Bool): Unit {
    let semPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
    let starvedPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FLAGS)
    if ((allowStarved || atomicLoadU32(starvedPtr, MEMORY_ORDER_ACQUIRE) == 0u32) && semTryDec(semPtr)) {
        return
    }
    let wPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS)
    if (atomicFetchAddU32(wPtr, 1u32) == !0u32) { cjTrap() }
    // Publish the sleeper before checking the permit. The release side
    // posts the permit before checking sleepers (SeqCst RMW on each side).
    if ((allowStarved || atomicLoadU32(starvedPtr, MEMORY_ORDER_SEQ_CST) == 0u32) &&
        atomicLoadU32(semPtr, MEMORY_ORDER_SEQ_CST) != 0u32 && semTryDec(semPtr)) {
        let _ = atomicFetchSubU32(wPtr, 1u32)
        return
    }
    if (schedOnWorker()) {
        while (true) {
            if ((allowStarved || atomicLoadU32(starvedPtr, MEMORY_ORDER_SEQ_CST) == 0u32) && semTryDec(semPtr)) {
                break
            }
            if (atomicLoadU32(semPtr, MEMORY_ORDER_SEQ_CST) == 0u32) {
                let _ = parkOnSequence(semPtr, 0u32, 0)
            } else {
                wakeSequence(semPtr, true)
                let _ = schedLiveTimerSleep(0)
            }
        }
        let _ = atomicFetchSubU32(wPtr, 1u32)
        return
    }
    let srTok = srEnter(tid)
    if (g_nativeCarriers) { schedCarrierWait(true) }
    while (true) {
        if ((allowStarved || atomicLoadU32(starvedPtr, MEMORY_ORDER_SEQ_CST) == 0u32) && semTryDec(semPtr)) {
            break
        }
        if (atomicLoadU32(semPtr, MEMORY_ORDER_ACQUIRE) == 0u32) {
            let _ = osAddrWait32(semPtr, 0u32, 0u64)
        } else {
            wakeSequence(semPtr, true)
            sysSchedYield()
        }
    }
    let _ = atomicFetchSubU32(wPtr, 1u32)
    if (g_nativeCarriers) { schedCarrierWait(false) }
    syncLeaveSaferegion(srTok)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func semAcquire(node: UInt64, tid: UInt64): Unit {
    semAcquireImpl(node, tid, false)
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
    if (atomicLoadU32(wPtr, MEMORY_ORDER_SEQ_CST) > 0u32) {
        wakeSequence(semPtr, false)
    }
}

// The kernel reads the timespec synchronously. The stack stays fixed
// throughout this NoStackGrow call, including the saferegion transition.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func futexWaitMaybeTimed(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: Int64): Bool {
    if (schedOnWorker()) { return parkOnSequence(uaddr, expected, timeoutNs) }
    if (atomicLoadU32(uaddr, MEMORY_ORDER_SEQ_CST) != expected) { return true }
    let srTok = syncEnterSaferegion()
    if (g_nativeCarriers) { schedCarrierWait(true) }
    var ok = true
    if (timeoutNs <= 0) {
        let _ = osAddrWait32(uaddr, expected, 0u64)
    } else {
        var ts = KernelTimespec.fromNanos(UInt64(timeoutNs))
        let rc = unsafe { osAddrWaitTimed32(uaddr, expected, CPointer<KernelTimespec>(inout ts)) }
        ok = rc != -SYS_ETIMEDOUT
    }
    if (g_nativeCarriers) { schedCarrierWait(false) }
    syncLeaveSaferegion(srTok)
    return ok
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncMonotonicNanos(): UInt64 {
    var ts = KernelTimespec()
    return unsafe { sysClockMonotonicNanos(CPointer<KernelTimespec>(inout ts)) }
}

// Even a voluntary yield can deschedule this carrier through a GC pause.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncSleepNanos(nanos: Int64): Unit {
    syncSleepNanosUnsigned(if (nanos <= 0) { 0u64 } else { UInt64(nanos) })
}

// The thread was not suspended, so the requested sleep did not happen.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncReportSleepFailure(): Unit {
    // "sleep failed because the timer could not be created\n"
    var msg: VArray<UInt8, $52> = [
        115, 108, 101, 101, 112, 32, 102, 97, 105, 108, 101, 100, 32, 98, 101, 99, 97, 117,
        115, 101, 32, 116, 104, 101, 32, 116, 105, 109, 101, 114, 32, 99, 111, 117, 108, 100,
        32, 110, 111, 116, 32, 98, 101, 32, 99, 114, 101, 97, 116, 101, 100, 10
    ]
    let _ = unsafe { sysWrite(2i32, CPointer<UInt8>(inout msg), 52u64) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func syncSleepNanosUnsigned(nanos: UInt64): Unit {
    if (schedOnWorker()) {
        let clamped = if (nanos > 0x7FFF_FFFF_FFFF_FFFFu64) { 0x7FFF_FFFF_FFFF_FFFFu64 } else { nanos }
        let err = schedLiveTimerSleep(Int64(clamped))
        if (err != 0i32 && nanos != 0u64) { syncReportSleepFailure() }
        return
    }
    let srTok = syncEnterSaferegion()
    if (nanos == 0u64) {
        sysSchedYield()
    } else {
        var req = KernelTimespec.fromNanos(nanos)
        var rem = KernelTimespec()
        if (g_nativeCarriers) { schedCarrierWait(true) }
        while (true) {
            let r = unsafe { sysNanosleep(CPointer<KernelTimespec>(inout req), CPointer<KernelTimespec>(inout rem)) }
            if (r.isOk() || r.errno() != SYS_EINTR) { break }
            req = rem
        }
        if (g_nativeCarriers) { schedCarrierWait(false) }
    }
    syncLeaveSaferegion(srTok)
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

// The off-heap wait node identifies a mutex even after the collector moves it.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func mutexLockdepId(mutexAddr: UInt64): UInt64 {
    return syncGetOrAllocNode(mutexAddr + CJ_MUTEX_OFF_WAIT_NATIVE)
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
        if (syncLockdepEnabled()) { syncLockdepAfterAcquire(tid, mutexLockdepId(mutexAddr), mutexAddr) }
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
        if (syncLockdepEnabled()) { syncLockdepCheckAndAcquire(tid, mutexLockdepId(mutexAddr), mutexAddr) }
        return
    }
    syncMutexLockSlowCount(mutexAddr, count, tid)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncMutexLockSlowCount(mutexAddr: UInt64, count: UInt64, tid: UInt64): Unit {
    mutexLockContended(mutexAddr, count, tid, 0u64, 0u64)
}

// The same protocol serves stable native addresses and moving-GC handles.
// Only the designated spinner (or the waiter chosen by unlock) clears SPINNING.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func mutexLockContended(initial: UInt64, count: UInt64, tid: UInt64, handleSlot: UInt64, ownerFieldOffset: UInt64): Unit {
    if (syncLockdepEnabled()) { syncLockdepBeforeLock(tid, mutexLockdepId(initial), initial) }
    var mutex = initial
    var tries = 0u32
    var spinner = false
    var starved = false
    var firstWait = 0u64
    while (true) {
        let state = syncAddrToU64Ptr(mutex + CJ_MUTEX_OFF_STATE)
        let cur = atomicLoadAcquireU64(state)
        let locked = (cur & MUTEX_STATE_LOCKED) != 0u64
        let starving = (cur & MUTEX_STATE_STARVING) != 0u64
        if (locked && !starving && tries < MUTEX_SPIN_TRIES) {
            // A native carrier has no scheduler processor to query. Give
            // short holds one round, then skip the rest for a parked owner.
            if (tries == 1u32) {
                let owner = atomicLoadAcquireU64(syncAddrToU64Ptr(mutex + CJ_MUTEX_OFF_OWNER))
                if (owner != SYNC_INVALID_THREAD_ID && syncIsThreadInSaferegion(owner)) {
                    tries = MUTEX_SPIN_TRIES
                    continue
                }
            }
            if (!spinner && cur >= MUTEX_STATE_WAITER_UNIT && (cur & MUTEX_STATE_SPINNING) == 0u64) {
                spinner = atomicCasBoolU64(state, cur, cur | MUTEX_STATE_SPINNING)
            }
            var pauses = 0u32
            while (pauses < MUTEX_SPIN_PAUSES) {
                cpuPause()
                pauses = pauses + 1u32
            }
            tries = tries + 1u32
            continue
        }

        var next = cur
        if (spinner) { next = next & (!MUTEX_STATE_SPINNING) }
        if (!locked && !starving) {
            if (!atomicCasBoolU64(state, cur, next | MUTEX_STATE_LOCKED)) { continue }
            break
        }

        // An unlocker can post immediately after this CAS. Publish the
        // off-heap semaphore before publishing the waiter count.
        let node = syncGetOrAllocNode(mutex + CJ_MUTEX_OFF_WAIT_NATIVE)
        if (node == 0u64) {
            syncSleepNanos(0)
            if (handleSlot != 0u64) {
                mutex = resolveMutexTarget(handleSlot, ownerFieldOffset)
                if (mutex == 0u64) { return }
            }
            continue
        }
        if (next > !0u64 - MUTEX_STATE_WAITER_UNIT) { cjTrap() }
        next = next + MUTEX_STATE_WAITER_UNIT
        if (starved && locked) { next = next | MUTEX_STATE_STARVING }
        let busy = syncAddrToU32Ptr(node + SYNC_NODE_OFF_BUSY)
        let starvedPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FLAGS)
        if (atomicFetchAddU32(busy, 1u32) == !0u32) { cjTrap() }
        if (starved && atomicFetchAddU32(starvedPtr, 1u32) == !0u32) { cjTrap() }
        if (!atomicCasBoolU64(state, cur, next)) {
            if (starved) { let _ = atomicFetchSubU32(starvedPtr, 1u32) }
            let _ = atomicFetchSubU32(busy, 1u32)
            continue
        }

        if (firstWait == 0u64) { firstWait = syncMonotonicNanos() }
        semAcquireImpl(node, tid, starved)
        if (starved) { let _ = atomicFetchSubU32(starvedPtr, 1u32) }
        if (handleSlot != 0u64) { mutex = resolveMutexTarget(handleSlot, ownerFieldOffset) }
        let _ = atomicFetchSubU32(busy, 1u32)
        if (mutex == 0u64) { return }
        starved = starved || syncMonotonicNanos() - firstWait > MUTEX_STARVING_NS
        let resumed = syncAddrToU64Ptr(mutex + CJ_MUTEX_OFF_STATE)
        let woken = atomicLoadAcquireU64(resumed)
        if ((woken & MUTEX_STATE_STARVING) == 0u64) {
            // Normal unlock already removed this waiter and reserved SPINNING.
            spinner = true
            tries = 0u32
            continue
        }
        // Direct handoff. STARVING excludes barging even with LOCKED clear.
        // Concurrent arrivals can only add waiters, so preserve them with RMW.
        var decrement = MUTEX_STATE_WAITER_UNIT - MUTEX_STATE_LOCKED
        if (!starved || woken < 2u64 * MUTEX_STATE_WAITER_UNIT) {
            decrement = decrement + MUTEX_STATE_STARVING
        }
        let _ = atomicFetchSubU64(resumed, decrement)
        break
    }
    rawWriteU64(mutex + CJ_MUTEX_OFF_OWN_COUNT, count)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mutex + CJ_MUTEX_OFF_OWNER), tid)
    if (syncLockdepEnabled()) { syncLockdepAfterAcquire(tid, mutexLockdepId(mutex), mutex) }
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
    // The compiler already tried 0 -> LOCKED. Check recursion without
    // another unconditional CAS on a contended cache line.
    let tid = currentTidU64()
    if (atomicLoadAcquireU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER)) == tid) {
        rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT) + 1u64)
        return
    }
    syncMutexLockSlowCount(mutexAddr, 1u64, tid)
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
    if (syncLockdepEnabled()) { syncLockdepOnRelease(currentTidU64(), atomicLoadAcquireU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_WAIT_NATIVE))) }
    rawWriteU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT, 0u64)
    atomicStoreReleaseU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_OWNER), SYNC_INVALID_THREAD_ID)
    let statePtr = syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_STATE)
    var rem = atomicFetchSubU64(statePtr, MUTEX_STATE_LOCKED) - MUTEX_STATE_LOCKED
    if (rem < MUTEX_STATE_WAITER_UNIT) { return }
    if ((rem & MUTEX_STATE_STARVING) == 0u64) {
        // Only the successful CAS reserves a wake. A new owner, a spinner
        // or another unlocker may have taken responsibility in the meantime.
        while (true) {
            if (rem < MUTEX_STATE_WAITER_UNIT ||
                (rem & (MUTEX_STATE_LOCKED | MUTEX_STATE_SPINNING | MUTEX_STATE_STARVING)) != 0u64) {
                return
            }
            let next = (rem - MUTEX_STATE_WAITER_UNIT) | MUTEX_STATE_SPINNING
            if (atomicCasBoolU64(statePtr, rem, next)) { break }
            rem = atomicLoadAcquireU64(statePtr)
        }
    }
    semRelease(atomicLoadAcquireU64(syncAddrToU64Ptr(mutexAddr + CJ_MUTEX_OFF_WAIT_NATIVE)))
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
func futureDeadline(timeoutNs: Int64): UInt64 {
    if (timeoutNs <= 0) { return !0u64 }
    let now = syncMonotonicNanos()
    let req = UInt64(timeoutNs)
    return if (req >= !0u64 - now) { !0u64 } else { now + req }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncFutureWait(futureAddr: UInt64, timeoutNs: Int64): Unit {
    if (futureAddr == 0u64 || syncFutureIsComplete(futureAddr)) {
        return
    }
    let deadline = futureDeadline(timeoutNs)
    var node = syncGetOrAllocNode(futureAddr + CJ_FUTURE_OFF_WAIT_NATIVE)
    while (node == 0u64) {
        // Out of memory: poll, because the caller reads the result as soon as this returns.
        if (syncMonotonicNanos() >= deadline) { return }
        syncSleepNanos(0)
        if (syncFutureIsComplete(futureAddr)) { return }
        node = syncGetOrAllocNode(futureAddr + CJ_FUTURE_OFF_WAIT_NATIVE)
    }
    // Dekker StoreLoad protocol: SeqCst store + fence on WQ_INIT before re-checking COMPLETE
    // pairs with SeqCst store + fence on COMPLETE before reading WQ_INIT in `syncFutureNotifyAll`.
    atomicStoreU32(syncAddrToU32Ptr(futureAddr + CJ_FUTURE_OFF_WQ_INIT), 1u32, MEMORY_ORDER_SEQ_CST)
    atomicFenceSeqCst()
    let seqPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS)
    let busyPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_BUSY)
    if (atomicFetchAddU32(busyPtr, 1u32) == !0u32) { cjTrap() }
    while (!syncFutureIsComplete(futureAddr)) {
        let seq = atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE)
        if (syncFutureIsComplete(futureAddr)) {
            break
        }
        var rem = timeoutNs
        if (timeoutNs > 0) {
            let now = syncMonotonicNanos()
            if (now >= deadline) { break }
            let remU64 = deadline - now
            rem = if (remU64 > 0x7FFF_FFFF_FFFF_FFFFu64) { 0x7FFF_FFFF_FFFF_FFFFi64 } else { Int64(remU64) }
        }
        if (atomicFetchAddU32(wPtr, 1u32) == !0u32) { cjTrap() }
        let ok = futexWaitMaybeTimed(seqPtr, seq, rem)
        let _ = atomicFetchSubU32(wPtr, 1u32)
        if (!ok && timeoutNs > 0 && syncMonotonicNanos() >= deadline) {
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
        // Publish the new generation before checking sleepers. A late
        // waiter checks it after registering and never sleeps on the old one.
        let _ = atomicFetchAddU32(seqPtr, 1u32)
        if (atomicLoadU32(syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS), MEMORY_ORDER_SEQ_CST) != 0u32) {
            wakeSequence(seqPtr, true)
        }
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

// How long a monitor wait gives up the mutex for when it has no node to sleep on.
const COND_NO_NODE_NANOS: Int64 = 1_000_000

// A monitor wait without a wait node: nobody can notify it, so it must not sleep for long.
// Returning with the mutex still held would let a caller that loops on its condition
// starve every thread that could change that condition.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func condNoNodeNanos(timeoutNs: Int64): Int64 {
    return if (timeoutNs < COND_NO_NODE_NANOS) { timeoutNs } else { COND_NO_NODE_NANOS }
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
    if (mutexAddr == 0u64 || timeoutNs <= 0) {
        return false
    }
    let savedCount = rawReadU64(mutexAddr + CJ_MUTEX_OFF_OWN_COUNT)
    if (savedCount == 0u64) {
        return false
    }
    if (waitNode == 0u64) {
        let nanos = condNoNodeNanos(timeoutNs)
        syncMutexUnlockCount(mutexAddr, savedCount)
        syncSleepNanos(nanos)
        syncMutexLockCount(mutexAddr, savedCount)
        // A spurious wakeup, unless the whole timeout has passed.
        return nanos < timeoutNs
    }
    let seqPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_WAITERS)
    let busyPtr = syncAddrToU32Ptr(waitNode + SYNC_NODE_OFF_BUSY)
    if (atomicFetchAddU32(busyPtr, 1u32) == !0u32) { cjTrap() }
    let seqBefore = atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE)
    if (atomicFetchAddU32(wPtr, 1u32) == !0u32) { cjTrap() }

    // Release mutex completely before parking
    syncMutexUnlockCount(mutexAddr, savedCount)

    let start = syncMonotonicNanos()
    let req = UInt64(timeoutNs)
    let deadline = if (req >= !0u64 - start) { !0u64 } else { start + req }
    var woken = false
    while (true) {
        if (atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE) != seqBefore) {
            woken = true
            break
        }
        let now = syncMonotonicNanos()
        if (now >= deadline) {
            break
        }
        let remU64 = deadline - now
        let rem = if (remU64 > 0x7FFF_FFFF_FFFF_FFFFu64) { 0x7FFF_FFFF_FFFF_FFFFi64 } else { Int64(remU64) }
        let ok = futexWaitMaybeTimed(seqPtr, seqBefore, rem)
        if (atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE) != seqBefore) {
            woken = true
            break
        }
        if (!ok && syncMonotonicNanos() >= deadline) {
            break
        }
    }
    let _ = atomicFetchSubU32(wPtr, 1u32)

    // Re-acquire mutex with original reentrant depth before returning
    syncMutexLockCount(mutexAddr, savedCount)
    let _ = atomicFetchSubU32(busyPtr, 1u32)
    return woken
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
            wakeSequence(seqPtr, true)
        } else {
            wakeSequence(seqPtr, false)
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

// Resolve once while running and again after each park in mutexLockContended.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func mutexLockSlowResolved(handleSlot: UInt64, ownerFieldOffset: UInt64, count: UInt64, tid: UInt64): Unit {
    if (handleSlot == 0u64 || count == 0u64) { return }
    let mutex = resolveMutexTarget(handleSlot, ownerFieldOffset)
    if (mutex == 0u64) { return }
    if (atomicLoadAcquireU64(syncAddrToU64Ptr(mutex + CJ_MUTEX_OFF_OWNER)) == tid) {
        rawWriteU64(mutex + CJ_MUTEX_OFF_OWN_COUNT, rawReadU64(mutex + CJ_MUTEX_OFF_OWN_COUNT) + count)
        return
    }
    mutexLockContended(mutex, count, tid, handleSlot, ownerFieldOffset)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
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
        if (syncLockdepEnabled()) { syncLockdepCheckAndAcquire(tid, mutexLockdepId(mutexAddr), mutexAddr) }
        return
    }
    mutexLockContended(mutexAddr, count, tid, handleSlot, ownerFieldOffset)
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
    let deadline = futureDeadline(timeoutNs)
    var node = syncGetOrAllocNode(futureAddr + CJ_FUTURE_OFF_WAIT_NATIVE)
    while (node == 0u64) {
        if (syncMonotonicNanos() >= deadline) { return }
        syncSleepNanos(0)
        futureAddr = syncResolveObjHandle(futureHandleSlot)
        if (futureAddr == 0u64 || syncFutureIsComplete(futureAddr)) { return }
        node = syncGetOrAllocNode(futureAddr + CJ_FUTURE_OFF_WAIT_NATIVE)
    }
    atomicStoreU32(syncAddrToU32Ptr(futureAddr + CJ_FUTURE_OFF_WQ_INIT), 1u32, MEMORY_ORDER_SEQ_CST)
    atomicFenceSeqCst()
    let seqPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
    let wPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS)
    let busyPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_BUSY)
    if (atomicFetchAddU32(busyPtr, 1u32) == !0u32) { cjTrap() }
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
            if (now >= deadline) { break }
            let remU64 = deadline - now
            rem = if (remU64 > 0x7FFF_FFFF_FFFF_FFFFu64) { 0x7FFF_FFFF_FFFF_FFFFi64 } else { Int64(remU64) }
        }
        if (atomicFetchAddU32(wPtr, 1u32) == !0u32) { cjTrap() }
        // Only off-heap `seqPtr` / scratch timespec are touched while in saferegion.
        let ok = futexWaitMaybeTimed(seqPtr, seq, rem)
        let _ = atomicFetchSubU32(wPtr, 1u32)
        if (!ok && timeoutNs > 0 && syncMonotonicNanos() >= deadline) {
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
    if (atomicFetchAddU32(busyPtr, 1u32) == !0u32) { cjTrap() }
    let seqBefore = atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE)
    if (atomicFetchAddU32(wPtr, 1u32) == !0u32) { cjTrap() }

    // Fully release mutex BEFORE entering saferegion.
    syncMutexUnlockCount(mutexAddrBefore, savedCount)

    // Park strictly on off-heap `waitNode` inside saferegion, looping against
    // a monotonic deadline so EINTR never surfaces as a spurious timeout.
    let start = syncMonotonicNanos()
    let req = UInt64(timeoutNs)
    let deadline = if (req >= !0u64 - start) { !0u64 } else { start + req }
    var woken = false
    while (true) {
        if (atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE) != seqBefore) {
            woken = true
            break
        }
        let now = syncMonotonicNanos()
        if (now >= deadline) {
            break
        }
        let remU64 = deadline - now
        let rem = if (remU64 > 0x7FFF_FFFF_FFFF_FFFFu64) { 0x7FFF_FFFF_FFFF_FFFFi64 } else { Int64(remU64) }
        let ok = futexWaitMaybeTimed(seqPtr, seqBefore, rem)
        if (atomicLoadU32(seqPtr, MEMORY_ORDER_ACQUIRE) != seqBefore) {
            woken = true
            break
        }
        if (!ok && syncMonotonicNanos() >= deadline) {
            break
        }
    }
    let _ = atomicFetchSubU32(wPtr, 1u32)

    // Re-acquire mutex via live handle resolution (safe across multiple relocations!).
    mutexLockCountResolved(ownerHandleSlot, ownerFieldOffset, savedCount)
    let _ = atomicFetchSubU32(busyPtr, 1u32)
    return woken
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

// The unused timespec area in a standalone node holds a 32-byte scheduler
// queue. Recheck the generation under its lock to close notify-before-park.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sequenceChanged(args: UInt64): UInt64 {
    let value = atomicLoadU32(syncAddrToU32Ptr(rawReadU64(args)), MEMORY_ORDER_SEQ_CST)
    return if (value == UInt32(rawReadU64(args + 8u64))) { 0u64 } else { 1u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func parkOnSequence(word: CPointer<UInt32>, expected: UInt32, ns: Int64): Bool {
    let node = UInt64(word.toUIntNative())
    var args: VArray<UInt64, $2> = [node, UInt64(expected)]
    let ptr = UInt64(unsafe { CPointer<UInt64>(inout args).toUIntNative() })
    let check: CFunc<(UInt64) -> UInt64> = sequenceChanged
    let timeout = if (ns <= 0) { 0x7fff_ffff_ffff_ffffi64 } else { ns }
    return schedLiveWaitqueuePark(node + SYNC_NODE_OFF_TS, timeout,
        UInt64(CPointer<Unit>(check).toUIntNative()), ptr, false) != WAIT_QUEUE_TIMEOUT_ERR
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeSequence(word: CPointer<UInt32>, all: Bool): Unit {
    if (schedLiveIsActive()) {
        let queue = UInt64(word.toUIntNative()) + SYNC_NODE_OFF_TS
        if (all) {
            let _ = schedLiveWaitqueueWakeAll(queue, 0u64, 0u64)
        } else if (schedLiveWaitqueueWakeOne(queue, 0u64, 0u64) == 0i32) {
            return
        }
    }
    if (all) { let _ = osAddrWakeAll32(word) }
    else { let _ = osAddrWakeOne32(word) }
}
