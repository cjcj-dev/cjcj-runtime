// Wait queues, timeout callbacks and semaphore operations.

package rt_sched

import rt_asm.asmCallFn3
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicFetchAddU32 as memAddU32,
    atomicFetchSubU32 as memSubU32
}

// Waitqueue layout (32B <= 72B caller buffer):
const WQ_OFF_LOCK: UInt64 = 0u64         // UInt32 spinlock
const WQ_OFF_NWAIT: UInt64 = 4u64        // UInt32 atomic
const WQ_OFF_TIMER_NWAIT: UInt64 = 8u64  // UInt32 atomic
const WQ_OFF_HEAD_NEXT: UInt64 = 16u64   // WaitqueueNode*
const WQ_OFF_TAIL: UInt64 = 24u64        // WaitqueueNode*

// WaitqueueNode layout (48B):
const WQN_OFF_PREV: UInt64 = 0u64
const WQN_OFF_NEXT: UInt64 = 8u64
const WQN_OFF_QUEUE: UInt64 = 16u64
const WQN_OFF_CJT: UInt64 = 24u64
const WQN_OFF_TIMEOUT_PTR: UInt64 = 32u64
const WQN_OFF_TIMER: UInt64 = 40u64
const WQN_SIZE: UInt64 = 48u64

// Sema layout (80B <= 88B caller buffer; semaVal @ +72 matches C++ SemaInner!):
const SEMA_OFF_WQ: UInt64 = 0u64
const SEMA_OFF_VAL: UInt64 = 72u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueNew(wq: UInt64): Int32 {
    if (wq == 0u64) { return ERRNO_SCHD_ATTR_INVALID }
    rawMemZero(wq, 32u64)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueDelete(wq: UInt64): Int32 {
    if (wq == 0u64) { return ERRNO_WQ_DOESNT_EXIST }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueGetWaitNum(wq: UInt64): UInt32 {
    if (wq == 0u64) { return 0u32 }
    return memLdU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wqUnlinkNode(wq: UInt64, node: UInt64): Unit {
    let prev = rawReadU64(node + WQN_OFF_PREV)
    let next = rawReadU64(node + WQN_OFF_NEXT)
    if (prev != 0u64) {
        rawWriteU64(prev + WQN_OFF_NEXT, next)
    } else {
        rawWriteU64(wq + WQ_OFF_HEAD_NEXT, next)
    }
    if (next != 0u64) {
        rawWriteU64(next + WQN_OFF_PREV, prev)
    } else {
        rawWriteU64(wq + WQ_OFF_TAIL, prev)
    }
    rawWriteU64(node + WQN_OFF_PREV, 0u64)
    rawWriteU64(node + WQN_OFF_NEXT, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampWqParkUnlock(wq: UInt64, handle: UInt64): UInt64 {
    let _ = handle
    spinUnlockAddr(wq + WQ_OFF_LOCK)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampWqTimerCb(node: UInt64): UInt64 {
    let wq = rawReadU64(node + WQN_OFF_QUEUE)
    spinLockAddr(wq + WQ_OFF_LOCK)
    let timer = rawReadU64(node + WQN_OFF_TIMER)
    if (timer == 0u64) {
        schedFree(node)
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return 0u64
    }
    wqUnlinkNode(wq, node)
    let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
    let _ = schedLiveTimerRelease(timer)
    rawWriteU64(node + WQN_OFF_TIMER, 0u64)
    let tOutPtr = rawReadU64(node + WQN_OFF_TIMEOUT_PTR)
    if (tOutPtr != 0u64) {
        rawWriteU32(tOutPtr, 1u32)
    }
    let cjt = rawReadU64(node + WQN_OFF_CJT)
    schedFree(node)
    let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
    spinUnlockAddr(wq + WQ_OFF_LOCK)
    let _ = schedLiveCJThreadReady(cjt)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueuePark(wq: UInt64, ns: Int64, cbFn: UInt64, arg: UInt64, toHead: Bool): Int32 {
    if (wq == 0u64) { return ERRNO_WQ_DOESNT_EXIST }
    if (ns <= 0) { return ERRNO_WQ_DURATION_INVALID }
    let curCjt = tlsGetCJThread()
    if (curCjt == 0u64) { return ERRNO_SCHD_CJTHREAD_NULL }
    var localNode: VArray<UInt64, $6> = VArray<UInt64, $6>(repeat: 0u64)
    var isTimeout: UInt32 = 0u32
    let untimed = ns == LLONG_MAX_I64
    var node: UInt64 = 0u64

    spinLockAddr(wq + WQ_OFF_LOCK)
    let prevWait = memAddU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
    if (prevWait == 0xFFFF_FFFFu32) {
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return ERRNO_WQ_MAX_NUM
    }
    if (cbFn != 0u64) {
        if ((asmCallFn3(cbFn, arg, 0u64, 0u64) & 0xFFu64) != 0u64) {
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            spinUnlockAddr(wq + WQ_OFF_LOCK)
            return ERRNO_WQ_CALLBACK_TRUE
        }
    }
    if (untimed) {
        node = UInt64(unsafe { CPointer<UInt8>(inout localNode).toUIntNative() })
    } else {
        node = schedCalloc(WQN_SIZE)
        if (node == 0u64) {
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            spinUnlockAddr(wq + WQ_OFF_LOCK)
            return ERRNO_WQ_MALLOC_FAILED
        }
    }
    rawWriteU64(node + WQN_OFF_QUEUE, wq)
    rawWriteU64(node + WQN_OFF_CJT, curCjt)
    rawWriteU64(node + WQN_OFF_PREV, 0u64)
    rawWriteU64(node + WQN_OFF_NEXT, 0u64)
    rawWriteU64(node + WQN_OFF_TIMER, 0u64)
    rawWriteU64(node + WQN_OFF_TIMEOUT_PTR, 0u64)

    let oldHead = rawReadU64(wq + WQ_OFF_HEAD_NEXT)
    if (oldHead == 0u64) {
        rawWriteU64(wq + WQ_OFF_HEAD_NEXT, node)
        rawWriteU64(wq + WQ_OFF_TAIL, node)
    } else if (toHead) {
        rawWriteU64(node + WQN_OFF_NEXT, oldHead)
        rawWriteU64(oldHead + WQN_OFF_PREV, node)
        rawWriteU64(wq + WQ_OFF_HEAD_NEXT, node)
    } else {
        let oldTail = rawReadU64(wq + WQ_OFF_TAIL)
        rawWriteU64(oldTail + WQN_OFF_NEXT, node)
        rawWriteU64(node + WQN_OFF_PREV, oldTail)
        rawWriteU64(wq + WQ_OFF_TAIL, node)
    }

    let unlockFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampWqParkUnlock
    let unlockAddr = UInt64(CPointer<Unit>(unlockFn).toUIntNative())
    if (untimed) {
        let parkErr = schedLiveCJThreadPark(unlockAddr, 0u32, wq)
        if (parkErr != 0i32) {
            wqUnlinkNode(wq, node)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            spinUnlockAddr(wq + WQ_OFF_LOCK)
            return parkErr
        }
        return 0i32
    }
    let _ = memAddU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
    rawWriteU64(node + WQN_OFF_TIMEOUT_PTR, UInt64(unsafe { CPointer<UInt8>(inout isTimeout).toUIntNative() }))
    let tcbFn: CFunc<(UInt64) -> UInt64> = schedTrampWqTimerCb
    let t = schedLiveTimerNew(UInt64(ns), 0u64, UInt64(CPointer<Unit>(tcbFn).toUIntNative()), node)
    if (t == 0u64) {
        wqUnlinkNode(wq, node)
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
        schedFree(node)
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        // The thread never parked, so nobody woke it. Callers treat every code except a timeout as a wakeup.
        return WAIT_QUEUE_TIMEOUT_ERR
    }
    rawWriteU64(node + WQN_OFF_TIMER, t)
    let parkErr = schedLiveCJThreadPark(unlockAddr, 0u32, wq)
    if (parkErr != 0i32) {
        if (schedLiveTimerTryStop(t) == 0i32) {
            wqUnlinkNode(wq, node)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            let _ = schedLiveTimerRelease(t)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
            schedFree(node)
        } else {
            wqUnlinkNode(wq, node)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            rawWriteU64(node + WQN_OFF_TIMER, 0u64)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
            let _ = schedLiveTimerRelease(t)
        }
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return parkErr
    }
    if (isTimeout != 0u32) {
        return WAIT_QUEUE_TIMEOUT_ERR
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueWakeOne(wq: UInt64, cbFn: UInt64, arg: UInt64): Int32 {
    if (wq == 0u64) { return ERRNO_WQ_DOESNT_EXIST }
    spinLockAddr(wq + WQ_OFF_LOCK)
    if (cbFn != 0u64 && (asmCallFn3(cbFn, arg, 0u64, 0u64) & 0xFFu64) != 0u64) {
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return ERRNO_WQ_CALLBACK_TRUE
    }
    var nd = rawReadU64(wq + WQ_OFF_HEAD_NEXT)
    while (nd != 0u64) {
        let timer = rawReadU64(nd + WQN_OFF_TIMER)
        if (timer != 0u64 && schedLiveTimerTryStop(timer) != 0i32) {
            nd = rawReadU64(nd + WQN_OFF_NEXT)
            continue
        }
        wqUnlinkNode(wq, nd)
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
        let cjt = rawReadU64(nd + WQN_OFF_CJT)
        if (timer != 0u64) {
            let _ = schedLiveTimerRelease(timer)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
            schedFree(nd)
        }
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        let _ = schedLiveCJThreadReady(cjt)
        return 0i32
    }
    spinUnlockAddr(wq + WQ_OFF_LOCK)
    return ERRNO_WQ_IS_EMPTY
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueWakeAll(wq: UInt64, cbFn: UInt64, arg: UInt64): Int32 {
    if (wq == 0u64) { return ERRNO_WQ_DOESNT_EXIST }
    spinLockAddr(wq + WQ_OFF_LOCK)
    if (cbFn != 0u64 && (asmCallFn3(cbFn, arg, 0u64, 0u64) & 0xFFu64) != 0u64) {
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return ERRNO_WQ_CALLBACK_TRUE
    }
    var local = tlsGetSchedule()
    if (local != 0u64 && (Int32(rawReadU32(local + SCH_OFF_TYPE)) != SCHD_TYPE_DEFAULT || tlsGetCJThread() == 0u64)) {
        local = 0u64
    }
    var wakeLocal = false
    if (memLdU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), MEMORY_ORDER_RELAXED) == 0u32) {
        var nd = rawReadU64(wq + WQ_OFF_HEAD_NEXT)
        rawWriteU64(wq + WQ_OFF_HEAD_NEXT, 0u64)
        rawWriteU64(wq + WQ_OFF_TAIL, 0u64)
        memStU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 0u32, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        while (nd != 0u64) {
            let next = rawReadU64(nd + WQN_OFF_NEXT)
            let cjt = rawReadU64(nd + WQN_OFF_CJT)
            if (schedLiveCJThreadReadyForBroadcast(cjt, local)) {
                wakeLocal = true
            }
            nd = next
        }
        if (wakeLocal) {
            let _ = schedLiveProcessorWake(local, 0u64)
        }
        return 0i32
    }
    var nd = rawReadU64(wq + WQ_OFF_HEAD_NEXT)
    while (nd != 0u64) {
        let next = rawReadU64(nd + WQN_OFF_NEXT)
        let timer = rawReadU64(nd + WQN_OFF_TIMER)
        if (timer != 0u64 && schedLiveTimerTryStop(timer) != 0i32) {
            nd = next
            continue
        }
        wqUnlinkNode(wq, nd)
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
        let cjt = rawReadU64(nd + WQN_OFF_CJT)
        if (timer != 0u64) {
            let _ = schedLiveTimerRelease(timer)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
            schedFree(nd)
        }
        if (schedLiveCJThreadReadyForBroadcast(cjt, local)) {
            wakeLocal = true
        }
        nd = next
    }
    spinUnlockAddr(wq + WQ_OFF_LOCK)
    if (wakeLocal) {
        let _ = schedLiveProcessorWake(local, 0u64)
    }
    return 0i32
}

// Sema:
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaNew(sema: UInt64, initVal: UInt32): Int32 {
    if (sema == 0u64) { return ERRNO_SCHD_ATTR_INVALID }
    memStU32(u64ToU32Ptr(sema + SEMA_OFF_VAL), initVal, MEMORY_ORDER_RELEASE)
    return schedLiveWaitqueueNew(sema + SEMA_OFF_WQ)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaTryAcquire(sema: UInt64): Bool {
    if (sema == 0u64) { return false }
    let p = u64ToU32Ptr(sema + SEMA_OFF_VAL)
    while (true) {
        let cur = memLdU32(p, MEMORY_ORDER_ACQUIRE)
        if (cur == 0u32) { return false }
        if (memCasU32(p, cur, cur - 1u32) == cur) { return true }
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSemaTryAcq(sema: UInt64): UInt64 {
    return if (schedLiveSemaTryAcquire(sema)) { 1u64 } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaAcquire(sema: UInt64, toHead: Bool): Int32 {
    if (sema == 0u64) { return ERRNO_SEMA_DOESNT_EXIST }
    if (schedLiveSemaTryAcquire(sema)) { return 0i32 }
    let tryFn: CFunc<(UInt64) -> UInt64> = schedTrampSemaTryAcq
    let tryAddr = UInt64(CPointer<Unit>(tryFn).toUIntNative())
    while (true) {
        let ret = schedLiveWaitqueuePark(sema + SEMA_OFF_WQ, LLONG_MAX_I64, tryAddr, sema, toHead)
        if (ret == ERRNO_WQ_CALLBACK_TRUE) { return 0i32 }
        if (ret != 0i32) { return ret }
        if (schedLiveSemaTryAcquire(sema)) { return 0i32 }
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaRelease(sema: UInt64): Int32 {
    if (sema == 0u64) { return ERRNO_SEMA_DOESNT_EXIST }
    let p = u64ToU32Ptr(sema + SEMA_OFF_VAL)
    while (true) {
        let old = memLdU32(p, MEMORY_ORDER_ACQUIRE)
        if (old == 0xFFFF_FFFFu32) { return ERRNO_SEMA_OVERFLOW }
        if (memCasU32(p, old, old + 1u32) == old) { break }
    }
    if (schedLiveWaitqueueGetWaitNum(sema + SEMA_OFF_WQ) == 0u32) {
        return 0i32
    }
    let ret = schedLiveWaitqueueWakeOne(sema + SEMA_OFF_WQ, 0u64, 0u64)
    if (ret != 0i32 && ret != ERRNO_WQ_IS_EMPTY) { return ret }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaDelete(sema: UInt64): Int32 {
    if (sema == 0u64) { return ERRNO_SEMA_DOESNT_EXIST }
    return schedLiveWaitqueueDelete(sema + SEMA_OFF_WQ)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaGetValue(sema: UInt64, outPtr: UInt64): Int32 {
    if (sema == 0u64) { return ERRNO_SEMA_DOESNT_EXIST }
    if (outPtr == 0u64) { return ERRNO_SEMA_ARG_INVALID }
    let v = Int32(memLdU32(u64ToU32Ptr(sema + SEMA_OFF_VAL), MEMORY_ORDER_ACQUIRE)) -
        Int32(schedLiveWaitqueueGetWaitNum(sema + SEMA_OFF_WQ))
    rawWriteU32(outPtr, UInt32(v))
    return 0i32
}
