// Runtime services for rt_loader. The loader also runs in image constructors,
// before the carrier and heap exist, so publish these only at runtime boot.
package rt_api

import rt_asm.{cjTrap, asmCallFn3WithTls}
import rt_eh.{ehGetImplicitExceptionRaiser, ehCallInitializer}
import rt_sched.{TLD_OFF_CJTHREAD, TLD_OFF_MUTATOR}
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}
import rt_loader.*
import rt_mem.{rawReadU64, rawReadU32}
import rt_sys.{osDlopen, osDlsym, osDlclose, sysCarrierTid}
import rt_zgc.zGlobalsIsHeapAddress
import rt_zgc_cycle.{
    zMccNewObject, zMccNewArray64, zMccNewArray, zMccReadRefField, zMccWriteRefField,
    zMccReadStaticRef, zMccWriteStaticRef, zMccWriteStructField, zRuntimePinArray
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderHook(index: UInt64, fn: CFunc<(UInt64, UInt64, UInt64) -> UInt64>): Unit {
    let _ = loaderSetRuntimeHook(index, UInt64(CPointer<Unit>(fn).toUIntNative()))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtInstallLoaderHooks(): Bool {
    if (loaderRegistry() == 0u64) { return false }
    rtLoaderHook(LOADER_HOOK_ALLOC_OBJECT, rtLoaderObject)
    rtLoaderHook(LOADER_HOOK_ALLOC_ARRAY, rtLoaderArray)
    rtLoaderHook(LOADER_HOOK_OOP_LOAD, rtLoaderLoad)
    rtLoaderHook(LOADER_HOOK_OOP_STORE, rtLoaderStore)
    rtLoaderHook(LOADER_HOOK_VALUE_COPY, rtLoaderCopy)
    rtLoaderHook(LOADER_HOOK_DLSYM, rtLoaderSymbol)
    rtLoaderHook(LOADER_HOOK_DLCLOSE, rtLoaderClose)
    rtLoaderHook(LOADER_HOOK_CURRENT_THREAD, rtLoaderThread)
    rtLoaderHook(LOADER_HOOK_EXEC_INIT_FUNC, rtLoaderInit)
    rtLoaderHook(LOADER_HOOK_EXEC_ANNOT_FUNC, rtLoaderAnnotations)
    rtLoaderHook(LOADER_HOOK_PIN_ARRAY, rtLoaderPin)
    rtLoaderHook(LOADER_HOOK_THROW_EXCEPTION, rtLoaderThrow)
    rtLoaderHook(LOADER_HOOK_IS_HEAP_ADDR, rtLoaderIsHeap)
    rtLoaderHook(LOADER_HOOK_EXEC_GENERIC_FN, rtLoaderGeneric)
    rtLoaderHook(LOADER_HOOK_ABORT, rtLoaderAbort)
    rtLoaderHook(LOADER_HOOK_DLOPEN, rtLoaderOpen)
    rtLoaderHook(LOADER_HOOK_ENTER_SAFE, rtLoaderEnterSafe)
    rtLoaderHook(LOADER_HOOK_LEAVE_SAFE, rtLoaderLeaveSafe)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtUninstallLoaderHooks(): Unit {
    var i = 0u64
    while (i < LOADER_HOOK_COUNT) {
        let _ = loaderSetRuntimeHook(i, 0u64)
        i += 1u64
    }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderOpen(path: UInt64, _: UInt64, _: UInt64): UInt64 {
    return osDlopen(path)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderSymbol(handle: UInt64, symbol: UInt64, _: UInt64): UInt64 {
    return osDlsym(handle, symbol)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderClose(handle: UInt64, _: UInt64, _: UInt64): UInt64 {
    return UInt64(Int64(osDlclose(handle)))
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderThread(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    if (tls != 0u64) {
        let thread = rawReadU64(tls + TLD_OFF_CJTHREAD)
        if (thread != 0u64) { return thread }
    }
    return UInt64(sysCarrierTid())
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderObject(ti: UInt64, size: UInt64, _: UInt64): UInt64 {
    return zMccNewObject(ti, UInt32(size))
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderArray(ti: UInt64, count: UInt64, width: UInt64): UInt64 {
    if (width == 8u64) { return zMccNewArray64(ti, Int64(count)) }
    return zMccNewArray(ti, Int64(count))
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderIsHeap(addr: UInt64, _: UInt64, _: UInt64): UInt64 {
    return if (zGlobalsIsHeapAddress(addr)) { 1u64 } else { 0u64 }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderPin(array: UInt64, enter: UInt64, _: UInt64): UInt64 {
    zRuntimePinArray(array, enter != 0u64)
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderLoad(obj: UInt64, field: UInt64, _: UInt64): UInt64 {
    if (obj == 0u64) { return zMccReadStaticRef(field) }
    return zMccReadRefField(obj, field)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderStore(obj: UInt64, field: UInt64, value: UInt64): UInt64 {
    if (obj == 0u64) { return zMccWriteStaticRef(value, field) }
    return zMccWriteRefField(value, obj, field)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderCopy(dst: UInt64, src: UInt64, ti: UInt64): UInt64 {
    let size = UInt64(rawReadU32(ti + TI_OFF_INSTANCE_SIZE))
    return zMccWriteStructField(dst, dst, size, src, size, rawReadU64(ti + TI_OFF_GCTIB))
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderInit(fn: UInt64, _: UInt64, _: UInt64): UInt64 {
    // InitCJLibrary can run before the first RunCJTask.
    let tls = unsafe { rtCarrierTls() }
    if (!rtEnsureMutator(tls)) { return 1u64 }
    let resumeNative = unsafe { rtLeaveNative() }
    let result = ehCallInitializer(fn, tls)
    if (resumeNative != 0u64) { let _ = syncEnterSaferegion() }
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEnsureMutator(tls: UInt64): Bool {
    if (tls == 0u64) { return false }
    if (tls == g_rtBootstrapTlsAddr && rawReadU64(tls + TLD_OFF_MUTATOR) ==
        UInt64(rtApiMutatorPtr(0u64).toUIntNative())) {
        return rtBindMutator(tls)
    }
    return true
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderAnnotations(fn: UInt64, out: UInt64, _: UInt64): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    if (tls == 0u64) { return 1u64 }
    // The hidden result pointer is x8 on AArch64 and argument zero on x64.
    rtExecuteTask(fn, out, 0u64, 0u64, tls)
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderGeneric(fn: UInt64, count: UInt64, args: UInt64): UInt64 {
    return asmCallFn3WithTls(fn, count, args, 0u64, unsafe { rtCarrierTls() })
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderThrow(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let raiser = ehGetImplicitExceptionRaiser()
    if (raiser == 0u64) { cjTrap() }
    // ExceptionManager::INCOMP expects a C string, not an image header.
    var msg: VArray<UInt8, $21> = [73, 110, 99, 111, 109, 112, 97, 116, 105, 98, 108, 101, 32, 112, 97, 99, 107, 97, 103, 101, 0]
    let p = UInt64(unsafe { CPointer<UInt8>(inout msg).toUIntNative() })
    return asmCallFn3WithTls(raiser, 3u64, p, 0u64, unsafe { rtCarrierTls() })
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderAbort(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    loaderReportInitFailure()
    unsafe { exit(70i32) }
    return 70u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderEnterSafe(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return syncEnterSaferegion()
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLoaderLeaveSafe(token: UInt64, _: UInt64, _: UInt64): UInt64 {
    syncLeaveSaferegion(token)
    return 0u64
}
