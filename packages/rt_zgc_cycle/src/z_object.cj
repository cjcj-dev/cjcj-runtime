// rt_zgc_cycle - object layout on top of rt_obj: 8-byte StateWord, then content.
// Sizes and reference slots come from the native TypeInfo mirror (MClass.h:1316-1354).

package rt_zgc_cycle

import rt_obj.{
    loadStateWordAcquire, GCTibSlotStream, isRefTypeKind, TYPE_KIND_RAWARRAY,
    TYPE_FLAG_HAS_REF_FIELD, OBJECT_HEADER_SIZE, ARRAY_HEADER_SIZE, TI64_TYPE_OFFSET,
    TI64_FLAG_OFFSET, TI64_INSTANCE_SIZE_OFFSET, TI64_GCTIB_OFFSET, TI64_SUPER_OFFSET
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zTypeInfoOf(obj: UInt64): UInt64 {
    let state = unsafe { loadStateWordAcquire(UIntNative(obj)) }
    return state.typeInfoAddr()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zTypeKind(ti: UInt64): Int8 {
    return Int8(zLd8(ti + UInt64(TI64_TYPE_OFFSET)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zTypeHasRefs(ti: UInt64): Bool {
    return (zLd8(ti + UInt64(TI64_FLAG_OFFSET)) & UInt64(TYPE_FLAG_HAS_REF_FIELD)) != 0u64
}

// Object bytes including the header, 8-byte aligned.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zObjectSize(obj: UInt64): UInt64 {
    return zObjectSizeForType(obj, zTypeInfoOf(obj))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zObjectSizeForType(obj: UInt64, ti: UInt64): UInt64 {
    let unit = zLd32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET))
    if (zTypeKind(ti) == TYPE_KIND_RAWARRAY) {
        return zAlign(UInt64(ARRAY_HEADER_SIZE) + zLd(obj + 8u64) * zArrayElemWidth(ti), 8u64)
    }
    return zAlign(UInt64(OBJECT_HEADER_SIZE) + unit, 8u64)
}

// Iterates the reference slots of one object: fields, reference arrays, and arrays of
// structs that contain references.
public struct ZSlotIter {
    var stream: GCTibSlotStream = GCTibSlotStream()
    var element: UInt64 = 0u64
    var end: UInt64 = 0u64
    var stride: UInt64 = 0u64
    var elementGctib: UInt64 = 0u64
    var refArray: Bool = false

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func of(obj: UInt64): ZSlotIter {
        return forType(obj, zTypeInfoOf(obj))
    }

    @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
    static func forType(obj: UInt64, ti: UInt64): ZSlotIter {
        var it = ZSlotIter()
        if (zTypeKind(ti) != TYPE_KIND_RAWARRAY) {
            if (zTypeHasRefs(ti)) {
                it.stream = unsafe {
                    GCTibSlotStream.fromNativeGCTib(zLd(ti + UInt64(TI64_GCTIB_OFFSET)),
                        UIntNative(obj) + OBJECT_HEADER_SIZE)
                }
            }
            return it
        }
        let component = zLd(ti + UInt64(TI64_SUPER_OFFSET))
        if (component == 0u64) {
            return it
        }
        let first = obj + UInt64(ARRAY_HEADER_SIZE)
        if (isRefTypeKind(zTypeKind(component))) {
            it.refArray = true
            it.stride = 8u64
        } else if (zTypeHasRefs(component)) {
            it.elementGctib = zLd(component + UInt64(TI64_GCTIB_OFFSET))
            it.stride = zLd32(component + UInt64(TI64_INSTANCE_SIZE_OFFSET))
        } else {
            return it
        }
        it.element = first
        it.end = first + zLd(obj + 8u64) * it.stride
        return it
    }

    // Next slot address, or 0 at the end.
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func next(): UInt64 {
        if (refArray) {
            if (element >= end) {
                return 0u64
            }
            let slot = element
            element = element + 8u64
            return slot
        }
        while (true) {
            let slot = UInt64(unsafe { stream.nextSlotAddr() })
            if (slot != 0u64) {
                return slot
            }
            if (element >= end) {
                return 0u64
            }
            stream = unsafe { GCTibSlotStream.fromNativeGCTib(elementGctib, UIntNative(element)) }
            element = element + stride
        }
        return 0u64
    }
}
