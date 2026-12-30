// Layer 3c (`rt_eh`) — Off-heap per-thread `ExceptionWrapper` registry & throw/catch state.
//
// C++ anchors:
//   - `Exception/Exception.h:42-115` (`ExceptionWrapper`)
//   - `Exception/ExceptionManager.cpp` (`MCC_GetExceptionWrapper`, `MCC_ThrowException`,
//      `MCC_PostThrowException`, `MCC_FillInStackTrace`)
//
// Zero managed heap allocation, zero libc, 100% `@NoHeapAlloc` & `--freestanding`-clean.

package rt_eh

import rt_asm.{asmReadFp, asmRtRootSlot, RT_ROOT_SLOT_EH_TABLE}
import rt_sys.{sysMmap, sysMunmap, sysCarrierTid, sysCarrierTls, TLD_OFFSET_EH_WRAPPER, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasValU64,
    rawReadU64,
    rawWriteU64,
    rawMemZero
}

public const EH_MAX_THREADS: Int64 = 8192
public const EH_MAX_TRACE_FRAMES: Int64 = 64

// Per-thread `ExceptionWrapper` slot layout (640 bytes = 128B header + 64 * 8B trace PCs):
public const EH_SLOT_OFF_TID: UInt64 = 0u64
public const EH_SLOT_OFF_EX_REF: UInt64 = 8u64
public const EH_SLOT_OFF_IS_CAUGHT: UInt64 = 16u64
public const EH_SLOT_OFF_TYPE_INDEX: UInt64 = 24u64
public const EH_SLOT_OFF_LANDING_PAD: UInt64 = 32u64
public const EH_SLOT_OFF_THROWING_OOME: UInt64 = 40u64
public const EH_SLOT_OFF_FATAL: UInt64 = 48u64
public const EH_SLOT_OFF_TOP_MANAGED_PC: UInt64 = 56u64
public const EH_SLOT_OFF_THROW_COUNT: UInt64 = 64u64
public const EH_SLOT_OFF_TRACE_COUNT: UInt64 = 72u64
const EH_SLOT_OFF_INIT_RETURN: UInt64 = 80u64
const EH_SLOT_OFF_SOF_PENDING: UInt64 = 88u64
const EH_SLOT_OFF_APPLY_FP: UInt64 = 96u64
const EH_SLOT_OFF_RETHROW_C2R: UInt64 = 104u64
public const EH_SLOT_OFF_TRACE_PCS: UInt64 = 128u64
const EH_SAVED_CONTEXT: UInt64 = 640u64
public const EH_SLOT_BYTES: UInt64 = 896u64

const EH_TABLE_HDR_BYTES: UInt64 = 64u64
const EH_TABLE_OFF_LOCK: UInt64 = 0u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func ehTableLock(tbl: UInt64): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(tbl + EH_TABLE_OFF_LOCK)) }
}

// Lock-free CAS publish on `.bss` slot; losing racer unmaps its candidate mapping.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func ehTableGet(): UInt64 {
    let rootSlot = asmRtRootSlot(RT_ROOT_SLOT_EH_TABLE)
    let cur = atomicLoadAcquireU64(rootSlot)
    if (cur != 0u64) {
        return cur
    }
    let total = EH_TABLE_HDR_BYTES + UInt64(EH_MAX_THREADS) * EH_SLOT_BYTES
    let pages = (total + 4095u64) & !4095u64
    let r = sysMmap(0u64, pages, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    if (r.isErr()) {
        return 0u64
    }
    let base = r.valU64()
    futexMutexInit(ehTableLock(base))
    rawWriteU64(base + 8u64, UInt64(EH_MAX_THREADS))
    let prev = atomicCasValU64(rootSlot, 0u64, base)
    if (prev == 0u64) {
        return base
    }
    let _ = sysMunmap(base, pages)
    return prev
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func ehCurrentTid(): UInt64 {
    let raw = sysCarrierTid()
    if (raw <= 0i32) { return 0u64 }
    return UInt64(Int64(raw))
}

// Returns the calling thread's `ExceptionWrapper` slot address (allocates one on first access).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehGetThreadWrapper(): UInt64 {
    let carrier = sysCarrierTls()
    if (carrier != 0u64) {
        let cached = rawReadU64(carrier + TLD_OFFSET_EH_WRAPPER)
        if (cached != 0u64) {
            return cached
        }
    }
    let tbl = ehTableGet()
    if (tbl == 0u64) {
        return 0u64
    }
    let tid = ehCurrentTid()
    if (tid == 0u64) {
        return 0u64
    }
    let lock = ehTableLock(tbl)
    futexMutexLock(lock)
    var freeIdx: Int64 = -1
    var i: Int64 = 0
    while (i < EH_MAX_THREADS) {
        let slot = tbl + EH_TABLE_HDR_BYTES + UInt64(i) * EH_SLOT_BYTES
        let slotTid = rawReadU64(slot + EH_SLOT_OFF_TID)
        if (slotTid == tid) {
            if (carrier != 0u64) {
                rawWriteU64(carrier + TLD_OFFSET_EH_WRAPPER, slot)
            }
            futexMutexUnlock(lock)
            return slot
        }
        if (slotTid == 0u64 && freeIdx < 0) {
            freeIdx = i
        }
        i = i + 1
    }
    if (freeIdx < 0) {
        futexMutexUnlock(lock)
        return 0u64
    }
    let slot = tbl + EH_TABLE_HDR_BYTES + UInt64(freeIdx) * EH_SLOT_BYTES
    rawMemZero(slot, EH_SLOT_BYTES)
    atomicStoreReleaseU64(unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(slot + EH_SLOT_OFF_TID)) }, tid)
    if (carrier != 0u64) {
        rawWriteU64(carrier + TLD_OFFSET_EH_WRAPPER, slot)
    }
    futexMutexUnlock(lock)
    return slot
}

// Records a thrown exception on the current thread, captures the live managed stack trace
// via frame-pointer walk, and resolves the first frame with an LSDA landingpad (if any).
// Returns the landingpad address (0 if uncaught / no LSDA handler on stack).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehRecordThrow(exRef: UInt64): UInt64 {
    let wrapper = ehGetThreadWrapper()
    if (wrapper == 0u64) {
        return 0u64
    }
    rawWriteU64(wrapper + EH_SLOT_OFF_EX_REF, exRef)
    rawWriteU64(wrapper + EH_SLOT_OFF_IS_CAUGHT, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_LANDING_PAD, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_THROW_COUNT, rawReadU64(wrapper + EH_SLOT_OFF_THROW_COUNT) + 1u64)

    let pcsAddr = wrapper + EH_SLOT_OFF_TRACE_PCS
    let fp = asmReadFp()
    let n = unwindCapturePcs(fp, pcsAddr, EH_MAX_TRACE_FRAMES, true)
    rawWriteU64(wrapper + EH_SLOT_OFF_TRACE_COUNT, UInt64(n))
    if (n > 0) {
        rawWriteU64(wrapper + EH_SLOT_OFF_TOP_MANAGED_PC, rawReadU64(pcsAddr))
    } else {
        rawWriteU64(wrapper + EH_SLOT_OFF_TOP_MANAGED_PC, 0u64)
    }

    // Walk captured frames looking for the first LSDA landingpad
    var i: Int64 = 0
    while (i < n) {
        let pc = rawReadU64(pcsAddr + UInt64(i) * 8u64)
        let res = ehLookupLandingPad(pc, 0u64)
        if (res.hasLandingPad) {
            let lp = UInt64(res.landingPad)
            rawWriteU64(wrapper + EH_SLOT_OFF_LANDING_PAD, lp)
            rawWriteU64(wrapper + EH_SLOT_OFF_TYPE_INDEX, res.typeIndex)
            rawWriteU64(wrapper + EH_SLOT_OFF_IS_CAUGHT, if (res.isCaught) { 1u64 } else { 0u64 })
            return lp
        }
        i = i + 1
    }
    return 0u64
}

// Clears active exception state after catch (`MCC_PostThrowException`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehClearWrapper(wrapper: UInt64): Unit {
    if (wrapper == 0u64) {
        return
    }
    rawWriteU64(wrapper + EH_SLOT_OFF_EX_REF, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_IS_CAUGHT, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_TYPE_INDEX, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_LANDING_PAD, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_THROWING_OOME, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_FATAL, 0u64)
    rawWriteU64(wrapper + EH_SLOT_OFF_TRACE_COUNT, 0u64)
}

// `CompilerCalls.cpp:790` (`CJ_MCC_EndCatch` / `MCC_EndCatch`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func ehEndCatch(): Unit {
    ehReArmStackGuard(sysCarrierTls())
}

// `CompilerCalls.cpp:3154` (`__ccc_personality_v0`: Cangjie frame LSDA personality anchor).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func ehPersonalityV0(): Int32 {
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ehDetachCarrier(): Unit {
    let carrier = sysCarrierTls()
    if (carrier != 0u64) {
        rawWriteU64(carrier + TLD_OFFSET_EH_WRAPPER, 0u64)
    }
    let tbl = atomicLoadAcquireU64(asmRtRootSlot(RT_ROOT_SLOT_EH_TABLE))
    if (tbl == 0u64) { return }
    let tid = ehCurrentTid()
    if (tid == 0u64) { return }
    let lock = ehTableLock(tbl)
    futexMutexLock(lock)
    var i = 0i64
    while (i < EH_MAX_THREADS) {
        let slot = tbl + EH_TABLE_HDR_BYTES + UInt64(i) * EH_SLOT_BYTES
        if (rawReadU64(slot + EH_SLOT_OFF_TID) == tid) {
            rawWriteU64(slot + EH_SLOT_OFF_EX_REF, 0u64)
            atomicStoreReleaseU64(unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(slot + EH_SLOT_OFF_TID)) }, 0u64)
            break
        }
        i += 1
    }
    futexMutexUnlock(lock)
}
