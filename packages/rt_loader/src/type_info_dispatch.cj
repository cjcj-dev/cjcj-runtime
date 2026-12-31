// Extension matching, virtual dispatch and subtype checks.

package rt_loader

import rt_asm.asmCallFn3
import rt_sys.sysSchedYield
import rt_mem.{
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicFetchAddU64,
    atomicFetchSubU64,
    rawReadU8,
    rawReadU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func edResolveInterface(ed: UInt64, ti: UInt64): UInt64 {
    if (ed == 0u64) {
        return 0u64
    }
    if (rawReadU8(ed + ED_OFF_INTERFACE_TYPE_INFO_FLAG) != 0u8) {
        return rawReadU64(ed + ED_OFF_INTERFACE_TYPE_INFO)
    }
    let fnAddr = rawReadU64(ed + ED_OFF_INTERFACE_TYPE_INFO)
    if (fnAddr == 0u64 || ti == 0u64) {
        return 0u64
    }
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    if (kind == XM_KIND_CPOINTER || kind == XM_KIND_RAWARRAY) {
        return timExecGenericFn(fnAddr, 1u32, ti + XM_TI_OFF_COMPONENT)
    }
    return timExecGenericFn(fnAddr, UInt32(rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM)), rawReadU64(ti + TI_OFF_TYPE_ARGS))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func edMatchesWhere(ed: UInt64, ti: UInt64): Bool {
    let whereFn = rawReadU64(ed + ED_OFF_WHERE_COND_FN)
    if (whereFn == 0u64) {
        return true
    }
    if (ti == 0u64) {
        return false
    }
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    let res = if (kind == XM_KIND_CPOINTER || kind == XM_KIND_RAWARRAY) {
        timExecGenericFn(whereFn, 1u32, ti + XM_TI_OFF_COMPONENT)
    } else {
        timExecGenericFn(whereFn, UInt32(rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM)), rawReadU64(ti + TI_OFF_TYPE_ARGS))
    }
    return (res & 1u64) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func edTargetMatchesTi(ed: UInt64, ti: UInt64): Bool {
    if (ed == 0u64 || ti == 0u64) {
        return false
    }
    let target = rawReadU64(ed + ED_OFF_TARGET)
    if (rawReadU32(ed + ED_OFF_ARG_NUM) == 0u32) {
        if (target == ti) {
            return true
        }
        let u1 = timTiUuid(ti)
        let u2 = if (target != 0u64) { timTiUuid(target) } else { 0u32 }
        return u1 != 0u32 && u1 == u2
    }
    let src = rawReadU64(ti + TI_OFF_SOURCE_GENERIC)
    if (src == 0u64 || target == 0u64) {
        return false
    }
    if (src == target) {
        return true
    }
    let u1 = timTemplateUuid(src)
    let u2 = timTemplateUuid(target)
    return u1 != 0u32 && u1 == u2
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func timSameType(a: UInt64, b: UInt64): Bool {
    if (a == 0u64 || b == 0u64) { return false }
    if (a == b) { return true }
    let uuid = timTiUuid(a)
    if (uuid != 0u32 && uuid == timTiUuid(b)) { return true }
    // Separately linked images emit private copies of closed generic
    // specializations. Their local UUIDs differ even for the same template.
    let tt = rawReadU64(a + TI_OFF_SOURCE_GENERIC)
    return tt != 0u64 && tt == rawReadU64(b + TI_OFF_SOURCE_GENERIC) &&
        typeInfoNameSame(rawReadU64(a + TI_OFF_NAME), rawReadU64(b + TI_OFF_NAME))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFindExtensionDataAny(ti: UInt64, itf: UInt64, unstable: CPointer<UInt64>): UInt64 {
    if (ti == 0u64 || itf == 0u64) { return 0u64 }
    // Fast direct lookup on `ti` itself first (never walk into superclasses
    // before checking conditional/dynamic/outer extensions on `ti`).
    let direct = findDirectExtensionData(ti, itf)
    if (direct != 0u64 || tiIsGeneric(ti)) {
        return direct
    }
    // Check dynamic/generic ExtensionData entries on hierarchy `vExtensionDataStart`.
    var cur = ti
    var hops = 0u64
    while (cur != 0u64 && hops < 65536u64) {
        let entries = tiVExtensionDataStart(cur)
        // validInheritNum bounds the superclass prefix only. Interface
        // records follow it until the target changes (ResolveInnerExtensionDefs).
        var i = 0u64
        while (entries != 0u64) {
            let ed = rawReadU64(entries + i * 8u64)
            if (ed == 0u64 || !edTargetMatchesTi(ed, cur)) {
                break
            }
            let fixed = extensionInterfaceType(ed)
            if (fixed != 0u64 && fixed != itf && !timSameType(fixed, itf)) {
                i = i + 1u64
                continue
            }
            if (rawReadU64(ed + ED_OFF_WHERE_COND_FN) != 0u64) { unsafe { unstable.write(1u64) } }
            if (edMatchesWhere(ed, cur)) {
                let edItf = if (fixed != 0u64) { fixed } else { edResolveInterface(ed, cur) }
                if (edItf == itf || timSameType(edItf, itf)) {
                    return ed
                }
            }
            i = i + 1u64
        }
        let outer = timFindOuterExtension(cur, itf, unstable)
        if (outer != 0u64) { return outer }
        cur = rawReadU64(cur + TI_OFF_SUPER)
        hops = hops + 1u64
    }
    return 0u64
}

// Index of the lowest set bit in a nonempty word.
@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFirstBit(bits: UInt64): UInt64 {
    let low = bits & (0u64 - bits)
    var bit = 0u64
    if ((low & 0xffff_ffff_0000_0000u64) != 0u64) { bit += 32u64 }
    if ((low & 0xffff_0000_ffff_0000u64) != 0u64) { bit += 16u64 }
    if ((low & 0xff00_ff00_ff00_ff00u64) != 0u64) { bit += 8u64 }
    if ((low & 0xf0f0_f0f0_f0f0_f0f0u64) != 0u64) { bit += 4u64 }
    if ((low & 0xcccc_cccc_cccc_ccccu64) != 0u64) { bit += 2u64 }
    if ((low & 0xaaaa_aaaa_aaaa_aaaau64) != 0u64) { bit += 1u64 }
    return bit
}

// Merge concrete, generic template and unresolved candidates by original
// slot number, including holes reused after unload. No callback runs under
// the writer lock, and the caller's reader pin protects the acquired ED.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timFindOuterExtension(ti: UInt64, itf: UInt64, unstable: CPointer<UInt64>): UInt64 {
    let mgr = timManagerPeek()
    if (mgr == 0u64) { return 0u64 }
    let list = timAcquire(mgr + TIM_OFF_EXT_LIST)
    if (list == 0u64) { return 0u64 }
    let cap = rawReadU64(list - OEXT_SLAB_HDR_BYTES)
    let sumWords = cap >> 12u64
    let exact = timOuterBucket(list, cap, timTiUuid(ti), false)
    let generic = timOuterBucket(list, cap, timTemplateUuid(rawReadU64(ti + TI_OFF_SOURCE_GENERIC)), true)
    let fallback = timOuterBucket(list, cap, 0u32, false)
    var s = 0u64
    while (s < sumWords) {
        let sOff = s * 8u64
        var groups = timAcquire(exact + sOff) | timAcquire(generic + sOff) | timAcquire(fallback + sOff)
        while (groups != 0u64) {
            let gBit = timFirstBit(groups)
            groups = groups & (groups - 1u64)
            let group = s * 64u64 + gBit
            let off = (sumWords + group) * 8u64
            var bits = timAcquire(exact + off) | timAcquire(generic + off) | timAcquire(fallback + off)
            while (bits != 0u64) {
                let i = group * 64u64 + timFirstBit(bits)
                bits = bits & (bits - 1u64)
                let ed = timAcquire(list + i * OEXT_BYTES + OEXT_OFF_ED)
                if (!edTargetMatchesTi(ed, ti)) { continue }
                let fixed = extensionInterfaceType(ed)
                if (fixed != 0u64 && fixed != itf && !timSameType(fixed, itf)) { continue }
                if (rawReadU64(ed + ED_OFF_WHERE_COND_FN) != 0u64) { unsafe { unstable.write(1u64) } }
                if (!edMatchesWhere(ed, ti)) { continue }
                let edItf = if (fixed != 0u64) { fixed } else { edResolveInterface(ed, ti) }
                if (edItf == itf || timSameType(edItf, itf)) { return ed }
            }
        }
        s += 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func edIsUpdated(ed: UInt64): Bool {
    return (atomicLoadAcquireU32(timU32Ptr(ed + 4u64)) & ED_FLAG_UPDATED_BITS) == ED_FLAG_UPDATED_BITS
}

// `CJ_MCC_UpdateVMT(ti, itf, extensionData)` (`MClass.cpp:751-859`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderUpdateVMT(ti: UInt64, itf: UInt64, ed: UInt64): UInt64 {
    if (ti == 0u64 || itf == 0u64 || ed == 0u64) {
        return 0u64
    }
    if (edIsUpdated(ed)) {
        return 1u64
    }
    let selfUuid = timTiUuid(ti)
    let itfUuid = timTiUuid(itf)
    if (selfUuid != 0u32 && selfUuid == itfUuid) {
        return 1u64
    }
    let itfVext = tiVExtensionDataStart(itf)
    if (itfVext == 0u64) {
        return 0u64
    }
    let itfExt = if (tiIsInterface(itf)) {
        rawReadU64(itfVext)
    } else {
        let vn = tiValidInheritNum(itf)
        if (vn > 0u64) { rawReadU64(itfVext + (vn - 1u64) * 8u64) } else { 0u64 }
    }
    if (itfExt == 0u64) {
        return 0u64
    }
    let itfFtSize = UInt64(readU16LE(itfExt + ED_OFF_FUNC_TABLE_SIZE))
    let wordPtr = timU32Ptr(ed + 4u64)
    while (!edIsUpdated(ed)) {
        let cur = atomicLoadAcquireU32(wordPtr)
        if ((cur & ED_FLAG_UPDATED_BITS) == ED_FLAG_UPDATED_BITS) {
            return 1u64
        }
        if ((cur & ED_FLAG_LOCK_BIT) != 0u32) {
            let (safeIn, safeTok) = loaderEnterSafe()
            sysSchedYield()
            loaderLeaveSafe(safeIn, safeTok)
            continue
        }
        let locked = (cur & !ED_FLAG_UPDATED_BITS) | ED_FLAG_LOCK_BIT
        if (atomicCasValU32(wordPtr, cur, locked) != cur) {
            continue
        }
        let ftSize = UInt64(locked >> 16u32)
        var publish = locked
        if (ftSize < itfFtSize) {
            var source = itfExt
            let sup = rawReadU64(ti + TI_OFF_SUPER)
            if (sup != 0u64) {
                let mgr = timManagerPeek()
                if (mgr != 0u64) { let _ = atomicFetchAddU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64) }
                var ignored = 0u64
                let supEd = timFindExtensionDataAny(sup, itf, unsafe { CPointer<UInt64>(inout ignored) })
                if (supEd != 0u64 && supEd != ed) {
                    if (!edIsUpdated(supEd)) {
                        let _ = loaderUpdateVMT(sup, itf, supEd)
                    }
                    if (UInt64(readU16LE(supEd + ED_OFF_FUNC_TABLE_SIZE)) >= itfFtSize) {
                        source = supEd
                    }
                }
                if (mgr != 0u64) { let _ = atomicFetchSubU64(timU64Ptr(mgr + TIM_OFF_READERS), 1u64) }
            }
            let hasOuterFast = (rawReadU8(ed + ED_OFF_FLAG) & ED_FLAG_OUTER_TI_FAST_PATH) != 0u8
            let tableBytes = itfFtSize * 8u64
            let allocBytes = if (hasOuterFast) { tableBytes * 2u64 } else { tableBytes }
            let newFt = loaderArenaAlloc(allocBytes)
            if (newFt == 0u64) {
                atomicStoreReleaseU32(wordPtr, cur)
                return 0u64
            } else {
                let oldFt = rawReadU64(ed + ED_OFF_FUNC_TABLE)
                let srcFt = rawReadU64(source + ED_OFF_FUNC_TABLE)
                if (ftSize > 0u64 && oldFt != 0u64) {
                    timCopyBytes(newFt, oldFt, ftSize * 8u64)
                }
                if (srcFt != 0u64) {
                    timCopyBytes(newFt + ftSize * 8u64, srcFt + ftSize * 8u64, (itfFtSize - ftSize) * 8u64)
                }
                if (hasOuterFast) {
                    let newOuter = newFt + tableBytes
                    if (ftSize > 0u64 && oldFt != 0u64) {
                        timCopyBytes(newOuter, oldFt + ftSize * 8u64, ftSize * 8u64)
                    }
                    rawMemZero(newOuter + ftSize * 8u64, (itfFtSize - ftSize) * 8u64)
                }
                rawWriteU64(ed + ED_OFF_FUNC_TABLE, newFt)
                publish = (locked & 0xffffu32) | (UInt32(itfFtSize) << 16u32)
            }
        }
        // Release-publish updated flag (bits 1&2 = 11).
        atomicStoreReleaseU32(wordPtr, publish | ED_FLAG_UPDATED_BITS)
        return 1u64
    }
    return 1u64
}

// `CJ_MCC_GetMTable(ti, itf) -> FuncPtr*`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetMTable(ti: UInt64, itf: UInt64): UInt64 {
    // No valid method has this index. Cache table-only calls without
    // evaluating an outer TypeInfo callback that the caller did not request.
    return loaderGetMTableAndOuterTI(ti, itf, !0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timDispatchEntry(ti: UInt64, itf: UInt64, unstable: CPointer<UInt64>): UInt64 {
    let ed = timFindExtensionDataAny(ti, itf, unstable)
    if (ed != 0u64 && !edIsUpdated(ed) && loaderUpdateVMT(ti, itf, ed) == 0u64) {
        return 0u64
    }
    return ed
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func timIsSelf(ti: UInt64, itf: UInt64): Bool {
    if (ti == 0u64 || itf == 0u64) { return false }
    if (ti == itf) { return true }
    if (tiIsGeneric(ti) || tiIsGeneric(itf)) { return false }
    let id = timTiUuid(ti)
    return id != 0u32 && id == timTiUuid(itf)
}

// `CJ_MCC_GetMethodOuterTI(ti, itf, index) -> TypeInfo*`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderGetMethodOuterTI(ti: UInt64, itf: UInt64, index: UInt64): UInt64 {
    if (ti == itf) { return ti }
    var outer = 0u64
    let _ = loaderGetMTableAndOuterTI(ti, itf, index, unsafe { UInt64(CPointer<UInt64>(inout outer).toUIntNative()) })
    return outer
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timOuterTI(ti: UInt64, itf: UInt64, index: UInt64, ed: UInt64, unstable: CPointer<UInt64>): UInt64 {
    if (ed == 0u64 || tiIsGeneric(ti)) { return 0u64 }
    let ftSize = UInt64(readU16LE(ed + ED_OFF_FUNC_TABLE_SIZE))
    if (index >= ftSize) {
        return 0u64
    }
    let ft = rawReadU64(ed + ED_OFF_FUNC_TABLE)
    if (ft == 0u64) {
        return 0u64
    }
    let entry = if ((rawReadU8(ed + ED_OFF_FLAG) & ED_FLAG_OUTER_TI_FAST_PATH) != 0u8) {
        rawReadU64(ft + ftSize * 8u64 + index * 8u64)
    } else { 0u64 }
    if (entry == 0u64) {
        let sup = rawReadU64(ti + TI_OFF_SUPER)
        if (sup != 0u64 && sup != ti) {
            let inherited = timDispatchEntry(sup, itf, unstable)
            if (inherited != 0u64 && index < UInt64(readU16LE(inherited + ED_OFF_FUNC_TABLE_SIZE))) {
                let parentFt = rawReadU64(inherited + ED_OFF_FUNC_TABLE)
                if (parentFt != 0u64 && rawReadU64(parentFt + index * 8u64) == rawReadU64(ft + index * 8u64)) {
                    if (timIsSelf(sup, itf)) { return sup }
                    return timOuterTI(sup, itf, index, inherited, unstable)
                }
            }
        }
        return ti
    }
    // Resolve the receiver superTi matching `ed`'s target. Both open generic
    // targets (`argNum > 0`) and closed generic instance targets (e.g.
    // `extend R<Int64> <: I`, where `InterfaceExtensionDef.cj` emits `argNum == 0`
    // while still populating outer slots with `GetOuterTiFn` callbacks) must invoke
    // `outerTiFunc(childTi)`; concrete non-generic targets return `entry` directly.
    var child = ti
    if (!edTargetMatchesTi(ed, child)) {
        var cur = rawReadU64(child + TI_OFF_SUPER)
        var hops = 0u64
        while (cur != 0u64 && cur != child && hops < 64u64) {
            if (edTargetMatchesTi(ed, cur) && edMatchesWhere(ed, cur)) {
                child = cur
                break
            }
            let next = rawReadU64(cur + TI_OFF_SUPER)
            if (next == cur) { break }
            cur = next
            hops += 1u64
        }
    }
    if (entry == 1u64 || (!tiIsGeneric(child) && !tiIsGenericInstance(child))) {
        return entry
    }
    // Generic or closed-generic-instance receiver: `OuterTiUnion.outerTiFunc(childTi)` (`ExtensionData.h:98`).
    return asmCallFn3(entry, child, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timDispatchMiss(ti: UInt64, itf: UInt64, index: UInt64, out: UInt64): UInt64 {
    let mgr = timManager()
    if (mgr == 0u64 || ti == 0u64 || itf == 0u64) {
        if (out != 0u64) { rawWriteU64(out, 0u64) }
        return 0u64
    }
    let readers = timU64Ptr(mgr + TIM_OFF_READERS)
    let _ = atomicFetchAddU64(readers, 1u64)
    let epoch = timEpoch()
    let ready = timCacheable(mgr, ti, itf)
    var dynamicWhere = 0u64
    let unstable = unsafe { CPointer<UInt64>(inout dynamicWhere) }
    let ed = timDispatchEntry(ti, itf, unstable)
    let table = if (ed == 0u64) { 0u64 } else { rawReadU64(ed + ED_OFF_FUNC_TABLE) }
    if (out != 0u64) {
        let outer = if (timIsSelf(ti, itf)) { ti } else { timOuterTI(ti, itf, index, ed, unstable) }
        rawWriteU64(out, outer)
        if (ready && dynamicWhere == 0u64 && table != 0u64 && outer != 0u64 && edIsUpdated(ed)) {
            timRemember(epoch, ti, itf, table, true, index, outer)
        }
    } else if (ready && dynamicWhere == 0u64 && table != 0u64 && edIsUpdated(ed)) {
        timRemember(epoch, ti, itf, table, true, index, 0u64)
    }
    let _ = atomicFetchSubU64(readers, 1u64)
    return table
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderIsSubType(ti: UInt64, target: UInt64): Bool {
    return timLookupSubtype(ti, target) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSubtypeMiss(ti: UInt64, target: UInt64): UInt32 {
    let mgr = timManager()
    if (mgr == 0u64) { return 0u32 }
    let readers = timU64Ptr(mgr + TIM_OFF_READERS)
    let _ = atomicFetchAddU64(readers, 1u64)
    let epoch = timEpoch()
    let ready = timCacheable(mgr, ti, target) && (tiIsInterface(target) || tiIsClass(target))
    var dynamicWhere = 0u64
    let unstable = unsafe { CPointer<UInt64>(inout dynamicWhere) }
    let result = timSubtypeSlow(ti, target, unstable)
    if (ready && dynamicWhere == 0u64) {
        timRemember(epoch, ti, target, UInt64(result), false, 0u64, 0u64)
    }
    let _ = atomicFetchSubU64(readers, 1u64)
    return result
}

// `CJ_MCC_IsTupleTypeOf(obj, typeInfo, targetTypeInfo) -> Bool` (`CompilerCalls.cpp:2350-2417`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderIsTupleTypeOfImpl(baseObj: UInt64, dataPtr: UInt64, typeInfo: UInt64, targetTypeInfo: UInt64): Bool {
    if (dataPtr == 0u64 || targetTypeInfo == 0u64 || !tiIsTuple(targetTypeInfo)) {
        return false
    }
    var ti = typeInfo
    var base = 0u64
    if (ti == 0u64) {
        ti = rawReadU64(dataPtr) & FI_HEADER_ADDRESS_MASK
        base = 8u64
    }
    if (ti == 0u64 || !tiIsTuple(ti)) {
        return false
    }
    let u1 = timTiUuid(ti)
    let u2 = timTiUuid(targetTypeInfo)
    if (ti == targetTypeInfo || (u1 != 0u32 && u1 == u2)) {
        return true
    }
    let fieldNum = UInt64(readU16LE(ti + TI_OFF_FIELD_NUM))
    if (fieldNum != UInt64(readU16LE(targetTypeInfo + TI_OFF_FIELD_NUM))) {
        return false
    }
    let offsets = rawReadU64(ti + TI_OFF_FIELD_OFFSETS)
    let fields = rawReadU64(ti + TI_OFF_FIELDS)
    let targetFields = rawReadU64(targetTypeInfo + TI_OFF_FIELDS)
    if (fieldNum > 0u64 && (offsets == 0u64 || fields == 0u64 || targetFields == 0u64)) {
        return false
    }
    var idx = 0u64
    while (idx < fieldNum) {
        let fieldTi = rawReadU64(fields + idx * 8u64)
        let targetFieldTi = rawReadU64(targetFields + idx * 8u64)
        if (fieldTi == 0u64 || targetFieldTi == 0u64) {
            return false
        }
        let off = UInt64(rawReadU32(offsets + idx * 4u64)) + base
        if (tlIsRef(targetFieldTi)) {
            if (!tiIsClass(fieldTi) && !tiIsInterface(fieldTi) && !tiIsFunc(fieldTi)) {
                return false
            }
            let slotAddr = dataPtr + off
            let oopHook = loaderGetRuntimeHook(LOADER_HOOK_OOP_LOAD)
            let curObj = if (oopHook != 0u64) {
                asmCallFn3(oopHook, baseObj, slotAddr, 0u64)
            } else {
                rawReadU64(slotAddr)
            }
            if (curObj == 0u64) {
                return false
            }
            let curTi = rawReadU64(curObj) & FI_HEADER_ADDRESS_MASK
            if (curTi == 0u64 || !loaderIsSubType(curTi, targetFieldTi)) {
                return false
            }
        } else if (tiIsTuple(targetFieldTi)) {
            if (!tiIsTuple(fieldTi) || !loaderIsTupleTypeOfImpl(baseObj, dataPtr + off, fieldTi, targetFieldTi)) {
                return false
            }
        } else if (!loaderIsSubType(fieldTi, targetFieldTi)) {
            return false
        }
        idx = idx + 1u64
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderIsTupleTypeOf(obj: UInt64, typeInfo: UInt64, targetTypeInfo: UInt64): Bool {
    return loaderIsTupleTypeOfImpl(obj, obj, typeInfo, targetTypeInfo)
}
