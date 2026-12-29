// Reflection entry for reference and integer results. Pack the actual
// arguments and trailing type metadata for the platform's N2C call stub.
package rt_api

import rt_asm.{asmReadSp}
import rt_mem.{rawReadU64, rawReadU32, rawReadU8, rawWriteU64}
import rt_loader.{
    omMethodIsInitializer, omMethodGetEntryPoint, omMethodHasSRet, loaderGetMethodReturnType, loaderGetActualParameterInfo,
    MI_OFF_ACTUAL_PARAM_CNT, MI_OFF_MODIFIER, PI_OFF_TYPE, TI_OFF_TYPE_ARGS_NUM, TI_OFF_SUPER,
    TI_OFF_GCTIB, TI_OFF_FLAG, TI_MODIFIER_UNKNOWN_SIZE, TI_OFF_REFLECT, EI_OFF_MODIFIER, omTypeIsEnumCtor, miKnownEnumReceiver,
    omTypeGetReflectionVersion, omTypeGetModifier, omTypeIsOptionLikeRefEnum, omTypeIsZeroSizedEnum,
    loaderGetEnumConstructorInfoFromAny
}
import rt_obj.{
    isRefTypeKind, TYPE_KIND_UNIT, TYPE_KIND_INT_NATIVE, TI64_TYPE_OFFSET, TI64_INSTANCE_SIZE_OFFSET,
    TYPE_KIND_ENUM, TYPE_KIND_TEMP_ENUM, TYPE_KIND_STRUCT, TYPE_KIND_TUPLE, TYPE_KIND_VARRAY,
    typeKindIsClass, typeKindIsGeneric, TYPE_FLAG_HAS_REF_FIELD, GCTibSlotStream
}
import rt_sys.{vmemCommitAnon, vmemRelease}
import rt_zgc.zGlobalsIsHeapAddress
import rt_zgc_cycle.{
    zMccNewObject, zMccReadRefField, zMccReadStructField, zMccWriteStructField, zRuntimePinArray,
    zMccCreateExportHandle, zMccRemoveExportedRef, Z_INVALID_EXPORT_HANDLE
}

@FastNative
foreign func ApplyCangjieMethodStub(args: UInt64, stackBytes: UInt64, entry: UInt64, tls: UInt64, sret: UInt64): UInt64

@When[arch == "aarch64"]
const APPLY_GPRS: UInt64 = 8u64
@When[arch != "aarch64"]
const APPLY_GPRS: UInt64 = 6u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtPutArgument(buf: UInt64, index: UInt64, word: UInt64): Unit {
    // The eight FP register slots precede spill arguments.
    let slot = if (index < APPLY_GPRS) { index } else { index + 8u64 }
    rawWriteU64(buf + slot * 8u64, word)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyView(view: UInt64, count: UInt64): UInt64 {
    if (view == 0u64 || rawReadU64(view + 16u64) != count) { return 0u64 }
    let arr = zMccReadRefField(view, view)
    if (arr == 0u64) { return 0u64 }
    let start = rawReadU64(view + 8u64)
    let size = rawReadU64(arr + 8u64)
    if (start > size || count > size - start) { return 0u64 }
    return arr + 16u64 + start * 8u64
}

const APPLY_INVALID = !0u64

// The carrier scans the frame, including the managed receiver base. Native
// value copies live outside that scan, so root and pin each managed slot.
// A block stores next, mapping size, pin count, and the pin list address,
// followed by the zero-filled ABI value and (object, handle) pairs.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtSnapshot(frame: UInt64, obj: UInt64, ti: UInt64, layout: UInt64): UInt64 {
    let size = UInt64(rawReadU32(layout + UInt64(TI64_INSTANCE_SIZE_OFFSET)))
    let width = UInt64(rawReadU32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET)))
    let capacity = if (size > width) { size } else { width }
    if (capacity == 0u64) { return 0u64 }
    let refs = (rawReadU8(layout + TI_OFF_FLAG) & TYPE_FLAG_HAS_REF_FIELD) != 0u8
    let bitmap = if (refs) { rawReadU64(layout + TI_OFF_GCTIB) } else { 0u64 }
    let offset = (32u64 + capacity + 7u64) & !7u64
    let bytes = offset + (if (refs) { (size >> 3) * 16u64 } else { 0u64 })
    let block = vmemCommitAnon(bytes)
    if (block == 0u64) { return APPLY_INVALID }
    rawWriteU64(block, rawReadU64(frame))
    rawWriteU64(frame, block)
    rawWriteU64(block + 8u64, bytes)
    rawWriteU64(block + 24u64, block + offset)
    let dst = block + 32u64
    // A constructor box can be shorter than its parent enum. Only the
    // active layout describes readable bytes and reference positions.
    let _ = zMccReadStructField(dst, obj, obj + 8u64, size, bitmap)
    if (refs) {
        var slots = unsafe { GCTibSlotStream.fromNativeGCTib(bitmap, UIntNative(dst)) }
        var slot = UInt64(unsafe { slots.nextSlotAddr() })
        while (slot != 0u64) {
            if (slot < dst || slot + 8u64 > dst + size) { return APPLY_INVALID }
            let ref = rawReadU64(slot)
            if (ref != 0u64 && zGlobalsIsHeapAddress(ref)) {
                let handle = zMccCreateExportHandle(ref)
                if (handle == Z_INVALID_EXPORT_HANDLE) { return APPLY_INVALID }
                zRuntimePinArray(ref, true)
                let n = rawReadU64(block + 16u64)
                let pair = block + offset + n * 16u64
                rawWriteU64(pair, ref)
                rawWriteU64(pair + 8u64, handle)
                rawWriteU64(block + 16u64, n + 1u64)
            }
            slot = UInt64(unsafe { slots.nextSlotAddr() })
        }
    }
    return dst
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtEnumWord(frame: UInt64, obj: UInt64, ti: UInt64, receiver: Bool): UInt64 {
    let parent = if (omTypeIsEnumCtor(ti) != 0u32) { rawReadU64(ti + TI_OFF_SUPER) } else { ti }
    if (parent == 0u64) { return APPLY_INVALID }
    let info = rawReadU64(parent + TI_OFF_REFLECT)
    if (info == 0u64) { return APPLY_INVALID }
    let flags = rawReadU32(info + EI_OFF_MODIFIER)
    if (omTypeIsZeroSizedEnum(ti) != 0u32) { return 0u64 }
    if ((flags & 0x2000u32) != 0u32) { return UInt64(rawReadU32(obj + 8u64)) }
    if (omTypeIsOptionLikeRefEnum(ti) != 0u32) { return zMccReadRefField(obj, obj + 8u64) }
    if (receiver && (flags & 0x4000u32) != 0u32) { return obj }
    let ctor = loaderGetEnumConstructorInfoFromAny(obj)
    if (ctor == 0u64) { return APPLY_INVALID }
    let layout = rawReadU64(ctor + 8u64)
    if (layout == 0u64) { return APPLY_INVALID }
    return rtSnapshot(frame, obj, ti, layout)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtStructReceiver(frame: UInt64, obj: UInt64, ti: UInt64): UInt64 {
    let size = UInt64(rawReadU32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET)))
    if (size == 0u64) { return 0u64 }
    if ((rawReadU8(ti + TI_OFF_FLAG) & TYPE_FLAG_HAS_REF_FIELD) == 0u8) {
        return rtSnapshot(frame, obj, ti, ti)
    }
    // A mut method can install new references. Keep this copy in a typed
    // object so the collector sees those writes throughout the call.
    if (size > 0xffff_fff7u64) { return APPLY_INVALID }
    let heap = zGlobalsIsHeapAddress(obj)
    if (heap) { zRuntimePinArray(obj, true) }
    let copy = zMccNewObject(ti, UInt32(size + 8u64))
    if (copy != 0u64) {
        rawWriteU64(frame + 8u64, copy)
        zRuntimePinArray(copy, true)
        let _ = zMccWriteStructField(copy, copy + 8u64, size, obj + 8u64, size, rawReadU64(ti + TI_OFF_GCTIB))
    }
    if (heap) { zRuntimePinArray(obj, false) }
    return if (copy == 0u64) { APPLY_INVALID } else { copy + 8u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApply(method: UInt64, receiver: UInt64, generic: UInt64, actual: UInt64, thisTi: UInt64, isStatic: Bool): UInt64 {
    var roots = VArray<UInt64, $2>(repeat: 0u64)
    let frame = UInt64(unsafe { CPointer<UInt64>(inout roots).toUIntNative() })
    let result = rtApplyImpl(method, receiver, generic, actual, thisTi, isStatic, frame)
    var block = rawReadU64(frame)
    while (block != 0u64) {
        var n = rawReadU64(block + 16u64)
        while (n != 0u64) {
            n -= 1u64
            let pair = rawReadU64(block + 24u64) + n * 16u64
            zRuntimePinArray(rawReadU64(pair), false)
            let _ = zMccRemoveExportedRef(rawReadU64(pair + 8u64))
        }
        let next = rawReadU64(block)
        let _ = vmemRelease(block, rawReadU64(block + 8u64))
        block = next
    }
    let copy = rawReadU64(frame + 8u64)
    if (copy != 0u64) { zRuntimePinArray(copy, false) }
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyImpl(method: UInt64, receiver: UInt64, generic: UInt64, actual: UInt64,
    thisTi: UInt64, isStatic: Bool, frame: UInt64): UInt64 {
    if (method == 0u64 || (!isStatic && receiver == 0u64)) { return 0u64 }
    let entry = omMethodGetEntryPoint(method)
    let resultTi = loaderGetMethodReturnType(method)
    if (entry == 0u64 || resultTi == 0u64) { return 0u64 }
    let kind = Int8(rawReadU8(resultTi + UInt64(TI64_TYPE_OFFSET)))
    if (typeKindIsGeneric(kind)) { return 0u64 }
    // Do not call a target with a guessed value-record or floating-point ABI.
    if (!isRefTypeKind(kind) && (kind < TYPE_KIND_UNIT || kind > TYPE_KIND_INT_NATIVE)) { return 0u64 }
    if (omMethodHasSRet(method) != 0u32 && kind != TYPE_KIND_UNIT) { return 0u64 }
    let counts = UInt64(rawReadU32(method + MI_OFF_ACTUAL_PARAM_CNT))
    let argc = counts & 0xffffu64
    let gcnt = counts >> 16u64
    var words = VArray<UInt64, $66>(repeat: 0u64)
    if (argc + gcnt > 52u64) { return 0u64 }
    let args = UInt64(unsafe { CPointer<UInt64>(inout words).toUIntNative() })
    let tls = unsafe { rtCarrierTls() }
    var n = 0u64
    let out = args + 65u64 * 8u64
    if (APPLY_GPRS == 6u64 && kind == TYPE_KIND_UNIT) {
        rtPutArgument(args, n, out)
        n += 1u64
    }
    let ti = rawReadU64(method + 40u64)
    let ctor = isStatic && ti != 0u64 && typeKindIsClass(Int8(rawReadU8(ti + UInt64(TI64_TYPE_OFFSET)))) &&
        omMethodIsInitializer(method)
    if (ctor) {
        // Keep the receiver in the same scanned, pinned slot used for
        // mutable struct copies. rtApply releases it on all return paths.
        let size = rawReadU32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET))
        if (size > 0xffff_fff7u32) { return 0u64 }
        let obj = zMccNewObject(ti, size + 8u32)
        if (obj == 0u64) { return 0u64 }
        rawWriteU64(frame + 8u64, obj)
        zRuntimePinArray(obj, true)
        rtPutArgument(args, n, obj)
        n += 1u64
    } else if (!isStatic) {
        if (ti == 0u64) { return 0u64 }
        let k = Int8(rawReadU8(ti + UInt64(TI64_TYPE_OFFSET)))
        var word = receiver
        var base = false
        if (k == TYPE_KIND_STRUCT || k == TYPE_KIND_ENUM || k == TYPE_KIND_TEMP_ENUM) {
            let unknown = if (omTypeGetReflectionVersion(ti) == 0u32) {
                rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM) != 0u8
            } else { (omTypeGetModifier(ti) & TI_MODIFIER_UNKNOWN_SIZE) != 0u32 }
            if (!unknown && k == TYPE_KIND_STRUCT) {
                word = rtStructReceiver(frame, receiver, ti)
                base = (rawReadU32(method + MI_OFF_MODIFIER) & 0x800u32) != 0u32
            } else if (!unknown && miKnownEnumReceiver(ti, 0u32) != 0u32) {
                word = rtEnumWord(frame, receiver, ti, true)
            }
        }
        if (word == APPLY_INVALID) { return 0u64 }
        rtPutArgument(args, n, word)
        n += 1u64
        if (base) {
            rtPutArgument(args, n, 0u64)
            n += 1u64
        }
    }
    let data = rtApplyView(actual, argc)
    let types = rtApplyView(generic, gcnt)
    if ((data == 0u64 && argc != 0u64) || (types == 0u64 && gcnt != 0u64)) { return 0u64 }
    var i = 0u64
    while (i < argc) {
        let param = loaderGetActualParameterInfo(method, UInt32(i))
        if (param == 0u64) { return 0u64 }
        let ti = rawReadU64(param + PI_OFF_TYPE)
        if (ti == 0u64) { return 0u64 }
        let k = Int8(rawReadU8(ti + UInt64(TI64_TYPE_OFFSET)))
        let obj = zMccReadRefField(0u64, data + i * 8u64)
        if (typeKindIsGeneric(k)) { return 0u64 }
        if (k == TYPE_KIND_ENUM || k == TYPE_KIND_STRUCT || k == TYPE_KIND_TUPLE || k == TYPE_KIND_VARRAY) {
            if (obj == 0u64) { return 0u64 }
            let word = if (k == TYPE_KIND_ENUM) { rtEnumWord(frame, obj, ti, false) } else {
                rtSnapshot(frame, obj, ti, ti)
            }
            if (word == APPLY_INVALID) { return 0u64 }
            rtPutArgument(args, n, word)
        } else if (isRefTypeKind(k)) {
            rtPutArgument(args, n, obj)
        } else if (k > TYPE_KIND_UNIT && k <= TYPE_KIND_INT_NATIVE && obj != 0u64) {
            rtPutArgument(args, n, rawReadU64(obj + 8u64))
        } else {
            return 0u64
        }
        i += 1u64
        n += 1u64
    }
    i = 0u64
    while (i < gcnt) {
        let concrete = rawReadU64(types + i * 8u64)
        if (concrete == 0u64 || typeKindIsGeneric(Int8(rawReadU8(concrete + UInt64(TI64_TYPE_OFFSET))))) {
            return 0u64
        }
        rtPutArgument(args, n, concrete)
        n += 1u64
        i += 1u64
    }
    rtPutArgument(args, n, ti) // declaring TypeInfo
    n += 1u64
    if (isStatic && !ctor) {
        rtPutArgument(args, n, thisTi)
        n += 1u64
    }
    let spill = if (n > APPLY_GPRS) { ((n - APPLY_GPRS + 1u64) & !1u64) * 8u64 } else { 0u64 }
    let low = asmReadSp() - spill - 512u64
    if (low < rawReadU64(tls + 40u64)) {
        if (rawReadU64(tls + CARRIER_GROW_REQUEST) == ENTRY_ARMED) {
            rawWriteU64(tls + CARRIER_GROW_REQUEST, low)
        }
        return 0u64
    }
    let result = unsafe { ApplyCangjieMethodStub(args, spill, entry, tls, out) }
    if (ctor && kind == TYPE_KIND_UNIT) { return rawReadU64(frame + 8u64) }
    if (isRefTypeKind(kind)) { return result }
    let box = zMccNewObject(resultTi, rawReadU32(resultTi + UInt64(TI64_INSTANCE_SIZE_OFFSET)) + 8u32)
    if (box != 0u64 && kind != TYPE_KIND_UNIT) { rawWriteU64(box + 8u64, result) }
    return box
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyInstance(mi: UInt64, obj: UInt64, args: UInt64): UInt64 {
    return rtApply(mi, obj, 0u64, args, 0u64, false)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyStatic(mi: UInt64, args: UInt64, ti: UInt64): UInt64 {
    return rtApply(mi, 0u64, 0u64, args, ti, true)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyGenericInstance(mi: UInt64, obj: UInt64, types: UInt64, args: UInt64): UInt64 {
    return rtApply(mi, obj, types, args, 0u64, false)
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtApplyGenericStatic(mi: UInt64, types: UInt64, args: UInt64, ti: UInt64): UInt64 {
    return rtApply(mi, 0u64, types, args, ti, true)
}
