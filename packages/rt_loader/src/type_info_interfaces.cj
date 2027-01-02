// Interface enumeration and generic constraint checks.

package rt_loader

import rt_sys.sysMunmap
import rt_mem.{atomicFetchAddU64, atomicFetchSubU64, rawReadU32, rawReadU64, rawWriteU64}

// Walks all unique interfaces implemented by `ti` (or interface upper bounds for
// `GenericTypeInfo`), returning the count when `wantIdx == 0xFFFF_FFFF` or the
// `wantIdx`-th interface `TypeInfo*` otherwise (`CjFileLoader.cpp:1206-1244`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func timEnumInterfaces(ti: UInt64, wantIdx: UInt32): UInt64 {
    let mgr = timManager()
    if (mgr == 0u64) { return 0u64 }
    // Match dispatch lookup's lifetime protocol. An extension callback
    // may re-enter the loader, so never hold the writer mutex here.
    let readers = timU64Ptr(mgr + TIM_OFF_READERS)
    let _ = atomicFetchAddU64(readers, 1u64)
    let result = timEnumInterfacesImpl(ti, wantIdx)
    let _ = atomicFetchSubU64(readers, 1u64)
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timEnumInterfacesImpl(ti: UInt64, wantIdx: UInt32): UInt64 {
    if (ti == 0u64) {
        return 0u64
    }
    if (tiIsGeneric(ti)) {
        if (tiType(ti) != TI_KIND_GENERIC_TI) {
            return 0u64
        }
        let cCnt = rawReadU32(ti + GTI_OFF_CONSTRAINT_NUM)
        let cArr = rawReadU64(ti + GTI_OFF_ARGS_OR_CONSTRAINTS)
        var found = 0u32
        var i = 0u32
        while (i < cCnt && cArr != 0u64) {
            let c = rawReadU64(cArr + UInt64(i) * 8u64)
            if (tiIsInterface(c)) {
                if (wantIdx != 0xFFFF_FFFFu32 && found == wantIdx) {
                    return c
                }
                found = found + 1u32
            }
            i = i + 1u32
        }
        return if (wantIdx == 0xFFFF_FFFFu32) { UInt64(found) } else { 0u64 }
    }

    // Borrow one cache line for the common case. Larger lists still grow
    // off-stack, including when an extension callback re-enters the loader.
    var scratch = VArray<UInt64, $8>(repeat: 0u64)
    var seen = TimBoundList()
    seen.data = UInt64(unsafe { CPointer<UInt64>(inout scratch).toUIntNative() })
    seen.bytes = UInt64(scratch.size) * 8u64
    var cur = ti
    var hops = 0u64
    while (cur != 0u64 && hops < 65536u64 && !seen.failed) {
        seen.addInner(cur)
        seen.addOuter(cur)
        cur = rawReadU64(cur + TI_OFF_SUPER)
        hops += 1u64
    }
    let result = if (seen.failed) { 0u64 } else if (wantIdx == 0xFFFF_FFFFu32) {
        seen.count
    } else if (UInt64(wantIdx) < seen.count) {
        rawReadU64(seen.data + UInt64(wantIdx) * 8u64)
    } else { 0u64 }
    seen.release()
    return result
}

// Temporary, deduplicated worklist. A fixed cap could silently discard a
// bound declaring a static member. Keep this off the permanent loader arena.
struct TimBoundList {
    var data = 0u64
    var count = 0u64
    var bytes = 0u64
    var mapped = false
    var failed = false

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    func release(): Unit {
        if (mapped) { let _ = sysMunmap(data, bytes) }
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    mut func add(ti: UInt64): Unit {
        if (failed || ti == 0u64) { return }
        if (tiIsGeneric(ti)) { failed = true; return }
        let uuid = timTiUuid(ti)
        var i = 0u64
        while (i < count) {
            let other = rawReadU64(data + i * 8u64)
            if (other == ti || (uuid != 0u32 && timTiUuid(other) == uuid)) { return }
            i += 1u64
        }
        if (count * 8u64 == bytes) {
            let size = if (mapped) { bytes * 2u64 } else { 4096u64 }
            let buf = anonMap(size)
            if (buf == 0u64) { failed = true; return }
            if (data != 0u64) {
                timCopyBytes(buf, data, bytes)
                release()
            }
            data = buf
            bytes = size
            mapped = true
        }
        rawWriteU64(data + count * 8u64, ti)
        count += 1u64
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    mut func addExtension(ed: UInt64, ti: UInt64): Unit {
        if (edMatchesWhere(ed, ti)) {
            let itf = edResolveInterface(ed, ti)
            if (tiIsInterface(itf)) { add(itf) }
        }
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    mut func addInner(ti: UInt64): Unit {
        let entries = tiVExtensionDataStart(ti)
        // validInheritNum covers only the prefix. Like subtype lookup,
        // stop at the first record belonging to another type.
        var i = 0u64
        while (entries != 0u64 && !failed) {
            let ed = rawReadU64(entries + i * 8u64)
            if (ed == 0u64 || !edTargetMatchesTi(ed, ti)) { break }
            addExtension(ed, ti)
            i += 1u64
        }
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    mut func addOuter(ti: UInt64): Unit {
        let mgr = timManagerPeek()
        if (mgr == 0u64) { return }
        let list = timAcquire(mgr + TIM_OFF_EXT_LIST)
        if (list == 0u64) { return }
        let cap = rawReadU64(list - OEXT_SLAB_HDR_BYTES)
        let n = timAcquire(mgr + TIM_OFF_EXT_COUNT)
        let limit = if (n < cap) { n } else { cap }
        var i = 0u64
        while (i < limit && !failed) {
            let ed = timAcquire(list + i * OEXT_BYTES + OEXT_OFF_ED)
            if (ed != 0u64 && edTargetMatchesTi(ed, ti)) { addExtension(ed, ti) }
            i += 1u64
        }
    }
}

// Nothing is bottom for ordinary subtype checks but has no static members.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSatisfiesConstraint(actual: UInt64, bound: UInt64): Bool {
    if (actual == 0u64 || bound == 0u64 || !loaderIsSubType(actual, bound)) { return false }
    if (tiType(actual) != TI_KIND_NOTHING || (!tiIsClass(bound) && !tiIsInterface(bound))) { return true }
    let mgr = timManager()
    if (mgr == 0u64) { return false }
    let readers = timU64Ptr(mgr + TIM_OFF_READERS)
    let _ = atomicFetchAddU64(readers, 1u64)
    var bounds = TimBoundList()
    bounds.add(bound)
    var i = 0u64
    while (i < bounds.count && !bounds.failed) {
        let ti = rawReadU64(bounds.data + i * 8u64)
        if (!tiHasReflection(ti) || omTypeGetReflectInfo(ti) == 0u64 || omTypeGetNumOfStaticMethodInfos(ti) != 0u32) {
            break
        }
        bounds.add(rawReadU64(ti + TI_OFF_SUPER))
        bounds.addInner(ti)
        bounds.addOuter(ti)
        i += 1u64
    }
    bounds.release()
    let _ = atomicFetchSubU64(readers, 1u64)
    return !bounds.failed && i == bounds.count
}

// `CJ_MCC_GetNumOfInterface(ti) -> U32`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetNumOfInterface(ti: UInt64): UInt32 {
    return UInt32(timEnumInterfaces(ti, 0xFFFF_FFFFu32))
}

// `CJ_MCC_GetInterface(ti, idx) -> TypeInfo*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetInterface(ti: UInt64, idx: UInt32): UInt64 {
    return timEnumInterfaces(ti, idx)
}
