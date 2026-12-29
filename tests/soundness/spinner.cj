package rt_sync

import rt_asm.asmSetSyncHookTable
import rt_sys.{sysGetTid, sysSchedYield, sysFutexWaitRelNanos, sysFutexWakeAddr}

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
