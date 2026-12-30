package rt_api

import rt_mem.{atomicLoadAcquireU32, atomicStoreReleaseU32, cpuPause}
import rt_sched.{
    schedLiveCJThreadSetState, CJTHREAD_STATE_IDLE, CJTHREAD_STATE_SYSCALL,
    schedInstallWorkers, schedLiveScheduleAttrInitWithParams, schedLiveScheduleNew,
    schedLiveProcessorWake, schedLiveSetActive, g_schedManagerAbi, SCHD_TYPE_DEFAULT
}
import rt_sys.vmemCommitAnon
import rt_zgc_cycle.zMccReferenceRuntimeRunning

@FastNative
foreign func CJ_MRT_GetCJThreadState(handle: UInt64): Int64

@C
func threadStateAbi(): Int32 {
    let thread = vmemCommitAnon(4096u64)
    if (thread == 0u64) { return 1 }
    if (unsafe { CJ_MRT_GetCJThreadState(0u64) } != -1i64) { return 2 }
    let _ = schedLiveCJThreadSetState(thread, Int32(CJTHREAD_STATE_IDLE))
    if (unsafe { CJ_MRT_GetCJThreadState(thread) } != -1i64) { return 3 }
    let _ = schedLiveCJThreadSetState(thread, Int32(CJTHREAD_STATE_SYSCALL))
    if (unsafe { CJ_MRT_GetCJThreadState(thread) } != 2i64) { return 4 }
    return 0
}

var foreignPhase = 0u32

@C
func attachedThread(_: UInt64): UInt64 {
    let phase = unsafe { CPointer<UInt32>(inout foreignPhase) }
    if (unsafe { rtAttachForeign() } != 1u64 || unsafe { rtAttachForeign() } != 0u64) { return 1u64 }
    atomicStoreReleaseU32(phase, 1u32)
    while (atomicLoadAcquireU32(phase) == 1u32) { cpuPause() }
    if (unsafe { rtDetachForeign() } != 1u64 || unsafe { rtDetachForeign() } != 0u64) { return 2u64 }
    atomicStoreReleaseU32(phase, 3u32)
    return 0u64
}

@C
func shutdownRace(): Int32 {
    if (!rtApiInit()) { return 1 }
    if (!rtApiSpawnTask(123u64, false) || rtApiShutdown() || rtApiPopLocalTask() != 123u64) { return 2 }
    let phase = unsafe { CPointer<UInt32>(inout foreignPhase) }
    var id = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout id), 0u64, attachedThread, 0u64) } != 0i32) { return 3 }
    while (atomicLoadAcquireU32(phase) == 0u32) { cpuPause() }
    if (rtApiShutdown() || !rtApiIsInitialized()) { return 4 }
    atomicStoreReleaseU32(phase, 2u32)
    if (unsafe { pthread_join(id, 0u64) } != 0i32 || atomicLoadAcquireU32(phase) != 3u32) { return 5 }
    // A retained heap must start a working finalizer after reinitialization.
    var i = 0u32
    while (i < 2u32) {
        let _ = unsafe { rtEnsureFinalizerCarrier(0u64, 0u64, 0u64) }
        if (g_finalizerThread == 0u64 || !zMccReferenceRuntimeRunning()) { return 6 }
        if (!rtApiShutdown() || g_finalizerThread != 0u64 || rtApiShutdown()) { return 7 }
        if (i == 0u32 && !rtApiInit()) { return 8 }
        i++
    }
    return 0
}

// Regression test for rt_loader_api ShutdownDrains: rtApiShutdown must stop the
// default M:N schedule and join all spawned worker threads before tearing down state.
@C
func shutdownDrainsMnWorkers(): Int32 {
    if (!rtApiInit()) { return 1i32 }
    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtWorkerHook
    let create: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtCreateWorker
    schedInstallWorkers(
        UInt64(CPointer<Unit>(hook).toUIntNative()),
        UInt64(CPointer<Unit>(create).toUIntNative())
    )
    var attr = VArray<UInt64, $3>(repeat: 0u64)
    let ap = UInt64(unsafe { CPointer<UInt64>(inout attr).toUIntNative() })
    let _ = schedLiveScheduleAttrInitWithParams(ap, 128u64, 64u64, 2u32, false, true)
    let sch = schedLiveScheduleNew(SCHD_TYPE_DEFAULT, ap)
    if (sch == 0u64) { return 2i32 }
    let _ = schedLiveSetActive(1u64)
    // Wake a second processor so a real OS worker thread starts in rtWorkerStart
    // and binds a ZGC mutator before rtApiShutdown runs.
    let _ = schedLiveProcessorWake(sch, 0u64)
    if (g_schedManagerAbi.words[1] != sch) { return 3i32 }
    if (!rtApiShutdown()) { return 4i32 }
    if (g_schedManagerAbi.words[1] != 0u64) { return 5i32 }
    if (rtApiIsInitialized()) { return 6i32 }
    return 0i32
}
