// Layer 1c (`rt_loader`) — Pure-Cangjie field, argument and receiver layout decisions and object header publication.
//
// Live replacements for C++ code in `FieldInfo.cpp`, `MethodInfo.cpp` and `MObject.cpp`. Functions bound to a C++
// member symbol are listed in `CJCJ_SELFHOST_RT_LOADER_OBJMODEL_BINDINGS`, functions the remaining C++ code calls by
// name in `CJCJ_SELFHOST_RT_LOADER_OBJMODEL_LEAVES` (`CjcjSelfhost.cmake`). Allocation, GC handles, barriered copies and
// exceptions stay with the C++ callers.
//
// ABI as in `object_model.cj`: pointers travel as `UInt64`, `bool` results as `UInt32`.

package rt_loader

import rt_mem.{atomicStoreReleaseU64, rawReadU8, rawReadU32, rawReadU64, RawAddr}

// `FieldInfo.cpp`: `enum class FieldKind`
const FI_KIND_REF: UInt32 = 0u32
const FI_KIND_STRUCT_LIKE: UInt32 = 1u32
const FI_KIND_PRIMITIVE: UInt32 = 2u32
const FI_KIND_VARRAY: UInt32 = 3u32
const FI_KIND_UNSUPPORTED: UInt32 = 4u32

const FI_KIND_CFUNC: UInt8 = 19u8
const FI_KIND_VARRAY_TYPE: UInt8 = 20u8
// `TYPE_KIND_FINALREF_CLASS`, the largest of the negative class kinds that start at `TYPE_KIND_CLASS`
const FI_KIND_LAST_CLASS: Int8 = -120i8
const FI_HEADER_BYTES: UInt32 = 8u32
const FI_RECORD_ALIGN_MASK: UInt64 = 15u64
const FI_MODIFIER_ENUM_KIND1: UInt32 = 0x4000u32

// `StateWord`: 48-bit `TypeInfo` address, `ObjectState` above it (`NORMAL` is 0)
const FI_HEADER_ADDRESS_MASK: UInt64 = 0x0000_FFFF_FFFF_FFFFu64

// Offset of the field in the payload of a `ti` instance, `UInt64.Max` when `ti` has no such field.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func fiFieldOffset(field: UInt64, ti: UInt64): UInt64 {
    let index = rawReadU32(field + IFI_OFF_FIELD_IDX)
    if (index >= tlFieldNum(ti)) {
        return 0xFFFF_FFFF_FFFF_FFFFu64
    }
    return UInt64(rawReadU32(rawReadU64(ti + TI_OFF_FIELD_OFFSETS) + UInt64(index) * 4u64))
}

// `TypeInfo` of the field, 0 when `ti` has no such field.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func fiFieldType(field: UInt64, ti: UInt64): UInt64 {
    let index = rawReadU32(field + IFI_OFF_FIELD_IDX)
    if (index >= tlFieldNum(ti)) {
        return 0u64
    }
    return tlFieldType(ti, index)
}

// How a value of type `ti` is stored in a field.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func fiValueKind(ti: UInt64): UInt32 {
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    if (kind >= TL_KIND_REF) {
        return FI_KIND_REF
    }
    if (kind <= FI_KIND_CFUNC) {
        return FI_KIND_PRIMITIVE
    }
    if (kind == TL_KIND_STRUCT || kind == TL_KIND_TUPLE || kind == TL_KIND_ENUM) {
        return FI_KIND_STRUCT_LIKE
    }
    if (kind == FI_KIND_VARRAY_TYPE) {
        return FI_KIND_VARRAY
    }
    return FI_KIND_UNSUPPORTED
}

// Size of the heap object that boxes a value of type `ti`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func fiBoxSize(ti: UInt64): UInt32 {
    return tlAlign(rawReadU32(ti + TI_OFF_INSTANCE_SIZE) + FI_HEADER_BYTES, FI_HEADER_BYTES)
}

// Field that constructor argument `index` initializes: enums with a tag (or its placeholder) store arguments after it.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func fiArgFieldIndex(ti: UInt64, index: UInt64): UInt64 {
    if (omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE)) && omTypeIsZeroSizedEnum(ti) == 0u32) {
        return index + 1u64
    }
    return index
}

// Whether `[start, start + length)` lies in an array of `arrayLength` elements; a wrapping sum is rejected.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func miArrayViewInBounds(start: UInt64, length: UInt64, arrayLength: UInt64): UInt32 {
    return omFlag(start <= arrayLength && length <= arrayLength - start)
}

// `MethodInfo::ValueRecordSize`: bytes of an argument passed as a value record, 0 for other argument kinds.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func miValueRecordSize(ti: UInt64): UInt32 {
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    if (kind == TL_KIND_TUPLE || kind == TL_KIND_STRUCT || kind == FI_KIND_VARRAY_TYPE) {
        return rawReadU32(ti + TI_OFF_INSTANCE_SIZE)
    }
    return 0u32
}

// `ScopedAllocBuffer::ValueRecordFootprint`: `size` aligned to 16 bytes, saturating.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func miValueRecordFootprint(size: UInt64): UInt64 {
    if (size > 0xFFFF_FFFF_FFFF_FFFFu64 - FI_RECORD_ALIGN_MASK) {
        return 0xFFFF_FFFF_FFFF_FFFFu64
    }
    return (size + FI_RECORD_ALIGN_MASK) & !FI_RECORD_ALIGN_MASK
}

// Whether an enum type (or the enum of a constructor type) has the kind `modifier`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func fiEnumHasKind(ti: UInt64, modifier: UInt32): Bool {
    if (ti == 0u64) {
        return false
    }
    var parent = ti
    if (omTypeIsEnumCtor(ti) != 0u32) {
        parent = rawReadU64(ti + TI_OFF_SUPER)
    }
    if (parent == 0u64) {
        return false
    }
    if (Int8(rawReadU8(parent + TI_OFF_TYPE)) == META_KIND_TEMP_ENUM) {
        return modifier == FI_MODIFIER_ENUM_KIND1
    }
    let info = xmEnumInfo(parent)
    return info != 0u64 && (rawReadU32(info + EI_OFF_MODIFIER) & modifier) != 0u32
}

// `TypeInfo::IsGenericTypeInfo`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func fiIsGeneric(ti: UInt64): Bool {
    let kind = Int8(rawReadU8(ti + TI_OFF_TYPE))
    return rawReadU8(ti + TI_OFF_TYPE_ARGS_NUM) != 0u8 || kind == META_KIND_RAWARRAY || kind == META_KIND_VARRAY ||
        kind == META_KIND_CPOINTER
}

// Whether methods of the enum `ti` take a receiver whose layout is known to the caller. Generic enum metadata lacks the
// unknown-size flag, so generic enums qualify only when they consist of a tag.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func miKnownEnumReceiver(ti: UInt64, unknownSize: UInt32): UInt32 {
    if (!omIsEnumKind(rawReadU8(ti + TI_OFF_TYPE)) || unknownSize != 0u32) {
        return 0u32
    }
    return omFlag(!fiIsGeneric(ti) || fiEnumHasKind(ti, XM_MODIFIER_ENUM_KIND0))
}

// Whether methods of `ti` take the receiver as a value record rather than as an object, a tag or a reference.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func miPassesValueReceiver(ti: UInt64, unknownSize: UInt32): UInt32 {
    if (rawReadU8(ti + TI_OFF_TYPE) == TL_KIND_STRUCT) {
        return omFlag(unknownSize == 0u32)
    }
    return omFlag(miKnownEnumReceiver(ti, unknownSize) != 0u32 && omTypeIsZeroSizedEnum(ti) == 0u32 &&
        !fiEnumHasKind(ti, XM_MODIFIER_ENUM_KIND0) && omTypeIsOptionLikeRefEnum(ti) == 0u32 &&
        !fiEnumHasKind(ti, FI_MODIFIER_ENUM_KIND1))
}

// `TypeInfo::IsObjectType`: kinds whose instances are plain heap objects (not interfaces or arrays).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omTypeIsObject(ti: UInt64): UInt32 {
    let kind = Int8(rawReadU8(ti + TI_OFF_TYPE))
    return omFlag(kind <= FI_KIND_LAST_CLASS && kind != META_KIND_INTERFACE && kind != META_KIND_RAWARRAY)
}

// Publishes the header of a newly allocated object: its class and the `NORMAL` state in one release store, after the
// caller cleared the payload.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func omObjectInit(object: UInt64, ti: UInt64): UInt64 {
    atomicStoreReleaseU64(CPointer<UInt64>(RawAddr.make(object).toBytePtr()), ti & FI_HEADER_ADDRESS_MASK)
    return object
}
