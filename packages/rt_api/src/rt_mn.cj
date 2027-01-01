package rt_api

import rt_asm.{cjTrap, asmCallFn3, asmCallFn3WithTls}
import rt_eh.ehReArmStackGuard
import rt_mem.{rawReadU64, rawWriteU64, RawAddr, atomicLoadAcquireU32, atomicStoreReleaseU32, atomicCasValU32}
import rt_sys.{vmemCommitAnon, vmemRelease, sysGetTid, osAddrWait32, osAddrWakeAll32}
@When[os == "macOS" || os == "iOS"]
import rt_sys.sysThreadCreate
import rt_obj.stateWordBitsTypeInfoAddr
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion, syncSuspendSafe, syncReleaseCarrier}
import rt_sched.{
    MN_DISPATCH, MN_RETURN, MN_TASK_EXIT, MN_ENTER_SAFE, MN_LEAVE_SAFE, MN_SUSPEND_SAFE,
    MN_RESTORE_SAFE, MN_RUN_TASK, MN_POLL, MN_JOIN, MN_SELF, MN_RETAIN, MN_RELEASE, LWT_DATA_OFF_FN, LWT_DATA_OFF_OBJ,
    LWT_DATA_OFF_FUTURE_TI, LWT_DATA_BYTES, schedInstallWorkers, schedIsMonitor, schedDetachCarrier, schedLiveStackReversedSet,
    schedLiveSetActive, schedLiveScheduleAttrInitWithParams, schedLiveScheduleNew,
    schedLiveCJThreadNew, schedLiveScheduleStart, schedLiveScheduleStartWithNotify,
    schedLiveScheduleExitMode, schedLiveSchdpollInit, g_schedManagerAbi,
    SCHD_TYPE_DEFAULT, TLS_DISARMED_POLL_WORD
}
import rt_loader.{loaderBeginProcessExit, loaderFindFunc, loaderImageForPC, funcDescStackMap, cjHeaderGcFlags, loaderRunPendingInitializersAbi}
import rt_zgc_cycle.{zInstallFrameLookup, zSwitchStack, zRuntimeDetach, zMutatorPoll, zLocalTaskExit}

const TASK_WORKER = 112u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtWorkerStart(tls: UInt64): UInt64 {
    let entry = rawReadU64(tls + CARRIER_FN)
    let arg = rawReadU64(tls + CARRIER_OBJ)
    rawWriteU64(tls + 48u64, TLS_DISARMED_POLL_WORD)
    rawWriteU64(tls + 56u64, UInt64(sysGetTid()))
    // The monitor only publishes ready work. It never runs managed code.
    if (!rtSetCarrier(tls) || (!schedIsMonitor(entry) && !rtBindMutator(tls))) { cjTrap() }
    let m = rawReadU64(tls + 8u64)
    if (m != 0u64) { zSwitchStack(m, 0u64, tls + 48u64) }
    let _ = asmCallFn3(entry, arg, 0u64, 0u64)
    syncReleaseCarrier()
    if (m != 0u64) { zRuntimeDetach(m) }
    let _ = rtSetCarrier(0u64)
    let _ = vmemRelease(tls, CARRIER_BYTES)
    return 0u64
}

@When[os == "macOS" || os == "iOS"]
const DARWIN_WORKER_STACK_BYTES: UInt64 = 2u64 * 1024u64 * 1024u64

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSpawnWorkerThread(id: UInt64, tls: UInt64): Int32 {
    let r = sysThreadCreate(
        RawAddr.make(id).toU64Ptr(),
        DARWIN_WORKER_STACK_BYTES,
        UInt64(CPointer<Unit>(rtWorkerStart).toUIntNative()),
        tls
    )
    return if (r.isOk()) { 0i32 } else { r.errno() }
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSpawnWorkerThread(id: UInt64, tls: UInt64): Int32 {
    return unsafe { pthread_create(RawAddr.make(id).toU64Ptr(), 0u64, rtWorkerStart, tls) }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCreateWorker(id: UInt64, entry: UInt64, arg: UInt64): UInt64 {
    let tls = vmemCommitAnon(CARRIER_BYTES)
    if (tls == 0u64) { return 1u64 }
    rawWriteU64(tls + CARRIER_FN, entry)
    rawWriteU64(tls + CARRIER_OBJ, arg)
    let rc = rtSpawnWorkerThread(id, tls)
    if (rc != 0i32) { let _ = vmemRelease(tls, CARRIER_BYTES) }
    return UInt64(rc)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtWorkerHook(op: UInt64, arg: UInt64, base: UInt64): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    if (op == MN_JOIN) {
        if (unsafe { pthread_join(arg, 0u64) } != 0i32) { cjTrap() }
        return 0u64
    }
    if (op == MN_SELF) {
        @When[os != "Windows"]
        let id = unsafe { pthread_self() }
        // Windows workers have joinable handles. The bootstrap M has none.
        @When[os == "Windows"]
        let id = 0u64
        return id
    }
    if (op == MN_RETAIN) { return if (rtRetainRuntime()) { 1u64 } else { 0u64 } }
    if (op == MN_RELEASE) { rtReleaseRuntime() }
    if (op == MN_ENTER_SAFE) { return syncEnterSaferegion() }
    if (op == MN_LEAVE_SAFE) { syncLeaveSaferegion(arg) }
    if (op == MN_SUSPEND_SAFE) { return syncSuspendSafe() }
    if (op == MN_RESTORE_SAFE) {
        var depth = arg
        while (depth != 0u64) {
            let _ = syncEnterSaferegion()
            depth -= 1u64
        }
    }
    if (op == MN_DISPATCH) {
        rawWriteU64(arg + TASK_WORKER, tls)
        rawWriteU64(arg, rawReadU64(tls))
        rawWriteU64(arg + 8u64, rawReadU64(tls + 8u64))
        rawWriteU64(arg + 56u64, rawReadU64(tls + 56u64))
        rawWriteU64(arg + 80u64, arg + 512u64)
        rawWriteU64(arg + 96u64, rawReadU64(tls + 96u64))
        let guard = rawReadU64(arg + 40u64)
        if (guard != 0u64) { rawWriteU64(arg + CARRIER_STACK_GUARD, guard) }
        zSwitchStack(rawReadU64(tls + 8u64), base, arg + 48u64)
        if (!rtSetCarrier(arg)) { cjTrap() }
    }
    if (op == MN_TASK_EXIT) { zLocalTaskExit(arg) }
    if (op == MN_RETURN) {
        let worker = rawReadU64(tls + TASK_WORKER)
        zSwitchStack(rawReadU64(tls + 8u64), 0u64, worker + 48u64)
        if (!rtSetCarrier(worker)) { cjTrap() }
    }
    if (op == MN_POLL) {
        ehReArmStackGuard(tls)
        zMutatorPoll(rawReadU64(tls + 8u64))
    }
    if (op == MN_RUN_TASK) {
        let obj = rawReadU64(arg + LWT_DATA_OFF_OBJ)
        var ti = rawReadU64(arg + LWT_DATA_OFF_FUTURE_TI)
        if (ti == 0u64) { ti = stateWordBitsTypeInfoAddr(rawReadU64(obj)) }
        var result = 0u64
        let out = UInt64(unsafe { CPointer<UInt64>(inout result).toUIntNative() })
        rtExecuteTask(rawReadU64(arg + LWT_DATA_OFF_FN), out, obj, ti, tls)
    }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtManagedMain(args: UInt64, _: UInt64, _: UInt64): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    let initFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = loaderRunPendingInitializersAbi
    let initAddr = UInt64(CPointer<Unit>(initFn).toUIntNative())
    if (asmCallFn3WithTls(initAddr, tls, 0u64, 0u64, tls) == 0u64) {
        return rtExitProcess(-1i32)
    }
    let result = Int32(asmCallFn3WithTls(rawReadU64(args + LWT_DATA_OFF_FN), 0u64, 0u64, 0u64, tls))
    return rtExitProcess(if (result >= 0i32 && result <= 255i32) { result } else { -1i32 })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtExitProcess(code: Int32): UInt64 {
    // exit runs native destructors. A collection on another carrier must
    // not wait for this stack, or lose its image metadata during teardown.
    loaderBeginProcessExit()
    let _ = syncEnterSaferegion()
    unsafe { exit(code) }
    return 0u64
}

@When[os == "macOS" || os == "iOS" || env == "ohos" || env == "android"]
const RT_DEFAULT_STACK_GROW: Bool = false
@When[os != "macOS" && os != "iOS" && env != "ohos" && env != "android"]
const RT_DEFAULT_STACK_GROW: Bool = true

var g_rtApiCoStackKB: UInt64 = 0u64
var g_rtApiProcNum: UInt32 = 0u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSetApiCoStackKB(kb: UInt64): Unit {
    g_rtApiCoStackKB = kb
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSetApiProcNum(n: UInt32): Unit {
    g_rtApiProcNum = n
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtResolveMnProcNum(): UInt64 {
    var key: VArray<UInt8, $15> = [99,106,80,114,111,99,101,115,115,111,114,78,117,109,0]
    let val = unsafe { getenv(UInt64(CPointer<UInt8>(inout key).toUIntNative())) }
    var n = if (val == 0u64) { 0u64 } else { rtApiParsePosNumFromEnv(val) }
    if (n == 0u64 && g_rtApiProcNum != 0u32) { n = UInt64(g_rtApiProcNum) }
    if (n == 0u64) { n = UInt64(rtApiOsInitProcessorCount()) }
    if (n > 256u64) { n = 256u64 }
    return n
}

const EMBEDDER_SCHED_OFF: UInt32 = 0u32
const EMBEDDER_SCHED_STARTING: UInt32 = 1u32
const EMBEDDER_SCHED_READY: UInt32 = 2u32

var g_embedderSchedState: UInt32 = 0u32
var g_embedderSchedThread: UInt64 = 0u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEmbedderSchedNotify(readyAddr: UInt64, _: UInt64, _: UInt64): UInt64 {
    if (readyAddr != 0u64) {
        let ready = unsafe { CPointer<UInt32>(CPointer<UInt8>() + Int64(readyAddr)) }
        rtSignalStart(ready, CARRIER_STARTED)
    }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEmbedderSchedMain(tls: UInt64): UInt64 {
    let readyAddr = rawReadU64(tls + CARRIER_READY)
    let ready = unsafe { CPointer<UInt32>(CPointer<UInt8>() + Int64(readyAddr)) }
    rawWriteU64(tls + 48u64, TLS_DISARMED_POLL_WORD)
    rawWriteU64(tls + 56u64, UInt64(sysGetTid()))
    if (!rtSetCarrier(tls) || !rtBindMutator(tls)) {
        let _ = rtSetCarrier(0u64)
        let _ = vmemRelease(tls, CARRIER_BYTES)
        rtSignalStart(ready, CARRIER_FAILED)
        return 0u64
    }
    let m = rawReadU64(tls + 8u64)
    if (m != 0u64) { zSwitchStack(m, 0u64, tls + 48u64) }
    let lookup: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtLookupFrame
    zInstallFrameLookup(UInt64(CPointer<Unit>(lookup).toUIntNative()))
    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtWorkerHook
    let create: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtCreateWorker
    schedInstallWorkers(UInt64(CPointer<Unit>(hook).toUIntNative()), UInt64(CPointer<Unit>(create).toUIntNative()))

    let n = rtResolveMnProcNum()
    var costackKey: VArray<UInt8, $16> = [67,74,67,74,95,67,79,83,84,65,67,75,95,75,66,0]
    var cjStackKey: VArray<UInt8, $12> = [99,106,83,116,97,99,107,83,105,122,101,0]
    var guardKey: VArray<UInt8, $17> = [67,74,67,74,95,83,84,65,67,75,95,71,85,65,82,68,0]
    let sizeVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout costackKey).toUIntNative())) }
    let cjStackVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout cjStackKey).toUIntNative())) }
    let guardVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout guardKey).toUIntNative())) }
    let protect = guardVal != 0u64 && rtApiParsePosNumFromEnv(guardVal) == 1u64
    let rawKB = if (sizeVal != 0u64) { rtApiParsePosNumFromEnv(sizeVal) } else { 0u64 }
    let sizeKB = if (sizeVal == 0u64 && cjStackVal != 0u64) { rtApiParseSizeFromEnv(cjStackVal) } else { 0u64 }
    let kb = rtSelectMnCoStackKB(rawKB, sizeKB, g_rtApiCoStackKB, RT_DEFAULT_STACK_GROW, protect)
    if (protect) {
        let _ = schedLiveStackReversedSet(64u64 * 1024u64)
    }
    var attr = VArray<UInt64, $3>(repeat: 0u64)
    let ap = UInt64(unsafe { CPointer<UInt64>(inout attr).toUIntNative() })
    let _ = schedLiveScheduleAttrInitWithParams(ap, 1024u64, kb, UInt32(n), protect, RT_DEFAULT_STACK_GROW)
    let sch = schedLiveScheduleNew(SCHD_TYPE_DEFAULT, ap)
    if (sch == 0u64) {
        schedInstallWorkers(0u64, 0u64)
        syncReleaseCarrier()
        if (m != 0u64) { zRuntimeDetach(m) }
        let _ = rtSetCarrier(0u64)
        let _ = vmemRelease(tls, CARRIER_BYTES)
        rtSignalStart(ready, CARRIER_FAILED)
        return 0u64
    }
    let _ = schedLiveSchdpollInit()
    let _ = schedLiveSetActive(1u64)
    let notify: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtEmbedderSchedNotify
    let rc = schedLiveScheduleStartWithNotify(UInt64(CPointer<Unit>(notify).toUIntNative()), readyAddr)
    if (rc != 0i32) {
        let _ = schedLiveScheduleExitMode(sch)
        let _ = schedLiveSetActive(0u64)
        schedInstallWorkers(0u64, 0u64)
        rtSignalStart(ready, CARRIER_FAILED)
    }
    syncReleaseCarrier()
    if (m != 0u64) { zRuntimeDetach(m) }
    let _ = rtSetCarrier(0u64)
    let _ = vmemRelease(tls, CARRIER_BYTES)
    return 0u64
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSpawnEmbedderSchedThread(idPtr: CPointer<UInt64>, tls: UInt64): Int32 {
    let r = sysThreadCreate(
        idPtr,
        DARWIN_WORKER_STACK_BYTES,
        UInt64(CPointer<Unit>(rtEmbedderSchedMain).toUIntNative()),
        tls
    )
    return if (r.isOk()) { 0i32 } else { r.errno() }
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSpawnEmbedderSchedThread(idPtr: CPointer<UInt64>, tls: UInt64): Int32 {
    return unsafe { pthread_create(idPtr, 0u64, rtEmbedderSchedMain, tls) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtHasEmbedderSchedule(): Bool {
    return atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_embedderSchedState) }) == EMBEDDER_SCHED_READY
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtJoinEmbedderThreadIfNeeded(id: UInt64): Unit {
    if (id != 0u64) {
        let _ = pthread_join(id, 0u64)
    }
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtJoinEmbedderThreadIfNeeded(_: UInt64): Unit {}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtResetEmbedderScheduleAfterExit(): Unit {
    rtJoinEmbedderThreadIfNeeded(g_embedderSchedThread)
    g_embedderSchedThread = 0u64
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_embedderSchedState) }, EMBEDDER_SCHED_OFF)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEnsureEmbedderSchedule(): UInt64 {
    let statePtr = unsafe { CPointer<UInt32>(inout g_embedderSchedState) }
    let existing = g_schedManagerAbi.words[1]
    if (existing != 0u64 && atomicLoadAcquireU32(statePtr) != EMBEDDER_SCHED_STARTING) {
        return existing
    }
    while (true) {
        let st = atomicLoadAcquireU32(statePtr)
        if (st == EMBEDDER_SCHED_READY) {
            return g_schedManagerAbi.words[1]
        }
        if (st == EMBEDDER_SCHED_OFF) {
            if (atomicCasValU32(statePtr, EMBEDDER_SCHED_OFF, EMBEDDER_SCHED_STARTING) == EMBEDDER_SCHED_OFF) {
                break
            }
        } else {
            let token = syncEnterSaferegion()
            let _ = osAddrWait32(statePtr, EMBEDDER_SCHED_STARTING, 0u64)
            syncLeaveSaferegion(token)
        }
    }
    let already = g_schedManagerAbi.words[1]
    if (already != 0u64) {
        atomicStoreReleaseU32(statePtr, EMBEDDER_SCHED_OFF)
        let _ = osAddrWakeAll32(statePtr)
        return already
    }
    let tls = vmemCommitAnon(CARRIER_BYTES)
    if (tls == 0u64) {
        atomicStoreReleaseU32(statePtr, EMBEDDER_SCHED_OFF)
        let _ = osAddrWakeAll32(statePtr)
        return 0u64
    }
    var started = 0u32
    let ready = unsafe { CPointer<UInt32>(inout started) }
    rawWriteU64(tls + CARRIER_READY, UInt64(ready.toUIntNative()))
    var id = 0u64
    if (rtSpawnEmbedderSchedThread(unsafe { CPointer<UInt64>(inout id) }, tls) != 0i32) {
        let _ = vmemRelease(tls, CARRIER_BYTES)
        atomicStoreReleaseU32(statePtr, EMBEDDER_SCHED_OFF)
        let _ = osAddrWakeAll32(statePtr)
        return 0u64
    }
    let token = syncEnterSaferegion()
    let status = rtAwaitSignal(ready)
    syncLeaveSaferegion(token)
    if (status == CARRIER_STARTED) {
        g_embedderSchedThread = id
        atomicStoreReleaseU32(statePtr, EMBEDDER_SCHED_READY)
        let _ = osAddrWakeAll32(statePtr)
        return g_schedManagerAbi.words[1]
    }
    let joinTok = syncEnterSaferegion()
    let _ = unsafe { pthread_join(id, 0u64) }
    syncLeaveSaferegion(joinTok)
    atomicStoreReleaseU32(statePtr, EMBEDDER_SCHED_OFF)
    let _ = osAddrWakeAll32(statePtr)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSelectMnCoStackKB(rawKB: UInt64, sizeKB: UInt64, apiKB: UInt64, imgStackGrow: Bool, protect: Bool): UInt64 {
    var kb = if (rawKB != 0u64) {
        rawKB
    } else if (sizeKB != 0u64) {
        sizeKB
    } else {
        apiKB
    }
    if (kb == 0u64 || kb > 1048576u64) {
        kb = if (imgStackGrow) { 16u64 } else { 8192u64 }
    }
    if (!imgStackGrow && kb < 8192u64) {
        kb = 8192u64
    }
    if (protect && kb < 128u64) {
        kb = 128u64
    }
    return kb
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtStartMn(execute: UInt64): Int32 {
    let n = rtResolveMnProcNum()
    let tls = g_rtBootstrapTlsAddr
    let lookup: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtLookupFrame
    zInstallFrameLookup(UInt64(CPointer<Unit>(lookup).toUIntNative()))
    schedDetachCarrier()
    zSwitchStack(rawReadU64(tls + 8u64), 0u64, tls + 48u64)
    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtWorkerHook
    let create: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtCreateWorker
    schedInstallWorkers(UInt64(CPointer<Unit>(hook).toUIntNative()), UInt64(CPointer<Unit>(create).toUIntNative()))
    // CJCJ_COSTACK_KB / cjStackSize control initial coroutine stack size (KB).
    // Targets or images compiled with --cj-stack-grow=false (Darwin, iOS,
    // Android, OHOS) cannot call CJ_MCC_StackGrowStub, so they must start with
    // a full demand-paged 8 MiB slot instead of 16 KiB.
    let entryHdr = loaderImageForPC(execute)
    let imgStackGrow = if (entryHdr != 0u64) {
        cjHeaderGcFlags(entryHdr).stackGrowConfig != 0u8
    } else {
        RT_DEFAULT_STACK_GROW
    }
    var costackKey: VArray<UInt8, $16> = [67,74,67,74,95,67,79,83,84,65,67,75,95,75,66,0]
    var cjStackKey: VArray<UInt8, $12> = [99,106,83,116,97,99,107,83,105,122,101,0]
    var guardKey: VArray<UInt8, $17> = [67,74,67,74,95,83,84,65,67,75,95,71,85,65,82,68,0]
    let sizeVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout costackKey).toUIntNative())) }
    let cjStackVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout cjStackKey).toUIntNative())) }
    let guardVal = unsafe { getenv(UInt64(CPointer<UInt8>(inout guardKey).toUIntNative())) }
    let protect = guardVal != 0u64 && rtApiParsePosNumFromEnv(guardVal) == 1u64
    let rawKB = if (sizeVal != 0u64) { rtApiParsePosNumFromEnv(sizeVal) } else { 0u64 }
    let sizeKB = if (sizeVal == 0u64 && cjStackVal != 0u64) { rtApiParseSizeFromEnv(cjStackVal) } else { 0u64 }
    let kb = rtSelectMnCoStackKB(rawKB, sizeKB, g_rtApiCoStackKB, imgStackGrow, protect)
    if (protect) {
        let _ = schedLiveStackReversedSet(64u64 * 1024u64)
    }
    var attr = VArray<UInt64, $3>(repeat: 0u64)
    let ap = UInt64(unsafe { CPointer<UInt64>(inout attr).toUIntNative() })
    let _ = schedLiveScheduleAttrInitWithParams(ap, 1024u64, kb, UInt32(n), protect, imgStackGrow)
    let sch = schedLiveScheduleNew(SCHD_TYPE_DEFAULT, ap)
    if (sch == 0u64) { return RT_E_FAILED }
    let _ = schedLiveSchdpollInit()
    let _ = schedLiveSetActive(1u64)
    var args = VArray<UInt64, $5>(repeat: 0u64)
    let lwt = UInt64(unsafe { CPointer<UInt64>(inout args).toUIntNative() })
    rawWriteU64(lwt + LWT_DATA_OFF_FN, execute)
    let start: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtManagedMain
    let fn = UInt64(CPointer<Unit>(start).toUIntNative())
    if (schedLiveCJThreadNew(sch, 0u64, fn, lwt, UInt32(LWT_DATA_BYTES), 0u32, 0u64) == 0u64) {
        return RT_E_FAILED
    }
    return schedLiveScheduleStart()
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLookupFrame(pc: UInt64, start: UInt64, _: UInt64): UInt64 {
    let (begin, desc) = loaderFindFunc(pc)
    if (desc == 0u64) { return 0u64 }
    let map = funcDescStackMap(desc)
    if (map == 0u64) { return 0u64 }
    let hdr = loaderImageForPC(pc)
    if (hdr == 0u64) { return 0u64 }
    rawWriteU64(start, begin)
    rawWriteU64(start + 8u64, UInt64(cjHeaderGcFlags(hdr).hasStackPointerMap))
    return map
}

// Win64 COFF references these freestanding value-type descriptors from
// the stack walker and loader even though there is no managed type table.
// Match WinFreestandingStructTiStub (96 bytes, 8-byte alignment).
@When[os == "Windows"]
globalAsm(#"
    .section .rdata,"dr"
    .p2align 3
    .globl "rt_obj:StackSlotStream.ti"
"rt_obj:StackSlotStream.ti": .zero 96
    .globl "rt_obj:PrologueRegStream.ti"
"rt_obj:PrologueRegStream.ti": .zero 96
    .globl "rt_zgc_cycle:ZMarkStats.ti"
"rt_zgc_cycle:ZMarkStats.ti": .zero 96
    .globl "rt_loader:TimBoundList.ti"
"rt_loader:TimBoundList.ti": .zero 96
    .globl "rt_loader:CjTableRange.ti"
"rt_loader:CjTableRange.ti": .zero 96
    .text
"#)
