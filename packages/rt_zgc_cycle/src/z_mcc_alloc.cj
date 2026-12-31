// rt_zgc_cycle - Pure-Cangjie Heap Allocation Entrypoints (`MCC_New*` / `CJ_MCC_New*`)
//
// Cangjie Runtime & HotSpot ZGC anchors:
//   - wt_008_int_rt/runtime/src/CompilerCalls.cpp:125-260, 1975-2013, 3032-3114
//   - wt_008_int_rt/runtime/src/ObjectManager.inline.h:22-69
//   - reference/jdk/src/hotspot/share/gc/z/zObjectAllocator.cpp
//
// Zero division/remainder instructions, zero managed heap allocations, 100% `--freestanding`.

package rt_zgc_cycle

import rt_mem.rawMemCopy
import rt_sys.{sysCarrierTls, TLD_OFFSET_MUTATOR}
import rt_obj.{
    initObjectHeaderRelease, StateWord, isRefTypeKind,
    OBJECT_HEADER_SIZE, ARRAY_HEADER_SIZE, MAX_MANAGED_ARRAY_BYTES,
    TI64_FIELD_NUM_OFFSET, TI64_INSTANCE_SIZE_OFFSET,
    TI64_FIELD_OFFSETS_OFFSET, TI64_FIELDS_OFFSET, TI64_SUPER_OFFSET,
    TYPE_KIND_CLASS, TYPE_KIND_INTERFACE, TYPE_KIND_RAWARRAY, TYPE_KIND_FUNC,
    TYPE_KIND_TEMP_ENUM, TYPE_KIND_WEAKREF_CLASS, TYPE_KIND_FOREIGN_PROXY,
    TYPE_KIND_EXPORTED_REF, TYPE_KIND_FINALREF_CLASS,
    TYPE_KIND_NOTHING, TYPE_KIND_UNIT, TYPE_KIND_BOOL, TYPE_KIND_RUNE,
    TYPE_KIND_UINT8, TYPE_KIND_UINT16, TYPE_KIND_UINT32, TYPE_KIND_UINT64,
    TYPE_KIND_UINT_NATIVE, TYPE_KIND_INT8, TYPE_KIND_INT16, TYPE_KIND_INT32,
    TYPE_KIND_INT64, TYPE_KIND_INT_NATIVE, TYPE_KIND_FLOAT16, TYPE_KIND_FLOAT32,
    TYPE_KIND_FLOAT64, TYPE_KIND_CSTRING, TYPE_KIND_CPOINTER, TYPE_KIND_CFUNC,
    TYPE_KIND_VARRAY, TYPE_KIND_TUPLE, TYPE_KIND_STRUCT, TYPE_KIND_ENUM
}
import rt_zgc.{
    zU64ToPagePtr, zPageAllocObjectAtomic, Z_PAGE_TYPE_SMALL, Z_PAGE_TYPE_LARGE,
    Z_OBJECT_SIZE_LIMIT_SMALL
}

// =============================================================================
// Division-Free Overflow-Safe Array Size Calculator
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMulCheckedU64(a: UInt64, b: UInt64, limit: UInt64): UInt64 {
    if (a == 0u64 || b == 0u64) {
        return 0u64
    }
    let aHi = a >> 32u64
    let aLo = a & 0xFFFF_FFFFu64
    let bHi = b >> 32u64
    let bLo = b & 0xFFFF_FFFFu64
    if (aHi != 0u64 && bHi != 0u64) {
        return Z_NO_OFFSET
    }
    let mid = aHi * bLo + aLo * bHi
    if (mid > 0xFFFF_FFFFu64) {
        return Z_NO_OFFSET
    }
    let lo = aLo * bLo
    let hiShift = mid << 32u64
    let prod = lo + hiShift
    if (prod < lo || prod > limit) {
        return Z_NO_OFFSET
    }
    return prod
}

// Returns aligned total array byte size (header + payload), or 0 on negative/overflow.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zCalcArrayBytes(nElems: Int64, elemBytes: UInt64): UInt64 {
    if (nElems < 0) {
        return 0u64
    }
    let hdr = UInt64(ARRAY_HEADER_SIZE)
    if (elemBytes == 0u64 || nElems == 0) {
        return hdr
    }
    let n = UInt64(nElems)
    let maxPayload = MAX_MANAGED_ARRAY_BYTES - hdr - 8u64
    // Fast path: 32-bit operands cannot overflow 64-bit multiplication.
    let payload = if (((n | elemBytes) >> 32u64) == 0u64) {
        let p = n * elemBytes
        if (p > maxPayload) { Z_NO_OFFSET } else { p }
    } else {
        zMulCheckedU64(n, elemBytes, maxPayload)
    }
    if (payload == Z_NO_OFFSET) {
        return 0u64
    }
    return zAlign(hdr + payload, 8u64)
}

// Allocates from a pinned page (ZP_PINNED = 1), guaranteed never to relocate.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zAllocPinnedBytes(h: UInt64, m: UInt64, bytes: UInt64): UInt64 {
    let base = zLd(h + ZH_HEAP_BASE)
    let kind = zPageTypeFor(bytes)
    if (kind == Z_PAGE_TYPE_LARGE) {
        let size = zPageSizeFor(kind, bytes)
        var d = zAllocPage(h, kind, size, 0u8)
        if (d == 0u64 && m != 0u64 && size <= zLd(h + ZH_MAX_CAPACITY)) {
            zMutatorPark(m)
            zRuntimeCollect(h, true)
            zMutatorResume(m)
            d = zAllocPage(h, kind, size, 0u8)
        }
        if (d == 0u64) {
            return 0u64
        }
        zSt(d + ZP_PINNED, 1u64)
        let addr = zPageAllocObjectAtomic(zU64ToPagePtr(d), bytes, base)
        if (addr != 0u64) {
            zAdd(h + ZH_STAT_ALLOCATED_BYTES, bytes)
        }
        return addr
    }
    var addr = zTryPinnedPage(h, kind, bytes, base)
    if (addr == 0u64 && m != 0u64) {
        zMutatorPark(m)
        zRuntimeCollect(h, true)
        zMutatorResume(m)
        // Another waiter may already have installed a new pinned page.
        addr = zTryPinnedPage(h, kind, bytes, base)
    }
    if (addr != 0u64) { zAdd(h + ZH_STAT_ALLOCATED_BYTES, bytes) }
    return addr
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zTryPinnedPage(h: UInt64, kind: UInt8, bytes: UInt64, base: UInt64): UInt64 {
    zLock(h, ZH_PINNED_LOCK)
    var d = zLd(h + ZH_PINNED_PAGE)
    var addr: UInt64 = 0u64
    if (d != 0u64 && zLd8(d + ZP_TYPE) == UInt64(kind)) {
        addr = zPageAllocObjectAtomic(zU64ToPagePtr(d), bytes, base)
    }
    if (addr == 0u64) {
        d = zAllocPage(h, kind, zCyclePageSize(h, kind, bytes), 0u8)
        if (d != 0u64) {
            zSt(d + ZP_PINNED, 1u64)
            if (kind == Z_PAGE_TYPE_SMALL) {
                zSt(h + ZH_PINNED_PAGE, d)
            }
            addr = zPageAllocObjectAtomic(zU64ToPagePtr(d), bytes, base)
        }
    }
    zUnlock(h, ZH_PINNED_LOCK)
    return addr
}

// =============================================================================
// Object Allocation (`MCC_NewObject`, `MCC_NewWeakRefObject`, `MCC_NewPinnedObject`,
//                    `MCC_NewGenericObject`)
// =============================================================================

// Outlined slow path for object allocation when fast TLAB bump misses.
// Reuses already-resolved (h, m) to avoid a second carrier TLS lookup on TLAB refills.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMccNewObjectSlow(klass: UInt64, bytes: UInt64, hIn: UInt64, mIn: UInt64): UInt64 {
    let h = if (hIn != 0u64) { hIn } else { zRuntimeEnsureHeap() }
    let m = if (mIn != 0u64) { mIn } else { zRuntimeCurrentMutator(h) }
    if (h == 0u64 || m == 0u64) {
        return 0u64
    }
    let addr = zAllocRaw(m, bytes, true)
    if (addr == 0u64) {
        return 0u64
    }
    if (bytes > Z_OBJECT_SIZE_LIMIT_SMALL) {
        zStRel(m + ZM_ALLOCATED, zLd(m + ZM_ALLOCATED) + bytes)
        zZero(addr + 8u64, bytes - 8u64)
    } else if (zLd(m + ZM_TLAB) == 0u64) {
        zStRel(m + ZM_ALLOCATED, zLd(m + ZM_ALLOCATED) + bytes)
    }
    zStRel(addr, StateWord.encode(klass, false).rawBits)
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewObject(klass: UInt64, size: UInt32): UInt64 {
    if (klass == 0u64) {
        return 0u64
    }
    let minBytes = UInt64(OBJECT_HEADER_SIZE)
    let rawBytes = if (UInt64(size) < minBytes) { minBytes } else { UInt64(size) }
    let bytes = zAlign(rawBytes, 8u64)
    let h = zRuntimeBoundHeap()
    var m = 0u64
    if (h != 0u64) {
        let tls = sysCarrierTls()
        if (tls != 0u64) {
            let cand = zLd(tls + TLD_OFFSET_MUTATOR)
            if (cand != 0u64 && zLd(cand + ZM_HEAP) == h) {
                m = cand
                let buf = zLd(cand + ZM_TLAB)
                if (buf != 0u64) {
                    let top = zLd(buf)
                    if (bytes <= zLd(buf + 8u64) - top) {
                        zSt(buf, top + bytes)
                        zStRel(top, StateWord.encode(klass, false).rawBits)
                        return top
                    }
                }
            }
        }
    }
    return zMccNewObjectSlow(klass, bytes, h, m)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewWeakRefObject(klass: UInt64, size: UInt32): UInt64 {
    let addr = zMccNewObject(klass, size)
    if (addr != 0u64) {
        zRegisterWeakRefObject(zRuntimeBoundHeap(), addr)
    }
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewPinnedObject(klass: UInt64, size: UInt32): UInt64 {
    if (klass == 0u64) {
        return 0u64
    }
    let minBytes = UInt64(OBJECT_HEADER_SIZE)
    let rawBytes = if (UInt64(size) < minBytes) { minBytes } else { UInt64(size) }
    let bytes = zAlign(rawBytes, 8u64)
    let h = zRuntimeEnsureHeap()
    if (h == 0u64) {
        return 0u64
    }
    let m = zRuntimeCurrentMutator(h)
    let addr = zAllocPinnedBytes(h, m, bytes)
    if (addr == 0u64) {
        return 0u64
    }
    zZero(addr, bytes)
    unsafe { initObjectHeaderRelease(UIntNative(addr), klass, false) }
    let _ = zBitSet(zLd(h + ZH_PAGE_INDEX), zOffsetOf(h, addr))
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewGenericObject(klass: UInt64, size: UInt32): UInt64 {
    return zMccNewObject(klass, size)
}

// =============================================================================
// Array Allocation (`MCC_NewArray`, `MCC_NewObjArray`, `MCC_NewArray{8,16,32,64}`,
//                   `MCC_NewArrayGeneric`)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zAllocArraySlow(arrayInfo: UInt64, nElems: Int64, bytes: UInt64, hIn: UInt64, mIn: UInt64): UInt64 {
    let h = if (hIn != 0u64) { hIn } else { zRuntimeEnsureHeap() }
    let m = if (mIn != 0u64) { mIn } else { zRuntimeCurrentMutator(h) }
    if (h == 0u64 || m == 0u64) {
        return 0u64
    }
    let addr = zAllocRaw(m, bytes, true)
    if (addr == 0u64) {
        return 0u64
    }
    if (bytes > Z_OBJECT_SIZE_LIMIT_SMALL) {
        zStRel(m + ZM_ALLOCATED, zLd(m + ZM_ALLOCATED) + bytes)
        zZero(addr + 16u64, bytes - 16u64)
    } else if (zLd(m + ZM_TLAB) == 0u64) {
        zStRel(m + ZM_ALLOCATED, zLd(m + ZM_ALLOCATED) + bytes)
    }
    zSt(addr + 8u64, UInt64(nElems))
    zStRel(addr, StateWord.encode(arrayInfo, false).rawBits)
    return addr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zAllocArrayWithWidth(arrayInfo: UInt64, nElems: Int64, elemBytes: UInt64): UInt64 {
    if (arrayInfo == 0u64 || nElems < 0) {
        return 0u64
    }
    let bytes = zCalcArrayBytes(nElems, elemBytes)
    if (bytes == 0u64) {
        return 0u64
    }
    let h = zRuntimeBoundHeap()
    var m = 0u64
    if (h != 0u64) {
        let tls = sysCarrierTls()
        if (tls != 0u64) {
            let cand = zLd(tls + TLD_OFFSET_MUTATOR)
            if (cand != 0u64 && zLd(cand + ZM_HEAP) == h) {
                m = cand
                let buf = zLd(cand + ZM_TLAB)
                if (buf != 0u64) {
                    let top = zLd(buf)
                    if (bytes <= zLd(buf + 8u64) - top) {
                        zSt(buf, top + bytes)
                        zSt(top + 8u64, UInt64(nElems))
                        zStRel(top, StateWord.encode(arrayInfo, false).rawBits)
                        return top
                    }
                }
            }
        }
    }
    return zAllocArraySlow(arrayInfo, nElems, bytes, h, m)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zArrayElemWidth(arrayInfo: UInt64): UInt64 {
    let comp = zLd(arrayInfo + UInt64(TI64_SUPER_OFFSET))
    if (comp != 0u64) {
        let compKind = zTypeKind(comp)
        if (isRefTypeKind(compKind)) {
            return 8u64
        }
        let compSize = zLd32(comp + UInt64(TI64_INSTANCE_SIZE_OFFSET))
        if (compSize != 0u64) {
            return compSize
        }
    }
    return zLd32(arrayInfo + UInt64(TI64_INSTANCE_SIZE_OFFSET))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewArray(arrayInfo: UInt64, nElems: Int64): UInt64 {
    if (arrayInfo == 0u64) {
        return 0u64
    }
    return zAllocArrayWithWidth(arrayInfo, nElems, zArrayElemWidth(arrayInfo))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewObjArray(arrayInfo: UInt64, nElems: Int64): UInt64 {
    return zAllocArrayWithWidth(arrayInfo, nElems, 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewArray8(arrayInfo: UInt64, nElems: Int64): UInt64 {
    return zAllocArrayWithWidth(arrayInfo, nElems, 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewArray16(arrayInfo: UInt64, nElems: Int64): UInt64 {
    return zAllocArrayWithWidth(arrayInfo, nElems, 2u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewArray32(arrayInfo: UInt64, nElems: Int64): UInt64 {
    return zAllocArrayWithWidth(arrayInfo, nElems, 4u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewArray64(arrayInfo: UInt64, nElems: Int64): UInt64 {
    return zAllocArrayWithWidth(arrayInfo, nElems, 8u64)
}

// Exact TypeKind dispatch matching `CompilerCalls.cpp:3044-3114`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewArrayGeneric(arrayInfo: UInt64, nElems: Int64): UInt64 {
    if (arrayInfo == 0u64 || zTypeKind(arrayInfo) != TYPE_KIND_RAWARRAY) {
        return 0u64
    }
    let comp = zLd(arrayInfo + UInt64(TI64_SUPER_OFFSET))
    if (comp == 0u64) {
        return zMccNewArray(arrayInfo, nElems)
    }
    let kind = zTypeKind(comp)
    if (kind == TYPE_KIND_CLASS || kind == TYPE_KIND_EXPORTED_REF || kind == TYPE_KIND_FOREIGN_PROXY ||
        kind == TYPE_KIND_FINALREF_CLASS || kind == TYPE_KIND_WEAKREF_CLASS || kind == TYPE_KIND_INTERFACE ||
        kind == TYPE_KIND_TEMP_ENUM || kind == TYPE_KIND_RAWARRAY || kind == TYPE_KIND_FUNC) {
        return zMccNewObjArray(arrayInfo, nElems)
    }
    if (kind == TYPE_KIND_BOOL || kind == TYPE_KIND_UINT8 || kind == TYPE_KIND_INT8) {
        return zMccNewArray8(arrayInfo, nElems)
    }
    if (kind == TYPE_KIND_UINT16 || kind == TYPE_KIND_INT16 || kind == TYPE_KIND_FLOAT16) {
        return zMccNewArray16(arrayInfo, nElems)
    }
    if (kind == TYPE_KIND_UINT32 || kind == TYPE_KIND_INT32 || kind == TYPE_KIND_RUNE || kind == TYPE_KIND_FLOAT32) {
        return zMccNewArray32(arrayInfo, nElems)
    }
    if (kind == TYPE_KIND_INT_NATIVE || kind == TYPE_KIND_UINT_NATIVE || kind == TYPE_KIND_UINT64 ||
        kind == TYPE_KIND_INT64 || kind == TYPE_KIND_FLOAT64 || kind == TYPE_KIND_CSTRING ||
        kind == TYPE_KIND_CPOINTER || kind == TYPE_KIND_CFUNC) {
        return zMccNewArray64(arrayInfo, nElems)
    }
    if (kind == TYPE_KIND_UNIT || kind == TYPE_KIND_NOTHING || kind == TYPE_KIND_VARRAY ||
        kind == TYPE_KIND_TUPLE || kind == TYPE_KIND_STRUCT || kind == TYPE_KIND_ENUM) {
        return zMccNewArray(arrayInfo, nElems)
    }
    return 0u64
}

// =============================================================================
// Enum & Tuple Object Creation & Field Initialization (`MCC_NewAndInitEnumTupleObject`)
// Matches `CompilerCalls.cpp:1975-2013`:
//   `args` points to a `CJArray { rawPtr: MArray* @+0, start: Int64 @+8, len: Int64 @+16 }`
//   holding boxed `Any` field values for each field of `ti`.
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccNewAndInitEnumTupleObject(ti: UInt64, args: UInt64): UInt64 {
    if (ti == 0u64 || args == 0u64) {
        return 0u64
    }
    let kind = zTypeKind(ti)
    if (kind != TYPE_KIND_ENUM && kind != TYPE_KIND_TEMP_ENUM && kind != TYPE_KIND_TUPLE) {
        return 0u64
    }
    // Validate the view before allocation or slot arithmetic. The raw
    // reference itself can be colored when the view is heap-resident.
    let rawArr = zMccReadRefField(args, args)
    let start = zLd(args + 8u64)
    let len = zLd(args + 16u64)
    if (rawArr == 0u64) { return 0u64 }
    let count = zLd(rawArr + 8u64)
    if (start > count || len > count - start) { return 0u64 }
    let instSize = zLd32(ti + UInt64(TI64_INSTANCE_SIZE_OFFSET))
    let totalSize = zAlign(instSize + UInt64(OBJECT_HEADER_SIZE), 8u64)
    if (totalSize > 0xFFFF_FFFFu64) { return 0u64 }
    let obj = zMccNewObject(ti, UInt32(totalSize))
    if (obj == 0u64 || len == 0u64) { return obj }
    let fieldNum = zLd(ti + UInt64(TI64_FIELD_NUM_OFFSET)) & 0xFFFFu64
    let fieldOffsets = zLd(ti + UInt64(TI64_FIELD_OFFSETS_OFFSET))
    let fieldTypes = zLd(ti + UInt64(TI64_FIELDS_OFFSET))
    if (fieldOffsets == 0u64 || fieldTypes == 0u64) {
        return obj
    }
    let limit = if (fieldNum < len) { fieldNum } else { len }
    var i: UInt64 = 0u64
    while (i < limit) {
        let argSlot = rawArr + UInt64(ARRAY_HEADER_SIZE) + (start + i) * 8u64
        let argObj = zMccReadRefField(rawArr, argSlot)
        let fOff = zLd32(fieldOffsets + i * 4u64)
        let fTi = zLd(fieldTypes + i * 8u64)
        let dstField = obj + UInt64(OBJECT_HEADER_SIZE) + fOff
        if (fTi != 0u64 && isRefTypeKind(zTypeKind(fTi))) {
            let _ = zMccWriteRefFieldStrong(argObj, obj, dstField)
        } else if (argObj != 0u64 && fTi != 0u64) {
            let fSize = zLd32(fTi + UInt64(TI64_INSTANCE_SIZE_OFFSET))
            if (fSize > 0u64) {
                if (zTypeHasRefs(fTi)) {
                    let _ = zMccWriteGeneric(obj, dstField, argObj, fSize)
                } else {
                    rawMemCopy(dstField, argObj + UInt64(OBJECT_HEADER_SIZE), fSize)
                }
            }
        }
        i = i + 1u64
    }
    return obj
}

// A page can have several outstanding native array borrows. Bit zero is
// reserved for permanently pinned allocations on the same page.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimePinArray(array: UInt64, enter: Bool): Unit {
    let heap = zRuntimeBoundHeap()
    if (heap == 0u64) { return }
    let page = zPageOf(heap, array)
    if (page == 0u64) { return }
    if (enter) {
        zAdd(page + ZP_PINNED, 2u64)
    } else if (zLdAcq(page + ZP_PINNED) >= 2u64) {
        // Each outstanding borrow owns two units until its matching
        // release. Concurrent releases preserve the permanent low bit.
        zSub(page + ZP_PINNED, 2u64)
    }
}
