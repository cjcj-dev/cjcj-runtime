// Process-lifetime side tables for TypeInfoManager. The compiler owns the
// bitmap/tag at TypeInfo+80. Never treat it as a native descriptor pointer.
package rt_loader

import rt_mem.{atomicCasValU64, atomicFetchAddU64, atomicStoreReleaseU64}
import rt_sys.sysCarrierTid

// Lower to LLVM atomics in freestanding builds (mov on x64, ldar on arm64).
@Intrinsic
func ptrAtomicLoad<T>(ptr: CPointer<T>, order: Int32): T where T <: CType

// One epoch line followed by 2048 dispatch, generic and subtype entries
// (64, 64 and 40 bytes respectively). Allow padding for cache-line alignment.
var g_timSlots = VArray<UInt64, $43024>(repeat: 0u64)

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSlots(): UInt64 {
    unsafe { return (UInt64(CPointer<UInt64>(inout g_timSlots).toUIntNative()) + 63u64) & !63u64 }
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timAcquire(addr: UInt64): UInt64 {
    return ptrAtomicLoad<UInt64>(timU64Ptr(addr), 2i32)
}

const TIM_OFF_READERS: UInt64 = 152u64
const TIM_CACHE_COUNT: UInt64 = 2048u64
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
func timCacheHash(ti: UInt64, target: UInt64): UInt64 {
    // Take high product bits so aligned pointers and equal offsets in
    // different images disperse. Use different multipliers for (a,b)/(b,a).
    return (ti * 0x9e3779b97f4a7c15u64) ^ (target * 0xc2b2ae3d27d4eb4fu64)
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSet(ti: UInt64, target: UInt64, dispatch: Bool): UInt64 {
    let first = (timCacheHash(ti, target) >> 53u64) & (TIM_CACHE_COUNT - TIM_PROBES)
    let base = timSlots() + 64u64
    return if (dispatch) { base + first * 64u64 } else { base + TIM_CACHE_COUNT * 128u64 + first * 40u64 }
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timGenericSlot(hash: UInt64): UInt64 {
    return timSlots() + 64u64 + TIM_CACHE_COUNT * 64u64 + (hash & ((TIM_CACHE_COUNT - 1u64) * 64u64))
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timShortHash(tt: UInt64, a: UInt64, b: UInt64): UInt64 {
    return (timCacheHash(tt, a) ^ (b * 0x94d049bb133111ebu64)) >> 47u64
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

// Short generic keys front an immutable intern table. The separate
// timRememberGeneric path claims an empty/stale slot once per epoch.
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

// Dispatch and subtype slots start with sequence, ti, target, value, epoch.
// Odd sequences belong to writers. Every payload word uses release/acquire:
// seeing even one new word orders the writer's claim before the validation
// load. An epoch alone cannot distinguish two publications within the same
// image lifetime. Hits never dereference unloadable metadata.
//
// A dispatch slot also holds two outer TIs and two 32-bit method tags.
// Methods 0..30 sharing an outer use a bitmap. Larger UInt16 method indices
// use an exact tag. A table-only request never invokes an outer callback.
@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timOuterTag(index: UInt64): UInt64 {
    if (index < 31u64) { return 1u64 << (index & 63u64) }
    return if (index < 65536u64) { 0x80000000u64 | index } else { 0u64 }
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timTagMatches(tags: UInt64, tag: UInt64): Bool {
    if ((tags | tag) >= 0x80000000u64) { return tags == tag }
    return (tags & tag) != 0u64
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timCachedOuter(slot: UInt64, index: UInt64): UInt64 {
    let tags = timAcquire(slot + 40u64)
    let tag = timOuterTag(index)
    if (timTagMatches(tags & 0xffffffffu64, tag)) { return timAcquire(slot + 48u64) }
    if (timTagMatches(tags >> 32u64, tag)) { return timAcquire(slot + 56u64) }
    return 0u64
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderGetMTableAndOuterTI(ti: UInt64, itf: UInt64, index: UInt64, out: UInt64): UInt64 {
    let epoch = timEpoch()
    var slot = timSet(ti, itf, true)
    let end = slot + TIM_PROBES * 64u64
    while (slot < end) {
        let seq = timAcquire(slot)
        if (seq == 0u64) { break }
        if ((seq & 1u64) == 0u64 && timMatch(slot, ti, itf) && timAcquire(slot + 32u64) == epoch) {
            let table = timAcquire(slot + 24u64)
            let outer = if (out == 0u64) { 0u64 } else { timCachedOuter(slot, index) }
            if ((out == 0u64 || outer != 0u64) && timAcquire(slot) == seq) {
                if (out != 0u64) { unsafe { timU64Ptr(out).write(outer) } }
                return table
            }
            break
        }
        slot += 64u64
    }
    return timDispatchMiss(ti, itf, index, out)
}

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timLookupSubtype(ti: UInt64, target: UInt64): UInt32 {
    if (ti == 0u64 || target == 0u64) { return 0u32 }
    if (ti == target) { return 1u32 }
    let epoch = timEpoch()
    var slot = timSet(ti, target, false)
    let end = slot + TIM_PROBES * 40u64
    while (slot < end) {
        let seq = timAcquire(slot)
        if (seq == 0u64) { break }
        if ((seq & 1u64) == 0u64 && timMatch(slot, ti, target) && timAcquire(slot + 32u64) == epoch) {
            let value = timAcquire(slot + 24u64)
            if (timAcquire(slot) == seq) { return UInt32(value) }
            break
        }
        slot += 40u64
    }
    return timSubtypeMiss(ti, target)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timStoreOuter(slot: UInt64, same: Bool, index: UInt64, outer: UInt64): Unit {
    let tag = timOuterTag(index)
    var tags = if (same) { timAcquire(slot + 40u64) } else { 0u64 }
    if (tag != 0u64 && outer != 0u64) {
        let first = tags & 0xffffffffu64
        let second = tags >> 32u64
        if (first == 0u64 || ((first | tag) < 0x80000000u64 && timAcquire(slot + 48u64) == outer)) {
            tags |= tag
            atomicStoreReleaseU64(timU64Ptr(slot + 48u64), outer)
        } else {
            let merge = (second | tag) < 0x80000000u64 && timAcquire(slot + 56u64) == outer
            tags = first | ((if (merge) { second | tag } else { tag }) << 32u64)
            atomicStoreReleaseU64(timU64Ptr(slot + 56u64), outer)
        }
    }
    atomicStoreReleaseU64(timU64Ptr(slot + 40u64), tags)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timRemember(epoch: UInt64, ti: UInt64, target: UInt64,
    value: UInt64, dispatch: Bool, index: UInt64, outer: UInt64): Unit {
    let stride = if (dispatch) { 64u64 } else { 40u64 }
    var slot = timSet(ti, target, dispatch)
    let end = slot + TIM_PROBES * stride
    var victim = 0u64
    var version = !0u64
    var same = false
    // Prefer a matching pair, then stale slots, then the least rewritten
    // way. Concurrent misses may drop a fill, but never wait for a writer.
    while (slot < end) {
        let seq = timAcquire(slot)
        if ((seq & 1u64) != 0u64) { return }
        let stamp = timAcquire(slot + 32u64)
        if (stamp == epoch && timMatch(slot, ti, target)) {
            if (!dispatch || outer == 0u64 || timCachedOuter(slot, index) != 0u64) { return }
            same = true
            victim = slot
            version = seq
            break
        }
        if (stamp < epoch || seq < version) {
            victim = slot
            version = seq
            if (stamp < epoch) { break }
        }
        slot += stride
    }
    if (timEpoch() != epoch || atomicCasValU64(timU64Ptr(victim), version, version + 1u64) != version) { return }
    if (!same) {
        atomicStoreReleaseU64(timU64Ptr(victim + 8u64), ti)
        atomicStoreReleaseU64(timU64Ptr(victim + 16u64), target)
        atomicStoreReleaseU64(timU64Ptr(victim + 24u64), value)
        atomicStoreReleaseU64(timU64Ptr(victim + 32u64), epoch)
    }
    if (dispatch) { timStoreOuter(victim, same, index, outer) }
    atomicStoreReleaseU64(timU64Ptr(victim), version + 2u64)
}
