// Process-lifetime side tables for TypeInfoManager. The compiler owns the
// bitmap/tag at TypeInfo+80. Never treat it as a native descriptor pointer.
package rt_loader

import rt_mem.{atomicCasValU64, atomicFetchAddU64, atomicStoreReleaseU64}
import rt_sys.sysCarrierTid

// Lower to LLVM atomics in freestanding builds (mov on x64, ldar on arm64).
@Intrinsic
func ptrAtomicLoad<T>(ptr: CPointer<T>, order: Int32): T where T <: CType

// Zero-filled native storage. The first cache line holds the epoch.
// 16384 dispatch and 16384 short generic slots of 8 words, followed
// by 16384 subtype slots of 4 words. No pointer into an evictable map.
var g_timSlots = VArray<UInt64, $327688>(repeat: 0u64)

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSlots(): UInt64 {
    unsafe { return UInt64(CPointer<UInt64>(inout g_timSlots).toUIntNative()) }
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timAcquire(addr: UInt64): UInt64 {
    return ptrAtomicLoad<UInt64>(timU64Ptr(addr), 2i32)
}

// 0 = empty, 1 = claimed, >=2 = published epoch. Each slot is filled
// at most once per epoch. A delayed writer cannot claim a newer stamp.
// An acquire of any replaced field observes the claim preceding its
// release store, so the second stamp load cannot accept mixed payloads.
const TIM_OFF_READERS: UInt64 = 152u64
const TIM_CACHE_COUNT: UInt64 = 16384u64
const TIM_PROBES: UInt64 = 4u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func timEpoch(): UInt64 {
    return timAcquire(timSlots()) + 2u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timInvalidate(): Unit {
    let _ = atomicFetchAddU64(timU64Ptr(timSlots()), 1u64)
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timCacheHash(ti: UInt64, target: UInt64, index: UInt64): UInt64 {
    // Use a byte offset, so the hot probe needs only scaled adds
    // and a mask. Spread adjacent method indices over different sets.
    return ti * 4u64 + target * 2u64 + index * 0x9e3779b9u64
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timDispatchSlot(hash: UInt64): UInt64 {
    return timSlots() + 64u64 + (hash & ((TIM_CACHE_COUNT - 1u64) * 64u64))
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSubtypeSlot(hash: UInt64): UInt64 {
    return timSlots() + 64u64 + TIM_CACHE_COUNT * 128u64 + ((hash >> 1u64) & ((TIM_CACHE_COUNT - 1u64) * 32u64))
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timGenericSlot(hash: UInt64): UInt64 {
    return timSlots() + 64u64 + TIM_CACHE_COUNT * 64u64 + (hash & ((TIM_CACHE_COUNT - 1u64) * 64u64))
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timShortHash(tt: UInt64, a: UInt64, b: UInt64): UInt64 {
    return (tt * 2u64 + a * 4u64) ^ b
}

// Only the constructing thread may see unfinished recursive shells, even
// when they already have an ID for interning. Never memoize those answers.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timCacheable(mgr: UInt64, ti: UInt64, target: UInt64): Bool {
    if (ti == 0u64 || target == 0u64 || tiIsGeneric(ti) || tiIsGeneric(target) ||
        timTiUuid(ti) == 0u32 || timTiUuid(target) == 0u32) { return false }
    let owner = timAcquire(mgr + TIM_OFF_BUILD_OWNER)
    return owner == 0u64 || owner != UInt64(sysCarrierTid())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timCacheFill(slot: UInt64, epoch: UInt64, ti: UInt64, target: UInt64,
    value: UInt64, dispatch: Bool, index: UInt64, outer: UInt64): Unit {
    let stamp = timAcquire(slot)
    if (stamp == 1u64 || stamp >= epoch || atomicCasValU64(timU64Ptr(slot), stamp, 1u64) != stamp) {
        return
    }
    atomicStoreReleaseU64(timU64Ptr(slot + 8u64), ti)
    atomicStoreReleaseU64(timU64Ptr(slot + 16u64), target)
    atomicStoreReleaseU64(timU64Ptr(slot + 24u64), value)
    if (dispatch) {
        atomicStoreReleaseU64(timU64Ptr(slot + 32u64), index)
        atomicStoreReleaseU64(timU64Ptr(slot + 40u64), outer)
    }
    atomicStoreReleaseU64(timU64Ptr(slot), epoch)
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timMatch(slot: UInt64, ti: UInt64, target: UInt64): Bool {
    return timAcquire(slot + 8u64) == ti && timAcquire(slot + 16u64) == target
}

// Probe only resident words. In particular, do not follow an ExtensionData*
// or touch a possibly unloaded image to validate a hit.
@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderGetMTableAndOuterTI(ti: UInt64, itf: UInt64, index: UInt64, out: UInt64): UInt64 {
    let epoch = timEpoch()
    let hash = timCacheHash(ti, itf, index)
    var probe = 0u64
    while (probe < TIM_PROBES) {
        let slot = timDispatchSlot(hash + probe * 64u64)
        if (timAcquire(slot) != epoch) { break }
        if (timMatch(slot, ti, itf) && timAcquire(slot + 32u64) == index) {
            let table = timAcquire(slot + 24u64)
            let outer = timAcquire(slot + 40u64)
            if (timAcquire(slot) == epoch) {
                if (out != 0u64) { unsafe { timU64Ptr(out).write(outer) } }
                return table
            }
            break
        }
        probe += 1u64
    }
    return timDispatchMiss(ti, itf, index, out)
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timLookupSubtype(ti: UInt64, target: UInt64): UInt32 {
    if (ti == 0u64 || target == 0u64) { return 0u32 }
    if (ti == target) { return 1u32 }
    let epoch = timEpoch()
    let hash = timCacheHash(ti, target, 0u64)
    var probe = 0u64
    while (probe < TIM_PROBES) {
        let slot = timSubtypeSlot(hash + probe * 64u64)
        if (timAcquire(slot) != epoch) { break }
        if (timMatch(slot, ti, target)) {
            let value = timAcquire(slot + 24u64)
            if (timAcquire(slot) == epoch) { return UInt32(value) }
            break
        }
        probe += 1u64
    }
    return timSubtypeMiss(ti, target)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timRemember(epoch: UInt64, ti: UInt64, target: UInt64,
    value: UInt64, dispatch: Bool, index: UInt64, outer: UInt64): Unit {
    let hash = timCacheHash(ti, target, index)
    var probe = 0u64
    while (probe < TIM_PROBES) {
        let slot = if (dispatch) { timDispatchSlot(hash + probe * 64u64) } else { timSubtypeSlot(hash + probe * 64u64) }
        if (timAcquire(slot) != epoch) {
            timCacheFill(slot, epoch, ti, target, value, dispatch, index, outer)
            return
        }
        if (timMatch(slot, ti, target) && (!dispatch || timAcquire(slot + 32u64) == index)) { return }
        probe += 1u64
    }
}
