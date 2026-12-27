// Standalone ELF runtime: one POSIX carrier per task when no M:N scheduler
// was supplied. No managed allocation or pinned register is available on
// entry from pthread_create.
package rt_api

import rt_asm.{asmReadFp}
import rt_mem.{rawReadU64, rawWriteU64, atomicLoadAcquireU64, atomicStoreReleaseU64}
import rt_sys.{sysGetTid, sysSchedYield, vmemCommitAnon, vmemRelease}
import rt_sync.{
    syncEnterSaferegion, syncLeaveSaferegion, syncSetSaferegionHooks, syncClearSaferegionHooks,
    syncReleaseCarrier, syncSetRefResolveHook, syncClearRefResolveHook
}
import rt_eh.{ehDetachCarrier}
import rt_obj.{stateWordBitsTypeInfoAddr}
import rt_sched.{
    schedInstallCarrierIO, schedLiveSchdpollWait, schedLiveGetTlsHookRegister,
    schedAttachCarrier, schedLiveCJThreadGetArg, LWT_DATA_OFF_THREAD_OBJ,
    schedLiveMccNewCJThread, schedLiveMccNewCJThreadNoReturn, TLS_DISARMED_POLL_WORD
}
import rt_zgc_cycle.{
    zMccReadRefField, zRuntimeEnsureHeap, zRuntimeCurrentMutator, zMccCreateExportHandle, zMccGetExportedRef,
    zMccRemoveExportedRef, Z_INVALID_EXPORT_HANDLE, zRuntimeDetach, zRootSet, zMutatorPark,
    zMutatorResume, zMutatorPoll, zMutatorMasks, zBindCarrierStack
}

@FastNative
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, start: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@FastNative
foreign func pthread_detach(id: UInt64): Int32

@FastNative
foreign func ExecuteCangjieStub(a0: UInt64, a1: UInt64, a2: UInt64, fn: UInt64, tls: UInt64, sret: UInt64): UInt64

@FastNative
foreign func pthread_key_delete(key: UInt32): Int32
@FastNative
foreign func pthread_key_create(key: CPointer<UInt32>, destructor: UInt64): Int32
@FastNative
foreign func pthread_setspecific(key: UInt32, value: UInt64): Int32
@FastNative
foreign func pthread_getspecific(key: UInt32): UInt64

var g_carrierKey: UInt32 = 0u32

// Native frames are free to reuse the managed TLS register. Resolve the
// binding independently of that register on re-entry and after C2R calls.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func rtCarrierTls(): UInt64 {
    return unsafe { pthread_getspecific(g_carrierKey) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtInstallCarrier(tls: UInt64): Bool {
    if (unsafe { pthread_key_create(CPointer<UInt32>(inout g_carrierKey), 0u64) } != 0i32) {
        return false
    }
    if (!schedInstallCarrierIO() || !syncSetRefResolveHook(rtResolveField, 0u64)) { return false }
    let getter: CFunc<() -> UInt64> = rtCarrierTls
    let _ = schedLiveGetTlsHookRegister(UInt64(CPointer<Unit>(getter).toUIntNative()))
    return unsafe { pthread_setspecific(g_carrierKey, tls) } == 0i32 && syncSetSaferegionHooks(rtPark, rtResume, 0u64)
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
const CARRIER_THREAD: UInt64 = 512u64
const CARRIER_BYTES: UInt64 = 4096u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCarrierStart(tls: UInt64): UInt64 {
    let ready = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(rawReadU64(tls + CARRIER_READY))) }
    if (!rtAttachCarrier(tls)) {
        atomicStoreReleaseU64(ready, 2u64)
        let _ = zMccRemoveExportedRef(rawReadU64(tls + CARRIER_OBJ))
        let _ = vmemRelease(tls, CARRIER_BYTES)
        return 0u64
    }
    let m = rawReadU64(tls + 8u64)
    let handle = rawReadU64(tls + CARRIER_OBJ)
    let obj = zMccGetExportedRef(handle)
    let ti = rawReadU64(tls + CARRIER_TI)
    zRootSet(m, 0u64, obj)
    let _ = zMccRemoveExportedRef(handle)
    atomicStoreReleaseU64(ready, 1u64)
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
    var started = 0u64
    let ready = unsafe { CPointer<UInt64>(inout started) }
    rawWriteU64(tls + CARRIER_READY, UInt64(ready.toUIntNative()))
    var id = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout id), 0u64, rtCarrierStart, tls) } != 0i32) {
        let _ = zMccRemoveExportedRef(handle)
        let _ = vmemRelease(tls, CARRIER_BYTES)
        return 0u64
    }
    let _ = unsafe { pthread_detach(id) }
    let token = syncEnterSaferegion()
    while (atomicLoadAcquireU64(ready) == 0u64) { let _ = sysSchedYield() }
    syncLeaveSaferegion(token)
    // Thread.setRuntimeCJThreadHandle reads the CJThread layout from
    // this handle. Future.execute waits for the parent to publish its id.
    return if (atomicLoadAcquireU64(ready) == 1u64) { tls + CARRIER_THREAD } else { 0u64 }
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

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtBindMutator(tls: UInt64): Bool {
    let m = zRuntimeCurrentMutator(zRuntimeEnsureHeap())
    if (m == 0u64) { return false }
    zBindCarrierStack(m, asmReadFp(), schedLiveCJThreadGetArg() + LWT_DATA_OFF_THREAD_OBJ, tls + 48u64)
    rawWriteU64(tls, tls + CARRIER_BUFFER)
    rawWriteU64(tls + 8u64, m)
    rawWriteU64(tls + 96u64, zMutatorMasks(m))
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
    if (unsafe { pthread_setspecific(g_carrierKey, tls) } != 0i32) { return false }
    let tid = UInt64(sysGetTid())
    rawWriteU64(tls + 48u64, TLS_DISARMED_POLL_WORD)
    rawWriteU64(tls + 56u64, tid)
    schedAttachCarrier(tls, tls + CARRIER_THREAD, tid)
    if (rtBindMutator(tls)) { return true }
    let _ = unsafe { pthread_setspecific(g_carrierKey, 0u64) }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtDetachCarrier(tls: UInt64): Unit {
    zRuntimeDetach(rawReadU64(tls + 8u64))
    syncReleaseCarrier()
    ehDetachCarrier()
    let _ = unsafe { pthread_setspecific(g_carrierKey, 0u64) }
    let _ = vmemRelease(tls, CARRIER_BYTES)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtUninstallCarrier(): Unit {
    syncClearRefResolveHook()
    syncClearSaferegionHooks()
    let _ = schedLiveGetTlsHookRegister(0u64)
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
    let ready = schedLiveSchdpollWait(pd, event)
    syncLeaveSaferegion(token)
    return ready
}
