// Layer 1c (`rt_loader`) — Pure-Cangjie Runtime Reflection Operations & Raw Array Pinning.
//
// Pure-Cangjie replacements for:
//   - `CompilerCalls.cpp:1235-1274` (`CJ_MCC_AcquireRawData`, `CJ_MCC_ReleaseRawData`)
//   - `CompilerCalls.cpp:1601, 1653-1673` (`CJ_MCC_GetMethodReturnType`, `CJ_MCC_GetActualParameterInfo`,
//      `CJ_MCC_CheckMethodActualArgs`, `CJ_MCC_GetMethodAnnotations`)
//   - `CompilerCalls.cpp:1873-2067` (`CJ_MCC_GetEnumConstructorInfoFromAny`, `CJ_MCC_GetNumOfFieldTypes`,
//      `CJ_MCC_GetFieldTypes`, `CJ_MCC_GetAssociatedValues`)
//   - `CompilerCalls.cpp:2158-2185, 2308` (`CJ_MCC_GetInstanceFieldValue`, `CJ_MCC_SetInstanceFieldValue`,
//      `CJ_MCC_GetStaticFieldValue`, `CJ_MCC_SetStaticFieldValue`,
//      `CJ_MCC_GetInstanceFieldAnnotations`, `CJ_MCC_GetStaticFieldAnnotations`,
//      `CJ_MCC_GetParameterAnnotations`, `CJ_MCC_GetTypeInfoAnnotations`)
//
// Zero managed heap allocation inside `rt_loader` (object/array boxing and GC barriers delegate
// cleanly via `LOADER_HOOK_*` using zero-C2N `asmCallFn3`), zero libc, zero `CJ_MCC_C2NStub`.

package rt_loader

import rt_asm.{asmCallFn3}
import rt_mem.{
    atomicLoadAcquireU64,
    atomicStoreReleaseU32,
    atomicStoreReleaseU64,
    rawReadU8,
    rawReadU32,
    rawReadU64,
    rawWriteU8,
    rawWriteU32,
    rawWriteU64,
    rawMemZero
}

// Extra struct offsets verified against `FieldInfo.h`, `MethodInfo.h`, `MClass.h`.
const IFI_OFF_ANNOT_METHOD: UInt64 = 8u64
const SFI_OFF_ADDR: UInt64 = 24u64
const SFI_OFF_ANNOT_METHOD: UInt64 = 32u64
const MI_OFF_RETURN_TYPE: UInt64 = 24u64
const MI_OFF_ANNOT_METHOD: UInt64 = 32u64
const PI_OFF_IS_GENERIC: UInt64 = 12u64
const PI_OFF_ANNOT_METHOD: UInt64 = 24u64
public const TI_MODIFIER_UNKNOWN_SIZE: UInt32 = 0x0040_0000u32

// `MArray` content offset: 8B StateWord + 8B length (`MArray.h`).
const MARRAY_CONTENT_OFF: UInt64 = 16u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func refReadOop(obj: UInt64, slotAddr: UInt64): UInt64 {
    let hook = loaderGetRuntimeHook(LOADER_HOOK_OOP_LOAD)
    if (hook != 0u64) {
        return asmCallFn3(hook, obj, slotAddr, 0u64)
    }
    return rawReadU64(slotAddr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func refWriteOop(obj: UInt64, slotAddr: UInt64, newVal: UInt64): Unit {
    let hook = loaderGetRuntimeHook(LOADER_HOOK_OOP_STORE)
    if (hook != 0u64) {
        let _ = asmCallFn3(hook, obj, slotAddr, newVal)
        return
    }
    rawWriteU64(slotAddr, newVal)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func refValueCopy(dst: UInt64, src: UInt64, ti: UInt64): Unit {
    let bytes = UInt64(rawReadU32(ti + TI_OFF_INSTANCE_SIZE))
    if (bytes == 0u64 || dst == 0u64 || src == 0u64) {
        return
    }
    let hook = loaderGetRuntimeHook(LOADER_HOOK_VALUE_COPY)
    if (hook != 0u64) {
        let _ = asmCallFn3(hook, dst, src, ti)
        return
    }
    timCopyBytes(dst, src, bytes)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func refObjTypeInfo(obj: UInt64): UInt64 {
    if (obj == 0u64) {
        return 0u64
    }
    return rawReadU64(obj) & FI_HEADER_ADDRESS_MASK
}

// ---------------------------------------------------------------------------
// 1. Annotations (`CJ_MCC_Get*Annotations`)
// ---------------------------------------------------------------------------

// Shared annotation builder (`MClass.cpp:1885-1934`, `FieldInfo.cpp:234-263`, `MethodInfo.cpp:265-296`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderBuildAnnotations(annotMethod: UInt64, arrayTi: UInt64): UInt64 {
    if (arrayTi == 0u64) {
        return 0u64
    }
    let payloadSize = UInt64(rawReadU32(arrayTi + TI_OFF_INSTANCE_SIZE))
    let boxSize = UInt64(fiBoxSize(arrayTi))
    let obj = loaderCallHook3(LOADER_HOOK_ALLOC_OBJECT, arrayTi, boxSize, 0u64)
    if (obj == 0u64) {
        return 0u64
    }
    if (annotMethod == 0u64) {
        return obj
    }
    // Array<Object> is a raw array reference, start and length. Keep this
    // temporary off the permanent loader arena and visible on the carrier.
    var result = VArray<UInt64, $3>(repeat: 0u64)
    if (payloadSize > 24u64) { return 0u64 }
    let sretBuf = UInt64(unsafe { CPointer<UInt64>(inout result).toUIntNative() })
    let annotHook = loaderGetRuntimeHook(LOADER_HOOK_EXEC_ANNOT_FUNC)
    if (annotHook != 0u64) {
        if (asmCallFn3(annotHook, annotMethod, sretBuf, 0u64) != 0u64) { return 0u64 }
    } else {
        let _ = asmCallFn3(annotMethod, sretBuf, 0u64, 0u64)
    }
    if (payloadSize > 0u64) {
        refValueCopy(obj + 8u64, sretBuf, arrayTi)
    }
    return obj
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func enumCtorAnnotationMethod(ei: UInt64, idx: UInt32): UInt64 {
    if (ei == 0u64 || omEnumGetReflectVersion(ei) < 2u32) {
        return 0u64
    }
    let instM = UInt64(rawReadU32(ei + EI_OFF_INST_METHOD_CNT))
    let statM = UInt64(rawReadU32(ei + EI_OFF_STAT_METHOD_CNT))
    return rawReadU64(ei + EI_OFF_BASE + (instM + statM + UInt64(idx)) * 8u64)
}

// `CJ_MCC_GetTypeInfoAnnotations(ti, arrayTi)` (`MClass.cpp:2169-2210`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetTypeInfoAnnotations(ti: UInt64, arrayTi: UInt64): UInt64 {
    if (ti == 0u64 || !tiHasReflection(ti)) {
        return loaderBuildAnnotations(0u64, arrayTi)
    }
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    if (omIsEnumKind(kind)) {
        if (omTypeIsEnumCtor(ti) == 0u32) {
            let ei = xmEnumInfoParsed(ti)
            let fnAddr = if (ei != 0u64) { rawReadU64(ei + EI_OFF_ANNOTATION_METHOD) } else { 0u64 }
            return loaderBuildAnnotations(fnAddr, arrayTi)
        }
        let sup = rawReadU64(ti + TI_OFF_SUPER)
        let ei = if (sup != 0u64) { xmEnumInfoParsed(sup) } else { 0u64 }
        if (ei == 0u64 || omEnumGetReflectVersion(ei) < 2u32) {
            return loaderBuildAnnotations(0u64, arrayTi)
        }
        let num = rawReadU32(ei + EI_OFF_CTOR_CNT)
        let selfUuid = rawReadU32(ti + TI_OFF_UUID)
        let ctorsBase = dataRefOffset64(ei + EI_OFF_CTORS)
        let annotSourceEi = if (tiIsGenericInstance(ti) && sup != 0u64) {
            let srcTt = rawReadU64(sup + TI_OFF_SOURCE_GENERIC)
            if (srcTt != 0u64) { rawReadU64(srcTt + TT_OFF_REFLECT_INFO) } else { 0u64 }
        } else {
            ei
        }
        var idx = 0u32
        while (idx < num && ctorsBase != 0u64) {
            let ctorTi = rawReadU64(ctorsBase + UInt64(idx) * ENUM_CTOR_INFO_BYTES + XM_ECI_OFF_TYPE_INFO)
            if (ctorTi == ti || (ctorTi != 0u64 && selfUuid != 0u32 && rawReadU32(ctorTi + TI_OFF_UUID) == selfUuid)) {
                return loaderBuildAnnotations(enumCtorAnnotationMethod(annotSourceEi, idx), arrayTi)
            }
            idx = idx + 1u32
        }
        return loaderBuildAnnotations(0u64, arrayTi)
    }
    let ri = rawReadU64(ti + TI_OFF_REFLECT)
    let fnAddr = if (ri != 0u64) { rawReadU64(ri + RI_OFF_ANNOTATION_METHOD) } else { 0u64 }
    return loaderBuildAnnotations(fnAddr, arrayTi)
}

// `CJ_MCC_GetMethodAnnotations(methodInfo, arrayTi)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetMethodAnnotations(mi: UInt64, arrayTi: UInt64): UInt64 {
    let fnAddr = if (mi != 0u64) { rawReadU64(mi + MI_OFF_ANNOT_METHOD) } else { 0u64 }
    return loaderBuildAnnotations(fnAddr, arrayTi)
}

// `CJ_MCC_GetInstanceFieldAnnotations(fieldInfo, arrayTi)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetInstanceFieldAnnotations(fi: UInt64, arrayTi: UInt64): UInt64 {
    let fnAddr = if (fi != 0u64) { rawReadU64(fi + IFI_OFF_ANNOT_METHOD) } else { 0u64 }
    return loaderBuildAnnotations(fnAddr, arrayTi)
}

// `CJ_MCC_GetStaticFieldAnnotations(fieldInfo, arrayTi)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetStaticFieldAnnotations(fi: UInt64, arrayTi: UInt64): UInt64 {
    let fnAddr = if (fi != 0u64) { rawReadU64(fi + SFI_OFF_ANNOT_METHOD) } else { 0u64 }
    return loaderBuildAnnotations(fnAddr, arrayTi)
}

// `CJ_MCC_GetParameterAnnotations(parameterInfo, arrayTi)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetParameterAnnotations(pi: UInt64, arrayTi: UInt64): UInt64 {
    let fnAddr = if (pi != 0u64) { rawReadU64(pi + PI_OFF_ANNOT_METHOD) } else { 0u64 }
    return loaderBuildAnnotations(fnAddr, arrayTi)
}

// ---------------------------------------------------------------------------
// 2. Reflective Field Get/Set (`CJ_MCC_{Get,Set}{Instance,Static}FieldValue`)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderBoxFieldValue(obj: UInt64, fieldTi: UInt64, fieldAddr: UInt64): UInt64 {
    let kind = fiValueKind(fieldTi)
    if (kind == FI_KIND_REF) {
        return refReadOop(obj, fieldAddr)
    }
    if (kind == FI_KIND_UNSUPPORTED) {
        return 0u64
    }
    let boxSize = UInt64(fiBoxSize(fieldTi))
    let fieldSize = UInt64(rawReadU32(fieldTi + TI_OFF_INSTANCE_SIZE))
    // Keep the base live on the scanned carrier across allocation. The
    // counted page pin also keeps the derived address stable. Static and
    // local storage do not belong to a movable heap page.
    let pin = obj != 0u64 && fieldSize != 0u64 &&
        loaderCallHook3(LOADER_HOOK_IS_HEAP_ADDR, obj, 0u64, 0u64) != 0u64
    if (pin) { let _ = loaderCallHook3(LOADER_HOOK_PIN_ARRAY, obj, 1u64, 0u64) }
    let box = loaderCallHook3(LOADER_HOOK_ALLOC_OBJECT, fieldTi, boxSize, 0u64)
    if (box != 0u64 && fieldSize != 0u64) {
        if (kind == FI_KIND_STRUCT_LIKE || (kind == FI_KIND_VARRAY && tlHasRefField(fieldTi))) {
            refValueCopy(box + 8u64, fieldAddr, fieldTi)
        } else {
            timCopyBytes(box + 8u64, fieldAddr, fieldSize)
        }
    }
    if (pin) { let _ = loaderCallHook3(LOADER_HOOK_PIN_ARRAY, obj, 0u64, 0u64) }
    return box
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderUnboxToField(obj: UInt64, fieldTi: UInt64, fieldAddr: UInt64, newValue: UInt64): UInt64 {
    let kind = fiValueKind(fieldTi)
    if (kind == FI_KIND_REF) {
        refWriteOop(obj, fieldAddr, newValue)
        return 1u64
    }
    if (kind == FI_KIND_UNSUPPORTED || newValue == 0u64) {
        return 0u64
    }
    let fieldSize = UInt64(rawReadU32(fieldTi + TI_OFF_INSTANCE_SIZE))
    if (fieldSize == 0u64) {
        return 1u64
    }
    let src = newValue + 8u64
    if (kind == FI_KIND_STRUCT_LIKE || (kind == FI_KIND_VARRAY && tlHasRefField(fieldTi))) {
        refValueCopy(fieldAddr, src, fieldTi)
    } else {
        timCopyBytes(fieldAddr, src, fieldSize)
    }
    return 1u64
}

// `CJ_MCC_GetInstanceFieldValue(fieldInfo, declaringTi, obj) -> void*` (`FieldInfo.cpp:108-183`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetInstanceFieldValue(fi: UInt64, declaringTi: UInt64, obj: UInt64): UInt64 {
    if (fi == 0u64 || declaringTi == 0u64 || obj == 0u64) {
        return 0u64
    }
    let off = fiFieldOffset(fi, declaringTi)
    let fieldTi = fiFieldType(fi, declaringTi)
    if (off == 0xFFFF_FFFF_FFFF_FFFFu64 || fieldTi == 0u64) {
        return 0u64
    }
    return loaderBoxFieldValue(obj, fieldTi, obj + 8u64 + off)
}

// `CJ_MCC_SetInstanceFieldValue(fieldInfo, declaringTi, obj, newValue)` (`FieldInfo.cpp:185-232`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderSetInstanceFieldValue(fi: UInt64, declaringTi: UInt64, obj: UInt64, newValue: UInt64): UInt64 {
    if (fi == 0u64 || declaringTi == 0u64 || obj == 0u64) {
        return 0u64
    }
    let off = fiFieldOffset(fi, declaringTi)
    let fieldTi = fiFieldType(fi, declaringTi)
    if (off == 0xFFFF_FFFF_FFFF_FFFFu64 || fieldTi == 0u64) {
        return 0u64
    }
    return loaderUnboxToField(obj, fieldTi, obj + 8u64 + off, newValue)
}

// `CJ_MCC_GetStaticFieldValue(fieldInfo) -> void*` (`FieldInfo.cpp:265-315`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetStaticFieldValue(fi: UInt64): UInt64 {
    if (fi == 0u64) {
        return 0u64
    }
    let fieldTi = rawReadU64(fi + SFI_OFF_TYPE)
    let addr = rawReadU64(fi + SFI_OFF_ADDR)
    if (fieldTi == 0u64 || addr == 0u64) {
        return 0u64
    }
    return loaderBoxFieldValue(0u64, fieldTi, addr)
}

// `CJ_MCC_SetStaticFieldValue(fieldInfo, newValue)` (`FieldInfo.cpp:317-357`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderSetStaticFieldValue(fi: UInt64, newValue: UInt64): UInt64 {
    if (fi == 0u64) {
        return 0u64
    }
    let fieldTi = rawReadU64(fi + SFI_OFF_TYPE)
    let addr = rawReadU64(fi + SFI_OFF_ADDR)
    if (fieldTi == 0u64 || addr == 0u64) {
        return 0u64
    }
    return loaderUnboxToField(0u64, fieldTi, addr, newValue)
}

// ---------------------------------------------------------------------------
// 3. Enum / Tuple Field Inspection & Associated Values
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func cstrStartsWithNDO(s: UInt64): Bool {
    // Checks prefix "N$_" (0x4E, 0x24, 0x5F) (`MClass.cpp:2024`).
    return s != 0u64 && rawReadU8(s) == 0x4Eu8 && rawReadU8(s + 1u64) == 0x24u8 && rawReadU8(s + 2u64) == 0x5Fu8
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func cstrEqualsNone(s: UInt64): Bool {
    // Checks exact string "None\0".
    return s != 0u64 && rawReadU8(s) == 0x4Eu8 && rawReadU8(s + 1u64) == 0x6Fu8 &&
        rawReadU8(s + 2u64) == 0x6Eu8 && rawReadU8(s + 3u64) == 0x65u8 && rawReadU8(s + 4u64) == 0u8
}

// `TypeInfo::IsOptionLikeUnassociatedCtor()` (`MClass.cpp:2008-2038`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func omTypeIsOptionLikeUnassociatedCtor(ti: UInt64): UInt32 {
    if (ti == 0u64 || omTypeIsEnumCtor(ti) == 0u32) {
        return 0u32
    }
    let sup = rawReadU64(ti + TI_OFF_SUPER)
    if (sup == 0u64 || Int8(rawReadU8(sup + TI_OFF_TYPE)) == META_KIND_TEMP_ENUM) {
        return 0u32
    }
    let ei = xmEnumInfoParsed(sup)
    if (ei == 0u64 || (rawReadU32(ei + EI_OFF_MODIFIER) & XM_MODIFIER_ENUM_KIND2) == 0u32) {
        return 0u32
    }
    let num = rawReadU32(ei + EI_OFF_CTOR_CNT)
    let ctorsBase = dataRefOffset64(ei + EI_OFF_CTORS)
    let selfUuid = rawReadU32(ti + TI_OFF_UUID)
    var isBareNone = false
    var hasPrefixed = false
    var idx = 0u32
    while (idx < num && ctorsBase != 0u64) {
        let ctor = ctorsBase + UInt64(idx) * ENUM_CTOR_INFO_BYTES
        let ctorName = dataRefOffset64(ctor)
        let ctorTi = rawReadU64(ctor + XM_ECI_OFF_TYPE_INFO)
        let same = (ctorTi == ti) || (ctorTi != 0u64 && selfUuid != 0u32 && rawReadU32(ctorTi + TI_OFF_UUID) == selfUuid)
        if (same) {
            if (cstrStartsWithNDO(ctorName)) {
                return 1u32
            }
            isBareNone = cstrEqualsNone(ctorName)
        } else if (cstrStartsWithNDO(ctorName)) {
            hasPrefixed = true
        }
        idx = idx + 1u32
    }
    return omFlag(isBareNone && !hasPrefixed)
}

// `CJ_MCC_GetNumOfFieldTypes(ti) -> U32` (`CompilerCalls.cpp:1944-1954`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetNumOfFieldTypes(ti: UInt64): UInt32 {
    if (ti == 0u64) {
        return 0u32
    }
    let num = tlFieldNum(ti)
    if (omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE)) && omTypeIsZeroSizedEnum(ti) == 0u32) {
        if (omTypeIsOptionLikeUnassociatedCtor(ti) != 0u32) {
            return if (num >= 2u32) { num - 2u32 } else { 0u32 }
        }
        return if (num >= 1u32) { num - 1u32 } else { 0u32 }
    }
    return num
}

// `CJ_MCC_GetFieldTypes(ti) -> TypeInfo**` (`CompilerCalls.cpp:1956-1968`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetFieldTypes(ti: UInt64): UInt64 {
    if (ti == 0u64) {
        return 0u64
    }
    let fields = rawReadU64(ti + TI_OFF_FIELDS)
    if (omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE)) && omTypeIsZeroSizedEnum(ti) == 0u32) {
        if (omTypeIsOptionLikeUnassociatedCtor(ti) != 0u32) {
            return 0u64
        }
        return if (fields != 0u64) { fields + 8u64 } else { 0u64 }
    }
    return fields
}

// `FieldInitializer::GetEnumTag(obj, ti)` (`FieldInfo.cpp:654-687`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetEnumTag(obj: UInt64, ti: UInt64): Int32 {
    if (obj == 0u64 || ti == 0u64) {
        return 0i32
    }
    var parent = ti
    if (omTypeIsEnumCtor(ti) != 0u32) {
        parent = rawReadU64(ti + TI_OFF_SUPER)
    }
    if (parent == 0u64) {
        return 0i32
    }
    let ei = xmEnumInfoParsed(parent)
    if (ei == 0u64 || omTypeIsZeroSizedEnum(ti) != 0u32) {
        return 0i32
    }
    let isTempEnum = Int8(rawReadU8(parent + TI_OFF_TYPE)) == META_KIND_TEMP_ENUM
    if (!isTempEnum && omTypeIsOptionLikeRefEnum(ti) != 0u32) {
        let ctorNum = rawReadU32(ei + EI_OFF_CTOR_CNT)
        let ctorsBase = dataRefOffset64(ei + EI_OFF_CTORS)
        let fieldRef = refReadOop(obj, obj + 8u64)
        var idx = 0u32
        while (idx < ctorNum && ctorsBase != 0u64) {
            let ctorTi = rawReadU64(ctorsBase + UInt64(idx) * ENUM_CTOR_INFO_BYTES + XM_ECI_OFF_TYPE_INFO)
            let isUnassoc = omTypeIsOptionLikeUnassociatedCtor(ctorTi) != 0u32
            if ((isUnassoc && fieldRef == 0u64) || (!isUnassoc && fieldRef != 0u64)) {
                return Int32(idx)
            }
            idx = idx + 1u32
        }
        return 0i32
    }
    if (!isTempEnum && (rawReadU32(ei + EI_OFF_MODIFIER) & XM_MODIFIER_ENUM_KIND2) != 0u32) {
        return Int32(Int8(rawReadU8(obj + 8u64)))
    }
    return Int32(rawReadU32(obj + 8u64))
}

// `CJ_MCC_GetEnumConstructorInfoFromAny(obj) -> EnumCtorInfo*` (`CompilerCalls.cpp:1873-1886`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetEnumConstructorInfoFromAny(obj: UInt64): UInt64 {
    let ti = refObjTypeInfo(obj)
    if (ti == 0u64 || !omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        return 0u64
    }
    var ei = xmEnumInfoParsed(ti)
    if (omTypeIsEnumCtor(ti) != 0u32) {
        let sup = rawReadU64(ti + TI_OFF_SUPER)
        ei = if (sup != 0u64) { xmEnumInfoParsed(sup) } else { 0u64 }
    }
    if (ei == 0u64) {
        return 0u64
    }
    let tag = loaderGetEnumTag(obj, ti)
    if (tag < 0i32 || UInt32(tag) >= rawReadU32(ei + EI_OFF_CTOR_CNT)) {
        return 0u64
    }
    let ctorsBase = dataRefOffset64(ei + EI_OFF_CTORS)
    if (ctorsBase == 0u64) {
        return 0u64
    }
    return ctorsBase + UInt64(UInt32(tag)) * ENUM_CTOR_INFO_BYTES
}

// `CJ_MCC_GetAssociatedValues(obj, arrayTi) -> ObjRef` (`CompilerCalls.cpp:2014-2067`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetAssociatedValues(obj: UInt64, arrayTi: UInt64): UInt64 {
    if (obj == 0u64 || arrayTi == 0u64) {
        return 0u64
    }
    var ti = refObjTypeInfo(obj)
    if (ti == 0u64) {
        return 0u64
    }
    if (omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE)) && omTypeIsEnumCtor(ti) == 0u32) {
        let ei = xmEnumInfoParsed(ti)
        if (ei != 0u64) {
            let tag = loaderGetEnumTag(obj, ti)
            let ctorsBase = dataRefOffset64(ei + EI_OFF_CTORS)
            if (tag >= 0i32 && UInt32(tag) < rawReadU32(ei + EI_OFF_CTOR_CNT) && ctorsBase != 0u64) {
                let ctorTi = rawReadU64(ctorsBase + UInt64(UInt32(tag)) * ENUM_CTOR_INFO_BYTES + XM_ECI_OFF_TYPE_INFO)
                if (ctorTi != 0u64) {
                    ti = ctorTi
                }
            }
        }
    }
    let fieldNum = UInt64(loaderGetNumOfFieldTypes(ti))
    let rawArrayTi = tlFieldType(arrayTi, 0u32)
    let rawArr = loaderCallHook3(LOADER_HOOK_ALLOC_ARRAY, rawArrayTi, fieldNum, 8u64)
    if (rawArr == 0u64) {
        return 0u64
    }
    let offsets = rawReadU64(ti + TI_OFF_FIELD_OFFSETS)
    var idx = 0u64
    while (idx < fieldNum) {
        let fIdx = fiArgFieldIndex(ti, idx)
        let fTi = tlFieldType(ti, UInt32(fIdx))
        let fOff = if (offsets != 0u64) { UInt64(rawReadU32(offsets + fIdx * 4u64)) } else { 0u64 }
        let boxed = if (fTi != 0u64) { loaderBoxFieldValue(obj, fTi, obj + 8u64 + fOff) } else { 0u64 }
        refWriteOop(rawArr, rawArr + MARRAY_CONTENT_OFF + idx * 8u64, boxed)
        idx = idx + 1u64
    }
    let arrayObjSize = UInt64(fiBoxSize(arrayTi))
    let arrayObj = loaderCallHook3(LOADER_HOOK_ALLOC_OBJECT, arrayTi, arrayObjSize, 0u64)
    if (arrayObj == 0u64) {
        return 0u64
    }
    refWriteOop(arrayObj, arrayObj + 8u64, rawArr)
    rawWriteU64(arrayObj + 16u64, 0u64)
    rawWriteU64(arrayObj + 24u64, fieldNum)
    return arrayObj
}

// ---------------------------------------------------------------------------
// 4. Method Return Type, Actual Parameters & Argument Validation
// ---------------------------------------------------------------------------

// Resolves a generic type referenced by a method (`MethodInfo.cpp:432-520`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func methodResolveGenericType(mi: UInt64, gti: UInt64, genericArgs: UInt64): UInt64 {
    if (gti == 0u64) {
        return 0u64
    }
    let kind = Int8(rawReadU8(gti + GTI_OFF_TYPE))
    if (kind == META_KIND_GENERIC_TI && genericArgs != 0u64) {
        let rawArr = refReadOop(genericArgs, genericArgs)
        let start = rawReadU64(genericArgs + 8u64)
        let length = rawReadU64(genericArgs + 16u64)
        if (rawArr == 0u64 || miArrayViewInBounds(start, length, rawReadU64(rawArr + 8u64)) == 0u32) {
            return 0u64
        }
        let gCnt = UInt32(readU16LE(mi + MI_OFF_GENERIC_PARAM_CNT))
        var idx = 0u32
        while (idx < gCnt) {
            if (omMethodGetGenericParameterInfo(mi, idx) == gti) {
                if (UInt64(idx) >= length) {
                    return 0u64
                }
                return rawReadU64(rawArr + MARRAY_CONTENT_OFF + (start + UInt64(idx)) * 8u64)
            }
            idx = idx + 1u32
        }
    }
    if (kind == META_KIND_GENERIC_TI) {
        let declTi = rawReadU64(mi + TL_MI_OFF_DECLARING_TYPE)
        if (declTi == 0u64 || !tiIsGenericInstance(declTi)) {
            return 0u64
        }
        var ri = atomicLoadAcquireU64(timU64Ptr(declTi + TI_OFF_REFLECT))
        if (ri == 0u64) {
            let src = rawReadU64(declTi + TI_OFF_SOURCE_GENERIC)
            if (src != 0u64) {
                ri = rawReadU64(src + TT_OFF_REFLECT_INFO)
            }
        }
        let declGti = if (ri != 0u64) { rawReadU64(ri + RI_OFF_DECLARING_GTI) } else { 0u64 }
        if (declGti == 0u64) {
            return 0u64
        }
        let gCnt = UInt64(rawReadU8(declGti + GTI_OFF_ARGS_NUM))
        let gArr = rawReadU64(declGti + GTI_OFF_ARGS_OR_CONSTRAINTS)
        var tArgs = rawReadU64(declTi + TI_OFF_TYPE_ARGS)
        var tLimit = gCnt
        let dKind = Int8(rawReadU8(declTi + TI_OFF_TYPE))
        if (tArgs == 0u64 && (dKind == META_KIND_RAWARRAY || dKind == META_KIND_CPOINTER || dKind == META_KIND_VARRAY)) {
            tArgs = declTi + TI_OFF_SUPER
            tLimit = if (gCnt > 1u64) { 1u64 } else { gCnt }
        }
        var idx = 0u64
        while (idx < tLimit && gArr != 0u64 && tArgs != 0u64) {
            if (rawReadU64(gArr + idx * 8u64) == gti) {
                return rawReadU64(tArgs + idx * 8u64)
            }
            idx = idx + 1u64
        }
        return 0u64
    }
    if (kind == META_KIND_GENERIC_CUSTOM) {
        let tt = rawReadU64(gti + GTI_OFF_SOURCE_GENERIC)
        let cnt = UInt64(rawReadU8(gti + GTI_OFF_ARGS_NUM))
        let gArr = rawReadU64(gti + GTI_OFF_ARGS_OR_CONSTRAINTS)
        if (tt == 0u64 || cnt == 0u64 || cnt > 256u64 || gArr == 0u64) {
            return 0u64
        }
        var resolvedArr = VArray<UInt64, $256>(repeat: 0u64)
        let resolvedArgs = UInt64(unsafe { CPointer<UInt64>(inout resolvedArr).toUIntNative() })
        var idx = 0u64
        while (idx < cnt) {
            let sub = rawReadU64(gArr + idx * 8u64)
            var rTi = sub
            if (sub != 0u64 && tiIsGeneric(sub)) {
                rTi = methodResolveGenericType(mi, sub, genericArgs)
                if (rTi == 0u64 && genericArgs != 0u64) {
                    rTi = methodResolveGenericType(mi, sub, 0u64)
                }
                if (rTi == 0u64 || tiIsGeneric(rTi)) {
                    return 0u64
                }
            }
            rawWriteU64(resolvedArgs + idx * 8u64, rTi)
            idx = idx + 1u64
        }
        return loaderGetOrCreateTypeInfo(tt, UInt32(cnt), resolvedArgs)
    }
    return gti
}

// `CJ_MCC_GetMethodReturnType(methodInfo) -> TypeInfo*` (`MethodInfo.cpp:458-469`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetMethodReturnType(mi: UInt64): UInt64 {
    if (mi == 0u64) {
        return 0u64
    }
    let retTi = rawReadU64(mi + MI_OFF_RETURN_TYPE)
    if (retTi == 0u64 || !tiIsGeneric(retTi)) {
        return retTi
    }
    let resolved = methodResolveGenericType(mi, retTi, 0u64)
    return if (resolved != 0u64) { resolved } else { retTi }
}

// `CJ_MCC_GetActualParameterInfo(methodInfo, index) -> ParameterInfo*` (`MethodInfo.cpp:304-327`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetActualParameterInfo(mi: UInt64, index: UInt32): UInt64 {
    if (mi == 0u64 || index >= UInt32(readU16LE(mi + MI_OFF_ACTUAL_PARAM_CNT))) {
        return 0u64
    }
    let base = dataRefOffset64(mi + OM_MI_OFF_ACTUAL_PARAMS)
    if (base == 0u64) {
        return 0u64
    }
    let pi = base + UInt64(index) * TL_PI_BYTES
    let declTi = rawReadU64(mi + TL_MI_OFF_DECLARING_TYPE)
    if (declTi == 0u64) {
        return pi
    }
    let paramTi = atomicLoadAcquireU64(timU64Ptr(pi + PI_OFF_TYPE))
    if (paramTi == 0u64 || !tiIsGeneric(paramTi)) {
        return pi
    }
    let resolved = methodResolveGenericType(mi, paramTi, 0u64)
    if (resolved != 0u64) {
        let isBareGeneric = Int8(rawReadU8(paramTi + GTI_OFF_TYPE)) == META_KIND_GENERIC_TI
        let isKnownStruct = rawReadU8(resolved + TI_OFF_TYPE) == TL_KIND_STRUCT &&
            omTypeGetReflectionVersion(resolved) != 0u32 &&
            (omTypeGetModifier(resolved) & TI_MODIFIER_UNKNOWN_SIZE) == 0u32
        if (isBareGeneric || !isKnownStruct) {
            atomicStoreReleaseU32(timU32Ptr(pi + PI_OFF_IS_GENERIC), 1u32)
        }
        atomicStoreReleaseU64(timU64Ptr(pi + PI_OFF_TYPE), resolved)
    }
    return pi
}

// `CJ_MCC_CheckMethodActualArgs(methodInfo, genericArgs, actualArgs) -> Bool` (`MethodInfo.cpp:365-429`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderCheckMethodActualArgs(mi: UInt64, genericArgs: UInt64, actualArgs: UInt64): Bool {
    if (mi == 0u64 || actualArgs == 0u64) {
        return false
    }
    let gCnt = UInt32(readU16LE(mi + MI_OFF_GENERIC_PARAM_CNT))
    if (gCnt > 0u32) {
        if (genericArgs == 0u64) {
            return false
        }
        let gRaw = refReadOop(genericArgs, genericArgs)
        let gStart = rawReadU64(genericArgs + 8u64)
        let gLen = rawReadU64(genericArgs + 16u64)
        if (gRaw == 0u64 || miArrayViewInBounds(gStart, gLen, rawReadU64(gRaw + 8u64)) == 0u32 || gLen < UInt64(gCnt)) {
            return false
        }
        var gIdx = 0u32
        while (gIdx < gCnt) {
            let gti = omMethodGetGenericParameterInfo(mi, gIdx)
            if (gti == 0u64) {
                return false
            }
            let actualG = methodResolveGenericType(mi, gti, genericArgs)
            if (actualG == 0u64 || tiIsGeneric(actualG)) {
                return false
            }
            let cCnt = rawReadU32(gti + GTI_OFF_CONSTRAINT_NUM)
            let cArr = rawReadU64(gti + GTI_OFF_ARGS_OR_CONSTRAINTS)
            var cIdx = 0u32
            if (cCnt != 0u32 && cArr == 0u64) { return false }
            while (cIdx < cCnt) {
                var cTi = rawReadU64(cArr + UInt64(cIdx) * 8u64)
                if (cTi != 0u64 && tiIsGeneric(cTi)) {
                    cTi = methodResolveGenericType(mi, cTi, genericArgs)
                }
                if (!timSatisfiesConstraint(actualG, cTi)) {
                    return false
                }
                cIdx = cIdx + 1u32
            }
            gIdx = gIdx + 1u32
        }
    }

    let aRaw = refReadOop(actualArgs, actualArgs)
    let aStart = rawReadU64(actualArgs + 8u64)
    let aLen = rawReadU64(actualArgs + 16u64)
    if (aRaw == 0u64 || miArrayViewInBounds(aStart, aLen, rawReadU64(aRaw + 8u64)) == 0u32) {
        return false
    }
    if (aLen != UInt64(readU16LE(mi + MI_OFF_ACTUAL_PARAM_CNT))) {
        return false
    }
    var idx = 0u64
    while (idx < aLen) {
        let argObj = refReadOop(aRaw, aRaw + MARRAY_CONTENT_OFF + (aStart + idx) * 8u64)
        let pi = loaderGetActualParameterInfo(mi, UInt32(idx))
        if (argObj == 0u64 || pi == 0u64) {
            return false
        }
        var argType = rawReadU64(pi + PI_OFF_TYPE)
        if (argType != 0u64 && tiIsGeneric(argType)) {
            argType = methodResolveGenericType(mi, argType, genericArgs)
        }
        if (argType == 0u64 || !loaderIsSubType(refObjTypeInfo(argObj), argType)) {
            return false
        }
        idx = idx + 1u64
    }
    return true
}

// ---------------------------------------------------------------------------
// 5. Raw Array Data Acquisition & Release (`CJ_MCC_{Acquire,Release}RawData`)
// ---------------------------------------------------------------------------

// `CJ_MCC_AcquireRawData(array, isCopy*) -> void*` (`CompilerCalls.cpp:1235-1260`)
// Call the existing rt_api leaf directly. zRuntimePinArray -> zPageOf
// checks unsigned (array - heapBase) < virtualSize before the page lookup.
// LTO can inline this check without a separate heap predicate or hook call.
@FastNative
foreign func rtLoaderPin(array: UInt64, enter: UInt64, unused: UInt64): UInt64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderAcquireRawData(array: UInt64, isCopy: UInt64): UInt64 {
    if (array == 0u64) {
        return 0u64
    }
    if (isCopy != 0u64) {
        rawWriteU8(isCopy, 0u8)
    }
    let _ = unsafe { rtLoaderPin(array, 1u64, 0u64) }
    return array + MARRAY_CONTENT_OFF
}

// `CJ_MCC_ReleaseRawData(array, rawPtr)` (`CompilerCalls.cpp:1263-1274`)
// ZGC `jni.cpp:2890-2896`: never dereferences the object header.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderReleaseRawData(array: UInt64, rawPtr: UInt64): UInt64 {
    let _ = rawPtr
    if (array == 0u64) {
        return 0u64
    }
    let _ = unsafe { rtLoaderPin(array, 0u64, 0u64) }
    return 1u64
}
