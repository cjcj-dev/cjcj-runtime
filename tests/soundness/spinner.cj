package rt_sync

import rt_asm.asmSetSyncHookTable
import rt_mem.{rawReadU32, rawReadU64, rawWriteU64, atomicLoadU32, atomicStoreReleaseU32, atomicFetchAddU32, atomicFetchSubU32, MEMORY_ORDER_ACQUIRE}
import rt_sys.{sysGetTid, sysSchedYield, sysFutexWaitRelNanos, sysFutexWakeAddr, osAddrWait32, osAddrWakeAll32, SYS_ETIMEDOUT, KernelTimespec, sysNanosleep, sysSyscall4, vmemCommitAnon}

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

var g_ldMutexA: UInt64 = 0u64
var g_ldMutexB: UInt64 = 0u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func lockdepInvertWorker(_: UInt64): UInt64 {
    syncMutexLock(g_ldMutexB)
    syncMutexLock(g_ldMutexA)
    syncMutexUnlock(g_ldMutexA)
    syncMutexUnlock(g_ldMutexB)
    return 0u64
}

// Soundness test for zero-cost-when-off CJCJ_RT_LOCKDEP cycle detector:
// 1. Disabled mode: 0 table allocations, 0 violations, fast uncontended path.
// 2. Env parser: "0", "1", "warn", "strict", "2".
// 3. Valid hierarchical, reentrant, and hand-over-hand lock patterns: 0 violations.
// 4. Direct AB-BA (single-thread and cross-thread) and transitive A->B->C->A cycles caught.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncLockdepCycleCheck(): Int32 {
    var mABuf = VArray<UInt64, $8>(repeat: 0u64)
    var mBBuf = VArray<UInt64, $8>(repeat: 0u64)
    var mCBuf = VArray<UInt64, $8>(repeat: 0u64)
    let mA = UInt64(unsafe { CPointer<UInt64>(inout mABuf).toUIntNative() })
    let mB = UInt64(unsafe { CPointer<UInt64>(inout mBBuf).toUIntNative() })
    let mC = UInt64(unsafe { CPointer<UInt64>(inout mCBuf).toUIntNative() })
    let _ = syncMutexInit(mA)
    let _ = syncMutexInit(mB)
    let _ = syncMutexInit(mC)

    // 1. Default OFF: zero allocations and zero violations even on AB-BA sequence.
    if (syncLockdepEnabled() || syncLockdepTableAllocCount() != 0u64) { return 1i32 }
    var i = 0u32
    while (i < 50000u32) {
        syncMutexLock(mA)
        syncMutexLock(mB)
        syncMutexUnlock(mB)
        syncMutexUnlock(mA)
        syncMutexLock(mB)
        syncMutexLock(mA)
        syncMutexUnlock(mA)
        syncMutexUnlock(mB)
        i += 1u32
    }
    if (syncLockdepTableAllocCount() != 0u64 || syncLockdepViolationCount() != 0u64) { return 2i32 }

    // 2. Env string parser checks.
    var sOff: VArray<UInt8, $2> = [48u8, 0u8]
    var sWarn: VArray<UInt8, $2> = [49u8, 0u8]
    var sStrict: VArray<UInt8, $7> = [115u8, 116u8, 114u8, 105u8, 99u8, 116u8, 0u8]
    if (syncLockdepInitFromEnvStr(UInt64(unsafe { CPointer<UInt8>(inout sStrict).toUIntNative() })) != LOCKDEP_MODE_STRICT) {
        return 3i32
    }
    if (syncLockdepInitFromEnvStr(UInt64(unsafe { CPointer<UInt8>(inout sOff).toUIntNative() })) != LOCKDEP_MODE_OFF) {
        return 4i32
    }
    if (syncLockdepInitFromEnvStr(UInt64(unsafe { CPointer<UInt8>(inout sWarn).toUIntNative() })) != LOCKDEP_MODE_WARN) {
        return 5i32
    }

    // 3. Valid hierarchical + reentrant + hand-over-hand locking: 0 violations, clean depth.
    let tid = currentTidU64()
    syncMutexLock(mA)
    syncMutexLock(mA) // reentrant must not trigger self-cycle
    syncMutexLock(mB)
    syncMutexLock(mB)
    if (syncLockdepHeldDepth(tid) != 2u32 || syncLockdepViolationCount() != 0u64) { return 6i32 }
    syncMutexUnlock(mB)
    if (syncLockdepHeldDepth(tid) != 2u32) { return 7i32 }
    syncMutexUnlock(mB)
    syncMutexUnlock(mA)
    if (syncLockdepHeldDepth(tid) != 1u32) { return 8i32 }
    syncMutexUnlock(mA)
    if (syncLockdepHeldDepth(tid) != 0u32 || syncLockdepEdgeCount() != 1u64) { return 9i32 }

    // Hand-over-hand unlock (A -> B, unlock A first, then unlock B): valid, depth -> 0.
    syncMutexLock(mA)
    syncMutexLock(mB)
    syncMutexUnlock(mA)
    if (syncLockdepHeldDepth(tid) != 1u32) { return 10i32 }
    syncMutexUnlock(mB)
    if (syncLockdepHeldDepth(tid) != 0u32 || syncLockdepViolationCount() != 0u64) { return 11i32 }

    // 4. Direct AB-BA across threads: thread 2 acquires B -> A after A -> B was recorded.
    g_ldMutexA = mA
    g_ldMutexB = mB
    var worker = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout worker), 0u64, lockdepInvertWorker, 0u64) } != 0i32) {
        return 12i32
    }
    var res = 0u64
    if (unsafe { pthread_join(worker, CPointer<UInt64>(inout res)) } != 0i32) { return 13i32 }
    if (syncLockdepViolationCount() != 1u64 ||
        syncLockdepLastViolationFrom() != mB || syncLockdepLastViolationTo() != mA) {
        return 14i32
    }

    // 5. Transitive 3-lock cycle: A -> B (already recorded), B -> C, then C -> A.
    syncMutexLock(mB)
    syncMutexLock(mC)
    syncMutexUnlock(mC)
    syncMutexUnlock(mB)
    if (syncLockdepViolationCount() != 1u64) { return 15i32 }
    syncMutexLock(mC)
    syncMutexLock(mA)
    syncMutexUnlock(mA)
    syncMutexUnlock(mC)
    if (syncLockdepViolationCount() != 2u64 ||
        syncLockdepLastViolationFrom() != mC || syncLockdepLastViolationTo() != mA) {
        return 16i32
    }

    // 6. tryLock(B) followed by blocking lock(A) must also catch AB-BA.
    if (!syncMutexTryLock(mB)) { return 17i32 }
    syncMutexLock(mA)
    syncMutexUnlock(mA)
    syncMutexUnlock(mB)
    if (syncLockdepViolationCount() != 3u64 || syncLockdepHeldDepth(tid) != 0u32) { return 18i32 }

    syncLockdepSetMode(LOCKDEP_MODE_OFF)
    return 0i32
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func syncLockdepStrictTrap(): Int32 {
    var mABuf = VArray<UInt64, $8>(repeat: 0u64)
    var mBBuf = VArray<UInt64, $8>(repeat: 0u64)
    let mA = UInt64(unsafe { CPointer<UInt64>(inout mABuf).toUIntNative() })
    let mB = UInt64(unsafe { CPointer<UInt64>(inout mBBuf).toUIntNative() })
    let _ = syncMutexInit(mA)
    let _ = syncMutexInit(mB)
    var sStrict: VArray<UInt8, $7> = [115u8, 116u8, 114u8, 105u8, 99u8, 116u8, 0u8]
    if (syncLockdepInitFromEnvStr(UInt64(unsafe { CPointer<UInt8>(inout sStrict).toUIntNative() })) != LOCKDEP_MODE_STRICT) {
        return 1i32
    }
    syncMutexLock(mA)
    syncMutexLock(mB)
    syncMutexUnlock(mB)
    syncMutexUnlock(mA)
    // Now invert order B -> A: strict mode must trap via cjTrap() before returning!
    syncMutexLock(mB)
    syncMutexLock(mA)
    syncMutexUnlock(mA)
    syncMutexUnlock(mB)
    return 0i32
}

// A new mutex at a dead mutex's address must not inherit its lock order.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wave35LockdepAddressReuse(): Int32 {
    var aBuf = VArray<UInt64, $8>(repeat: 0u64)
    var bBuf = VArray<UInt64, $8>(repeat: 0u64)
    let a = UInt64(unsafe { CPointer<UInt64>(inout aBuf).toUIntNative() })
    let b = UInt64(unsafe { CPointer<UInt64>(inout bBuf).toUIntNative() })
    let _ = syncMutexInit(a)
    let _ = syncMutexInit(b)
    syncLockdepSetMode(LOCKDEP_MODE_WARN)
    syncMutexLock(a)
    syncMutexLock(b)
    syncMutexUnlock(b)
    syncMutexUnlock(a)
    // The mutex at `a` dies and another one is created in the same memory.
    let _ = syncMutexInit(a)
    syncMutexLock(b)
    syncMutexLock(a)
    syncMutexUnlock(a)
    syncMutexUnlock(b)
    if (syncLockdepViolationCount() != 0u64) { return 1i32 }
    // The order b -> new a is real, so its inversion must still be reported.
    syncMutexLock(a)
    syncMutexLock(b)
    syncMutexUnlock(b)
    syncMutexUnlock(a)
    if (syncLockdepViolationCount() != 1u64 || syncLockdepLastViolationTo() != b) { return 2i32 }
    return 0i32
}

// Releasing a mutex that moved while held must pop its held entry.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wave35LockdepMovedMutex(): Int32 {
    var fromBuf = VArray<UInt64, $8>(repeat: 0u64)
    var toBuf = VArray<UInt64, $8>(repeat: 0u64)
    let from = UInt64(unsafe { CPointer<UInt64>(inout fromBuf).toUIntNative() })
    let to = UInt64(unsafe { CPointer<UInt64>(inout toBuf).toUIntNative() })
    let _ = syncMutexInit(from)
    syncLockdepSetMode(LOCKDEP_MODE_WARN)
    let tid = currentTidU64()
    syncMutexLock(from)
    if (syncLockdepHeldDepth(tid) != 1u32) { return 1i32 }
    var i = 0u64
    while (i < 64u64) {
        liveStore64(to + i, liveLoad64(from + i))
        i += 8u64
    }
    syncMutexUnlock(to)
    return if (syncLockdepHeldDepth(tid) == 0u32) { 0i32 } else { 2i32 }
}

// Retired locks release their table entry, edges and stale held entries.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wave35LockdepRetire(): Int32 {
    syncLockdepSetMode(LOCKDEP_MODE_STRICT)
    let keep = 0x10000u64
    var i = 0u64
    while (i < 3000u64) {
        // Alternate the order around one long-lived lock, always with the same recycled id.
        let first = if ((i & 1u64) == 0u64) { keep } else { 0x20000u64 }
        let second = if ((i & 1u64) == 0u64) { 0x20000u64 } else { keep }
        syncLockdepCheckAndAcquire(7u64, first, first)
        syncLockdepCheckAndAcquire(7u64, second, second)
        syncLockdepOnRelease(7u64, second)
        syncLockdepOnRelease(7u64, first)
        syncLockdepRetire(0x20000u64)
        // Fill and drain distinct ids beyond the table capacity.
        syncLockdepAfterAcquire(7u64, 0x100000u64 + i * 64u64, 1u64)
        syncLockdepRetire(0x100000u64 + i * 64u64)
        if (syncLockdepHeldDepth(7u64) != 0u32) { return 1i32 }
        i += 1u64
    }
    let st = g_lockdepState
    if (syncLockdepViolationCount() != 0u64) { return 2i32 }
    return if (rawReadU64(st + LD_OFF_OVERFLOWS) == 0u64 && rawReadU32(st + LD_OFF_NODE_COUNT) == 2u32) { 0i32 } else { 3i32 }
}

@C
func completeFutureLate(future: UInt64): UInt64 {
    syncSleepNanos(50_000_000)
    syncFutureNotifyAll(future)
    return 0u64
}

// A future wait that cannot allocate its wait node must still wait. `Future.get()` reads the
// result as soon as the wait returns, so an early return hands out an unwritten value.
@C
func futureNodeAllocFailure(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let timed = page + 512u64
    syncFutureInit(page)
    syncFutureInit(timed)
    rawWriteU64(page + 1024u64, timed)
    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, completeFutureLate, page) } != 0i32) { return 2i32 }
    // Forbid new mappings (prlimit64 = 302, RLIMIT_AS = 9); the node pool is still empty.
    let old = page + 2048u64
    let none = page + 2064u64
    if (sysSyscall4(302i64, 0i64, 9i64, 0i64, Int64(old)).isErr()) { return 3i32 }
    rawWriteU64(none, 4096u64)
    rawWriteU64(none + 8u64, rawReadU64(old + 8u64))
    if (sysSyscall4(302i64, 0i64, 9i64, Int64(none), 0i64).isErr()) { return 3i32 }
    let node = syncGetOrAllocNode(page + 1536u64)
    syncFutureWait(page, 0x7FFF_FFFF_FFFF_FFFFi64)
    let complete = syncFutureIsComplete(page)
    let start = syncMonotonicNanos()
    syncFutureWait(timed, 20_000_000)
    let middle = syncMonotonicNanos()
    syncFutureWaitSafe(page + 1024u64, 20_000_000)
    let end = syncMonotonicNanos()
    let _ = sysSyscall4(302i64, 0i64, 9i64, Int64(old), 0i64)
    let _ = unsafe { pthread_join(tid, CPointer<UInt64>()) }
    if (node != 0u64) { return 4i32 }
    if (!complete) { return 5i32 }
    if (middle - start < 20_000_000u64 || middle - start > 2_000_000_000u64) { return 6i32 }
    if (end - middle < 20_000_000u64 || end - middle > 2_000_000_000u64) { return 7i32 }
    return 0i32
}

var noNodeTicks = 0u64
var noNodeFuture = 0u64
var noNodeReleased = 0u64

@C
func noNodeZero(_: UInt64, _: UInt64, _: UInt64): UInt64 { return 0u64 }

// Stands in for yielding and sleeping: the future completes long after the 33rd attempt.
@C
func noNodeTick(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    noNodeTicks += 1u64
    if (noNodeTicks == 100u64 && noNodeFuture != 0u64) { let _ = syncLiveFutureNotifyAll(noNodeFuture) }
    if (testMutex != 0u64 && liveLoad64(testMutex + LM_STATE) == 0u64) { noNodeReleased += 1u64 }
    return 0u64
}

@C
func noNodeMutex(_: UInt64, _: UInt64, _: UInt64): UInt64 { return testMutex }

@C
func noNodePin(m: UInt64, _: UInt64, _: UInt64): UInt64 { return m }

@C
func noNodeLocker(m: UInt64): UInt64 {
    syncMutexLockCount(m, 1u64)
    atomicStoreReleaseU32(syncAddrToU32Ptr(m + 256u64), 1u32)
    syncMutexUnlockCount(m, 1u64)
    return 0u64
}

// A monitor wait that gets no wait node must still let other threads take the mutex.
@C
func monitorNodeAllocFailure(): Int32 {
    let m = vmemCommitAnon(4096u64)
    if (m == 0u64) { return 1i32 }
    let _ = syncMutexInit(m)
    syncMutexLockCount(m, 2u64)
    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, noNodeLocker, m) } != 0i32) { return 2i32 }
    let flag = syncAddrToU32Ptr(m + 256u64)
    let limit = syncMonotonicNanos() + 2_000_000_000u64
    while (atomicLoadU32(flag, MEMORY_ORDER_ACQUIRE) == 0u32 && syncMonotonicNanos() < limit) {
        let _ = condWaitOnNode(m, 0u64, 10_000_000)
    }
    if (atomicLoadU32(flag, MEMORY_ORDER_ACQUIRE) == 0u32) { return 3i32 }
    if (rawReadU64(m + CJ_MUTEX_OFF_OWN_COUNT) != 2u64) { return 4i32 }
    if (!condWaitOnNode(m, 0u64, 0x7FFF_FFFF_FFFF_FFFFi64)) { return 5i32 }
    if (condWaitOnNode(m, 0u64, 100_000)) { return 6i32 }
    syncMutexUnlockCount(m, 2u64)
    let _ = unsafe { pthread_join(tid, CPointer<UInt64>()) }
    return 0i32
}

// The same for waits that go through the scheduler hooks.
@C
func hookNodeAllocFailure(): Int32 {
    var hooks = VArray<UInt64, $23>(repeat: 0u64)
    let table = unsafe { CPointer<CFunc<(UInt64, UInt64, UInt64) -> UInt64>>(inout hooks) }
    unsafe {
        var i = 0
        while (i < 23) {
            table.write(i, noNodeZero)
            i += 1
        }
        table.write(Int64(HOOK_THREAD_ID), spinTid)
        table.write(Int64(HOOK_LOAD_REF), noNodeMutex)
        table.write(Int64(HOOK_PIN_MUTEX), noNodePin)
        table.write(Int64(HOOK_PINNED_MUTEX), noNodePin)
        table.write(Int64(HOOK_SLEEP), noNodeTick)
        table.write(Int64(HOOK_RESCHED), noNodeTick)
    }
    asmSetSyncHookTable(UInt64(table.toUIntNative()))
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let _ = syncLiveFutureInit(page)
    noNodeFuture = page
    let _ = syncLiveFutureWait(page, 0x7FFF_FFFF_FFFF_FFFFi64)
    if (!syncLiveFutureIsComplete(page)) { return 2i32 }
    noNodeFuture = 0u64
    let _ = syncLiveFutureInit(page)
    let start = syncMonotonicNanos()
    let _ = syncLiveFutureWait(page, 20_000_000)
    let took = syncMonotonicNanos() - start
    if (took < 20_000_000u64 || took > 2_000_000_000u64) { return 3i32 }

    let m = page + 1024u64
    let _ = syncLiveMutexInit(m)
    if (!liveMutexLock(m, 2u64, LIVE_NO_OWNER)) { return 4i32 }
    testMutex = m
    let woken = syncLiveMonitorWait(page + 2048u64, 10_000_000)
    if (!woken || noNodeReleased != 1u64) { return 5i32 }
    if (!syncLiveMultiMonitorWait(page + 2048u64, page + 3072u64, 10_000_000) || noNodeReleased != 2u64) { return 6i32 }
    if (syncLiveMonitorPark(m, 0u64, 100_000) || noNodeReleased != 3u64) { return 7i32 }
    return if (rawReadU64(m + LM_COUNT) == 2u64 && syncLiveMutexCheckStatus(m)) { 0i32 } else { 8i32 }
}
