// Native callers use the C ABI. Keep the mangled package entries available
// to direct Cangjie calls, including their Unit result slots.
package rt_api

import rt_eh.ehEndCatch
@When[os == "Windows"]
import rt_eh.ehThrowPending
import rt_loader.{loaderGetQualifiedName, loaderLibraryOnLoad, loaderLibraryOnLoadRetainedV1}
import rt_sched.{schedLiveCJThreadGetState, schedLiveIsExclusiveCJThread,
    CJTHREAD_STATE_IDLE, CJTHREAD_STATE_RUNNING, CJTHREAD_STATE_SYSCALL}
import rt_sync.syncEnterSaferegion
import rt_zgc_cycle.{zMccReadGeneric, zMccWriteGeneric}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtGetQualifiedName(ti: CPointer<Unit>, out: CPointer<UInt8>): Unit {
    loaderGetQualifiedName(ti, out)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEndCatch(): Unit { ehEndCatch() }

// std.core.ThreadState.parse takes Int64. Cached descriptors have terminated
// and a thread in a syscall is still running from the language's perspective.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtGetCJThreadState(handle: UInt64): Int64 {
    let state = schedLiveCJThreadGetState(handle)
    if (state == Int32(CJTHREAD_STATE_IDLE)) { return -1 }
    if (state == Int32(CJTHREAD_STATE_SYSCALL)) { return Int64(CJTHREAD_STATE_RUNNING) }
    return Int64(state)
}

// ExclusiveScope tests the full integer register, including on AArch64.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtIsExclusiveCJThread(handle: UInt64): Int32 {
    return if (schedLiveIsExclusiveCJThread(handle)) { 1i32 } else { 0i32 }
}

// The stubs save the unwind context separately and pass false. Only the
// low bit of the internal, slot-indexed safe-region token is a Boolean.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEnterSaferegion(_: Bool): Bool {
    return (syncEnterSaferegion() & 1u64) != 0u64
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtCompleteWindowsExceptionReturn(boundary: UInt64, _: UInt32): Unit {
    // The freestanding unwinder restores its own saved register image.
    // The caller's stack cleanup byte count belongs to the native epilogue.
    let _ = ehThrowPending(boundary)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLibraryOnLoad(address: UInt64, enableGC: Bool): Unit {
    let _ = loaderLibraryOnLoad(address, if (enableGC) { 1u32 } else { 0u32 })
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLibraryOnLoadRetained(address: UInt64, enableGC: Bool, retainer: UInt64): Unit {
    let _ = loaderLibraryOnLoadRetainedV1(address, if (enableGC) { 1u32 } else { 0u32 }, retainer)
}

// CJDirectRuntime's generic field size is unsigned i32. Payload calls
// already arrive widened by the backend.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtReadGeneric(dst: UInt64, obj: UInt64, field: UInt64, size: UInt32): Unit {
    let _ = zMccReadGeneric(dst, obj, field, UInt64(size))
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtWriteGeneric(obj: UInt64, field: UInt64, src: UInt64, size: UInt32): Unit {
    let _ = zMccWriteGeneric(obj, field, src, UInt64(size))
}
