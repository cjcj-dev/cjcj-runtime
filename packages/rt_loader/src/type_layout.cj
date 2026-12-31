// Layer 1c (`rt_loader`) — Pure-Cangjie type layout, GC bitmap and generic-key logic.
//
// Live replacements for C++ code in `TypeInfoManager.cpp`. Functions bound to a C++ member symbol are
// listed in `CJCJ_SELFHOST_RT_LOADER_LAYOUT_BINDINGS`, functions the remaining C++ code calls by name in
// `CJCJ_SELFHOST_RT_LOADER_LAYOUT_LEAVES` (`CjcjSelfhost.cmake`). Locking, arena allocation and logging
// stay with the C++ callers.
//
// ABI as in `object_model.cj`: pointers travel as `UInt64`, `bool` results as `UInt32`, and
// replacements of C++ `void` members return a dummy `UInt64`.

package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64}

// `Flags.h`; reference kinds are the negative `TypeKind` values.
const TL_KIND_UNIT: UInt8 = 1u8
const TL_KIND_TUPLE: UInt8 = 21u8
const TL_KIND_STRUCT: UInt8 = 22u8
const TL_KIND_ENUM: UInt8 = 23u8
const TL_KIND_REF: UInt8 = 128u8
const TL_KIND_FINALREF_CLASS: UInt8 = 136u8
const TL_FLAG_SYNC_CLASS: UInt8 = 0x3Cu8
const TL_PTR_SIZE: UInt32 = 8u32

// Results with this bit set are errors: the low byte holds the unexpected type kind, or
// `TL_ERR_RANGE` marks an unrepresentable layout or a reference outside the GC bitmap.
const TL_ERR: UInt64 = 0x8000_0000_0000_0000u64
const TL_ERR_RANGE: UInt64 = 0x8000_0000_0000_0100u64

// `TypeInfoManager.cpp`: `TypeLayoutState { U32 offset; U32 align; U32 hasRefField; }`
const TL_STATE_OFF_OFFSET: UInt64 = 0u64
const TL_STATE_OFF_ALIGN: UInt64 = 4u64
const TL_STATE_OFF_HAS_REF: UInt64 = 8u64

// `MethodInfo`, `ParameterInfo`
const TL_MI_OFF_DECLARING_TYPE: UInt64 = 40u64
const TL_MI_BYTES: UInt64 = 64u64
const TL_PI_BYTES: UInt64 = 32u64

// `MRT_ALIGN`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlAlign(value: UInt32, align: UInt32): UInt32 {
    return (value + align - 1u32) & !(align - 1u32)
}

// Keep both padding and field extent wide until the result fits the ABI.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlCheckedEnd(offset: UInt32, align: UInt32, size: UInt64): UInt64 {
    if (size >= TL_ERR) { return size }
    let mask = UInt64(align) - 1u64
    let end = ((UInt64(offset) + mask) & !mask) + size
    if (end > 0xFFFF_FFFFu64) { return TL_ERR_RANGE }
    return end
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlIsRef(ti: UInt64): Bool {
    return rawReadU8(ti + TI_OFF_TYPE) >= TL_KIND_REF
}

// `TypeInfo::IsNothing() || TypeInfo::IsUnit()`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlIsEmpty(ti: UInt64): Bool {
    return rawReadU8(ti + TI_OFF_TYPE) <= TL_KIND_UNIT
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlFieldNum(ti: UInt64): UInt32 {
    return UInt32(readU16LE(ti + TI_OFF_FIELD_NUM))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlFieldType(ti: UInt64, index: UInt32): UInt64 {
    return rawReadU64(omSlot(rawReadU64(ti + TI_OFF_FIELDS), UInt64(index)))
}

// Alignment of a field of type `ti`: references are pointers.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlFieldAlign(ti: UInt64): UInt32 {
    if (tlIsRef(ti)) {
        return TL_PTR_SIZE
    }
    return UInt32(rawReadU8(ti + TI_OFF_ALIGN))
}

// `TypeInfo::HasRefField`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlHasRefField(ti: UInt64): Bool {
    var cur = ti
    var kind = rawReadU8(cur + TI_OFF_TYPE)
    while (kind == XM_KIND_RAWARRAY || kind == XM_KIND_VARRAY) {
        cur = rawReadU64(cur + XM_TI_OFF_COMPONENT)
        kind = rawReadU8(cur + TI_OFF_TYPE)
        if (kind >= TL_KIND_REF) {
            return true
        }
    }
    return (rawReadU8(cur + TI_OFF_FLAG) & OM_FLAG_HAS_REF_FIELD) != 0u8
}

// `TypeInfoManager::GetTypeSize`: bytes a value of type `ti` occupies, or `TL_ERR | kind`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiTypeSize(ti: UInt64): UInt64 {
    let kind = rawReadU8(ti + TI_OFF_TYPE)
    if (kind <= TL_KIND_UNIT) {
        return 0u64
    }
    if (kind <= XM_KIND_CFUNC) {
        return UInt64(rawReadU32(ti + TI_OFF_INSTANCE_SIZE))
    }
    if (kind >= TL_KIND_REF && kind <= TL_KIND_FINALREF_CLASS) {
        return UInt64(TL_PTR_SIZE)
    }
    if (kind > TL_KIND_ENUM) {
        return TL_ERR | UInt64(kind)
    }
    let count = tlFieldNum(ti)
    var total = 0u64
    var idx = 0u32
    if (kind == XM_KIND_VARRAY) {
        let component = rawReadU64(ti + XM_TI_OFF_COMPONENT)
        let align = UInt32(rawReadU8(component + TI_OFF_ALIGN))
        if (count != 0u32) {
            let size = tiTypeSize(component)
            if (size >= TL_ERR) {
                return size
            }
            while (idx < count) {
                total = tlCheckedEnd(UInt32(total), align, size)
                if (total >= TL_ERR) { return total }
                idx = idx + 1u32
            }
        }
        return tlCheckedEnd(UInt32(total), align, 0u64)
    }
    // An enum without fields records its size directly.
    if (kind == TL_KIND_ENUM && count == 0u32) {
        return UInt64(rawReadU32(ti + TI_OFF_INSTANCE_SIZE))
    }
    while (idx < count) {
        let field = tlFieldType(ti, idx)
        if (!tlIsEmpty(field)) {
            total = tlCheckedEnd(UInt32(total), tlFieldAlign(field), tiTypeSize(field))
            if (total >= TL_ERR) { return total }
        }
        idx = idx + 1u32
    }
    return tlCheckedEnd(UInt32(total), UInt32(rawReadU8(ti + TI_OFF_ALIGN)), 0u64)
}

// One field of `TypeInfoManager::FillOffsets`: record its type and offset in `ti` and advance `state`.
// Returns 0 or a `TL_ERR` value.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiLayoutAdd(state: UInt64, ti: UInt64, index: UInt32, field: UInt64): UInt64 {
    rawWriteU64(omSlot(rawReadU64(ti + TI_OFF_FIELDS), UInt64(index)), field)
    if (tlIsEmpty(field)) {
        return 0u64
    }
    if (tlIsRef(field) || tlHasRefField(field)) {
        rawWriteU32(state + TL_STATE_OFF_HAS_REF, 1u32)
    }
    let align = tlFieldAlign(field)
    let size = tiTypeSize(field)
    let end = tlCheckedEnd(rawReadU32(state + TL_STATE_OFF_OFFSET), align, size)
    if (end >= TL_ERR) { return end }
    rawWriteU32(rawReadU64(ti + TI_OFF_FIELD_OFFSETS) + UInt64(index) * 4u64, UInt32(end - size))
    if (align > rawReadU32(state + TL_STATE_OFF_ALIGN)) {
        rawWriteU32(state + TL_STATE_OFF_ALIGN, align)
    }
    rawWriteU32(state + TL_STATE_OFF_OFFSET, UInt32(end))
    return 0u64
}

// `tiLayoutAdd` for the tuple and function kinds, whose fields are the type arguments themselves.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiLayoutArgs(state: UInt64, ti: UInt64, count: UInt32, args: UInt64): UInt64 {
    var idx = 0u32
    while (idx < count) {
        let err = tiLayoutAdd(state, ti, idx, rawReadU64(omSlot(args, UInt64(idx))))
        if (err != 0u64) {
            return err
        }
        idx = idx + 1u32
    }
    return 0u64
}

// Tail of `TypeInfoManager::FillOffsets`: flag, alignment and instance size of `ti`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiLayoutFinish(state: UInt64, ti: UInt64, syncPayload: UInt32): UInt64 {
    if (rawReadU32(state + TL_STATE_OFF_HAS_REF) != 0u32) {
        omTypeSetFlagHasRefField(ti)
    }
    let align = rawReadU32(state + TL_STATE_OFF_ALIGN)
    if (tlIsRef(ti)) {
        rawWriteU8(ti + TI_OFF_ALIGN, 8u8)
    } else {
        rawWriteU8(ti + TI_OFF_ALIGN, UInt8(align))
    }
    if ((rawReadU8(ti + TI_OFF_FLAG) & TL_FLAG_SYNC_CLASS) != 0u8) {
        rawWriteU32(ti + TI_OFF_INSTANCE_SIZE, syncPayload)
    } else {
        let size = tlCheckedEnd(rawReadU32(state + TL_STATE_OFF_OFFSET), align, 0u64)
        if (size >= TL_ERR) { return size }
        rawWriteU32(ti + TI_OFF_INSTANCE_SIZE, UInt32(size))
    }
    return 0u64
}

// Number of pointer-sized slots the GC bitmap of `ti` describes.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiGcTibSlots(ti: UInt64): UInt32 {
    return UInt32((UInt64(rawReadU32(ti + TI_OFF_INSTANCE_SIZE)) + 7u64) >> 3)
}

// `TypeGCInfo::FillTypeGCInfo` / `FillArrayTypeGCInfo`: mark the references of one value of type `ti`
// placed at the next aligned offset after `offset`. `base` is the slot `offset` 0 falls into. Returns the
// offset behind the value or a `TL_ERR` value.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlMarkValue(ti: UInt64, bits: UInt64, slots: UInt32, base: UInt32, offset: UInt32): UInt64 {
    if (rawReadU8(ti + TI_OFF_TYPE) == XM_KIND_VARRAY) {
        let component = rawReadU64(ti + XM_TI_OFF_COMPONENT)
        let count = tlFieldNum(ti)
        var end = UInt64(offset)
        var idx = 0u32
        while (idx < count) {
            end = tlMarkValue(component, bits, slots, base, UInt32(end))
            if (end >= TL_ERR) {
                return end
            }
            idx = idx + 1u32
        }
        return end
    }
    let size = tiTypeSize(ti)
    let end = tlCheckedEnd(offset, tlFieldAlign(ti), size)
    if (end >= TL_ERR) { return end }
    let slot = base + (UInt32(end - size) >> 3)
    if (tlIsRef(ti)) {
        if (slot >= slots) {
            return TL_ERR_RANGE
        }
        let byteAddr = bits + UInt64(slot >> 3)
        rawWriteU8(byteAddr, rawReadU8(byteAddr) | tlBit(slot))
    } else {
        let err = tlMarkFields(ti, bits, slots, slot)
        if (err != 0u64) {
            return err
        }
    }
    return end
}

// Mask of bitmap bit `slot` inside its byte.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlBit(slot: UInt32): UInt8 {
    var mask = 1u8
    var n = slot & 7u32
    while (n != 0u32) {
        mask = mask + mask
        n = n - 1u32
    }
    return mask
}

// Mark the references among the fields of `ti`, an object or value that starts at slot `base`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlMarkFields(ti: UInt64, bits: UInt64, slots: UInt32, base: UInt32): UInt64 {
    if (!tlHasRefField(ti)) {
        return 0u64
    }
    let count = tlFieldNum(ti)
    var offset = 0u64
    var idx = 0u32
    while (idx < count) {
        let field = tlFieldType(ti, idx)
        if (!tlIsEmpty(field)) {
            offset = tlMarkValue(field, bits, slots, base, UInt32(offset))
            if (offset >= TL_ERR) {
                return offset
            }
        }
        idx = idx + 1u32
    }
    return 0u64
}

// `TypeInfoManager::CalculateGCTib`: write the reference bitmap of `ti`, one bit per slot, to the
// `(tiGcTibSlots(ti) + 7) / 8` bytes at `bits`. Returns 0 or a `TL_ERR` value.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiGcTibBuild(ti: UInt64, bits: UInt64): UInt64 {
    let slots = tiGcTibSlots(ti)
    let bytes = (UInt64(slots) + 7u64) >> 3
    var idx = 0u64
    while (idx < bytes) {
        rawWriteU8(bits + idx, 0u8)
        idx = idx + 1u64
    }
    return tlMarkFields(ti, bits, slots, 0u32)
}

// `GenericTiDesc::ResolveKey`: hash of a generic template and the `count` argument UUIDs at `ids`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiKeyHash(templateUuid: UInt32, ids: UInt64, count: UInt32): UInt32 {
    var hash = 31u32 + templateUuid
    var idx = 0u32
    while (idx < count) {
        hash = 31u32 * hash + rawReadU32(ids + UInt64(idx) * 4u64)
        idx = idx + 1u32
    }
    return hash
}

// `GenericTiDesc::operator==`: compare two argument UUID lists of the same length.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiKeyIdsEqual(lhs: UInt64, rhs: UInt64, count: UInt32): UInt32 {
    var idx = 0u32
    while (idx < count) {
        let off = UInt64(idx) * 4u64
        if (rawReadU32(lhs + off) != rawReadU32(rhs + off)) {
            return 0u32
        }
        idx = idx + 1u32
    }
    return 1u32
}

// `TypeInfoManager::CopyLayoutExceptUUID`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiCopyLayoutExceptUuid(_: UInt64, dst: UInt64, src: UInt64): UInt64 {
    rawWriteU32(dst + TI_OFF_INSTANCE_SIZE, rawReadU32(src + TI_OFF_INSTANCE_SIZE))
    rawWriteU8(dst + TI_OFF_ALIGN, rawReadU8(src + TI_OFF_ALIGN))
    rawWriteU8(dst + TI_OFF_FIELD_NUM, rawReadU8(src + TI_OFF_FIELD_NUM))
    rawWriteU8(dst + TI_OFF_FIELD_NUM + 1u64, rawReadU8(src + TI_OFF_FIELD_NUM + 1u64))
    rawWriteU64(dst + TI_OFF_FIELD_OFFSETS, rawReadU64(src + TI_OFF_FIELD_OFFSETS))
    rawWriteU64(dst + TI_OFF_FIELDS, rawReadU64(src + TI_OFF_FIELDS))
    rawWriteU64(dst + TI_OFF_GCTIB, rawReadU64(src + TI_OFF_GCTIB))
    rawWriteU64(dst + TI_OFF_SUPER, rawReadU64(src + TI_OFF_SUPER))
    rawWriteU8(dst + TI_OFF_FLAG, rawReadU8(src + TI_OFF_FLAG))
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tlCopyWords(dst: UInt64, src: UInt64, bytes: UInt64): UInt64 {
    var off = 0u64
    while (off < bytes) {
        rawWriteU64(dst + off, rawReadU64(src + off))
        off = off + 8u64
    }
    return 0u64
}

// `TypeInfoManager::CopyMethodInfo` without the parameters: relative references are rebased.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiMethodInfoCopy(dst: UInt64, src: UInt64, declaringTi: UInt64): UInt64 {
    tlCopyWords(dst, src, TL_MI_BYTES)
    rawWriteU64(dst + TL_MI_OFF_DECLARING_TYPE, declaringTi)
    omMethodSetMethodName(dst, dataRefOffset64(src + MI_OFF_NAME))
    return omMethodSetGenericParameterInfos(dst, dataRefOffset64(src + MI_OFF_GENERIC_PARAMS))
}

// `TypeInfoManager::CopyParameterInfos`: copy the actual parameters of `src` to `infos`, which has room
// for all of them, and attach them to `dst`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func tiParameterInfosCopy(dst: UInt64, src: UInt64, infos: UInt64): UInt64 {
    let count = UInt64(readU16LE(src + MI_OFF_ACTUAL_PARAM_CNT))
    let from = dataRefOffset64(src + OM_MI_OFF_ACTUAL_PARAMS)
    tlCopyWords(infos, from, count * TL_PI_BYTES)
    var off = 0u64
    while (off < count * TL_PI_BYTES) {
        omParameterSetName(infos + off, dataRefOffset64(from + off + PI_OFF_NAME))
        off = off + TL_PI_BYTES
    }
    return omMethodSetActualParameterInfos(dst, infos)
}
