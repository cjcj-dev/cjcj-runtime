// Standalone runtime: one native carrier per task when no M:N scheduler
// was supplied. No managed allocation or pinned register is available on
// entry from pthread_create.
package rt_api

@When[os == "Windows"]
import rt_sys.{sysTlsKeyAlloc, sysTlsKeyFree, sysTlsSet, sysTlsGet, sysOsThreadCreateCrt, sysOsThreadJoin, winCloseHandle}
@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_sys.{sysNativeCarrierTls}
import rt_asm.{asmReadFp, asmCallFn3}
import rt_mem.{atomicLoadAcquireU32, atomicCasValU32, atomicStoreReleaseU32, rawReadU64, rawWriteU64, cpuPause}
import rt_sys.{sysGetTid, osAddrWait32, osAddrWakeOne32, vmemCommitAnon, vmemRelease}
import rt_sync.{
    syncEnterSaferegion, syncLeaveSaferegion, syncSetSaferegionHooks, syncClearSaferegionHooks,
    syncReleaseCarrier, syncSetRefResolveHook, syncClearRefResolveHook
}
import rt_eh.{ehDetachCarrier}
import rt_loader.{loaderVisitStaticRootsAddr, loaderSetRuntimeHook, LOADER_HOOK_UNREGISTER_ROOTS}
import rt_obj.{stateWordBitsTypeInfoAddr, rtObjHasWrappedEnv}
import rt_sched.{
    schedInstallCarrierIO, schedLiveSchdpollWait, schedLiveGetTlsHookRegister,
    schedAttachCarrier, schedDetachCarrier, schedCarrierWait, schedLiveCJThreadGetArg, LWT_DATA_OFF_THREAD_OBJ,
    schedLiveMccNewCJThread, schedLiveMccNewCJThreadNoReturn, TLS_DISARMED_POLL_WORD
}
import rt_zgc_cycle.{
    zMccReadRefField, zRuntimeEnsureHeap, zRuntimeAttach, zMccCreateExportHandle, zMccGetExportedRef,
    zMccRemoveExportedRef, Z_INVALID_EXPORT_HANDLE, zRuntimeDetach, zRootSet, zMutatorPark,
    zMutatorResume, zMutatorPoll, zMutatorMasks, zRuntimeInstallHooks, zVisitStaticTableAddr,
    zRuntimeSetFinalizerStarter, zRuntimeSignalReferenceStop, zMccReferenceWaitPending,
    zMccReferenceInvokeFinalize
}

@When[os != "Windows"]
@FastNative
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, start: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@When[os != "Windows"]
@FastNative
foreign func pthread_detach(id: UInt64): Int32
@When[os != "Windows"]
@FastNative
foreign func pthread_join(id: UInt64, result: UInt64): Int32

@FastNative
foreign func ExecuteCangjieStub(a0: UInt64, a1: UInt64, a2: UInt64, fn: UInt64, tls: UInt64, sret: UInt64): UInt64

// Darwin pthread_key_t is unsigned long. pthread_key_create writes the
// entire native key through its output pointer.
@When[os == "macOS" || os == "iOS"]
type CarrierKey = UInt64
@When[os != "macOS" && os != "iOS"]
type CarrierKey = UInt32

@When[os != "Windows"]
@FastNative
foreign func pthread_key_delete(key: CarrierKey): Int32
@When[os != "Windows"]
@FastNative
foreign func pthread_key_create(key: CPointer<CarrierKey>, destructor: UInt64): Int32
@When[os != "Windows"]
@FastNative
foreign func pthread_setspecific(key: CarrierKey, value: UInt64): Int32
@When[os != "Windows"]
@FastNative
foreign func pthread_getspecific(key: CarrierKey): UInt64

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pthread_create(id: CPointer<UInt64>, _: UInt64, start: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32 {
    let handle = sysOsThreadCreateCrt(UInt64(CPointer<Unit>(start).toUIntNative()), arg, 0u32, CPointer<UInt32>())
    unsafe { id.write(handle) }
    return if (handle == 0u64) { -1i32 } else { 0i32 }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pthread_detach(id: UInt64): Bool { return winCloseHandle(id) }

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pthread_join(id: UInt64, _: UInt64): Int32 {
    let rc = sysOsThreadJoin(id, 0xffffffffu32)
    let _ = winCloseHandle(id)
    return rc
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pthread_key_create(key: CPointer<UInt32>, _: UInt64): Int32 {
    let k = sysTlsKeyAlloc()
    unsafe { key.write(k) }
    return if (k == 0xffff_ffffu32) { -1i32 } else { 0i32 }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pthread_key_delete(key: UInt32): Bool { return sysTlsKeyFree(key) }

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pthread_setspecific(key: UInt32, value: UInt64): Int32 {
    return if (sysTlsSet(key, value)) { 0i32 } else { -1i32 }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pthread_getspecific(key: UInt32): UInt64 { return sysTlsGet(key) }

var g_cleanerKeyState = 0u32
var g_cleanerKey: CarrierKey = 0
var g_carrierInstalled = 0u32

var g_carrierKey: CarrierKey = 0

// Native frames are free to reuse the managed TLS register. Resolve the
// binding independently of that register on re-entry and after C2R calls.
@When[os == "Linux" && env != "android" && env != "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtCarrierTls(): UInt64 {
    return sysNativeCarrierTls()
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtCarrierTls(): UInt64 {
    return unsafe { pthread_getspecific(g_carrierKey) }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@FastNative
foreign func cj_tls_set_carrier(tls: UInt64): Unit

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSetCarrier(tls: UInt64): Bool {
    let ok = unsafe { pthread_setspecific(g_carrierKey, tls) } == 0i32
    // Never leave a pointer to a released carrier in the fast slot.
    if (ok || tls == 0u64) { unsafe { cj_tls_set_carrier(tls) } }
    return ok
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSetCarrier(tls: UInt64): Bool {
    return unsafe { pthread_setspecific(g_carrierKey, tls) } == 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtInstallCarrier(tls: UInt64): Bool {
    if (unsafe { pthread_key_create(CPointer<CarrierKey>(inout g_carrierKey), 0u64) } != 0i32) {
        return false
    }
    if (!schedInstallCarrierIO() || !syncSetRefResolveHook(rtResolveField, 0u64)) { return false }
    let getter: CFunc<() -> UInt64> = rtCarrierTls
    let _ = schedLiveGetTlsHookRegister(UInt64(CPointer<Unit>(getter).toUIntNative()))
    if (!rtSetCarrier(tls)) { return false }
    if (!syncSetSaferegionHooks(rtPark, rtResume, 0u64)) {
        let _ = rtSetCarrier(0u64)
        return false
    }
    let _ = loaderSetRuntimeHook(LOADER_HOOK_UNREGISTER_ROOTS, zVisitStaticTableAddr())
    zRuntimeInstallHooks(UInt64(CPointer<Unit>(getter).toUIntNative()), loaderVisitStaticRootsAddr())
    let finStarter: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rtEnsureFinalizerCarrier
    zRuntimeSetFinalizerStarter(UInt64(CPointer<Unit>(finStarter).toUIntNative()))
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_carrierInstalled) }, 1u32)
    return true
}

// The monitor owns a managed mutex reference. Resolve it through the same
// load barrier as compiler-generated field accesses before releasing it.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtResolveField(slot: UInt64, _: UInt64): UInt64 {
    return zMccReadRefField(0u64, slot)
}

// ThreadLocalData followed by an empty allocation buffer (the slow path
// allocates from the carrier's own ZGC eden page), masks and task arguments.
const CARRIER_BUFFER: UInt64 = 128u64
const CARRIER_FN: UInt64 = 320u64
const CARRIER_OBJ: UInt64 = 328u64
const CARRIER_TI: UInt64 = 336u64
const CARRIER_READY: UInt64 = 344u64
const CARRIER_STACK_GUARD: UInt64 = 464u64
const CARRIER_THREAD: UInt64 = 512u64
const CARRIER_BYTES: UInt64 = 4096u64

// Wake before publishing the final result. The parent can discard this
// stack word as soon as it observes success or failure.
const CARRIER_WAKING: UInt32 = 1u32
const CARRIER_STARTED: UInt32 = 2u32
const CARRIER_FAILED: UInt32 = 3u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSignalStart(ready: CPointer<UInt32>, result: UInt32): Unit {
    atomicStoreReleaseU32(ready, CARRIER_WAKING)
    let _ = osAddrWakeOne32(ready)
    atomicStoreReleaseU32(ready, result)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCarrierStart(tls: UInt64): UInt64 {
    let ready = unsafe { CPointer<UInt32>(CPointer<UInt8>() + Int64(rawReadU64(tls + CARRIER_READY))) }
    if (!rtAttachCarrier(tls)) {
        let _ = zMccRemoveExportedRef(rawReadU64(tls + CARRIER_OBJ))
        let _ = vmemRelease(tls, CARRIER_BYTES)
        rtSignalStart(ready, CARRIER_FAILED)
        return 0u64
    }
    let m = rawReadU64(tls + 8u64)
    let handle = rawReadU64(tls + CARRIER_OBJ)
    let obj = zMccGetExportedRef(handle)
    let ti = rawReadU64(tls + CARRIER_TI)
    zRootSet(m, 0u64, obj)
    let _ = zMccRemoveExportedRef(handle)
    rtSignalStart(ready, CARRIER_STARTED)
    // Managed Unit has an indirect result argument on SysV x86-64.
    var result = 0u64
    let out = UInt64(unsafe { CPointer<UInt64>(inout result).toUIntNative() })
    rtExecuteTask(rawReadU64(tls + CARRIER_FN), out, obj, ti, tls)
    zRootSet(m, 0u64, 0u64)
    rtDetachCarrier(tls)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSpawnCarrier(fn: UInt64, obj: UInt64, ti: UInt64): UInt64 {
    if (fn == 0u64 || obj == 0u64) { return 0u64 }
    let tls = vmemCommitAnon(CARRIER_BYTES)
    if (tls == 0u64) { return 0u64 }
    // pthread_create does not guarantee the new carrier runs before the
    // parent reaches its next safepoint. Keep the task visible during handoff.
    let handle = zMccCreateExportHandle(obj)
    if (handle == Z_INVALID_EXPORT_HANDLE) {
        let _ = vmemRelease(tls, CARRIER_BYTES)
        return 0u64
    }
    rawWriteU64(tls + CARRIER_FN, fn)
    rawWriteU64(tls + CARRIER_OBJ, handle)
    rawWriteU64(tls + CARRIER_TI, ti)
    // Do not publish a Future that cannot run (e.g. mutator table full).
    // The child releases our stack slot before entering managed code.
    var started = 0u32
    let ready = unsafe { CPointer<UInt32>(inout started) }
    rawWriteU64(tls + CARRIER_READY, UInt64(ready.toUIntNative()))
    var id = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout id), 0u64, rtCarrierStart, tls) } != 0i32) {
        let _ = zMccRemoveExportedRef(handle)
        let _ = vmemRelease(tls, CARRIER_BYTES)
        return 0u64
    }
    let _ = unsafe { pthread_detach(id) }
    let token = syncEnterSaferegion()
    while (atomicLoadAcquireU32(ready) == 0u32) { let _ = osAddrWait32(ready, 0u32, 0u64) }
    while (atomicLoadAcquireU32(ready) == CARRIER_WAKING) { cpuPause() }
    syncLeaveSaferegion(token)
    // Thread.setRuntimeCJThreadHandle reads the CJThread layout from
    // this handle. Future.execute waits for the parent to publish its id.
    return if (atomicLoadAcquireU32(ready) == CARRIER_STARTED) { tls + CARRIER_THREAD } else { 0u64 }
}

var g_finalizerStarted: UInt32 = 0u32
var g_finalizerThread: UInt64 = 0u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtFinalizerCarrierMain(tls: UInt64): UInt64 {
    let ready = unsafe { CPointer<UInt32>(CPointer<UInt8>() + Int64(rawReadU64(tls + CARRIER_READY))) }
    if (!rtAttachCarrier(tls)) {
        let _ = vmemRelease(tls, CARRIER_BYTES)
        rtSignalStart(ready, CARRIER_FAILED)
        return 0u64
    }
    let m = rawReadU64(tls + 8u64)
    rtSignalStart(ready, CARRIER_STARTED)
    var obj = zMccReferenceWaitPending()
    while (obj != 0u64) {
        zRootSet(m, 0u64, obj)
        let _ = zMccReferenceInvokeFinalize(obj)
        zRootSet(m, 0u64, 0u64)
        obj = zMccReferenceWaitPending()
    }
    rtDetachCarrier(tls)
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEnsureFinalizerCarrier(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let startedPtr = unsafe { CPointer<UInt32>(inout g_finalizerStarted) }
    if (atomicLoadAcquireU32(startedPtr) != 0u32) { return 0u64 }
    if (atomicCasValU32(startedPtr, 0u32, 1u32) != 0u32) { return 0u64 }
    let tls = vmemCommitAnon(CARRIER_BYTES)
    if (tls == 0u64) {
        atomicStoreReleaseU32(startedPtr, 0u32)
        return 0u64
    }
    var started = 0u32
    let ready = unsafe { CPointer<UInt32>(inout started) }
    rawWriteU64(tls + CARRIER_READY, UInt64(ready.toUIntNative()))
    var id = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout id), 0u64, rtFinalizerCarrierMain, tls) } != 0i32) {
        let _ = vmemRelease(tls, CARRIER_BYTES)
        atomicStoreReleaseU32(startedPtr, 0u32)
        return 0u64
    }
    let token = syncEnterSaferegion()
    while (atomicLoadAcquireU32(ready) == 0u32) { let _ = osAddrWait32(ready, 0u32, 0u64) }
    while (atomicLoadAcquireU32(ready) == CARRIER_WAKING) { cpuPause() }
    syncLeaveSaferegion(token)
    if (atomicLoadAcquireU32(ready) == CARRIER_STARTED) {
        g_finalizerThread = id
    } else {
        let _ = unsafe { pthread_join(id, 0u64) }
        atomicStoreReleaseU32(startedPtr, 0u32)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtStopFinalizerCarrier(): Unit {
    zRuntimeSetFinalizerStarter(0u64)
    let id = g_finalizerThread
    if (id != 0u64) {
        zRuntimeSignalReferenceStop()
        let token = syncEnterSaferegion()
        let _ = unsafe { pthread_join(id, 0u64) }
        syncLeaveSaferegion(token)
        g_finalizerThread = 0u64
    }
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_finalizerStarted) }, 0u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtSpawn(fn: UInt64, obj: UInt64, scheduler: UInt64): UInt64 {
    if (scheduler != 0u64) { return schedLiveMccNewCJThread(fn, obj, scheduler) }
    if (obj == 0u64) { return 0u64 }
    return rtSpawnCarrier(fn, obj, stateWordBitsTypeInfoAddr(rawReadU64(obj)))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtSpawnClosure(fn: UInt64, obj: UInt64, scheduler: UInt64, ti: UInt64): UInt64 {
    if (scheduler != 0u64) { return schedLiveMccNewCJThreadNoReturn(fn, obj, scheduler, ti) }
    return rtSpawnCarrier(fn, obj, ti)
}

// The binding frame returns before managed execution. Its FP can be
// below live caller frames, especially on callbacks from a native host.
@When[os == "Linux" && env != "android" && env != "ohos"]
foreign {
    @FastNative
    func pthread_self(): UInt64
    @FastNative
    func pthread_getattr_np(thread: UInt64, attr: UInt64): Int32
    @FastNative
    func pthread_attr_getstack(attr: UInt64, addr: CPointer<UInt64>, size: CPointer<UInt64>): Int32
    @FastNative
    func pthread_attr_destroy(attr: UInt64): Int32
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCarrierStackBounds(): (UInt64, UInt64) {
    var attr = VArray<UInt64, $16>(repeat: 0u64)
    var addr = 0u64
    var size = 0u64
    unsafe {
        let buf = UInt64(CPointer<UInt64>(inout attr).toUIntNative())
        if (pthread_getattr_np(pthread_self(), buf) == 0i32) {
            let rc = pthread_attr_getstack(buf, CPointer<UInt64>(inout addr), CPointer<UInt64>(inout size))
            let _ = pthread_attr_destroy(buf)
            let fp = asmReadFp()
            if (rc == 0i32 && fp >= addr && fp < addr + size) { return (addr, addr + size) }
        }
    }
    return (0u64, asmReadFp())
}

@When[os == "macOS" || os == "iOS"]
foreign {
    @FastNative
    func pthread_self(): UInt64
    @FastNative
    func pthread_get_stackaddr_np(thread: UInt64): UInt64
    @FastNative
    func pthread_get_stacksize_np(thread: UInt64): UInt64
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCarrierStackBounds(): (UInt64, UInt64) {
    let fp = asmReadFp()
    unsafe {
        let th = pthread_self()
        let high = pthread_get_stackaddr_np(th)
        let size = pthread_get_stacksize_np(th)
        if (high > size && size != 0u64) {
            let low = high - size
            if (fp >= low && fp < high) { return (low, high) }
        }
    }
    return (0u64, fp)
}

@When[os == "Windows"]
foreign {
    @FastNative
    func GetCurrentThreadStackLimits(low: CPointer<UInt64>, high: CPointer<UInt64>): Unit
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCarrierStackBounds(): (UInt64, UInt64) {
    let fp = asmReadFp()
    var low = 0u64
    var high = 0u64
    unsafe {
        GetCurrentThreadStackLimits(CPointer<UInt64>(inout low), CPointer<UInt64>(inout high))
    }
    if (low != 0u64 && high > low && fp >= low && fp < high) {
        return (low, high)
    }
    return (0u64, fp)
}

@When[(os != "Linux" || env == "android" || env == "ohos") && os != "macOS" && os != "iOS" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCarrierStackBounds(): (UInt64, UInt64) { return (0u64, asmReadFp()) }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtBindMutator(tls: UInt64): Bool {
    let args = schedLiveCJThreadGetArg()
    var slot = 0u64
    if (args != 0u64) { slot = args + LWT_DATA_OFF_THREAD_OBJ }
    let (stackLow, stackTop) = rtCarrierStackBounds()
    let m = zRuntimeAttach(zRuntimeEnsureHeap(), stackTop, slot, tls + 48u64)
    if (m == 0u64) { return false }
    rawWriteU64(tls, tls + CARRIER_BUFFER)
    rawWriteU64(tls + 8u64, m)
    rawWriteU64(tls + 96u64, zMutatorMasks(m))
    if (stackLow != 0u64 && stackTop > stackLow) {
        let span = stackTop - stackLow
        let margin = if (span >= 1024u64 * 1024u64) { 256u64 * 1024u64 } else { span >> 2u64 }
        let guard = stackLow + margin
        rawWriteU64(tls + 40u64, guard)
        rawWriteU64(tls + CARRIER_STACK_GUARD, guard)
    }
    return true
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtPark(_: UInt64, _: UInt64): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    if (tls == 0u64) { return 0u64 }
    let m = rawReadU64(tls + 8u64)
    if (m != 0u64) { zMutatorPark(m) }
    return m
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtResume(m: UInt64, _: UInt64): UInt64 {
    if (m != 0u64) { zMutatorResume(m) }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSafepoint(tls: UInt64): UInt64 {
    if (tls != 0u64) {
        let m = rawReadU64(tls + 8u64)
        if (m != 0u64) { zMutatorPoll(m) }
    }
    return tls
}

@When[arch == "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtExecuteTask(fn: UInt64, out: UInt64, obj: UInt64, ti: UInt64, tls: UInt64): Unit {
    let _ = unsafe { ExecuteCangjieStub(obj, ti, 0u64, fn, tls, out) }
}

@When[arch != "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtExecuteTask(fn: UInt64, out: UInt64, obj: UInt64, ti: UInt64, tls: UInt64): Unit {
    let _ = unsafe { ExecuteCangjieStub(out, obj, ti, fn, tls, 0u64) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtAttachCarrier(tls: UInt64): Bool {
    if (!rtSetCarrier(tls)) { return false }
    let tid = UInt64(sysGetTid())
    rawWriteU64(tls + 48u64, TLS_DISARMED_POLL_WORD)
    rawWriteU64(tls + 56u64, tid)
    schedAttachCarrier(tls, tls + CARRIER_THREAD, tid)
    if (rtBindMutator(tls)) { return true }
    schedDetachCarrier()
    let _ = rtSetCarrier(0u64)
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtDetachCarrier(tls: UInt64): Unit {
    // Drop per-thread tokens while this carrier still owns its mutator.
    syncReleaseCarrier()
    ehDetachCarrier()
    zRuntimeDetach(rawReadU64(tls + 8u64))
    schedDetachCarrier()
    rawWriteU64(tls + 8u64, 0u64)
    let _ = rtSetCarrier(0u64)
    let _ = vmemRelease(tls, CARRIER_BYTES)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtUninstallCarrier(): Unit {
    rtStopFinalizerCarrier()
    // The bootstrap TLS lives in the API control slab. Unregister its
    // poll and stack before shutdown releases that slab. Before main is
    // prepared the slot still points at the API handshake placeholder.
    let tls = g_rtBootstrapTlsAddr
    if (tls != 0u64) {
        let m = rawReadU64(tls + 8u64)
        if (m != 0u64 && m != UInt64(rtApiMutatorPtr(0u64).toUIntNative())) {
            syncReleaseCarrier()
            ehDetachCarrier()
            zRuntimeDetach(m)
            rawWriteU64(tls + 8u64, 0u64)
        }
    }
    schedDetachCarrier()
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_carrierInstalled) }, 0u32)
    zRuntimeInstallHooks(0u64, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_UNREGISTER_ROOTS, 0u64)
    syncClearRefResolveHook()
    syncClearSaferegionHooks()
    let _ = schedLiveGetTlsHookRegister(0u64)
    let _ = rtSetCarrier(0u64)
    let _ = unsafe { pthread_key_delete(g_carrierKey) }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtAttachForeign(): UInt64 {
    if (unsafe { rtCarrierTls() } != 0u64) { return 0u64 }
    let tls = vmemCommitAnon(CARRIER_BYTES)
    if (tls == 0u64 || !rtAttachCarrier(tls)) { unsafe { abort() } }
    return 1u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtDetachForeign(): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    if (tls == 0u64 || tls == g_rtBootstrapTlsAddr || rawReadU64(tls + CARRIER_FN) != 0u64) {
        return 0u64
    }
    rtDetachCarrier(tls)
    return 1u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtWaitIO(pd: UInt64, event: Int32): Bool {
    let token = syncEnterSaferegion()
    schedCarrierWait(true)
    let ready = schedLiveSchdpollWait(pd, event)
    schedCarrierWait(false)
    syncLeaveSaferegion(token)
    return ready
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MCC_GetJSLambdaAddr(obj: UInt64): UInt64 {
    var current = obj
    while (current != 0u64) {
        if (!rtObjHasWrappedEnv(current)) {
            return rawReadU64(current + 8u64)
        }
        // Two function pointers precede the wrapped environment reference.
        current = zMccReadRefField(current, current + 24u64)
    }
    return 0u64
}

// Macro hosts may install a different libc's thread-exit registrar before
// InitCJRuntime. Keep its key independent of the runtime's disposable key.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCleanForeign(_: UInt64): UInt64 {
    if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_carrierInstalled) }) != 0u32) {
        let _ = unsafe { rtDetachForeign() }
    }
    let _ = unsafe { pthread_setspecific(g_cleanerKey, 0u64) }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MRT_SetForeignThreadCleanerRegistrarV1(registrar: UInt64): Int32 {
    if (registrar == 0u64) { return 1i32 }
    let state = unsafe { CPointer<UInt32>(inout g_cleanerKeyState) }
    while (atomicLoadAcquireU32(state) != 2u32) {
        if (atomicCasValU32(state, 0u32, 1u32) == 0u32) {
            if (unsafe { pthread_key_create(CPointer<CarrierKey>(inout g_cleanerKey), 0u64) } != 0i32) {
                atomicStoreReleaseU32(state, 0u32)
                return 1i32
            }
            atomicStoreReleaseU32(state, 2u32)
        }
    }
    let previous = unsafe { pthread_getspecific(g_cleanerKey) }
    if (previous != 0u64) { return if (previous == registrar) { 0i32 } else { 2i32 } }
    if (unsafe { pthread_setspecific(g_cleanerKey, registrar) } != 0i32) { return 1i32 }
    let cleaner: CFunc<(UInt64) -> UInt64> = rtCleanForeign
    let fn = UInt64(CPointer<Unit>(cleaner).toUIntNative())
    // The registrar locates the owning image by an address inside it.
    if (Int32(asmCallFn3(registrar, fn, 0u64, fn)) != 0i32) {
        let _ = unsafe { pthread_setspecific(g_cleanerKey, 0u64) }
        return 1i32
    }
    return 0i32
}
