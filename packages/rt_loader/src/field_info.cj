// Layer 1c (`rt_loader`) — Pure-Cangjie field and argument layout decisions of the reflection object model.
//
// Live replacements for C++ code in `ObjectModel/FieldInfo.cpp` and `ObjectModel/MethodInfo.cpp`. Functions bound to a
// C++ member symbol are listed in `CJCJ_SELFHOST_RT_LOADER_OBJMODEL_BINDINGS`, functions the remaining C++ code calls by
// name in `CJCJ_SELFHOST_RT_LOADER_OBJMODEL_LEAVES` (`CjcjSelfhost.cmake`). Allocation, GC handles, barriered copies and
// exceptions stay with the C++ callers.
//
// ABI as in `object_model.cj`: pointers travel as `UInt64`, `bool` results as `UInt32`.

package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64}

// `FieldInfo.cpp`: `enum class FieldKind`
const FI_KIND_REF: UInt32 = 0u32
const FI_KIND_STRUCT_LIKE: UInt32 = 1u32
const FI_KIND_PRIMITIVE: UInt32 = 2u32
const FI_KIND_VARRAY: UInt32 = 3u32
const FI_KIND_UNSUPPORTED: UInt32 = 4u32

const FI_KIND_CFUNC: UInt8 = 19u8
const FI_KIND_VARRAY_TYPE: UInt8 = 20u8
const FI_HEADER_BYTES: UInt32 = 8u32
const FI_RECORD_ALIGN_MASK: UInt64 = 15u64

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
