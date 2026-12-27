// Native/managed transition ABI. The unwind context belongs to the carrier,
// including while the platform ABI permits native code to reuse the TLS register.
package rt_api

import rt_eh.{ehContextEnterNative, ehContextEnterManaged, ehUpdateContext, ehExchangeN2C}
import rt_mem.{rawReadU64, rawWriteU64}
import rt_asm.{asmReadSp}
import rt_sched.{schedLiveHasStableStack, schedLiveSetStackGrow, schedLiveStackBaseAddrGet, schedLiveStackGrow}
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
func rtLeaveC2N(token: UInt64, _: UInt64): UInt64 {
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
@FastNative
foreign func abort(): Unit

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtGrowTo(low: UInt64): UInt64 {
    let base = schedLiveStackBaseAddrGet()
    if (base <= low || !schedLiveHasStableStack() || schedLiveStackGrow(base - low) != 0) {
        unsafe { abort() }
    }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtStackGrow(frame: UInt64, size: UInt32, _: UInt64): UInt64 {
    let top = if (frame != 0u64) { frame } else { asmReadSp() }
    return rtGrowTo(top - UInt64(size))
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEntryGrow(_: UInt64, low: UInt64, _: UInt64, _: UInt64): UInt64 {
    return rtGrowTo(low)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtFreeOldStack(delta: UInt64): UInt64 {
    if (delta != 0u64) { unsafe { abort() } }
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
