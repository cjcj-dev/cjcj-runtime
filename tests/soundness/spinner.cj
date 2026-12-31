package rt_sync

import rt_asm.asmSetSyncHookTable
import rt_mem.{atomicLoadU32, atomicStoreReleaseU32, atomicFetchAddU32, atomicFetchSubU32, MEMORY_ORDER_ACQUIRE}
import rt_sys.{sysGetTid, sysSchedYield, sysFutexWaitRelNanos, sysFutexWakeAddr, osAddrWait32, osAddrWakeAll32, SYS_ETIMEDOUT, KernelTimespec, sysNanosleep}

@FastNative
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, fn: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@FastNative
foreign func pthread_join(id: UInt64, result: CPointer<UInt64>): Int32

var testMutex = 0u64
const PARKED = 48u64
const WOKEN = 56u64

@C
func spinTid(_: UInt64, _: UInt64, _: UInt64): UInt64 { return UInt64(sysGetTid()) }

// Keep both clock samples equal so OS scheduling cannot induce starvation mode.
@C
func spinClock(_: UInt64, _: UInt64, _: UInt64): UInt64 { return 1u64 }

@C
func spinNode(m: UInt64, _: UInt64, _: UInt64): UInt64 { return m }

@C
func spinProbe(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let m = testMutex
    // The first contender exhausts its reservation and parks. For the
    // second, run the owner's unlock exactly after the reservation CAS.
    if (liveLoad64(m + PARKED) == 1u64 && (liveLoad64(m + LM_STATE) & LIVE_SPINNING) != 0u64) {
        liveMutexUnlock(m, 1u64)
    }
    return 1u64
}

@C
func spinPark(m: UInt64, _: UInt64, _: UInt64): UInt64 {
    let queued = liveLoad64(m + LM_STATE) == (LIVE_LOCKED | LIVE_WAITER_UNIT)
    liveStore64(m + PARKED, if (queued) { 1u64 } else { 2u64 })
    while (liveLoad64(m + WOKEN) == 0u64) {
        let _ = sysFutexWaitRelNanos(m + WOKEN, 0u32, 0u64)
    }
    return m
}

@C
func spinWake(m: UInt64, _: UInt64, _: UInt64): UInt64 {
    liveStore64(m + WOKEN, 1u64)
    let _ = sysFutexWakeAddr(m + WOKEN, 1i32)
    return 0u64
}

@C
func spinWaiter(m: UInt64): UInt64 {
    let _ = syncLiveMutexLock(m)
    if (!syncLiveMutexCheckStatus(m) || liveLoad64(m + LM_STATE) != LIVE_LOCKED) { return 1u64 }
    return syncLiveMutexUnlock(m)
}

@C
func spinnerWake(): Int32 {
    var hooks = VArray<UInt64, $7>(repeat: 0u64)
    let table = unsafe { CPointer<CFunc<(UInt64, UInt64, UInt64) -> UInt64>>(inout hooks) }
    unsafe {
        table.write(Int64(HOOK_THREAD_ID), spinTid)
        table.write(Int64(HOOK_CAN_SPIN), spinProbe)
        table.write(Int64(HOOK_MUTEX_WAIT), spinNode)
        table.write(Int64(HOOK_SEM_ACQUIRE), spinPark)
        table.write(Int64(HOOK_SEM_RELEASE), spinWake)
        table.write(Int64(HOOK_MICROS), spinClock)
    }
    asmSetSyncHookTable(UInt64(table.toUIntNative()))
    var storage = VArray<UInt64, $8>(repeat: 0u64)
    let m = UInt64(unsafe { CPointer<UInt64>(inout storage).toUIntNative() })
    testMutex = m
    let _ = syncLiveMutexInit(m)
    liveStore64(m + LM_WAIT_NATIVE, m)
    // Model an initial owner distinct from both real contenders.
    if (!liveMutexLock(m, 1u64, 0u64)) { return 1 }
    var waiter = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout waiter), 0u64, spinWaiter, m) } != 0i32) { return 2 }
    while (liveLoad64(m + PARKED) == 0u64) { sysSchedYield() }
    if (liveLoad64(m + PARKED) != 1u64) { return 3 }
    let _ = syncLiveMutexLock(m)
    if (liveLoad64(m + LM_STATE) != (LIVE_LOCKED | LIVE_WAITER_UNIT) || liveLoad64(m + WOKEN) != 0u64) { return 4 }
    let _ = syncLiveMutexUnlock(m)
    if (liveLoad64(m + WOKEN) != 1u64) { return 5 }
    var result = 1u64
    if (unsafe { pthread_join(waiter, CPointer<UInt64>(inout result)) } != 0i32 || result != 0u64) { return 6 }
    return if (liveLoad64(m + LM_STATE) == 0u64) { 0i32 } else { 7i32 }
}

// Regression test for Wave-2B1 Bug #8: Linux osAddrWait32 with non-zero timeoutNs
// must pass &timespec to futex and return -SYS_ETIMEDOUT instead of blocking forever.
@C
func osAddrWaitTimeout(): Int32 {
    var word: UInt32 = 0u32
    let rc = osAddrWait32(unsafe { CPointer<UInt32>(inout word) }, 0u32, 20_000_000u64)
    return if (rc == -SYS_ETIMEDOUT) { 0i32 } else { 1i32 }
}

// Regression test for Wave-2B1 Bug #20: semAcquire must not livelock when
// semRelease has raised the permit count to >= 2.
@C
func semMultiPermit(): Int32 {
    var node = VArray<UInt64, $8>(repeat: 0u64)
    let addr = UInt64(unsafe { CPointer<UInt64>(inout node).toUIntNative() })
    let tid = UInt64(sysGetTid())
    semRelease(addr)
    semRelease(addr)
    semAcquire(addr, tid)
    semAcquire(addr, tid)
    let rem = atomicLoadU32(syncAddrToU32Ptr(addr + SYNC_NODE_OFF_FUTEX), MEMORY_ORDER_ACQUIRE)
    return if (rem == 0u32) { 0i32 } else { 1i32 }
}

var g_s1Node: UInt64 = 0u64
var g_s1NewStarted: UInt32 = 0u32
var g_s1NewAcquired: UInt32 = 0u32

@C
func sync1NewArrival(_: UInt64): UInt64 {
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_s1NewStarted) }, 1u32)
    semAcquire(g_s1Node, UInt64(sysGetTid()))
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_s1NewAcquired) }, 1u32)
    return 0u64
}

// Regression test for SYNC-1: while a starved waiter is active (SYNC_NODE_OFF_FLAGS > 0),
// a new arrival's semAcquire fast path must NOT steal the STARVING handoff permit.
@C
func syncStarvingHandoffNoSteal(): Int32 {
    var nodeBuf = VArray<UInt64, $8>(repeat: 0u64)
    let node = UInt64(unsafe { CPointer<UInt64>(inout nodeBuf).toUIntNative() })
    g_s1Node = node
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_s1NewStarted) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_s1NewAcquired) }, 0u32)

    // Simulate a starved waiter waiting for a handoff permit that was just posted.
    let starvedPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FLAGS)
    let semPtr = syncAddrToU32Ptr(node + SYNC_NODE_OFF_FUTEX)
    let _ = atomicFetchAddU32(starvedPtr, 1u32)
    semRelease(node)

    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, sync1NewArrival, 0u64) } != 0i32) {
        return 1i32
    }
    while (atomicLoadU32(unsafe { CPointer<UInt32>(inout g_s1NewStarted) }, MEMORY_ORDER_ACQUIRE) == 0u32) {
        sysSchedYield()
    }
    // Give the new arrival ample time to hit semAcquire's fast path and wait loop.
    var ts = KernelTimespec.fromNanos(15_000_000u64)
    var rem = KernelTimespec()
    let _ = unsafe { sysNanosleep(CPointer<KernelTimespec>(inout ts), CPointer<KernelTimespec>(inout rem)) }

    // The new arrival must NOT have stolen the starved waiter's permit!
    if (atomicLoadU32(unsafe { CPointer<UInt32>(inout g_s1NewAcquired) }, MEMORY_ORDER_ACQUIRE) != 0u32) {
        return 2i32
    }
    if (atomicLoadU32(semPtr, MEMORY_ORDER_ACQUIRE) != 1u32) {
        return 3i32
    }

    // Now the starved waiter claims its handoff permit and clears starvedCount.
    semAcquireImpl(node, UInt64(sysGetTid()), true)
    let _ = atomicFetchSubU32(starvedPtr, 1u32)
    if (atomicLoadU32(semPtr, MEMORY_ORDER_ACQUIRE) != 0u32) {
        return 4i32
    }

    // Post the next permit for the new arrival and verify it wakes cleanly.
    semRelease(node)
    var res = 0u64
    if (unsafe { pthread_join(tid, CPointer<UInt64>(inout res)) } != 0i32) {
        return 5i32
    }
    if (atomicLoadU32(unsafe { CPointer<UInt32>(inout g_s1NewAcquired) }, MEMORY_ORDER_ACQUIRE) != 1u32) {
        return 6i32
    }
    return if (atomicLoadU32(semPtr, MEMORY_ORDER_ACQUIRE) == 0u32) { 0i32 } else { 7i32 }
}

var g_w15LeaveHookCalls: UInt32 = 0u32
var g_w15LeaveInStw: UInt32 = 0u32
var g_w15WorkerParked: UInt32 = 0u32
var g_w15WorkerDone: UInt32 = 0u32

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func w15EnterHook(tid: UInt64, _: UInt64): UInt64 { return tid }

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func w15LeaveHook(_: UInt64, _: UInt64): UInt64 {
    let ctrl = syncSaferegionCtrlPeek()
    if (ctrl != 0u64 && atomicLoadU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE), MEMORY_ORDER_ACQUIRE) != 0u32) {
        atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_w15LeaveInStw) }, 1u32)
    }
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_w15LeaveHookCalls) }, 1u32)
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func w15StwLeaveWorker(_: UInt64): UInt64 {
    let tok = syncEnterSaferegion()
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_w15WorkerParked) }, 1u32)
    // Wait until main thread starts STW pause before attempting to leave.
    let ctrl = syncSaferegionCtrlPeek()
    while (atomicLoadU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE), MEMORY_ORDER_ACQUIRE) == 0u32) {
        sysSchedYield()
    }
    syncLeaveSaferegion(tok)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_w15WorkerDone) }, 1u32)
    return 0u64
}

// Regression test for Wave 15 rt_sync FIND-4, FIND-5, FIND-6, FIND-7.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncWave15FormalFixes(): Int32 {
    // FIND-7: syncLiveMutexInitImpl null check + zeroing stale LM_STATE.
    if (syncLiveMutexInitImpl(0u64) != -1i32) { return 1i32 }
    var mBuf = VArray<UInt64, $8>(repeat: 0u64)
    let m = UInt64(unsafe { CPointer<UInt64>(inout mBuf).toUIntNative() })
    liveStore64(m + LM_STATE, 0xDEAD_BEEFu64)
    if (syncLiveMutexInitImpl(m) != 0i32 || liveLoad64(m + LM_STATE) != 0u64) { return 2i32 }

    // FIND-6: null node in syncLiveMonitorPark / syncLiveMultiMonitorWait must return false cleanly.
    var qBuf = VArray<UInt64, $8>(repeat: 0u64)
    let q = UInt64(unsafe { CPointer<UInt64>(inout qBuf).toUIntNative() })
    if (syncLiveMonitorPark(m, 0u64, 1_000_000) || syncLiveMultiMonitorWait(m, q, 1_000_000)) { return 3i32 }
    if (syncLiveMultiMonitorNotify(m, q) != 0u64 || syncLiveMultiMonitorNotifyAll(m, q) != 0u64) { return 4i32 }

    // FIND-5: duplicate outer syncLeaveSaferegion must not invoke leaveHook twice.
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_w15LeaveHookCalls) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_w15LeaveInStw) }, 0u32)
    if (!syncSetSaferegionHooks(w15EnterHook, w15LeaveHook, 0u64)) { return 5i32 }
    let tok = syncEnterSaferegion()
    syncLeaveSaferegion(tok)
    syncLeaveSaferegion(tok)
    if (atomicLoadU32(unsafe { CPointer<UInt32>(inout g_w15LeaveHookCalls) }, MEMORY_ORDER_ACQUIRE) != 1u32) {
        syncClearSaferegionHooks()
        return 6i32
    }

    // FIND-4: leaveHook must NOT execute while gcPauseActive != 0.
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_w15LeaveHookCalls) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_w15WorkerParked) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_w15WorkerDone) }, 0u32)
    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, w15StwLeaveWorker, 0u64) } != 0i32) {
        syncClearSaferegionHooks()
        return 7i32
    }
    while (atomicLoadU32(unsafe { CPointer<UInt32>(inout g_w15WorkerParked) }, MEMORY_ORDER_ACQUIRE) == 0u32) {
        sysSchedYield()
    }
    let ctrl = syncSaferegionCtrlPeek()
    atomicStoreReleaseU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE), 1u32)
    var ts = KernelTimespec.fromNanos(15_000_000u64)
    var rem = KernelTimespec()
    let _ = unsafe { sysNanosleep(CPointer<KernelTimespec>(inout ts), CPointer<KernelTimespec>(inout rem)) }
    let callsDuringStw = atomicLoadU32(unsafe { CPointer<UInt32>(inout g_w15LeaveHookCalls) }, MEMORY_ORDER_ACQUIRE)
    let inStw = atomicLoadU32(unsafe { CPointer<UInt32>(inout g_w15LeaveInStw) }, MEMORY_ORDER_ACQUIRE)
    atomicStoreReleaseU32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE), 0u32)
    let _ = osAddrWakeAll32(syncAddrToU32Ptr(ctrl + SR_CTRL_OFF_GC_PAUSE))
    var res = 0u64
    let _ = unsafe { pthread_join(tid, CPointer<UInt64>(inout res)) }
    syncClearSaferegionHooks()
    if (callsDuringStw != 0u32 || inStw != 0u32) { return 8i32 }
    if (atomicLoadU32(unsafe { CPointer<UInt32>(inout g_w15LeaveHookCalls) }, MEMORY_ORDER_ACQUIRE) != 1u32) {
        return 9i32
    }
    return 0i32
}
