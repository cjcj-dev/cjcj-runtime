package rt_api

import rt_mem.{atomicLoadAcquireU32, rawReadU64, rawWriteU64}
import rt_sched.{schedLiveWaitqueueGetWaitNum, schedOnWorker}
import rt_sync.{CJ_FUTURE_MIN_BYTES, CJ_FUTURE_OFF_WAIT_NATIVE, SYNC_NODE_OFF_TS, SYNC_NODE_OFF_WAITERS,
    syncAddrToU32Ptr, syncFutureInit, syncFutureIsComplete, syncFutureNotifyAll, syncFutureWait,
    syncFutureWaitSafe, syncGetOrAllocNode, syncNodeBusyCount, syncNodeFree}
import rt_sys.{FUTEX_REQUEUE_PRIVATE, SYS_NR_FUTEX, sysSchedYield, sysSyscall6, vmemCommitAnon, vmemRelease}

// Each pair shares one future. Neither wait may time out and mistake COMPLETE for a wake.
@C
func awaitFuture(slot: UInt64): UInt64 {
    let future = rawReadU64(slot)
    if (slot == future + CJ_FUTURE_MIN_BYTES) {
        syncFutureWait(future, 0)
    } else {
        syncFutureWaitSafe(slot, 0)
    }
    return if (syncFutureIsComplete(future)) { future } else { 0u64 }
}

@C
func nativeFutureWaiter(slot: UInt64): UInt64 {
    if (unsafe { rtAttachForeign() } != 1u64 || schedOnWorker()) { return 0u64 }
    let result = unsafe { awaitFuture(slot) }
    return if (unsafe { rtDetachForeign() } == 1u64) { result } else { 0u64 }
}

// Registration precedes the actual futex wait. Move sleepers without waking any,
// then put them back on the generation word before the single broadcast.
func moveSleepers(from: UInt64, to: UInt64): Int64 {
    return sysSyscall6(SYS_NR_FUTEX, Int64(from), Int64(FUTEX_REQUEUE_PRIVATE), 0, 2, Int64(to), 0).raw
}

func checkFutureBroadcast(native: Bool, managed: Bool, active: Bool): Int32 {
    rtSetApiProcNum(1u32)
    if (!rtApiInit() || (active && rtEnsureEmbedderSchedule() == 0u64)) { return 1 }
    let future = vmemCommitAnon(4096u64)
    if (future == 0u64) { return 2 }
    syncFutureInit(future)
    let node = syncGetOrAllocNode(future + CJ_FUTURE_OFF_WAIT_NATIVE)
    if (node == 0u64) { return 3 }
    let queue = node + SYNC_NODE_OFF_TS
    let slots = future + CJ_FUTURE_MIN_BYTES
    let scratch = slots + 16u64
    var threads = VArray<UInt64, $2>(repeat: 0u64)
    var tasks = VArray<UInt64, $2>(repeat: 0u64)
    let fn: CFunc<(UInt64) -> UInt64> = awaitFuture
    var i = 0i64
    while (i < 2) {
        let slot = slots + UInt64(i) * 8u64
        rawWriteU64(slot, future)
        if (managed) {
            tasks[i] = rtApiRunTaskPure(UInt64(CPointer<Unit>(fn).toUIntNative()), slot, 0u64, false)
            if (tasks[i] == 0u64) { return 4 }
        }
        if (native && unsafe { pthread_create(CPointer<UInt64>(inout threads) + i, 0u64, nativeFutureWaiter, slot) } != 0) {
            return 5
        }
        i++
    }
    if (managed) {
        while (schedLiveWaitqueueGetWaitNum(queue) != 2u32) { sysSchedYield() }
    }
    if (native) {
        var parked = 0i64
        while (parked < 2) {
            let moved = moveSleepers(node, scratch)
            if (moved < 0) { return 6 }
            parked += moved
            if (parked < 2) { sysSchedYield() }
        }
        if (moveSleepers(scratch, node) != 2) { return 7 }
    }
    syncFutureNotifyAll(future)
    if (moveSleepers(node, scratch) != 0) { return 8 }
    if (schedLiveWaitqueueGetWaitNum(queue) != 0u32) { return 9 }
    i = 0
    while (i < 2) {
        if (native && (unsafe { pthread_join(threads[i], scratch) } != 0 || rawReadU64(scratch) != future)) { return 10 }
        if (managed) {
            if (rtApiLiveGetTaskRet(tasks[i], scratch) != RT_E_OK || rawReadU64(scratch) != future) { return 11 }
            let _ = rtApiLiveReleaseHandle(tasks[i])
        }
        i++
    }
    if (syncNodeBusyCount(node) != 0u32 || atomicLoadAcquireU32(syncAddrToU32Ptr(node + SYNC_NODE_OFF_WAITERS)) != 0u32) {
        return 12
    }
    syncNodeFree(node)
    let _ = vmemRelease(future, 4096u64)
    return if (rtApiShutdown()) { 0 } else { 13 }
}

@C
func futureBroadcastNative(): Int32 { checkFutureBroadcast(true, false, false) }
@C
func futureBroadcastNativeActive(): Int32 { checkFutureBroadcast(true, false, true) }
@C
func futureBroadcastManaged(): Int32 { checkFutureBroadcast(false, true, true) }
@C
func futureBroadcastMixed(): Int32 { checkFutureBroadcast(true, true, true) }
