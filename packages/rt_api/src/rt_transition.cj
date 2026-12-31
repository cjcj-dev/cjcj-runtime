// Native/managed transition ABI. The unwind context belongs to the carrier,
// including while the platform ABI permits native code to reuse the TLS register.
package rt_api

import rt_eh.{ehContextEnterNative, ehContextEnterManaged, ehUpdateContext, ehExchangeN2C, ehRaiseStackOverflowObject}
import rt_mem.{rawReadU64, rawWriteU64}
import rt_sys.{vmemCommitAnon, vmemRelease}
import rt_asm.{cjTrap, asmReadSp}
import rt_sched.{schedLiveHasStableStack, schedLiveSetStackGrow, schedLiveStackBaseAddrGet, schedLiveStackGrow,
    schedLiveStackSizeGet, schedLiveStackSizeForLow, schedLiveStackReversedGet}
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion, syncIsCurrentThreadInSaferegion}

const CARRIER_CONTEXT: UInt64 = 352u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSaveC2N(pc: UInt64, fa: UInt64, tls: UInt64): UInt64 {
    if (tls == 0u64) { return 0u64 }
    return ehContextEnterNative(tls + CARRIER_CONTEXT, pc, fa)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtDeleteC2N(tls: UInt64): UInt64 {
    if (tls == 0u64) { return 0u64 }
    return ehContextEnterManaged(tls + CARRIER_CONTEXT)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEnterC2N(pc: UInt64, fa: UInt64, tls: UInt64): UInt64 {
    let _ = unsafe { rtSaveC2N(pc, fa, tls) }
    return syncEnterSaferegion()
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLeaveC2N(token: UInt64, previousTop: UInt64): UInt64 {
    rtRestoreUiStack(previousTop)
    syncLeaveSaferegion(token)
    let tls = unsafe { rtCarrierTls() }
    let _ = unsafe { rtDeleteC2N(tls) }
    return tls
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtLeaveNative(): UInt64 {
    if (!syncIsCurrentThreadInSaferegion()) { return 0u64 }
    syncLeaveSaferegion(1u64)
    return 1u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSaveN2C(fa: UInt64): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    return ehExchangeN2C(tls + CARRIER_CONTEXT, fa, true)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtRestoreN2C(fa: UInt64): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    return ehExchangeN2C(tls + CARRIER_CONTEXT, fa, false)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtUpdateUw(pc: UInt64, fa: UInt64, status: UInt32, tls: UInt64): UInt64 {
    return ehUpdateContext(tls + CARRIER_CONTEXT, pc, fa, status)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtPinNativeStack(enable: Bool): UInt64 {
    if (schedLiveHasStableStack()) { return 0u64 }
    return schedLiveSetStackGrow(enable)
}

// Standalone carriers use fixed-address stacks. Never treat a failure
// code as a stack displacement: the assembly stub adds it to SP and FP.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtExtendStack(low: UInt64): Bool {
    if (!schedLiveHasStableStack()) { return false }
    // Keep the overflow handler's margin committed after every growth.
    var target = 0u64
    let out = UInt64(unsafe { CPointer<UInt64>(inout target).toUIntNative() })
    if (!schedLiveStackSizeForLow(schedLiveStackSizeGet(), schedLiveStackBaseAddrGet(),
        low, schedLiveStackReversedGet(), out) || target > 8u64 * 1024u64 * 1024u64 ||
        schedLiveStackGrow(target) != 0) { return false }
    let tls = unsafe { rtCarrierTls() }
    rawWriteU64(tls + CARRIER_STACK_GUARD, rawReadU64(tls + 40u64))
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtGrowTo(low: UInt64): UInt64 {
    if (!rtExtendStack(low)) {
        cjTrap()
    }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtC2nTryGrowStack(sp: UInt64, cpStackSize: UInt64): UInt64 {
    if (cpStackSize > 0xffff_ffff_ffff_ffffu64 - 16u64 || sp <= cpStackSize + 16u64) { return 0u64 }
    let low = sp - cpStackSize - 16u64
    return if (rtExtendStack(low)) { 1u64 } else { 0u64 }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtStackGrow(frame: UInt64, size: UInt32, _: UInt64): UInt64 {
    let top = if (frame != 0u64) { frame } else { asmReadSp() }
    let low = top - UInt64(size)
    if (rtExtendStack(low)) {
        return 0u64
    }
    let tls = unsafe { rtCarrierTls() }
    if (tls != 0u64) {
        // Temporarily disarm stack guard so StackOverflowError construction and
        // unwinding can run in the reserved margin; ehPrepareTransfer /
        // ehMccPostThrowException re-arms it once SP is above the saved guard.
        let curGuard = rawReadU64(tls + 40u64)
        if (curGuard != 0u64) { rawWriteU64(tls + CARRIER_STACK_GUARD, curGuard) }
        rawWriteU64(tls + 40u64, 0u64)
        if (ehRaiseStackOverflowObject(tls) != 0u64) {
            return 0xFFFF_FFFF_FFFF_FFFFu64
        }
    }
    cjTrap()
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEntryGrow(_: UInt64, low: UInt64, _: UInt64, _: UInt64): UInt64 {
    return rtGrowTo(low)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtFreeOldStack(delta: UInt64): UInt64 {
    if (delta != 0u64) { cjTrap() }
    return 0u64
}

const CARRIER_GROW_REQUEST: UInt64 = 448u64
const ENTRY_ARMED: UInt64 = 1u64

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtArmEntry(): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    rawWriteU64(tls + CARRIER_GROW_REQUEST, ENTRY_ARMED)
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtTakeEntry(): UInt64 {
    let slot = unsafe { rtCarrierTls() } + CARRIER_GROW_REQUEST
    let value = rawReadU64(slot)
    rawWriteU64(slot, 0u64)
    return if (value == ENTRY_ARMED) { 0u64 } else { value }
}

// OHOS switches between UI and managed stacks on nested C2N / N2C calls.
// The chain belongs to this carrier. A zero head means no separate UI stack.
@When[env == "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_GetUIThreadStackTop(): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    if (tls == 0u64) { return 0u64 }
    let node = rawReadU64(tls + 456u64)
    return if (node == 0u64) { 0u64 } else { rawReadU64(node) }
}

@When[env == "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_PushUIThreadStackTop(top: UInt64): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    if (tls == 0u64 || top == 0u64) { return 0u64 }
    let node = vmemCommitAnon(16u64)
    if (node == 0u64) { cjTrap() }
    rawWriteU64(node, top)
    rawWriteU64(node + 8u64, rawReadU64(tls + 456u64))
    rawWriteU64(tls + 456u64, node)
    return top
}

@When[env == "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_PopUIThreadStackTop(): UInt64 {
    let tls = unsafe { rtCarrierTls() }
    if (tls == 0u64) { return 0u64 }
    let node = rawReadU64(tls + 456u64)
    if (node == 0u64) { return 0u64 }
    rawWriteU64(tls + 456u64, rawReadU64(node + 8u64))
    let _ = vmemRelease(node, 16u64)
    return 0u64
}

@When[env == "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func MRT_UpdateStackTop(top: UInt64): UInt64 {
    let previous = unsafe { CJ_GetUIThreadStackTop() }
    if (previous != 0u64) { let _ = unsafe { CJ_PushUIThreadStackTop(top) } }
    return previous
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func MRT_GetStubCallerFrameAddress(frame: UInt64): UInt64 {
    return rawReadU64(frame)
}

@When[env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtRestoreUiStack(previous: UInt64): Unit {
    if (previous != 0u64) { let _ = unsafe { CJ_PopUIThreadStackTop() } }
}

@When[env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtRestoreUiStack(_: UInt64): Unit {}
