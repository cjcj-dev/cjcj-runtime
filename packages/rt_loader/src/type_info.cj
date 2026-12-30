// Layer 1c (`rt_loader`) — TypeInfo / TypeTemplate / GC-root / global-init table access.
//
// Layout anchors:
//   - `ObjectModel/MClass.h:1331-1368` (`TypeInfo`, 96 B: typeInfoName@0, type@8, flag@9,
//      fieldNum@10, instanceSize@12, gctib@16, uuid@24, align@28, typeArgsNum@29,
//      validInheritNum@30, fieldOffsets@32, sourceGeneric@40, typeArgs@48, fields@56,
//      superTypeInfo@64, vExtensionDataStart@72, mTableDesc@80, reflectInfo@88)
//   - `ObjectModel/MClass.h:1014-1040` (`TypeTemplate`, 64 B: name@0, type@8, flag@9,
//      fieldNum@10, typeArgsNum@12, fieldFns@16, superFn@24, finalizerMethod@32,
//      reflectInfo@40, vExtensionDataStart@48, validInheritNum@56)
//   - `Loader/BinaryFile/CjFile/CjFile.cpp:82-86` (gcRootSize = bytes / sizeof(ArchUInt))
//   - `Loader/BinaryFile/CjFile/CjFile.cpp:226-236` (`GetGlobalInitFunc`: non-null Uptr array)

package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64, futexMutexLock, futexMutexUnlock}

public const TYPE_INFO_BYTES: UInt64 = 96u64
public const TYPE_TEMPLATE_BYTES: UInt64 = 64u64

public const TI_OFF_NAME: UInt64 = 0u64
public const TI_OFF_TYPE: UInt64 = 8u64
public const TI_OFF_FLAG: UInt64 = 9u64
public const TI_OFF_FIELD_NUM: UInt64 = 10u64
public const TI_OFF_INSTANCE_SIZE: UInt64 = 12u64
public const TI_OFF_GCTIB: UInt64 = 16u64
public const TI_OFF_UUID: UInt64 = 24u64
public const TI_OFF_ALIGN: UInt64 = 28u64
public const TI_OFF_TYPE_ARGS_NUM: UInt64 = 29u64
public const TI_OFF_VALID_INHERIT_NUM: UInt64 = 30u64
public const TI_OFF_FIELD_OFFSETS: UInt64 = 32u64
public const TI_OFF_SOURCE_GENERIC: UInt64 = 40u64
public const TI_OFF_TYPE_ARGS: UInt64 = 48u64
public const TI_OFF_FIELDS: UInt64 = 56u64
public const TI_OFF_SUPER: UInt64 = 64u64
public const TI_OFF_VEXT: UInt64 = 72u64
public const TI_OFF_MTABLE_DESC: UInt64 = 80u64
public const TI_OFF_REFLECT: UInt64 = 88u64

public const TT_OFF_NAME: UInt64 = 0u64
public const TT_OFF_VEXT: UInt64 = 48u64

// GenericTypeInfo is a compact runtime-only descriptor, not a TypeInfo.  Its
// layout is needed when subtype is queried on an open generic interface.
const GTI_OFF_TYPE: UInt64 = 8u64
const GTI_OFF_CONSTRAINT_NUM: UInt64 = 12u64
const GTI_OFF_ARGS_OR_CONSTRAINTS: UInt64 = 16u64
const GTI_OFF_SOURCE_GENERIC: UInt64 = 24u64

// `Flags.h` TypeKind values used by subtype and interface dispatch leaves.
const TI_KIND_CLASS: Int8 = -128i8
const TI_KIND_INTERFACE: Int8 = -127i8
const TI_KIND_FUNC: Int8 = -125i8
const TI_KIND_TEMP_ENUM: Int8 = -124i8
const TI_KIND_WEAKREF_CLASS: Int8 = -123i8
const TI_KIND_FOREIGN_PROXY: Int8 = -122i8
const TI_KIND_EXPORTED_REF: Int8 = -121i8
const TI_KIND_FINALREF_CLASS: Int8 = -120i8
const TI_KIND_GENERIC_TI: Int8 = -1i8
const TI_KIND_GENERIC_CUSTOM: Int8 = -2i8
const TI_KIND_NOTHING: Int8 = 0i8
const TI_KIND_TUPLE: Int8 = 21i8

// `ExtensionData` (`ExtensionData.h`) is packed to four-byte alignment.
const ED_OFF_ARG_NUM: UInt64 = 0u64
const ED_OFF_INTERFACE_TYPE_INFO_FLAG: UInt64 = 4u64
const ED_OFF_FLAG: UInt64 = 5u64
const ED_OFF_FUNC_TABLE_SIZE: UInt64 = 6u64
const ED_OFF_TARGET: UInt64 = 8u64
const ED_OFF_INTERFACE_TYPE_INFO: UInt64 = 16u64
const ED_OFF_WHERE_COND_FN: UInt64 = 24u64
const ED_OFF_FUNC_TABLE: UInt64 = 32u64

const ED_FLAG_OUTER_TI_FAST_PATH: UInt8 = 1u8

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiType(ti: UInt64): Int8 {
    return Int8(rawReadU8(ti + TI_OFF_TYPE))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiIsClass(ti: UInt64): Bool {
    let k = tiType(ti)
    return k == TI_KIND_CLASS || k == TI_KIND_TEMP_ENUM || k == TI_KIND_WEAKREF_CLASS ||
        k == TI_KIND_FOREIGN_PROXY || k == TI_KIND_EXPORTED_REF || k == TI_KIND_FINALREF_CLASS
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiIsInterface(ti: UInt64): Bool {
    return ti != 0u64 && tiType(ti) == TI_KIND_INTERFACE
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiIsTuple(ti: UInt64): Bool {
    return ti != 0u64 && tiType(ti) == TI_KIND_TUPLE
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiIsFunc(ti: UInt64): Bool {
    return ti != 0u64 && tiType(ti) == TI_KIND_FUNC
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiIsGeneric(ti: UInt64): Bool {
    return tiType(ti) == TI_KIND_GENERIC_TI || tiType(ti) == TI_KIND_GENERIC_CUSTOM
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiVExtensionDataStart(ti: UInt64): UInt64 {
    if (tiIsGeneric(ti)) {
        let source = rawReadU64(ti + GTI_OFF_SOURCE_GENERIC)
        return if (source == 0u64) { 0u64 } else { rawReadU64(source + TT_OFF_VEXT) }
    }
    let direct = timAcquire(ti + TI_OFF_VEXT)
    if (direct != 0u64 || !tiIsGenericInstance(ti)) {
        return direct
    }
    let source = rawReadU64(ti + TI_OFF_SOURCE_GENERIC)
    if (source == 0u64) {
        return 0u64
    }
    return rawReadU64(source + TT_OFF_VEXT)
}

// Returns the fixed interface TypeInfo stored in one ExtensionData record.
// Generic records and where conditions are resolved by the manager on a miss.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func extensionInterfaceType(ed: UInt64): UInt64 {
    if (ed == 0u64 || rawReadU8(ed + ED_OFF_INTERFACE_TYPE_INFO_FLAG) == 0u8) {
        return 0u64
    }
    return rawReadU64(ed + ED_OFF_INTERFACE_TYPE_INFO)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func findDirectExtensionData(ti: UInt64, itf: UInt64): UInt64 {
    let generic = tiIsGeneric(ti)
    let count = if (generic) { 0u64 } else { tiValidInheritNum(ti) }
    if (!generic && count == 0u64) { return 0u64 }
    let entries = tiVExtensionDataStart(ti)
    if (entries == 0u64) { return 0u64 }
    let genericTarget = if (generic) { rawReadU64(ti + GTI_OFF_SOURCE_GENERIC) } else { 0u64 }
    var i = 0u64
    // `vExtensionDataStart` points at a contiguous ExtensionData* array. The
    // valid-inherit count is the ABI bound; there is no per-record next link.
    while ((generic && i < 65536u64) || (!generic && i < count && i < 65536u64)) {
        let ed = rawReadU64(entries + i * 8u64)
        if (ed == 0u64) {
            return 0u64
        }
        if (generic && (rawReadU32(ed + ED_OFF_ARG_NUM) == 0u32 ||
            rawReadU64(ed + ED_OFF_TARGET) != genericTarget)) {
            return 0u64
        }
        if (extensionInterfaceType(ed) == itf && rawReadU64(ed + ED_OFF_WHERE_COND_FN) == 0u64) {
            return ed
        }
        i += 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func findExtensionDataInHierarchy(ti: UInt64, itf: UInt64): UInt64 {
    if (ti == 0u64 || itf == 0u64) { return 0u64 }
    if (tiIsGeneric(ti)) {
        return findDirectExtensionData(ti, itf)
    }
    var cur = ti
    var count = 0u64
    while (cur != 0u64 && count < 65536u64) {
        let ed = findDirectExtensionData(cur, itf)
        if (ed != 0u64) {
            return ed
        }
        // Do not walk into a superclass when `cur` itself has generic/conditional
        // extensions that `findDirectExtensionData` skips; otherwise a superclass
        // extension would shadow a matching conditional subclass override.
        if (tiIsGenericInstance(cur)) {
            return 0u64
        }
        let entries = tiVExtensionDataStart(cur)
        let n = tiValidInheritNum(cur)
        var i = 0u64
        while (entries != 0u64 && i < n && i < 65536u64) {
            let e = rawReadU64(entries + i * 8u64)
            if (e == 0u64) { break }
            if (rawReadU64(e + ED_OFF_WHERE_COND_FN) != 0u64 || extensionInterfaceType(e) == 0u64) {
                return 0u64
            }
            i += 1u64
        }
        cur = rawReadU64(cur + TI_OFF_SUPER)
        count += 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func typeInfoNameSame(a: UInt64, b: UInt64): Bool {
    if (a == b) {
        return a != 0u64
    }
    if (a == 0u64 || b == 0u64) {
        return false
    }
    var i = 0u64
    while (i < 65536u64) {
        let ca = rawReadU8(a + i)
        if (ca != rawReadU8(b + i)) {
            return false
        }
        if (ca == 0u8) {
            return true
        }
        i += 1u64
    }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiIsAny(ti: UInt64): Bool {
    // TypeInfoManager registers Any under this stable runtime name.
    if (ti == 0u64 || rawReadU64(ti + TI_OFF_NAME) == 0u64) {
        return false
    }
    let name = rawReadU64(ti + TI_OFF_NAME)
    return rawReadU8(name) == 115u8 && rawReadU8(name + 1u64) == 116u8 &&
        rawReadU8(name + 2u64) == 100u8 && rawReadU8(name + 3u64) == 46u8 &&
        rawReadU8(name + 4u64) == 99u8 && rawReadU8(name + 5u64) == 111u8 &&
        rawReadU8(name + 6u64) == 114u8 && rawReadU8(name + 7u64) == 101u8 &&
        rawReadU8(name + 8u64) == 58u8 && rawReadU8(name + 9u64) == 65u8 &&
        rawReadU8(name + 10u64) == 110u8 && rawReadU8(name + 11u64) == 121u8 &&
        rawReadU8(name + 12u64) == 0u8
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiIsObject(ti: UInt64): Bool {
    if (ti == 0u64 || rawReadU64(ti + TI_OFF_NAME) == 0u64) {
        return false
    }
    let name = rawReadU64(ti + TI_OFF_NAME)
    return rawReadU8(name) == 115u8 && rawReadU8(name + 1u64) == 116u8 &&
        rawReadU8(name + 2u64) == 100u8 && rawReadU8(name + 3u64) == 46u8 &&
        rawReadU8(name + 4u64) == 99u8 && rawReadU8(name + 5u64) == 111u8 &&
        rawReadU8(name + 6u64) == 114u8 && rawReadU8(name + 7u64) == 101u8 &&
        rawReadU8(name + 8u64) == 58u8 && rawReadU8(name + 9u64) == 79u8 &&
        rawReadU8(name + 10u64) == 98u8 && rawReadU8(name + 11u64) == 106u8 &&
        rawReadU8(name + 12u64) == 101u8 && rawReadU8(name + 13u64) == 99u8 &&
        rawReadU8(name + 14u64) == 116u8 && rawReadU8(name + 15u64) == 0u8
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiField(ti: UInt64, index: UInt64): UInt64 {
    return rawReadU64(rawReadU64(ti + TI_OFF_FIELDS) + index * 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiTypeArg(ti: UInt64, index: UInt64): UInt64 {
    return rawReadU64(rawReadU64(ti + TI_OFF_TYPE_ARGS) + index * 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiTypeArgCount(ti: UInt64): UInt64 {
    return UInt64(rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tiValidInheritNum(ti: UInt64): UInt64 {
    // TypeInfo tags publication state in bit 15 of validInheritNum.
    let raw = UInt64(rawReadU8(ti + TI_OFF_VALID_INHERIT_NUM)) |
        (UInt64(rawReadU8(ti + TI_OFF_VALID_INHERIT_NUM + 1u64)) << 8u64)
    return raw & 0x7fffu64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func isVariantSubtype(source: UInt64, target: UInt64): Bool {
    if (source == 0u64 || target == 0u64) {
        return false
    }
    if (tiIsInterface(target) && !tiIsClass(source) && !tiIsInterface(source)) {
        return false
    }
    return loaderTypeInfoIsSubType(source, target) == 1u32
}

// Pure-Cangjie replacement for `TypeInfo::IsSubType`'s stable class/interface
// fast path. The UUID and superclass fields are immutable after publication;
// direct ExtensionData entries are likewise compiler-emitted and fixed-size.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderTypeInfoIsSubType(ti: UInt64, target: UInt64): UInt32 {
    return timLookupSubtype(ti, target)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timSubtypeSlow(ti: UInt64, target: UInt64, unstable: CPointer<UInt64>): UInt32 {
    if (tiType(ti) == TI_KIND_NOTHING) {
        return 1u32
    }
    if (tiIsAny(target)) {
        return 1u32
    }
    if (tiIsGeneric(ti) || tiIsGeneric(target)) {
        if (!tiIsGeneric(ti)) {
            return 0u32
        }
        if (tiType(ti) == TI_KIND_GENERIC_TI) {
            let constraints = rawReadU64(ti + GTI_OFF_ARGS_OR_CONSTRAINTS)
            let count = rawReadU32(ti + GTI_OFF_CONSTRAINT_NUM)
            var i = 0u64
            while (constraints != 0u64 && i < UInt64(count) && i < 65536u64) {
                let constraint = rawReadU64(constraints + i * 8u64)
                if (constraint != 0u64 && loaderTypeInfoIsSubType(constraint, target) == 1u32) {
                    return 1u32
                }
                i += 1u64
            }
            return 0u32
        }
        if (!tiIsInterface(target)) { return 0u32 }
        let sourceGeneric = rawReadU64(ti + GTI_OFF_SOURCE_GENERIC)
        let entries = if (sourceGeneric == 0u64) { 0u64 } else { rawReadU64(sourceGeneric + TT_OFF_VEXT) }
        var i = 0u64
        while (entries != 0u64 && i < 65536u64) {
            let ed = rawReadU64(entries + i * 8u64)
            if (ed == 0u64 || rawReadU32(ed + ED_OFF_ARG_NUM) == 0u32 ||
                rawReadU64(ed + ED_OFF_TARGET) != sourceGeneric) {
                break
            }
            if (rawReadU64(ed + ED_OFF_WHERE_COND_FN) == 0u64) {
                let interfaceType = extensionInterfaceType(ed)
                if (interfaceType != 0u64 && loaderTypeInfoIsSubType(interfaceType, target) == 1u32) {
                    return 1u32
                }
            }
            i += 1u64
        }
        return 0u32
    }
    if (timSameType(ti, target)) { return 1u32 }
    let targetKind = tiType(target)
    if (tiIsTuple(ti) && tiIsTuple(target)) {
        let sourceCount = UInt64(rawReadU8(ti + TI_OFF_FIELD_NUM)) |
            (UInt64(rawReadU8(ti + TI_OFF_FIELD_NUM + 1u64)) << 8u64)
        let targetCount = UInt64(rawReadU8(target + TI_OFF_FIELD_NUM)) |
            (UInt64(rawReadU8(target + TI_OFF_FIELD_NUM + 1u64)) << 8u64)
        if (sourceCount != targetCount) {
            return 0u32
        }
        var i = 0u64
        while (i < sourceCount) {
            if (!isVariantSubtype(tiField(ti, i), tiField(target, i))) {
                return 0u32
            }
            i += 1u64
        }
        return 1u32
    }
    if (targetKind == TI_KIND_FUNC) {
        let sourceFunc = if (tiIsFunc(ti)) { ti } else { rawReadU64(ti + TI_OFF_SUPER) }
        if (sourceFunc == 0u64 || !tiIsFunc(sourceFunc)) {
            return 0u32
        }
        let sourceSignature = tiTypeArg(sourceFunc, 0u64)
        let targetSignature = tiTypeArg(target, 0u64)
        if (sourceSignature == 0u64 || targetSignature == 0u64) {
            return 0u32
        }
        let sourceCount = tiTypeArgCount(sourceSignature)
        if (sourceCount != tiTypeArgCount(targetSignature) || sourceCount == 0u64 ||
            !isVariantSubtype(tiTypeArg(sourceSignature, 0u64), tiTypeArg(targetSignature, 0u64))) {
            return 0u32
        }
        var i = 1u64
        while (i < sourceCount) {
            if (!isVariantSubtype(tiTypeArg(targetSignature, i), tiTypeArg(sourceSignature, i))) {
                return 0u32
            }
            i += 1u64
        }
        return 1u32
    }
    if (targetKind == TI_KIND_INTERFACE) {
        return if (timFindExtensionDataAny(ti, target, unstable) != 0u64) { 1u32 } else { 0u32 }
    }
    if (!tiIsClass(ti) || !tiIsClass(target)) {
        return 0u32
    }
    if (tiIsObject(target)) {
        return if (tiType(ti) == TI_KIND_TEMP_ENUM) { 0u32 } else { 1u32 }
    }
    let targetUuid = timTiUuid(target)
    var curSuper = rawReadU64(ti + TI_OFF_SUPER)
    if (curSuper != 0u64 && tiType(curSuper) == TI_KIND_FUNC) {
        return 0u32
    }
    var hops = 0u64
    while (curSuper != 0u64 && hops < 65536u64) {
        if (curSuper == target) {
            return 1u32
        }
        let curUuid = timTiUuid(curSuper)
        if (targetUuid != 0u32 && curUuid != 0u32 && curUuid == targetUuid) {
            return 1u32
        }
        curSuper = rawReadU64(curSuper + TI_OFF_SUPER)
        hops += 1u64
    }
    return 0u32
}

// Interface dispatch lookup over the fixed ExtensionData representation. The
// C++ builder remains responsible for constructing and updating those records;
// this leaf only reads their published function-table state.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderTypeInfoGetMTable(ti: UInt64, itf: UInt64): UInt64 {
    let ed = findExtensionDataInHierarchy(ti, itf)
    if (ed == 0u64 || !edIsUpdated(ed)) {
        return 0u64
    }
    return rawReadU64(ed + ED_OFF_FUNC_TABLE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderTypeInfoGetMethodOuterTI(ti: UInt64, itf: UInt64, index: UInt64): UInt64 {
    if (ti == 0u64 || itf == 0u64) {
        return 0u64
    }
    if (ti == itf) {
        return ti
    }
    if (!tiIsGeneric(ti) && !tiIsGeneric(itf)) {
        let tiUuid = timTiUuid(ti)
        let itfUuid = timTiUuid(itf)
        if (tiUuid != 0u32 && tiUuid == itfUuid) {
            return ti
        }
    }
    let ed = findExtensionDataInHierarchy(ti, itf)
    if (ed == 0u64 || !edIsUpdated(ed) ||
        (rawReadU8(ed + ED_OFF_FLAG) & ED_FLAG_OUTER_TI_FAST_PATH) == 0u8) {
        return 0u64
    }
    let size = UInt64(rawReadU8(ed + ED_OFF_FUNC_TABLE_SIZE)) |
        (UInt64(rawReadU8(ed + ED_OFF_FUNC_TABLE_SIZE + 1u64)) << 8u64)
    if (index >= size || tiIsGeneric(ti) || tiIsGenericInstance(ti)) {
        return 0u64
    }
    return rawReadU64(rawReadU64(ed + ED_OFF_FUNC_TABLE) + size * 8u64 + index * 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderTypeInfoGetMTableAndOuterTI(
    ti: UInt64, itf: UInt64, index: UInt64, outerTI: UInt64
): UInt64 {
    let table = loaderTypeInfoGetMTable(ti, itf)
    if (outerTI != 0u64) {
        // The caller passes a `TypeInfo**`; the direct pointer write is the
        // native equivalent of `*outerTI = ...` with no managed allocation.
        let outer = loaderTypeInfoGetMethodOuterTI(ti, itf, index)
        unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(outerTI)).write(outer) }
    }
    return table
}

// Table kinds accepted by the name-lookup helpers.
public const LOADER_KIND_TYPE_INFO: Int32 = 0i32
public const LOADER_KIND_TYPE_TEMPLATE: Int32 = 1i32

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func kindTable(kind: Int32): Int64 {
    return if (kind == LOADER_KIND_TYPE_TEMPLATE) { CJ_TABLE_TYPE_TEMPLATE } else { CJ_TABLE_TYPE_INFO }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func kindStride(kind: Int32): UInt64 {
    return if (kind == LOADER_KIND_TYPE_TEMPLATE) { TYPE_TEMPLATE_BYTES } else { TYPE_INFO_BYTES }
}

// Number of whole records in an image's TypeInfo / TypeTemplate table.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageRecordCount(hdr: UInt64, kind: Int32): UInt64 {
    return cjHeaderTable(hdr, kindTable(kind)).size() / kindStride(kind)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageRecordAt(hdr: UInt64, kind: Int32, i: UInt64): UInt64 {
    let r = cjHeaderTable(hdr, kindTable(kind))
    if (i >= r.size() / kindStride(kind)) {
        return 0u64
    }
    return r.begin + i * kindStride(kind)
}

// Compares the NUL-terminated C string at `cstr` with `name[0..len)` exactly.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cstrEquals(cstr: UInt64, name: CPointer<UInt8>, len: Int64): Bool {
    if (cstr == 0u64) {
        return false
    }
    var k: Int64 = 0
    while (k < len) {
        if (rawReadU8(cstr + UInt64(k)) != unsafe { name.read(k) }) {
            return false
        }
        k = k + 1
    }
    return rawReadU8(cstr + UInt64(len)) == 0u8
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageFindRecordByName(hdr: UInt64, kind: Int32, name: CPointer<UInt8>, len: Int64): UInt64 {
    let n = cjImageRecordCount(hdr, kind)
    var i = 0u64
    while (i < n) {
        let rec = cjImageRecordAt(hdr, kind, i)
        if (cstrEquals(rawReadU64(rec + TI_OFF_NAME), name, len)) {
            return rec
        }
        i = i + 1u64
    }
    return 0u64
}

// Searches every live image (registration order) for a TypeInfo / TypeTemplate by exact name.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderFindRecordByName(kind: Int32, name: CPointer<UInt8>, len: Int64): UInt64 {
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return 0u64
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    var i: Int64 = 0
    while (i < LOADER_MAX_IMAGES) {
        let hdr = rawReadU64(loaderSlotAddr(reg, i) + SLOT_OFF_HEADER)
        if (hdr != 0u64) {
            let rec = cjImageFindRecordByName(hdr, kind, name, len)
            if (rec != 0u64) {
                futexMutexUnlock(lock)
                return rec
            }
        }
        i = i + 1
    }
    futexMutexUnlock(lock)
    return 0u64
}

// True when `addr` is the start of a TypeInfo record inside some live image's TypeInfo table.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderIsStaticTypeInfo(addr: UInt64): Bool {
    let reg = loaderRegistry()
    if (reg == 0u64 || addr == 0u64) {
        return false
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    var i: Int64 = 0
    while (i < LOADER_MAX_IMAGES) {
        let hdr = rawReadU64(loaderSlotAddr(reg, i) + SLOT_OFF_HEADER)
        if (hdr != 0u64) {
            let r = cjHeaderTable(hdr, CJ_TABLE_TYPE_INFO)
            if (r.contains(addr) && (addr - r.begin) % TYPE_INFO_BYTES == 0u64) {
                futexMutexUnlock(lock)
                return true
            }
        }
        i = i + 1
    }
    futexMutexUnlock(lock)
    return false
}

// Static GC roots of an image: `count` slots of `ArchUInt` starting at `begin`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageGcRootCount(hdr: UInt64): UInt64 {
    return cjHeaderTable(hdr, CJ_TABLE_GC_ROOT).size() / 8u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageGcRootSlot(hdr: UInt64, i: UInt64): UInt64 {
    let r = cjHeaderTable(hdr, CJ_TABLE_GC_ROOT)
    if (i >= r.size() / 8u64) {
        return 0u64
    }
    return r.begin + i * 8u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageGlobalInitCount(hdr: UInt64): UInt64 {
    return cjHeaderTable(hdr, CJ_TABLE_GLOBAL_INIT_FUNC).size() / 8u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func cjImageGlobalInitFunc(hdr: UInt64, i: UInt64): UInt64 {
    let r = cjHeaderTable(hdr, CJ_TABLE_GLOBAL_INIT_FUNC)
    if (i >= r.size() / 8u64) {
        return 0u64
    }
    return rawReadU64(r.begin + i * 8u64)
}
