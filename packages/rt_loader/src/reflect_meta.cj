// Layer 1c (`rt_loader`) — Pure-Cangjie Reflection & Metadata Table Decoders.
//
// Byte-exact mirror of C++ `ObjectModel` & `CompilerCalls.cpp` metadata table leaf queries:
//   - `Common/Dataref.h:36-50` (`DataRefOffset64`: 0 => null, else self-relative signed 64-bit)
//   - `ObjectModel/Flags.h:15-145` (`TypeKind`, `FLAG_REFLECTION=0x40`, `MODIFIER_*`)
//   - `ObjectModel/MClass.h:911-1084, 1331-1368` (`ReflectInfo` 40B, `EnumCtorInfo` 16B,
//      `EnumDebugInfo` 16B, `EnumInfo` 40B, `TypeTemplate` 64B, `TypeInfo` 96B)
//   - `ObjectModel/MethodInfo.h:22-46, 85-146` (`ParameterInfo` 32B, `GenericParameterInfo` 8B,
//      `MethodInfo` 64B)
//   - `ObjectModel/FieldInfo.h:16-49`, `FieldInfo.cpp:22-46` (`InstanceFieldInfo` 16B,
//      `StaticFieldInfo` 40B)
//   - `CompilerCalls.cpp:1587-1645, 1835-1871, 2048-2166`
//
// Every function carries `@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @OverflowWrapping`:
// zero heap allocations, zero locks, zero libc calls, zero `.ti` metadata dependencies.

package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64}

// `Flags.h:15-145`
public const META_KIND_CLASS: Int8 = -128i8
public const META_KIND_INTERFACE: Int8 = -127i8
public const META_KIND_RAWARRAY: Int8 = -126i8
public const META_KIND_FUNC: Int8 = -125i8
public const META_KIND_TEMP_ENUM: Int8 = -124i8
public const META_KIND_GENERIC_CUSTOM: Int8 = -2i8
public const META_KIND_GENERIC_TI: Int8 = -1i8
public const META_KIND_CPOINTER: Int8 = 18i8
public const META_KIND_VARRAY: Int8 = 20i8
public const META_KIND_ENUM: Int8 = 23i8

public const META_FLAG_REFLECTION: UInt8 = 0x40u8
public const META_MODIFIER_BOXCLASS: UInt32 = 0x0000_0020u32
public const META_MODIFIER_INVALID: UInt32 = 0x8000_0000u32

// `TypeTemplate` offsets (`sizeof(TypeTemplate) == 64`, `MClass.h:1063-1084`)
public const TT_OFF_FLAG: UInt64 = 9u64
public const TT_OFF_REFLECT_INFO: UInt64 = 40u64

// `ReflectInfo` / `EnumInfo` offsets (`sizeof == 40`, `MClass.h:941-1011`)
public const RI_OFF_FIELD_NAMES: UInt64 = 0u64
public const RI_OFF_MODIFIER: UInt64 = 8u64
public const RI_OFF_INST_FIELD_CNT: UInt64 = 12u64
public const RI_OFF_STAT_FIELD_CNT: UInt64 = 14u64
public const RI_OFF_INST_METHOD_CNT: UInt64 = 16u64
public const RI_OFF_STAT_METHOD_CNT: UInt64 = 20u64
public const RI_OFF_BASE: UInt64 = 40u64

public const EI_OFF_CTORS: UInt64 = 0u64
public const EI_OFF_MODIFIER: UInt64 = 8u64
public const EI_OFF_CTOR_CNT: UInt64 = 12u64
public const EI_OFF_INST_METHOD_CNT: UInt64 = 16u64
public const EI_OFF_STAT_METHOD_CNT: UInt64 = 20u64
public const EI_OFF_BASE: UInt64 = 40u64
public const ENUM_CTOR_INFO_BYTES: UInt64 = 16u64

// `MethodInfo` offsets (`sizeof(MethodInfo) == 64`, `MethodInfo.h:136-146`)
public const MI_OFF_NAME: UInt64 = 0u64
public const MI_OFF_MODIFIER: UInt64 = 8u64
public const MI_OFF_ACTUAL_PARAM_CNT: UInt64 = 12u64
public const MI_OFF_GENERIC_PARAM_CNT: UInt64 = 14u64
public const MI_OFF_ENTRYPOINT: UInt64 = 16u64
public const MI_OFF_GENERIC_PARAMS: UInt64 = 56u64

// `ParameterInfo` offsets (`sizeof(ParameterInfo) == 32`, `MethodInfo.h:33-38`)
public const PI_OFF_NAME: UInt64 = 0u64
public const PI_OFF_INDEX: UInt64 = 8u64
public const PI_OFF_TYPE: UInt64 = 16u64

// `InstanceFieldInfo` (`sizeof == 16`) & `StaticFieldInfo` (`sizeof == 40`, `FieldInfo.h:27-49`)
public const IFI_OFF_MODIFIER: UInt64 = 0u64
public const IFI_OFF_FIELD_IDX: UInt64 = 4u64

public const SFI_OFF_NAME: UInt64 = 0u64
public const SFI_OFF_MODIFIER: UInt64 = 8u64
public const SFI_OFF_TYPE: UInt64 = 16u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func addrOfUnit(p: CPointer<Unit>): UInt64 {
    return UInt64(p.toUIntNative())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func unitPtr(addr: UInt64): CPointer<Unit> {
    if (addr == 0u64) {
        return CPointer<Unit>()
    }
    return CPointer<Unit>(unsafe { CPointer<UInt8>() + Int64(addr) })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func bytePtr(addr: UInt64): CPointer<UInt8> {
    if (addr == 0u64) {
        return CPointer<UInt8>()
    }
    return unsafe { CPointer<UInt8>() + Int64(addr) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func readU16LE(addr: UInt64): UInt16 {
    return UInt16(rawReadU8(addr)) | (UInt16(rawReadU8(addr + 1u64)) << 8)
}

// `Dataref.h:36-50` (`DataRefOffset64::GetDataRef`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func dataRefOffset64(fieldAddr: UInt64): UInt64 {
    if (fieldAddr == 0u64) {
        return 0u64
    }
    let rel = rawReadU64(fieldAddr)
    if (rel == 0u64) {
        return 0u64
    }
    return fieldAddr + rel
}

// `MClass.inline.h:179-182` (`TypeInfo::IsGenericTypeInfo`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiIsGenericInstance(tiAddr: UInt64): Bool {
    if (tiAddr == 0u64) {
        return false
    }
    let typeArgsNum = rawReadU8(tiAddr + TI_OFF_TYPE_ARGS_NUM)
    if (typeArgsNum > 0u8) {
        return true
    }
    let kind = Int8(rawReadU8(tiAddr + TI_OFF_TYPE))
    return kind == META_KIND_RAWARRAY || kind == META_KIND_VARRAY || kind == META_KIND_CPOINTER
}

// `MClass.cpp:1788-1790, 1813, 1937`: checks `ReflectIsEnable()` on `ti` and (when
// `IsGenericTypeInfo()`) on `ti->GetSourceGeneric()`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiHasReflection(tiAddr: UInt64): Bool {
    if ((rawReadU8(tiAddr + TI_OFF_FLAG) & META_FLAG_REFLECTION) == 0u8) {
        return false
    }
    if (tiIsGenericInstance(tiAddr)) {
        let ttAddr = rawReadU64(tiAddr + TI_OFF_SOURCE_GENERIC)
        if (ttAddr == 0u64 || (rawReadU8(ttAddr + TT_OFF_FLAG) & META_FLAG_REFLECTION) == 0u8) {
            return false
        }
    }
    return true
}

// `MClass.cpp:1940-1952, 1994-2000`: generic instantiations read field descriptors from
// `GetSourceGeneric()->GetReflectInfo()`, whereas non-generic types read `ti->GetReflectInfo()`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiFieldReflectInfo(tiAddr: UInt64): UInt64 {
    if (tiIsGenericInstance(tiAddr)) {
        let ttAddr = rawReadU64(tiAddr + TI_OFF_SOURCE_GENERIC)
        if (ttAddr == 0u64) {
            return 0u64
        }
        return rawReadU64(ttAddr + TT_OFF_REFLECT_INFO)
    }
    return rawReadU64(tiAddr + TI_OFF_REFLECT)
}

// `CompilerCalls.cpp:2096` / `MClass.cpp:1807-1822` (`CJ_MCC_GetTypeInfoModifier`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetTypeInfoModifier(ti: CPointer<Unit>): UInt32 {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64) {
        return META_MODIFIER_INVALID
    }
    let kind = Int8(rawReadU8(tiAddr + TI_OFF_TYPE))
    if (kind == META_KIND_GENERIC_TI || kind == META_KIND_GENERIC_CUSTOM) {
        return META_MODIFIER_INVALID
    }
    if (!tiHasReflection(tiAddr)) {
        return META_MODIFIER_INVALID
    }
    let infoAddr = omTypeReflectOrTemplateEnumInfo(tiAddr)
    if (infoAddr == 0u64) {
        return META_MODIFIER_INVALID
    }
    return rawReadU32(infoAddr + RI_OFF_MODIFIER)
}

// `CompilerCalls.cpp:1868-1871` / `MClass.inline.h:264-270` (`CJ_MCC_IsBox`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderIsBox(ti: CPointer<Unit>): Bool {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64) {
        return false
    }
    let kind = Int8(rawReadU8(tiAddr + TI_OFF_TYPE))
    if (kind == META_KIND_GENERIC_TI || kind == META_KIND_GENERIC_CUSTOM) {
        return false
    }
    return (loaderGetTypeInfoModifier(ti) & META_MODIFIER_BOXCLASS) != 0u32
}

// `CompilerCalls.cpp:1835-1841` / `MClass.cpp:2018-2025` (`CJ_MCC_GetNumOfEnumConstructorInfos`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetNumOfEnumConstructorInfos(ti: CPointer<Unit>): UInt32 {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64) {
        return 0u32
    }
    let kind = Int8(rawReadU8(tiAddr + TI_OFF_TYPE))
    if (kind != META_KIND_ENUM && kind != META_KIND_TEMP_ENUM) {
        return 0u32
    }
    if (!tiHasReflection(tiAddr)) {
        return 0u32
    }
    let ei = xmEnumInfoParsed(tiAddr)
    if (ei == 0u64) {
        return 0u32
    }
    return rawReadU32(ei + EI_OFF_CTOR_CNT)
}

// `CompilerCalls.cpp:1843-1846` / `MClass.cpp:2027-2031, 2114-2119` (`CJ_MCC_GetEnumConstructorInfo`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetEnumConstructorInfo(ti: CPointer<Unit>, idx: UInt32): CPointer<Unit> {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64) {
        return CPointer<Unit>()
    }
    let kind = Int8(rawReadU8(tiAddr + TI_OFF_TYPE))
    if (kind != META_KIND_ENUM && kind != META_KIND_TEMP_ENUM) {
        return CPointer<Unit>()
    }
    let ei = xmEnumInfoParsed(tiAddr)
    if (ei == 0u64) {
        return CPointer<Unit>()
    }
    let ctorsBase = dataRefOffset64(ei + EI_OFF_CTORS)
    if (ctorsBase == 0u64) {
        return CPointer<Unit>()
    }
    return unitPtr(ctorsBase + UInt64(idx) * ENUM_CTOR_INFO_BYTES)
}

// `CompilerCalls.cpp:1848-1851` / `MClass.h:954` (`CJ_MCC_GetEnumConstructorName`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetEnumConstructorName(ctor: CPointer<Unit>): CPointer<UInt8> {
    let cAddr = addrOfUnit(ctor)
    if (cAddr == 0u64) {
        return CPointer<UInt8>()
    }
    return bytePtr(dataRefOffset64(cAddr))
}

// `CompilerCalls.cpp:2048-2050` (`CJ_MCC_GetQualifiedNameLength`, `CJ_MCC_GetQualifiedName` @deprecated).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetQualifiedNameLength(ti: CPointer<Unit>): UInt32 {
    let _ = ti
    return 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetQualifiedName(ti: CPointer<Unit>, out: CPointer<UInt8>): Unit {
    let _ = ti
    let _ = out
}

// `CompilerCalls.cpp:2053-2094` / `MClass.cpp:1935-2016` (TypeInfo method & field tables).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetNumOfInstanceMethodInfos(ti: CPointer<Unit>): UInt32 {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64 || !tiHasReflection(tiAddr)) {
        return 0u32
    }
    let info = omTypeReflectOrTemplateEnumInfo(tiAddr)
    if (info == 0u64) {
        return 0u32
    }
    return rawReadU32(info + RI_OFF_INST_METHOD_CNT)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetInstanceMethodInfo(ti: CPointer<Unit>, index: UInt32): CPointer<Unit> {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64) {
        return CPointer<Unit>()
    }
    let kind = Int8(rawReadU8(tiAddr + TI_OFF_TYPE))
    if (kind == META_KIND_ENUM || kind == META_KIND_TEMP_ENUM) {
        let info = xmEnumInfoParsed(tiAddr)
        if (info == 0u64) {
            return CPointer<Unit>()
        }
        return unitPtr(dataRefOffset64(info + EI_OFF_BASE + UInt64(index) * 8u64))
    }
    let info = rawReadU64(tiAddr + TI_OFF_REFLECT)
    if (info == 0u64) {
        return CPointer<Unit>()
    }
    let instF = UInt64(readU16LE(info + RI_OFF_INST_FIELD_CNT))
    let statF = UInt64(readU16LE(info + RI_OFF_STAT_FIELD_CNT))
    return unitPtr(dataRefOffset64(info + RI_OFF_BASE + (instF + statF + UInt64(index)) * 8u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetNumOfStaticMethodInfos(ti: CPointer<Unit>): UInt32 {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64 || !tiHasReflection(tiAddr)) {
        return 0u32
    }
    let info = omTypeReflectOrTemplateEnumInfo(tiAddr)
    if (info == 0u64) {
        return 0u32
    }
    return rawReadU32(info + RI_OFF_STAT_METHOD_CNT)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderGetStaticMethodInfo(ti: CPointer<Unit>, index: UInt32): CPointer<Unit> {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64) {
        return CPointer<Unit>()
    }
    let kind = Int8(rawReadU8(tiAddr + TI_OFF_TYPE))
    if (kind == META_KIND_ENUM || kind == META_KIND_TEMP_ENUM) {
        let info = xmEnumInfoParsed(tiAddr)
        if (info == 0u64) {
            return CPointer<Unit>()
        }
        let instM = UInt64(rawReadU32(info + RI_OFF_INST_METHOD_CNT))
        return unitPtr(dataRefOffset64(info + EI_OFF_BASE + (instM + UInt64(index)) * 8u64))
    }
    let info = rawReadU64(tiAddr + TI_OFF_REFLECT)
    if (info == 0u64) {
        return CPointer<Unit>()
    }
    let instM = UInt64(rawReadU32(info + RI_OFF_INST_METHOD_CNT))
    let instF = UInt64(readU16LE(info + RI_OFF_INST_FIELD_CNT))
    let statF = UInt64(readU16LE(info + RI_OFF_STAT_FIELD_CNT))
    return unitPtr(dataRefOffset64(info + RI_OFF_BASE + (instF + statF + instM + UInt64(index)) * 8u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetNumOfInstanceFieldInfos(ti: CPointer<Unit>): UInt32 {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64 || !tiHasReflection(tiAddr)) {
        return 0u32
    }
    let ri = tiFieldReflectInfo(tiAddr)
    if (ri == 0u64) {
        return 0u32
    }
    return UInt32(readU16LE(ri + RI_OFF_INST_FIELD_CNT))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetInstanceFieldInfo(ti: CPointer<Unit>, index: UInt32): CPointer<Unit> {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64) {
        return CPointer<Unit>()
    }
    let ri = tiFieldReflectInfo(tiAddr)
    if (ri == 0u64) {
        return CPointer<Unit>()
    }
    return unitPtr(dataRefOffset64(ri + RI_OFF_BASE + UInt64(index) * 8u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetNumOfStaticFieldInfos(ti: CPointer<Unit>): UInt32 {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64 || !tiHasReflection(tiAddr)) {
        return 0u32
    }
    let ri = tiFieldReflectInfo(tiAddr)
    if (ri == 0u64) {
        return 0u32
    }
    return UInt32(readU16LE(ri + RI_OFF_STAT_FIELD_CNT))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetStaticFieldInfo(ti: CPointer<Unit>, index: UInt32): CPointer<Unit> {
    let tiAddr = addrOfUnit(ti)
    if (tiAddr == 0u64) {
        return CPointer<Unit>()
    }
    let ri = tiFieldReflectInfo(tiAddr)
    if (ri == 0u64) {
        return CPointer<Unit>()
    }
    let instF = UInt64(readU16LE(ri + RI_OFF_INST_FIELD_CNT))
    return unitPtr(dataRefOffset64(ri + RI_OFF_BASE + (instF + UInt64(index)) * 8u64))
}

// `CompilerCalls.cpp:1587-1645` / `MethodInfo.h:85-97` / `MethodInfo.cpp:321-328`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetMethodName(methodInfo: CPointer<Unit>): CPointer<UInt8> {
    let mi = addrOfUnit(methodInfo)
    if (mi == 0u64) {
        return CPointer<UInt8>()
    }
    return bytePtr(dataRefOffset64(mi + MI_OFF_NAME))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetMethodModifier(methodInfo: CPointer<Unit>): UInt32 {
    let mi = addrOfUnit(methodInfo)
    if (mi == 0u64) {
        return 0u32
    }
    return rawReadU32(mi + MI_OFF_MODIFIER)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderMethodEntryPointIsNull(methodInfo: CPointer<Unit>): Bool {
    let mi = addrOfUnit(methodInfo)
    if (mi == 0u64) {
        return true
    }
    return rawReadU64(mi + MI_OFF_ENTRYPOINT) == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetNumOfActualParameters(methodInfo: CPointer<Unit>): UInt32 {
    let mi = addrOfUnit(methodInfo)
    if (mi == 0u64) {
        return 0u32
    }
    return UInt32(readU16LE(mi + MI_OFF_ACTUAL_PARAM_CNT))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetNumOfGenericParameters(methodInfo: CPointer<Unit>): UInt32 {
    let mi = addrOfUnit(methodInfo)
    if (mi == 0u64) {
        return 0u32
    }
    return UInt32(readU16LE(mi + MI_OFF_GENERIC_PARAM_CNT))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetGenericParameterInfo(methodInfo: CPointer<Unit>, index: UInt32): CPointer<Unit> {
    let mi = addrOfUnit(methodInfo)
    if (mi == 0u64) {
        return CPointer<Unit>()
    }
    let cnt = UInt32(readU16LE(mi + MI_OFF_GENERIC_PARAM_CNT))
    if (index >= cnt) {
        return CPointer<Unit>()
    }
    let arr = dataRefOffset64(mi + MI_OFF_GENERIC_PARAMS)
    if (arr == 0u64) {
        return CPointer<Unit>()
    }
    return unitPtr(rawReadU64(arr + UInt64(index) * 8u64))
}

// `CompilerCalls.cpp:2114-2130` / `FieldInfo.cpp:22-46` / `MClass.cpp:1696-1703`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetInstanceFieldName(fieldInfo: CPointer<Unit>, declaringTi: CPointer<Unit>): CPointer<UInt8> {
    let fi = addrOfUnit(fieldInfo)
    let ti = addrOfUnit(declaringTi)
    if (fi == 0u64 || ti == 0u64) {
        return CPointer<UInt8>()
    }
    let ri = tiFieldReflectInfo(ti)
    if (ri == 0u64) {
        return CPointer<UInt8>()
    }
    var idx = rawReadU32(fi + IFI_OFF_FIELD_IDX)
    let sup = rawReadU64(ti + TI_OFF_SUPER)
    if (sup != 0u64) {
        idx = idx - UInt32(readU16LE(sup + TI_OFF_FIELD_NUM))
    }
    let fieldNames = dataRefOffset64(ri + RI_OFF_FIELD_NAMES)
    if (fieldNames == 0u64) {
        return CPointer<UInt8>()
    }
    let slotAddr = fieldNames + UInt64(idx) * 8u64
    let rel = rawReadU64(slotAddr)
    return bytePtr(slotAddr + rel)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetInstanceFieldType(fieldInfo: CPointer<Unit>, declaringTi: CPointer<Unit>): CPointer<Unit> {
    let fi = addrOfUnit(fieldInfo)
    let ti = addrOfUnit(declaringTi)
    if (fi == 0u64 || ti == 0u64) {
        return CPointer<Unit>()
    }
    let idx = rawReadU32(fi + IFI_OFF_FIELD_IDX)
    let fields = rawReadU64(ti + TI_OFF_FIELDS)
    if (fields == 0u64) {
        return CPointer<Unit>()
    }
    return unitPtr(rawReadU64(fields + UInt64(idx) * 8u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetInstanceFieldModifier(fieldInfo: CPointer<Unit>): UInt32 {
    let fi = addrOfUnit(fieldInfo)
    if (fi == 0u64) {
        return 0u32
    }
    return rawReadU32(fi + IFI_OFF_MODIFIER)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetStaticFieldName(fieldInfo: CPointer<Unit>): CPointer<UInt8> {
    let fi = addrOfUnit(fieldInfo)
    if (fi == 0u64) {
        return CPointer<UInt8>()
    }
    return bytePtr(dataRefOffset64(fi + SFI_OFF_NAME))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetStaticFieldType(fieldInfo: CPointer<Unit>): CPointer<Unit> {
    let fi = addrOfUnit(fieldInfo)
    if (fi == 0u64) {
        return CPointer<Unit>()
    }
    return unitPtr(rawReadU64(fi + SFI_OFF_TYPE))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetStaticFieldModifier(fieldInfo: CPointer<Unit>): UInt32 {
    let fi = addrOfUnit(fieldInfo)
    if (fi == 0u64) {
        return 0u32
    }
    return rawReadU32(fi + SFI_OFF_MODIFIER)
}

// `CompilerCalls.cpp:2161-2166` / `MethodInfo.h:24-28` (`ParameterInfo`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetParameterName(parameterInfo: CPointer<Unit>): CPointer<UInt8> {
    let pi = addrOfUnit(parameterInfo)
    if (pi == 0u64) {
        return CPointer<UInt8>()
    }
    return bytePtr(dataRefOffset64(pi + PI_OFF_NAME))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetParameterIndex(parameterInfo: CPointer<Unit>): UInt32 {
    let pi = addrOfUnit(parameterInfo)
    if (pi == 0u64) {
        return 0u32
    }
    return rawReadU32(pi + PI_OFF_INDEX)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetParameterType(parameterInfo: CPointer<Unit>): CPointer<Unit> {
    let pi = addrOfUnit(parameterInfo)
    if (pi == 0u64) {
        return CPointer<Unit>()
    }
    return unitPtr(rawReadU64(pi + PI_OFF_TYPE))
}
