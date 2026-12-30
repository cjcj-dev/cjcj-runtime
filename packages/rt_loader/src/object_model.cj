// Layer 1c (`rt_loader`) — Pure-Cangjie `ObjectModel` metadata accessors.
//
// Live replacements for C++ member functions of `PackageInfo`, `ReflectInfo`, `EnumInfo`,
// `EnumDebugInfo`, `TypeTemplate`, `TypeInfo`, `InstanceFieldInfo`, `MethodInfo` and
// `ParameterInfo` whose bodies only read or write compiler-emitted metadata records.
// `CjcjSelfhost.cmake` binds each C++ member symbol to the function here and the C++ body is
// compiled out (`CJCJ_SELFHOST_LOADER`).
//
// ABI: `this` and every pointer travel as `UInt64`; `bool` and `U8` results are returned as
// `UInt32` so the whole return register is defined for C++ callers. Setters bound to C++ `void`
// members return a dummy `UInt64`: a `Unit` result is returned through a hidden pointer in the first
// argument register, which would shift every argument of a C++ call by one.
//
// Null handling follows the C++ bodies exactly: a pointer the C++ code dereferences unchecked is
// read unchecked here as well.

package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU64}

// `Flags.h`
const OM_FLAG_HAS_REF_FIELD: UInt8 = 0x01u8
const OM_MODIFIER_SRET_MASK: UInt32 = 0x001E_0000u32
const OM_MODIFIER_ENUM_CTOR: UInt32 = 0x0020_0000u32

// `TypeTemplate::finalizerMethod`, `TypeInfo::{finalizerMethod,sourceGeneric}` (union)
const OM_TT_OFF_TYPE: UInt64 = 8u64
const OM_TT_OFF_FINALIZER: UInt64 = 32u64
const OM_TI_OFF_FINALIZER: UInt64 = 40u64

// `MethodInfo::actualParameterInfos`
const OM_MI_OFF_ACTUAL_PARAMS: UInt64 = 48u64

// `PackageInfo` (`PackageInfo.h`)
const OM_PKG_OFF_RELATED: UInt64 = 0u64
const OM_PKG_OFF_TYPE_INFO_CNT: UInt64 = 8u64
const OM_PKG_OFF_TYPE_TEMPLATE_CNT: UInt64 = 12u64
const OM_PKG_OFF_GLOBAL_METHOD_CNT: UInt64 = 16u64
const OM_PKG_OFF_BASE: UInt64 = 72u64

const OM_SLOT: UInt64 = 8u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omSlot(addr: UInt64, index: UInt64): UInt64 {
    return addr + index * OM_SLOT
}

// `DataRefOffset64`: store `target` relative to the field itself.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omSetRef(fieldAddr: UInt64, target: UInt64): Unit {
    rawWriteU64(fieldAddr, target - fieldAddr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omIsEnumKind(kind: UInt8): Bool {
    let k = Int8(kind)
    return k == META_KIND_ENUM || k == META_KIND_TEMP_ENUM
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omFlag(value: Bool): UInt32 {
    if (value) {
        return 1u32
    }
    return 0u32
}

// `MODIFIER_REFLECT_VER_BIT1..3` are the consecutive bits 28..30.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omReflectVersion(modifier: UInt32): UInt32 {
    return (modifier >> 28) & 7u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omRiStaticFields(ri: UInt64): UInt64 {
    return omSlot(ri + RI_OFF_BASE, UInt64(readU16LE(ri + RI_OFF_INST_FIELD_CNT)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omRiInstanceMethods(ri: UInt64): UInt64 {
    return omSlot(omRiStaticFields(ri), UInt64(readU16LE(ri + RI_OFF_STAT_FIELD_CNT)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omRiStaticMethods(ri: UInt64): UInt64 {
    return omSlot(omRiInstanceMethods(ri), UInt64(rawReadU32(ri + RI_OFF_INST_METHOD_CNT)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omEiStaticMethods(ei: UInt64): UInt64 {
    return omSlot(ei + EI_OFF_BASE, UInt64(rawReadU32(ei + EI_OFF_INST_METHOD_CNT)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omPkgTypeTemplates(pkg: UInt64): UInt64 {
    return omSlot(pkg + OM_PKG_OFF_BASE, UInt64(rawReadU32(pkg + OM_PKG_OFF_TYPE_INFO_CNT)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omPkgGlobalMethods(pkg: UInt64): UInt64 {
    return omSlot(omPkgTypeTemplates(pkg), UInt64(rawReadU32(pkg + OM_PKG_OFF_TYPE_TEMPLATE_CNT)))
}

// `strcmp(lhs, rhs) == 0`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omCStrEquals(lhs: UInt64, rhs: UInt64): Bool {
    var i = 0u64
    while (true) {
        let c = rawReadU8(lhs + i)
        if (c != rawReadU8(rhs + i)) {
            return false
        }
        if (c == 0u8) {
            return true
        }
        i += 1u64
    }
    return false
}

// `PackageInfo::GetTypeInfo(const char*)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omPackageGetTypeInfoByName(pkg: UInt64, name: UInt64): UInt64 {
    var cur = pkg
    while (cur != 0u64) {
        let base = cur + OM_PKG_OFF_BASE
        let count = UInt64(rawReadU32(cur + OM_PKG_OFF_TYPE_INFO_CNT))
        var i = 0u64
        while (i < count) {
            let ti = rawReadU64(omSlot(base, i))
            if (omCStrEquals(name, rawReadU64(ti + TI_OFF_NAME))) {
                return ti
            }
            i += 1u64
        }
        cur = rawReadU64(cur + OM_PKG_OFF_RELATED)
    }
    return 0u64
}

// `PackageInfo::GetTypeTemplate(const char*)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omPackageGetTypeTemplateByName(pkg: UInt64, name: UInt64): UInt64 {
    var cur = pkg
    while (cur != 0u64) {
        let base = omPkgTypeTemplates(cur)
        let count = UInt64(rawReadU32(cur + OM_PKG_OFF_TYPE_TEMPLATE_CNT))
        var i = 0u64
        while (i < count) {
            let tt = rawReadU64(omSlot(base, i))
            if (tt != 0u64 && omCStrEquals(name, rawReadU64(tt))) {
                return tt
            }
            i += 1u64
        }
        cur = rawReadU64(cur + OM_PKG_OFF_RELATED)
    }
    return 0u64
}

// `PackageInfo::GetTypeInfo(U32)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omPackageGetTypeInfo(pkg: UInt64, index: UInt32): UInt64 {
    return rawReadU64(omSlot(pkg + OM_PKG_OFF_BASE, UInt64(index)))
}

// `PackageInfo::GetGlobalMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omPackageGetGlobalMethodInfo(pkg: UInt64, index: UInt32): UInt64 {
    return dataRefOffset64(omSlot(omPkgGlobalMethods(pkg), UInt64(index)))
}

// `PackageInfo::GetGlobalFieldInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omPackageGetGlobalFieldInfo(pkg: UInt64, index: UInt32): UInt64 {
    let fields = omSlot(omPkgGlobalMethods(pkg), UInt64(rawReadU32(pkg + OM_PKG_OFF_GLOBAL_METHOD_CNT)))
    return dataRefOffset64(omSlot(fields, UInt64(index)))
}

// `ReflectInfo::SetFieldNames`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectSetFieldNames(ri: UInt64, fieldNames: UInt64): UInt64 {
    omSetRef(ri + RI_OFF_FIELD_NAMES, fieldNames)
    return 0u64
}

// `ReflectInfo::SetInstanceMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectSetInstanceMethodInfo(ri: UInt64, index: UInt32, methodInfo: UInt64): UInt64 {
    omSetRef(omSlot(omRiInstanceMethods(ri), UInt64(index)), methodInfo)
    return 0u64
}

// `ReflectInfo::SetStaticMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectSetStaticMethodInfo(ri: UInt64, index: UInt32, methodInfo: UInt64): UInt64 {
    omSetRef(omSlot(omRiStaticMethods(ri), UInt64(index)), methodInfo)
    return 0u64
}

// `ReflectInfo::GetFieldName`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectGetFieldName(ri: UInt64, index: UInt32): UInt64 {
    let entry = omSlot(dataRefOffset64(ri + RI_OFF_FIELD_NAMES), UInt64(index))
    return entry + rawReadU64(entry)
}

// `ReflectInfo::GetInstanceFieldInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectGetInstanceFieldInfo(ri: UInt64, index: UInt32): UInt64 {
    return dataRefOffset64(omSlot(ri + RI_OFF_BASE, UInt64(index)))
}

// `ReflectInfo::GetStaticFieldInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectGetStaticFieldInfo(ri: UInt64, index: UInt32): UInt64 {
    return dataRefOffset64(omSlot(omRiStaticFields(ri), UInt64(index)))
}

// `ReflectInfo::GetInstanceMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectGetInstanceMethodInfo(ri: UInt64, index: UInt32): UInt64 {
    return dataRefOffset64(omSlot(omRiInstanceMethods(ri), UInt64(index)))
}

// `ReflectInfo::GetStaticMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectGetStaticMethodInfo(ri: UInt64, index: UInt32): UInt64 {
    return dataRefOffset64(omSlot(omRiStaticMethods(ri), UInt64(index)))
}

// `ReflectInfo::GetReflectVersion`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omReflectGetReflectVersion(ri: UInt64): UInt32 {
    return omReflectVersion(rawReadU32(ri + RI_OFF_MODIFIER))
}

// `EnumInfo::GetReflectVersion`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omEnumGetReflectVersion(ei: UInt64): UInt32 {
    return omReflectVersion(rawReadU32(ei + EI_OFF_MODIFIER))
}

// `EnumInfo::GetInstanceMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omEnumGetInstanceMethodInfo(ei: UInt64, index: UInt32): UInt64 {
    return dataRefOffset64(omSlot(ei + EI_OFF_BASE, UInt64(index)))
}

// `EnumInfo::GetStaticMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omEnumGetStaticMethodInfo(ei: UInt64, index: UInt32): UInt64 {
    return dataRefOffset64(omSlot(omEiStaticMethods(ei), UInt64(index)))
}

// `EnumInfo::SetInstanceMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omEnumSetInstanceMethodInfo(ei: UInt64, index: UInt32, methodInfo: UInt64): UInt64 {
    omSetRef(omSlot(ei + EI_OFF_BASE, UInt64(index)), methodInfo)
    return 0u64
}

// `EnumInfo::SetStaticMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omEnumSetStaticMethodInfo(ei: UInt64, index: UInt32, methodInfo: UInt64): UInt64 {
    omSetRef(omSlot(omEiStaticMethods(ei), UInt64(index)), methodInfo)
    return 0u64
}

// `EnumDebugInfo::SetEnumCtors`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omEnumDebugSetEnumCtors(info: UInt64, ctors: UInt64): UInt64 {
    omSetRef(info + EI_OFF_CTORS, ctors)
    return 0u64
}

// `TypeTemplate::ReflectIsEnable`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTemplateReflectIsEnable(tt: UInt64): UInt32 {
    return omFlag((rawReadU8(tt + TT_OFF_FLAG) & META_FLAG_REFLECTION) != 0u8)
}

// `TypeTemplate::IsEnumCtor`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTemplateIsEnumCtor(tt: UInt64): UInt32 {
    if (!omIsEnumKind(rawReadU8(tt + OM_TT_OFF_TYPE))) {
        return 0u32
    }
    let info = rawReadU64(tt + TT_OFF_REFLECT_INFO)
    return omFlag(info == 0u64 || (rawReadU32(info + EI_OFF_MODIFIER) & OM_MODIFIER_ENUM_CTOR) != 0u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func omTypeReflectOrTemplateEnumInfo(ti: UInt64): UInt64 {
    if (omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        return xmEnumInfo(ti)
    }
    return rawReadU64(ti + TI_OFF_REFLECT)
}

// `TypeInfo::GetReflectInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetReflectInfo(ti: UInt64): UInt64 {
    return omTypeReflectOrTemplateEnumInfo(ti)
}

// `TypeInfo::ReflectIsEnable`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeReflectIsEnable(ti: UInt64): UInt32 {
    return omFlag((rawReadU8(ti + TI_OFF_FLAG) & META_FLAG_REFLECTION) != 0u8)
}

// `TypeInfo::GetReflectionVersion`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetReflectionVersion(ti: UInt64): UInt32 {
    if ((rawReadU8(ti + TI_OFF_FLAG) & META_FLAG_REFLECTION) == 0u8) {
        return 0u32
    }
    let info = omTypeReflectOrTemplateEnumInfo(ti)
    if (info == 0u64) {
        return 0u32
    }
    return omReflectVersion(rawReadU32(info + RI_OFF_MODIFIER))
}

// `TypeInfo::GetModifier`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetModifier(ti: UInt64): UInt32 {
    let kind = Int8(rawReadU8(ti + TI_OFF_TYPE))
    if (kind == META_KIND_GENERIC_TI || kind == META_KIND_GENERIC_CUSTOM) {
        return META_MODIFIER_INVALID
    }
    if (!tiHasReflection(ti)) {
        return META_MODIFIER_INVALID
    }
    let info = omTypeReflectOrTemplateEnumInfo(ti)
    if (info == 0u64) {
        return META_MODIFIER_INVALID
    }
    return rawReadU32(info + RI_OFF_MODIFIER)
}

// `TypeInfo::SetFlagHasRefField`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeSetFlagHasRefField(ti: UInt64): UInt64 {
    rawWriteU8(ti + TI_OFF_FLAG, rawReadU8(ti + TI_OFF_FLAG) | OM_FLAG_HAS_REF_FIELD)
    return 0u64
}

// `TypeInfo::IsEnumCtor`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeIsEnumCtor(ti: UInt64): UInt32 {
    if (!omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        return 0u32
    }
    let info = xmEnumInfo(ti)
    return omFlag(info == 0u64 || (rawReadU32(info + EI_OFF_MODIFIER) & OM_MODIFIER_ENUM_CTOR) != 0u32)
}

// `TypeInfo::GetFinalizeMethod`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetFinalizeMethod(ti: UInt64): UInt64 {
    if (!tiIsGenericInstance(ti)) {
        return rawReadU64(ti + OM_TI_OFF_FINALIZER)
    }
    let source = rawReadU64(ti + TI_OFF_SOURCE_GENERIC)
    return if (source != 0u64) { rawReadU64(source + OM_TT_OFF_FINALIZER) } else { 0u64 }
}

// `TypeInfo::GetNumOfInstanceFieldInfos`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetNumOfInstanceFieldInfos(ti: UInt64): UInt32 {
    if (!tiHasReflection(ti)) {
        return 0u32
    }
    return UInt32(readU16LE(tiFieldReflectInfo(ti) + RI_OFF_INST_FIELD_CNT))
}

// `TypeInfo::GetNumOfStaticFieldInfos`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetNumOfStaticFieldInfos(ti: UInt64): UInt32 {
    if (!tiHasReflection(ti)) {
        return 0u32
    }
    return UInt32(readU16LE(tiFieldReflectInfo(ti) + RI_OFF_STAT_FIELD_CNT))
}

// `TypeInfo::GetNumOfInstanceMethodInfos`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetNumOfInstanceMethodInfos(ti: UInt64): UInt32 {
    if (!tiHasReflection(ti)) {
        return 0u32
    }
    let info = omTypeReflectOrTemplateEnumInfo(ti)
    if (info == 0u64) {
        return 0u32
    }
    return rawReadU32(info + RI_OFF_INST_METHOD_CNT)
}

// `TypeInfo::GetNumOfStaticMethodInfos`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetNumOfStaticMethodInfos(ti: UInt64): UInt32 {
    if (!tiHasReflection(ti)) {
        return 0u32
    }
    let info = omTypeReflectOrTemplateEnumInfo(ti)
    if (info == 0u64) {
        return 0u32
    }
    return rawReadU32(info + RI_OFF_STAT_METHOD_CNT)
}

// `TypeInfo::GetInstanceFieldInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetInstanceFieldInfo(ti: UInt64, index: UInt32): UInt64 {
    return omReflectGetInstanceFieldInfo(tiFieldReflectInfo(ti), index)
}

// `TypeInfo::GetStaticFieldInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeGetStaticFieldInfo(ti: UInt64, index: UInt32): UInt64 {
    return omReflectGetStaticFieldInfo(tiFieldReflectInfo(ti), index)
}

// `TypeInfo::GetInstanceMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func omTypeGetInstanceMethodInfo(ti: UInt64, index: UInt32): UInt64 {
    if (omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        let info = xmEnumInfoParsed(ti)
        if (info == 0u64) { return 0u64 }
        return omEnumGetInstanceMethodInfo(info, index)
    }
    let info = rawReadU64(ti + TI_OFF_REFLECT)
    if (info == 0u64) { return 0u64 }
    return omReflectGetInstanceMethodInfo(info, index)
}

// `TypeInfo::GetStaticMethodInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func omTypeGetStaticMethodInfo(ti: UInt64, index: UInt32): UInt64 {
    if (omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE))) {
        let info = xmEnumInfoParsed(ti)
        if (info == 0u64) { return 0u64 }
        return omEnumGetStaticMethodInfo(info, index)
    }
    let info = rawReadU64(ti + TI_OFF_REFLECT)
    if (info == 0u64) { return 0u64 }
    return omReflectGetStaticMethodInfo(info, index)
}

// `InstanceFieldInfo::GetModifier`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omInstanceFieldGetModifier(field: UInt64): UInt32 {
    return rawReadU32(field + IFI_OFF_MODIFIER)
}

// `MethodInfo::GetEntryPoint`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omMethodGetEntryPoint(method: UInt64): UInt64 {
    return rawReadU64(method + MI_OFF_ENTRYPOINT)
}

// `MethodInfo::HasSRet`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omMethodHasSRet(method: UInt64): UInt32 {
    return omFlag((rawReadU32(method + MI_OFF_MODIFIER) & OM_MODIFIER_SRET_MASK) != 0u32)
}

// `MethodInfo::SetMethodName`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omMethodSetMethodName(method: UInt64, name: UInt64): UInt64 {
    omSetRef(method + MI_OFF_NAME, name)
    return 0u64
}

// `MethodInfo::SetActualParameterInfos`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omMethodSetActualParameterInfos(method: UInt64, infos: UInt64): UInt64 {
    omSetRef(method + OM_MI_OFF_ACTUAL_PARAMS, infos)
    return 0u64
}

// `MethodInfo::SetGenericParameterInfos`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omMethodSetGenericParameterInfos(method: UInt64, infos: UInt64): UInt64 {
    omSetRef(method + MI_OFF_GENERIC_PARAMS, infos)
    return 0u64
}

// `MethodInfo::GetGenericParameterInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omMethodGetGenericParameterInfo(method: UInt64, index: UInt32): UInt64 {
    if (index >= UInt32(readU16LE(method + MI_OFF_GENERIC_PARAM_CNT))) {
        return 0u64
    }
    return rawReadU64(omSlot(dataRefOffset64(method + MI_OFF_GENERIC_PARAMS), UInt64(index)))
}

// `ParameterInfo::SetName`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omParameterSetName(param: UInt64, name: UInt64): UInt64 {
    omSetRef(param + PI_OFF_NAME, name)
    return 0u64
}

// ConstructorInfo.apply enters through the static stub, but the metadata
// describes an instance initializer. A static method has no receiver.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func omMethodIsInitializer(method: UInt64): Bool {
    if ((rawReadU32(method + MI_OFF_MODIFIER) & 0x1000u32) != 0u32) { return false }
    let name = dataRefOffset64(method + MI_OFF_NAME)
    return name != 0u64 && rawReadU8(name) == 105u8 && rawReadU8(name + 1u64) == 110u8 &&
        rawReadU8(name + 2u64) == 105u8 && rawReadU8(name + 3u64) == 116u8 && rawReadU8(name + 4u64) == 0u8
}
