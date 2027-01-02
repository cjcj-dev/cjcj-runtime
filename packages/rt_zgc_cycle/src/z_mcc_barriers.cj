// rt_zgc_cycle - Pure-Cangjie ZGC Read/Write/Struct/Generic/ArrayCopy/Atomic Barriers
// and Preloaded Load / Store Slow-Path Barriers.
//
// HotSpot ZGC & Cangjie Runtime anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zBarrier.inline.hpp:319-727
//   - reference/jdk/src/hotspot/share/gc/z/zBarrierSetRuntime.cpp:29-60
//   - runtime/src/CompilerCalls.cpp:76-95, 265-720, 2219-2315, 2518-2990, 3116-3195
//   - runtime/src/Heap/z/zBarrier.cpp:62-90
//   - runtime/src/Heap/z/zBarrierSet.cpp:140-160
//
// ABI rule: every pure-Cangjie entry bound to a C `void` symbol returns `UInt64`
// (0u64) so there is no hidden Unit sret pointer shifting C arguments.

package rt_zgc_cycle

import rt_mem.{
    atomicLoadU64, atomicStoreU64, atomicExchangeU64, atomicCasValU64,
    rawMemCopy, atomicFenceSeqCst, MEMORY_ORDER_RELAXED, MEMORY_ORDER_ACQUIRE,
    MEMORY_ORDER_RELEASE, MEMORY_ORDER_SEQ_CST
}
import rt_obj.{
    GCTibSlotStream, GCTIB_INLINE_SIGN_BIT, isRefTypeKind,
    OBJECT_HEADER_SIZE,
    TI64_INSTANCE_SIZE_OFFSET, TI64_GCTIB_OFFSET, TI64_SUPER_OFFSET,
    TYPE_KIND_WEAKREF_CLASS,
    TYPE_KIND_VARRAY, TYPE_KIND_TUPLE, TYPE_KIND_STRUCT, TYPE_KIND_ENUM
}
import rt_zgc.{
    ZPointer, ZAddress, zU64ToU64Ptr,
    zBarrierSelfHealLoadGood, zBarrierSelfHealMarkGood, Z_POINTER_FIXED_ADDRESS_SHIFT,
    zGlobalsIsHeapAddress, g_cjHeapRangeCount, g_cjHeapRangeStart, g_cjHeapRangeEnd, ZHeapRangeTable100
}

@Intrinsic
func ptrAtomicLoad<T>(ptr: CPointer<T>, order: Int32): T where T <: CType
@Intrinsic
func ptrAtomicStore<T>(ptr: CPointer<T>, val: T, order: Int32): Unit where T <: CType

const Z_BAR_ACQUIRE: Int32 = 2i32
const Z_BAR_RELEASE: Int32 = 3i32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zBarAcqLoad(addr: UInt64): UInt64 {
    return unsafe { ptrAtomicLoad<UInt64>(zU64ToU64Ptr(addr), Z_BAR_ACQUIRE) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zBarRelStore(addr: UInt64, val: UInt64): Unit {
    unsafe { ptrAtomicStore<UInt64>(zU64ToU64Ptr(addr), val, Z_BAR_RELEASE) }
}

// =============================================================================
// Target-Exact Global Struct Classification (`CompilerCalls.cpp:108-120`)
// =============================================================================

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zIsGlobalStruct(_: UInt64, field: UInt64): Bool {
    return (field & 0x8000_0000_0000_0000u64) != 0u64
}

@When[arch != "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zIsGlobalStruct(basePtr: UInt64, _: UInt64): Bool {
    return (basePtr & 1u64) != 0u64
}

@When[arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zStripGlobalTag(field: UInt64): UInt64 {
    return field & 0x7FFF_FFFF_FFFF_FFFFu64
}

@When[arch != "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zStripGlobalTag(field: UInt64): UInt64 {
    return field
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zNormalizeOrder(order: Int32): Int32 {
    if (order == 0i32) {
        return MEMORY_ORDER_RELAXED
    }
    if (order == 1i32 || order == 2i32) {
        return MEMORY_ORDER_ACQUIRE
    }
    if (order == 3i32) {
        return MEMORY_ORDER_RELEASE
    }
    return MEMORY_ORDER_SEQ_CST
}

// =============================================================================
// 1. Preloaded Load Barriers & Store-Only Slow-Path Barriers
//    (`CJ_MCC_LoadBarrierOn{Oop,WeakOop}FieldPreloaded`,
//     `CJ_MCC_StoreBarrierOnHeapField{,NoKeepAlive}`)
// =============================================================================

// ZGC zBarrierSetRuntime.cpp:29-39: consumes preloaded colored `o`, remaps/relocates
// if load-bad, self-heals `*p` via CAS, returns uncolored load-good object address.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccLoadBarrierOnOopFieldPreloaded(o: UInt64, p: UInt64): UInt64 {
    if (o == 0u64) {
        return 0u64
    }
    let obs = ZPointer.make(o)
    let h = zRuntimeBoundHeap()
    if (h == 0u64 || (o & zLd(h + ZH_LOAD_BAD)) == 0u64) {
        return if (obs.isNullAny()) { 0u64 } else { o >> 16u64 }
    }
    let cfg = zColor(h)
    if (obs.isNullAny()) {
        if (p != 0u64 && (o & cfg.loadBadMask) != 0u64) {
            let _ = zBarrierSelfHealLoadGood(zU64ToU64Ptr(p), obs, cfg.colorNull(), true, cfg)
        }
        return 0u64
    }
    let addr = zMakeLoadGood(h, o, cfg)
    if (p != 0u64 && (o & cfg.loadBadMask) != 0u64) {
        let heal = if (addr == 0u64) { cfg.colorNull() } else { cfg.loadGood(ZAddress.make(addr), obs) }
        let _ = zBarrierSelfHealLoadGood(zU64ToU64Ptr(p), obs, heal, addr == 0u64, cfg)
    }
    return addr
}

// Weak-reference preloaded load barrier (zBarrier.inline.hpp:518-568):
// Resolves referent; if active marking is running and referent is still live, keeps it
// alive (strong mark) and heals `*p` to mark-good via `zBarrierSelfHealMarkGood`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccLoadBarrierOnWeakOopFieldPreloaded(o: UInt64, p: UInt64): UInt64 {
    if (o == 0u64) {
        return 0u64
    }
    let obs = ZPointer.make(o)
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return if (obs.isNullAny()) { 0u64 } else { o >> 16u64 }
    }
    let cfg = zColor(h)
    if (obs.isNullAny()) {
        if (p != 0u64 && (o & cfg.markBadMask) != 0u64) {
            let _ = zBarrierSelfHealMarkGood(zU64ToU64Ptr(p), obs, cfg.colorNull(), true, cfg)
        }
        return 0u64
    }
    let addr = zMakeLoadGood(h, o, cfg)
    if (addr == 0u64) {
        if (p != 0u64) {
            let _ = zBarrierSelfHealMarkGood(zU64ToU64Ptr(p), obs, cfg.colorNull(), true, cfg)
        }
        return 0u64
    }
    let marking = zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK || zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK
    if (marking) {
        let m = zRuntimeCurrentMutator(h)
        if (m != 0u64) {
            zMarkObject(h, addr, m + ZM_TLS)
        } else {
            zMarkObjectGlobal(h, addr)
        }
    }
    if (p != 0u64 && (o & cfg.markBadMask) != 0u64) {
        let heal = cfg.markGood(ZAddress.make(addr), obs)
        let _ = zBarrierSelfHealMarkGood(zU64ToU64Ptr(p), obs, heal, false, cfg)
    }
    return addr
}

// CJ_MCC_StoreBarrierOnHeapField(volatile zpointer* slot) -> void (returns 0u64)
// Keep-alive store barrier without healing: buffers {slot, prev} or flushes & remembers.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccStoreBarrierOnHeapField(slot: UInt64): UInt64 {
    if (slot == 0u64) {
        return 0u64
    }
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    zPreStore(h, 0u64, slot)
    return 0u64
}

// CJ_MCC_StoreBarrierOnHeapFieldNoKeepAlive(volatile zpointer* slot) -> void (returns 0u64)
// ZGC zBarrier.cpp:74-78: remembers old-gen field without SATB keep-alive marking.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccStoreBarrierOnHeapFieldNoKeepAlive(slot: UInt64): UInt64 {
    if (slot == 0u64) {
        return 0u64
    }
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    zRemember(h, slot)
    return 0u64
}

// =============================================================================
// 2. Reference Read & Write Barriers
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLoadNativeSlot(h: UInt64, slot: UInt64): UInt64 {
    if (slot == 0u64) {
        return 0u64
    }
    let raw = zLdAcq(slot)
    if (raw == 0u64) {
        return 0u64
    }
    if (h == 0u64) {
        return raw
    }
    // If slot already holds a plain uncolored heap/local address (e.g., before coloring),
    // return directly; otherwise resolve colored ZPointer via ZGC load barrier.
    if (zGlobalsIsHeapAddress(raw)) {
        return raw
    }
    return zResolveLoad(h, slot, raw)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zStoreNativeSlot(h: UInt64, slot: UInt64, ref: UInt64): Unit {
    if (slot == 0u64) {
        return
    }
    if (h == 0u64) {
        zStRel(slot, ref)
        return
    }
    let marking = zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK || zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK
    if (marking) {
        let prev = zLoadNativeSlot(h, slot)
        if (prev != 0u64 && zGlobalsIsHeapAddress(prev)) {
            let m = zRuntimeCurrentMutator(h)
            if (m != 0u64) {
                zMarkObject(h, prev, m + ZM_TLS)
            } else {
                zMarkObjectGlobal(h, prev)
            }
        }
    }
    if (ref == 0u64) {
        zStRel(slot, zLd(h + ZH_COLOR_NULL))
    } else if (zGlobalsIsHeapAddress(ref)) {
        zStaticRootRegister(slot)
        zStoreColored(h, slot, ref)
    } else {
        zStRel(slot, ref)
    }
}

// CJ_MCC_ReadRefField(const ObjectPtr obj, RefField<false>* field) -> ObjectPtr
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReadRefField(obj: UInt64, field: UInt64): UInt64 {
    let h = zRuntimeBoundHeap()
    // The live heap is published first, even when the bootstrap arena is
    // registered too. The aggregate bounds can contain non-heap gaps.
    let starts = unsafe { CPointer<UInt64>(CPointer<ZHeapRangeTable100>(inout g_cjHeapRangeStart)) }
    let ends = unsafe { CPointer<UInt64>(CPointer<ZHeapRangeTable100>(inout g_cjHeapRangeEnd)) }
    if (field != 0u64 && h != 0u64 && g_cjHeapRangeCount != 0u64 &&
        field >= unsafe { starts.read() } && field < unsafe { ends.read() }) {
        let raw = zLdAcq(field)
        if ((raw & zLd(h + ZH_LOAD_BAD)) == 0u64) { return raw >> 16u64 }
        // Resolve and heal the observed value, never a second load.
        return zMccReadRefFieldSlow(obj, field, h, raw)
    }
    return zMccReadRefFieldSlow(obj, field, h, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zMccReadRefFieldSlow(obj: UInt64, field: UInt64, h: UInt64, bad: UInt64): UInt64 {
    if (bad != 0u64) {
        if (bad >> 16u64 == 0u64) { return 0u64 }
        return zLoadBarrierSlow(h, field, bad)
    }
    if (field == 0u64) { return 0u64 }
    if (zGlobalsIsHeapAddress(field)) {
        return if (h != 0u64) { zLoadBarrier(h, field) } else { zLdAcq(field) }
    }
    if (zIsGlobalStruct(obj, field)) {
        return zLoadNativeSlot(h, zStripGlobalTag(field))
    }
    return zLdAcq(field)
}

// CJ_MCC_ReadWeakRef(const ObjectPtr obj, RefField<false>* field) -> ObjectPtr
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReadWeakRef(_: UInt64, field: UInt64): UInt64 {
    if (field == 0u64) {
        return 0u64
    }
    let raw = zLdAcq(field)
    return zMccLoadBarrierOnWeakOopFieldPreloaded(raw, field)
}

// CJ_MCC_ReadStaticRef(NativeSlot* field) -> ObjectPtr
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReadStaticRef(field: UInt64): UInt64 {
    return zLoadNativeSlot(zRuntimeBoundHeap(), field)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zWriteHeapSlot(h: UInt64, field: UInt64, ref: UInt64): Unit {
    if (h == 0u64) {
        zStRel(field, ref)
        return
    }
    zPreStore(h, 0u64, field)
    zStoreColored(h, field, ref)
}

// MCC_WriteRefField_Strong(ref, obj, field) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccWriteRefFieldStrong(ref: UInt64, obj: UInt64, field: UInt64): UInt64 {
    if (field == 0u64) {
        return 0u64
    }
    let h = zRuntimeBoundHeap()
    if (zGlobalsIsHeapAddress(field)) {
        zWriteHeapSlot(h, field, ref)
        return 0u64
    }
    if (zIsGlobalStruct(obj, field)) {
        zStoreNativeSlot(h, zStripGlobalTag(field), ref)
        return 0u64
    }
    zStRel(field, ref)
    return 0u64
}

// MCC_WriteRefField_Weak(ref, obj, field) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccWriteRefFieldWeak(ref: UInt64, obj: UInt64, field: UInt64): UInt64 {
    if (field == 0u64) {
        return 0u64
    }
    let h = zRuntimeBoundHeap()
    if (zGlobalsIsHeapAddress(field)) {
        // Weak field write: no SATB keep-alive on previous referent, only remember old slot.
        if (h != 0u64) {
            zRemember(h, field)
            zStoreColored(h, field, ref)
        } else {
            zStRel(field, ref)
        }
        return 0u64
    }
    return zMccWriteRefFieldStrong(ref, obj, field)
}

// MCC_WriteRefField(ref, obj, field) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccWriteRefField(ref: UInt64, obj: UInt64, field: UInt64): UInt64 {
    if (field == 0u64) {
        return 0u64
    }
    if (obj != 0u64 && field == obj + UInt64(OBJECT_HEADER_SIZE) && zGlobalsIsHeapAddress(obj)) {
        let ti = zTypeInfoOf(obj)
        if (ti != 0u64 && zTypeKind(ti) == TYPE_KIND_WEAKREF_CLASS) {
            return zMccWriteRefFieldWeak(ref, obj, field)
        }
    }
    return zMccWriteRefFieldStrong(ref, obj, field)
}

// MCC_WriteStaticRef(ref, field) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccWriteStaticRef(ref: UInt64, field: UInt64): UInt64 {
    zStoreNativeSlot(zRuntimeBoundHeap(), field, ref)
    return 0u64
}

// =============================================================================
// 3. Struct & Generic Payload Value-Copy Barriers
// =============================================================================

// Kind encoding for value-copy endpoints:
//   0 = uncolored (stack/native plain)
//   1 = heap (ZGC colored slots)
//   2 = static/global (NativeSlot colored)
const ZVK_PLAIN: UInt64 = 0u64
const ZVK_HEAP: UInt64 = 1u64
const ZVK_NATIVE: UInt64 = 2u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zReadSlotByKind(h: UInt64, slot: UInt64, kind: UInt64): UInt64 {
    if (kind == ZVK_HEAP) {
        return if (h != 0u64) { zLoadBarrier(h, slot) } else { zLdAcq(slot) }
    }
    if (kind == ZVK_NATIVE) {
        return zLoadNativeSlot(h, slot)
    }
    return zLdAcq(slot)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zWriteSlotByKind(h: UInt64, slot: UInt64, val: UInt64, kind: UInt64): Unit {
    if (kind == ZVK_HEAP) {
        zWriteHeapSlot(h, slot, val)
        return
    }
    if (kind == ZVK_NATIVE) {
        zStoreNativeSlot(h, slot, val)
        return
    }
    zStRel(slot, val)
}

// A zero descriptor and an empty inline bitmap both denote plain bytes.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zNoRefSlots(gctib: UInt64): Bool {
    return (gctib & !GCTIB_INLINE_SIGN_BIT) == 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zValueGctib(ti: UInt64): UInt64 {
    if (ti == 0u64 || !zTypeHasRefs(ti)) { return 0u64 }
    return zLd(ti + UInt64(TI64_GCTIB_OFFSET))
}

// Load both halves before storing so even an overlapping 16-byte move
// needs no direction check. rawMemCopy unrolls the remaining aligned
// 24/32/40/48/56/64-byte cases. Never issue a typed load on packed data.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zCopySmallFast(dst: UInt64, src: UInt64, len: UInt64): Unit {
    if (((dst | src) & 7u64) == 0u64) {
        if (len == 8u64) {
            zSt(dst, zLd(src))
            return
        }
        if (len == 16u64) {
            let first = zLd(src)
            let last = zLd(src + 8u64)
            zSt(dst, first)
            zSt(dst + 8u64, last)
            return
        }
    }
    if (len == 4u64 && ((dst | src) & 3u64) == 0u64) {
        zSt32(dst, zLd32(src))
    } else if (len == 1u64) {
        zSt8(dst, zLd8(src))
    } else if (dst - src >= len && src - dst >= len) {
        rawMemCopy(dst, src, len)
    } else {
        zRawMemMove(dst, src, len)
    }
}

// Forward-only, including left shifts. Gaps between slots are whole
// words. The last gap may end in a partial word or a long byte tail.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zCopyForwardGap(dst: UInt64, src: UInt64, len: UInt64): Unit {
    if (len > 64u64 || ((dst | src | len) & 7u64) != 0u64) {
        zRawMemMove(dst, src, len)
        return
    }
    var off = 0u64
    while (off < len) {
        zSt(dst + off, zLd(src + off))
        off += 8u64
    }
}

// Only a non-null store-good word can be forwarded unchanged. A zero
// address (including a colored null) needs BOTH remembered bits.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zCopyColor(h: UInt64, slot: UInt64, raw: UInt64, loadBad: UInt64, storeBad: UInt64,
    storeGood: UInt64, colorNull: UInt64): UInt64 {
    if ((raw >> Z_POINTER_FIXED_ADDRESS_SHIFT) == 0u64) { return colorNull }
    if ((raw & storeBad) == 0u64) { return raw }
    let addr = if ((raw & loadBad) == 0u64) {
        raw >> Z_POINTER_FIXED_ADDRESS_SHIFT
    } else {
        zLoadBarrierSlow(h, slot, raw)
    }
    return if (addr == 0u64) { colorNull } else { (addr << Z_POINTER_FIXED_ADDRESS_SHIFT) | storeGood }
}

// Only commit a reference if both barriers can complete without a slow
// call. The caller checked the entire payload against the bound heap.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zTryCopyRef(h: UInt64, dst: UInt64, src: UInt64, off: UInt64, pos: UInt64,
    dstKind: UInt64, srcKind: UInt64): Bool {
    let raw = zLdAcq(src + pos)
    var value = raw
    if (dstKind == ZVK_HEAP) {
        let prev = zLdAcq(dst + pos)
        if (prev == 0u64) {
            // Index the slot itself when the payload straddles granules.
            let index = (off + pos) >> (zGranuleShift(h) & 63u64)
            if (!zIsYoungPage(zLdAcq(zLd(h + ZH_PAGE_TABLE) + (index << 3u64)))) { return false }
        } else if ((prev & zLd(h + ZH_STORE_BAD)) != 0u64) {
            return false
        }
        if (srcKind == ZVK_PLAIN) {
            value = if (raw == 0u64) { zLd(h + ZH_COLOR_NULL) } else {
                (raw << Z_POINTER_FIXED_ADDRESS_SHIFT) | zLd(h + ZH_STORE_GOOD)
            }
        } else if ((raw >> Z_POINTER_FIXED_ADDRESS_SHIFT) == 0u64) {
            value = zLd(h + ZH_COLOR_NULL)
        } else if ((raw & zLd(h + ZH_STORE_BAD)) != 0u64) {
            return false
        }
    } else {
        if ((raw & zLd(h + ZH_LOAD_BAD)) != 0u64) { return false }
        value = raw >> Z_POINTER_FIXED_ADDRESS_SHIFT
    }
    if (pos != 0u64) { zSt(dst, zLd(src)) }
    zStRel(dst + pos, value)
    return true
}

// All callers have checked for a non-empty payload. Only accept aligned
// forward copies entirely inside the bound heap for colored endpoints.
// Other ranges, global fields and local objects use the general path.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zTryCopyFixed(dst: UInt64, src: UInt64, len: UInt64, gctib: UInt64,
    dstKind: UInt64, srcKind: UInt64): Bool {
    if (len == 0u64 || len > 24u64 || ((dst | src | len) & 7u64) != 0u64 || dst - src < len) { return false }
    let h = zRuntimeBoundHeap()
    if (h == 0u64) { return false }
    let base = zLd(h + ZH_HEAP_BASE)
    let limit = zLd(h + ZH_VIRTUAL_SIZE) - len
    let off = dst - base
    if ((dstKind == ZVK_HEAP && off > limit) || (srcKind == ZVK_HEAP && src - base > limit)) { return false }
    if (gctib == (GCTIB_INLINE_SIGN_BIT | 2u64) && len >= 16u64) {
        if (!zTryCopyRef(h, dst, src, off, 8u64, dstKind, srcKind)) { return false }
    } else if (gctib == (GCTIB_INLINE_SIGN_BIT | 1u64)) {
        if (!zTryCopyRef(h, dst, src, off, 0u64, dstKind, srcKind)) { return false }
        if (len >= 16u64) { zSt(dst + 8u64, zLd(src + 8u64)) }
    } else if (gctib == (GCTIB_INLINE_SIGN_BIT | 3u64) && len == 16u64) {
        zCopyFixedPair(h, dst, src, dstKind, srcKind)
    } else {
        return false
    }
    if (len == 24u64) { zSt(dst + 16u64, zLd(src + 16u64)) }
    return true
}

// Keep the dominant {word, ref, word} layout at constant offsets. Both
// endpoints must be in the bound heap. Other ranges, global fields and
// local objects retain the general classification path.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zTryCopyHeapSmall(dst: UInt64, src: UInt64, len: UInt64, gctib: UInt64): Bool {
    if (len != 24u64 || gctib != (GCTIB_INLINE_SIGN_BIT | 2u64)) {
        return zTryCopyFixed(dst, src, len, gctib, ZVK_HEAP, ZVK_HEAP)
    }
    if (((dst | src) & 7u64) != 0u64 || dst - src < 24u64) { return false }
    let h = zRuntimeBoundHeap()
    if (h == 0u64) { return false }
    let base = zLd(h + ZH_HEAP_BASE)
    let limit = zLd(h + ZH_VIRTUAL_SIZE) - 24u64
    let off = dst - base
    if (off > limit || src - base > limit) { return false }
    if (!zTryCopyRef(h, dst, src, off, 8u64, ZVK_HEAP, ZVK_HEAP)) { return false }
    zSt(dst + 16u64, zLd(src + 16u64))
    return true
}

// Both references must complete even when the second needs a slow barrier.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCopyFixedPair(h: UInt64, dst: UInt64, src: UInt64, dstKind: UInt64, srcKind: UInt64): Unit {
    if (dstKind == ZVK_PLAIN) {
        zStRel(dst, zLoadBarrier(h, src))
        zStRel(dst + 8u64, zLoadBarrier(h, src + 8u64))
    } else if (srcKind == ZVK_PLAIN) {
        zWriteHeapSlot(h, dst, zLdAcq(src))
        zWriteHeapSlot(h, dst + 8u64, zLdAcq(src + 8u64))
    } else {
        let loadBad = zLd(h + ZH_LOAD_BAD)
        let storeBad = zLd(h + ZH_STORE_BAD)
        let storeGood = zLd(h + ZH_STORE_GOOD)
        let colorNull = zLd(h + ZH_COLOR_NULL)
        let first = zCopyColor(h, src, zLdAcq(src), loadBad, storeBad, storeGood, colorNull)
        zPreStore(h, 0u64, dst)
        zStRel(dst, first)
        let last = zCopyColor(h, src + 8u64, zLdAcq(src + 8u64), loadBad, storeBad, storeGood, colorNull)
        zPreStore(h, 0u64, dst + 8u64)
        zStRel(dst + 8u64, last)
    }
}

// Never copy over the previous reference before SATB / remembered-set
// processing. Masks and generation are stable until the next safepoint.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zCopyHeapInline(h: UInt64, dst: UInt64, src: UInt64, len: UInt64, mask: UInt64, srcHeap: Bool): Unit {
    let loadBad = zLd(h + ZH_LOAD_BAD)
    let storeBad = zLd(h + ZH_STORE_BAD)
    let storeGood = zLd(h + ZH_STORE_GOOD)
    let colorNull = zLd(h + ZH_COLOR_NULL)
    let onePage = ((dst ^ (dst + len - 1u64)) & !(zGranuleSize(h) - 1u64)) == 0u64
    var checkedPage = false
    var dstIsYoung = false
    var bits = mask
    var cursor = 0u64
    while (bits != 0u64) {
        let off = zxCtz(bits) << 3u64
        if (off > cursor) { zCopyForwardGap(dst + cursor, src + cursor, off - cursor) }
        let raw = zLdAcq(src + off)
        let colored = if (srcHeap) {
            zCopyColor(h, src + off, raw, loadBad, storeBad, storeGood, colorNull)
        } else if (raw == 0u64) {
            colorNull
        } else {
            (raw << Z_POINTER_FIXED_ADDRESS_SHIFT) | storeGood
        }
        let slot = dst + off
        let prev = zLdAcq(slot)
        if (prev == 0u64) {
            if (!checkedPage) {
                dstIsYoung = zIsYoungPage(zPageOf(h, slot))
                checkedPage = onePage
            }
            if (!dstIsYoung) { zPreStoreSlow(h, 0u64, slot, prev) }
        } else if ((prev & storeBad) != 0u64) {
            zPreStoreSlow(h, 0u64, slot, prev)
        }
        zStRel(slot, colored)
        cursor = off + 8u64
        bits = bits & (bits - 1u64)
    }
    if (cursor < len) { zCopyForwardGap(dst + cursor, src + cursor, len - cursor) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zCopyToPlainInline(h: UInt64, dst: UInt64, src: UInt64, len: UInt64, mask: UInt64): Unit {
    let loadBad = zLd(h + ZH_LOAD_BAD)
    var bits = mask
    var cursor = 0u64
    while (bits != 0u64) {
        let off = zxCtz(bits) << 3u64
        if (off > cursor) { zCopyForwardGap(dst + cursor, src + cursor, off - cursor) }
        let raw = zLdAcq(src + off)
        let addr = raw >> Z_POINTER_FIXED_ADDRESS_SHIFT
        let value = if ((raw & loadBad) == 0u64 || addr == 0u64) { addr } else { zLoadBarrierSlow(h, src + off, raw) }
        zStRel(dst + off, value)
        cursor = off + 8u64
        bits = bits & (bits - 1u64)
    }
    if (cursor < len) { zCopyForwardGap(dst + cursor, src + cursor, len - cursor) }
}

// Avoid constructing the external bitmap stream for the common inline
// representation. Reference slots still require barriers on both endpoints.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCopyInline(h: UInt64, dst: UInt64, dstKind: UInt64, src: UInt64, srcKind: UInt64,
    len: UInt64, mask: UInt64): Unit {
    var bits = mask
    var cursor = 0u64
    while (bits != 0u64) {
        let off = zxCtz(bits) << 3u64
        if (off + 8u64 > len) { break }
        if (off > cursor) { zRawMemMove(dst + cursor, src + cursor, off - cursor) }
        let value = zReadSlotByKind(h, src + off, srcKind)
        zWriteSlotByKind(h, dst + off, value, dstKind)
        cursor = off + 8u64
        bits = bits & (bits - 1u64)
    }
    if (cursor < len) { zRawMemMove(dst + cursor, src + cursor, len - cursor) }
}

// A right shift must consume the high slots first. At most 63 bits,
// including any slots outside a partial copy, are examined once.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCopyInlineBackward(h: UInt64, dst: UInt64, dstKind: UInt64, src: UInt64, srcKind: UInt64,
    len: UInt64, mask: UInt64): Unit {
    var cursor = len
    var index = if (len < 504u64) { len >> 3u64 } else { 63u64 }
    while (index != 0u64) {
        index -= 1u64
        if ((mask & (1u64 << (index & 63u64))) == 0u64) { continue }
        let off = index << 3u64
        let end = off + 8u64
        if (end < cursor) { zRawMemMove(dst + end, src + end, cursor - end) }
        let value = zReadSlotByKind(h, src + off, srcKind)
        zWriteSlotByKind(h, dst + off, value, dstKind)
        cursor = off
    }
    if (cursor != 0u64) { zRawMemMove(dst, src, cursor) }
}

// All callers pass the start of the payload (bit zero). Only complete
// reference words may be visited, even for a truncated final word.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zCopyRefs(dst: UInt64, dstKind: UInt64, src: UInt64, srcKind: UInt64,
    len: UInt64, gctib: UInt64): Unit {
    if (dst == src || dst == 0u64 || src == 0u64) { return }
    if (dstKind == ZVK_PLAIN && srcKind == ZVK_PLAIN) {
        zCopySmallFast(dst, src, len)
        return
    }
    let h = zRuntimeBoundHeap()
    if ((gctib & GCTIB_INLINE_SIGN_BIT) == 0u64) {
        zCopySlotStream(h, dst, dstKind, src, srcKind, len, gctib)
        return
    }
    let endWords = len >> 3u64
    var bits = gctib & !GCTIB_INLINE_SIGN_BIT
    if (endWords < 63u64) { bits &= (1u64 << (endWords & 63u64)) - 1u64 }
    if (bits == 0u64) {
        zCopySmallFast(dst, src, len)
    } else if (dst > src && dst - src < len) {
        zCopyInlineBackward(h, dst, dstKind, src, srcKind, len, bits)
    } else if (h == 0u64 || dstKind == ZVK_NATIVE || srcKind == ZVK_NATIVE) {
        zCopyInline(h, dst, dstKind, src, srcKind, len, bits)
    } else if (dstKind == ZVK_PLAIN) {
        zCopyToPlainInline(h, dst, src, len, bits)
    } else {
        zCopyHeapInline(h, dst, src, len, bits, srcKind == ZVK_HEAP)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCopySlotStream(h: UInt64, dst: UInt64, dstKind: UInt64, src: UInt64, srcKind: UInt64,
    copyLen: UInt64, gctib: UInt64): Unit {
    let dstEnd = dst + copyLen
    if (dst > src && dst - src < copyLen) {
        // Overlapping right shift: iterate ref slots in reverse order.
        var totalSlots: UInt64 = 0u64
        var sCount = unsafe { GCTibSlotStream.fromNativeGCTib(gctib, UIntNative(dst)) }
        var p = UInt64(unsafe { sCount.nextSlotAddr() })
        while (p != 0u64) {
            if (p >= dst && p + 8u64 <= dstEnd) {
                totalSlots = totalSlots + 1u64
            }
            p = UInt64(unsafe { sCount.nextSlotAddr() })
        }
        var cursor = copyLen
        var rem = totalSlots
        while (rem > 0u64) {
            var sPick = unsafe { GCTibSlotStream.fromNativeGCTib(gctib, UIntNative(dst)) }
            var idx: UInt64 = 0u64
            var off: UInt64 = 0u64
            var q = UInt64(unsafe { sPick.nextSlotAddr() })
            while (q != 0u64) {
                if (q >= dst && q + 8u64 <= dstEnd) {
                    idx = idx + 1u64
                    if (idx == rem) {
                        off = q - dst
                        break
                    }
                }
                q = UInt64(unsafe { sPick.nextSlotAddr() })
            }
            if (off + 8u64 < cursor) {
                zRawMemMove(dst + off + 8u64, src + off + 8u64, cursor - (off + 8u64))
            }
            let v = zReadSlotByKind(h, src + off, srcKind)
            zWriteSlotByKind(h, dst + off, v, dstKind)
            cursor = off
            rem = rem - 1u64
        }
        if (cursor > 0u64) {
            zRawMemMove(dst, src, cursor)
        }
        return
    }
    var cursor: UInt64 = 0u64
    var stream = unsafe { GCTibSlotStream.fromNativeGCTib(gctib, UIntNative(dst)) }
    var slot = UInt64(unsafe { stream.nextSlotAddr() })
    while (slot != 0u64) {
        if (slot >= dst && slot + 8u64 <= dstEnd) {
            let off = slot - dst
            if (off > cursor) {
                zRawMemMove(dst + cursor, src + cursor, off - cursor)
            }
            let v = zReadSlotByKind(h, src + off, srcKind)
            zWriteSlotByKind(h, dst + off, v, dstKind)
            cursor = off + 8u64
        }
        slot = UInt64(unsafe { stream.nextSlotAddr() })
    }
    if (cursor < copyLen) {
        zRawMemMove(dst + cursor, src + cursor, copyLen - cursor)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zClassifyFieldKind(owner: UInt64, addr: UInt64): UInt64 {
    if (zGlobalsIsHeapAddress(addr)) {
        return ZVK_HEAP
    }
    if (zIsGlobalStruct(owner, addr)) {
        return ZVK_NATIVE
    }
    return ZVK_PLAIN
}

// CJ_MCC_ReadStructField(dstPtr, obj, srcField, size, gctib) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReadStructField(dstPtr: UInt64, obj: UInt64, srcField: UInt64, size: UInt64, gctib: UInt64): UInt64 {
    if (size == 0u64 || dstPtr == 0u64 || srcField == 0u64) {
        return 0u64
    }
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(dstPtr, zStripGlobalTag(srcField), size)
        return 0u64
    }
    if (zTryCopyFixed(dstPtr, srcField, size, gctib, ZVK_PLAIN, ZVK_HEAP)) { return 0u64 }
    let srcKind = zClassifyFieldKind(obj, srcField)
    let cleanSrc = if (srcKind == ZVK_NATIVE) { zStripGlobalTag(srcField) } else { srcField }
    zCopyRefs(dstPtr, ZVK_PLAIN, cleanSrc, srcKind, size, gctib)
    return 0u64
}

// CJ_MCC_ReadStaticStruct(dstPtr, dstSize, srcPtr, srcSize, gctib) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReadStaticStruct(dstPtr: UInt64, dstSize: UInt64, srcPtr: UInt64, srcSize: UInt64, gctib: UInt64): UInt64 {
    let len = if (srcSize < dstSize) { srcSize } else { dstSize }
    if (len == 0u64 || dstPtr == 0u64 || srcPtr == 0u64) {
        return 0u64
    }
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(dstPtr, srcPtr, len)
        return 0u64
    }
    zCopyRefs(dstPtr, ZVK_PLAIN, srcPtr, ZVK_NATIVE, len, gctib)
    return 0u64
}

// MCC_WriteStructField(obj, dst, dstLen, src, srcLen, gctib) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccWriteStructField(obj: UInt64, dst: UInt64, dstLen: UInt64, src: UInt64,
    srcLen: UInt64, gctib: UInt64): UInt64 {
    if (srcLen == 0u64 || srcLen > dstLen || dst == 0u64 || src == 0u64) {
        return 0u64
    }
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(zStripGlobalTag(dst), src, srcLen)
        return 0u64
    }
    let dstKind = zClassifyFieldKind(obj, dst)
    let cleanDst = if (dstKind == ZVK_NATIVE) { zStripGlobalTag(dst) } else { dst }
    let srcKind = if (zGlobalsIsHeapAddress(src)) { ZVK_HEAP } else { ZVK_PLAIN }
    if (dstKind == ZVK_HEAP && zTryCopyFixed(dst, src, srcLen, gctib, ZVK_HEAP, srcKind)) {
        return 0u64
    }
    zCopyRefs(cleanDst, dstKind, src, srcKind, srcLen, gctib)
    return 0u64
}

// MCC_WriteStaticStruct(dst, dstLen, src, srcLen, gctib) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccWriteStaticStruct(dst: UInt64, dstLen: UInt64, src: UInt64, srcLen: UInt64, gctib: UInt64): UInt64 {
    if (srcLen == 0u64 || srcLen > dstLen || dst == 0u64 || src == 0u64) {
        return 0u64
    }
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(dst, src, srcLen)
        return 0u64
    }
    let srcKind = if (zGlobalsIsHeapAddress(src)) { ZVK_HEAP } else { ZVK_PLAIN }
    zCopyRefs(dst, ZVK_NATIVE, src, srcKind, srcLen, gctib)
    return 0u64
}

// CJ_MCC_WriteGeneric(obj, fieldPtr, src, size) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccWriteGeneric(obj: UInt64, fieldPtr: UInt64, src: UInt64, size: UInt64): UInt64 {
    if (src == 0u64 || size == 0u64 || fieldPtr == 0u64) {
        return 0u64
    }
    let srcPayload = src + UInt64(OBJECT_HEADER_SIZE)
    let gctib = zValueGctib(zTypeInfoOf(src))
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(zStripGlobalTag(fieldPtr), srcPayload, size)
        return 0u64
    }
    if (zTryCopyHeapSmall(fieldPtr, srcPayload, size, gctib)) {
        return 0u64
    }
    let srcKind = if (zGlobalsIsHeapAddress(srcPayload)) { ZVK_HEAP } else { ZVK_PLAIN }
    let dstKind = zClassifyFieldKind(obj, fieldPtr)
    if ((dstKind != ZVK_HEAP && zIsLocalAddress(fieldPtr)) || (srcKind != ZVK_HEAP && zIsLocalAddress(src))) {
        zCopyMaybeLocalStructImpl(obj, fieldPtr, size, src, srcPayload, size, gctib)
        return 0u64
    }
    let cleanDst = if (dstKind == ZVK_NATIVE) { zStripGlobalTag(fieldPtr) } else { fieldPtr }
    zCopyRefs(cleanDst, dstKind, srcPayload, srcKind, size, gctib)
    return 0u64
}

// CJ_MCC_ReadGeneric(dstPtr, obj, fieldPtr, size) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReadGeneric(dstPtr: UInt64, obj: UInt64, fieldPtr: UInt64, size: UInt64): UInt64 {
    if (dstPtr == 0u64 || fieldPtr == 0u64 || size == 0u64) {
        return 0u64
    }
    let dstPayload = dstPtr + UInt64(OBJECT_HEADER_SIZE)
    let dstTi = zTypeInfoOf(dstPtr)
    let gctib = zValueGctib(dstTi)
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(dstPayload, zStripGlobalTag(fieldPtr), size)
        return 0u64
    }
    if (zTryCopyHeapSmall(dstPayload, fieldPtr, size, gctib)) {
        return 0u64
    }
    let dstKind = if (zGlobalsIsHeapAddress(dstPayload)) { ZVK_HEAP } else { ZVK_PLAIN }
    let srcKind = zClassifyFieldKind(obj, fieldPtr)
    if ((dstKind != ZVK_HEAP && zIsLocalAddress(dstPtr)) || (srcKind != ZVK_HEAP && zIsLocalAddress(fieldPtr))) {
        zCopyMaybeLocalStructImpl(dstPtr, dstPayload, size, obj, fieldPtr, size, gctib)
        return 0u64
    }
    let cleanSrc = if (srcKind == ZVK_NATIVE) { zStripGlobalTag(fieldPtr) } else { fieldPtr }
    zCopyRefs(dstPayload, dstKind, cleanSrc, srcKind, size, gctib)
    return 0u64
}

// CJ_MCC_AssignGeneric(dst, src, typeInfo) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccAssignGeneric(dst: UInt64, src: UInt64, typeInfo: UInt64): UInt64 {
    if (dst == 0u64 || src == 0u64 || typeInfo == 0u64 || dst == src) {
        return 0u64
    }
    let instSize = zLd32(typeInfo + UInt64(TI64_INSTANCE_SIZE_OFFSET))
    if (instSize == 0u64) {
        return 0u64
    }
    let dstPayload = dst + UInt64(OBJECT_HEADER_SIZE)
    let srcPayload = src + UInt64(OBJECT_HEADER_SIZE)
    let gctib = zValueGctib(typeInfo)
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(dstPayload, srcPayload, instSize)
        return 0u64
    }
    if (zTryCopyHeapSmall(dstPayload, srcPayload, instSize, gctib)) {
        return 0u64
    }
    let dstKind = if (zGlobalsIsHeapAddress(dstPayload)) { ZVK_HEAP } else { ZVK_PLAIN }
    let srcKind = if (zGlobalsIsHeapAddress(srcPayload)) { ZVK_HEAP } else { ZVK_PLAIN }
    if ((dstKind != ZVK_HEAP && zIsLocalAddress(dst)) || (srcKind != ZVK_HEAP && zIsLocalAddress(src))) {
        zCopyMaybeLocalStructImpl(dst, dstPayload, instSize, src, srcPayload, instSize, gctib)
        return 0u64
    }
    zCopyRefs(dstPayload, dstKind, srcPayload, srcKind, instSize, gctib)
    return 0u64
}

// CJ_MCC_WriteGenericPayload(dst, srcField, srcSize) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccWriteGenericPayload(dst: UInt64, srcField: UInt64, srcSize: UInt64): UInt64 {
    if (dst == 0u64 || srcField == 0u64 || srcSize == 0u64) {
        return 0u64
    }
    let ti = zTypeInfoOf(dst)
    let dstAddr = dst + UInt64(OBJECT_HEADER_SIZE)
    let gctib = zValueGctib(ti)
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(dstAddr, srcField, srcSize)
        return 0u64
    }
    let dstKind = if (zGlobalsIsHeapAddress(dstAddr)) { ZVK_HEAP } else { ZVK_PLAIN }
    if (dstKind != ZVK_HEAP && zIsLocalAddress(dst)) {
        zCopyMaybeLocalStructImpl(dst, dstAddr, srcSize, 0u64, srcField, srcSize, gctib)
        return 0u64
    }
    let srcKind = if (zGlobalsIsHeapAddress(srcField)) { ZVK_HEAP } else { ZVK_PLAIN }
    zCopyRefs(dstAddr, dstKind, srcField, srcKind, srcSize, gctib)
    return 0u64
}

// CJ_MCC_ReadGenericPayload(dstNative, obj, size) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccReadGenericPayload(dstNative: UInt64, obj: UInt64, size: UInt64): UInt64 {
    if (dstNative == 0u64 || obj == 0u64 || size == 0u64) {
        return 0u64
    }
    let ti = zTypeInfoOf(obj)
    let srcPayload = obj + UInt64(OBJECT_HEADER_SIZE)
    let gctib = zValueGctib(ti)
    if (zNoRefSlots(gctib)) {
        zCopySmallFast(dstNative, srcPayload, size)
        return 0u64
    }
    let srcKind = if (zGlobalsIsHeapAddress(srcPayload)) { ZVK_HEAP } else { ZVK_PLAIN }
    zCopyRefs(dstNative, ZVK_PLAIN, srcPayload, srcKind, size, gctib)
    return 0u64
}

// CJ_MCC_CopyStructField (placeholder matching CompilerCalls.cpp:3193)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccCopyStructField(_: UInt64, _: UInt64, _: UInt64, _: UInt64, _: UInt64, _: UInt64): UInt64 {
    return 0u64
}

// =============================================================================
// 4. ArrayCopy Barriers (`CJ_MCC_ArrayCopyRef`, `CJ_MCC_ArrayCopyStruct`,
//                        `CJ_MCC_ArrayCopyGeneric`)
//
// HotSpot ZGC anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zBarrierSet.inline.hpp:329-410
//   - reference/jdk/src/hotspot/cpu/x86/gc/z/zBarrierSetAssembler_x86.cpp:635-840
//
// Hoists heap range checks, color masks and per-granule generation lookups out
// of element loops while preserving ZGC SATB, remembered-set, colored-null and
// overlapping-direction invariants.
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func zRangeInBoundHeap(h: UInt64, addr: UInt64, bytes: UInt64): Bool {
    if (h == 0u64) { return false }
    let base = zLd(h + ZH_HEAP_BASE)
    let vsize = zLd(h + ZH_VIRTUAL_SIZE)
    return vsize >= bytes && (addr - base) <= (vsize - bytes)
}

// Single-slot heap-to-heap barriered copy with hoisted masks and cached destination generation.
// Observes destination `prev` before overwriting to preserve SATB and old-gen remset invariants.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zArrayCopySlotHeapSlow(h: UInt64, dstSlot: UInt64, srcSlot: UInt64, dstIsYoung: Bool,
    loadBad: UInt64, storeBad: UInt64, storeGood: UInt64, colorNull: UInt64): Unit {
    let raw = zBarAcqLoad(srcSlot)
    let colored = if (raw >= 0x1_0000u64 && (raw & storeBad) == 0u64) {
        raw
    } else if (raw < 0x1_0000u64) {
        colorNull
    } else if ((raw & loadBad) == 0u64) {
        (raw & !0xFFFFu64) | storeGood
    } else {
        let addr = zLoadBarrierSlow(h, srcSlot, raw)
        if (addr == 0u64) { colorNull } else { (addr << Z_POINTER_FIXED_ADDRESS_SHIFT) | storeGood }
    }
    let prev = zBarAcqLoad(dstSlot)
    if (prev == 0u64) {
        if (!dstIsYoung) { zPreStoreSlow(h, 0u64, dstSlot, prev) }
    } else if ((prev & storeBad) != 0u64) {
        if (!dstIsYoung || prev >= 0x1_0000u64) {
            zPreStoreSlow(h, 0u64, dstSlot, prev)
        }
    }
    zBarRelStore(dstSlot, colored)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zArrayCopyRef4SlowFwd(h: UInt64, d: UInt64, s: UInt64, dstIsYoung: Bool,
    loadBad: UInt64, storeBad: UInt64, storeGood: UInt64, colorNull: UInt64): Unit {
    zArrayCopySlotHeapSlow(h, d, s, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
    zArrayCopySlotHeapSlow(h, d + 8u64, s + 8u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
    zArrayCopySlotHeapSlow(h, d + 16u64, s + 16u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
    zArrayCopySlotHeapSlow(h, d + 24u64, s + 24u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zArrayCopyRef4SlowBwd(h: UInt64, d: UInt64, s: UInt64, dstIsYoung: Bool,
    loadBad: UInt64, storeBad: UInt64, storeGood: UInt64, colorNull: UInt64): Unit {
    zArrayCopySlotHeapSlow(h, d + 24u64, s + 24u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
    zArrayCopySlotHeapSlow(h, d + 16u64, s + 16u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
    zArrayCopySlotHeapSlow(h, d + 8u64, s + 8u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
    zArrayCopySlotHeapSlow(h, d, s, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
}

// Granule-chunked heap-to-heap reference arraycopy. Within each destination
// granule, `dstIsYoung` is constant (safepoints cannot flip page ages mid-call).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zArrayCopyRefHeapForward(h: UInt64, dstStart: UInt64, srcStart: UInt64, count: UInt64): Unit {
    let base = zLd(h + ZH_HEAP_BASE)
    let pageTable = zLd(h + ZH_PAGE_TABLE)
    let shift = zGranuleShift(h) & 63u64
    let granuleBytes = 1u64 << shift
    let granuleMask = granuleBytes - 1u64
    let loadBad = zLd(h + ZH_LOAD_BAD)
    let storeBad = zLd(h + ZH_STORE_BAD)
    let storeGood = zLd(h + ZH_STORE_GOOD)
    let colorNull = zLd(h + ZH_COLOR_NULL)

    var d = dstStart
    var s = srcStart
    var rem = count
    while (rem > 0u64) {
        let off = d - base
        let dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + ((off >> shift) << 3u64)))
        let toBoundary = (granuleBytes - (off & granuleMask)) >> 3u64
        var chunk = if (rem < toBoundary) { rem } else { toBoundary }
        rem -= chunk

        if (dstIsYoung) {
            while (chunk >= 4u64) {
                let r0 = zBarAcqLoad(s)
                let r1 = zBarAcqLoad(s + 8u64)
                let r2 = zBarAcqLoad(s + 16u64)
                let r3 = zBarAcqLoad(s + 24u64)
                let p0 = zBarAcqLoad(d)
                let p1 = zBarAcqLoad(d + 8u64)
                let p2 = zBarAcqLoad(d + 16u64)
                let p3 = zBarAcqLoad(d + 24u64)
                let rDiff = ((r0 ^ storeGood) | (r1 ^ storeGood) | (r2 ^ storeGood) | (r3 ^ storeGood)) & 0xFFFFu64
                let pBad = (p0 | p1 | p2 | p3) & storeBad
                let under = (r0 - 0x1_0000u64) | (r1 - 0x1_0000u64) | (r2 - 0x1_0000u64) | (r3 - 0x1_0000u64)
                if ((rDiff | pBad | (under >> 63u64)) == 0u64) {
                    zBarRelStore(d, r0)
                    zBarRelStore(d + 8u64, r1)
                    zBarRelStore(d + 16u64, r2)
                    zBarRelStore(d + 24u64, r3)
                } else {
                    zArrayCopyRef4SlowFwd(h, d, s, true, loadBad, storeBad, storeGood, colorNull)
                }
                d += 32u64
                s += 32u64
                chunk -= 4u64
            }
        } else {
            while (chunk >= 4u64) {
                let r0 = zBarAcqLoad(s)
                let r1 = zBarAcqLoad(s + 8u64)
                let r2 = zBarAcqLoad(s + 16u64)
                let r3 = zBarAcqLoad(s + 24u64)
                let p0 = zBarAcqLoad(d)
                let p1 = zBarAcqLoad(d + 8u64)
                let p2 = zBarAcqLoad(d + 16u64)
                let p3 = zBarAcqLoad(d + 24u64)
                let cDiff = ((r0 ^ storeGood) | (r1 ^ storeGood) | (r2 ^ storeGood) | (r3 ^ storeGood) |
                    (p0 ^ storeGood) | (p1 ^ storeGood) | (p2 ^ storeGood) | (p3 ^ storeGood)) & 0xFFFFu64
                let under = (r0 - 0x1_0000u64) | (r1 - 0x1_0000u64) | (r2 - 0x1_0000u64) | (r3 - 0x1_0000u64)
                if ((cDiff | (under >> 63u64)) == 0u64) {
                    zBarRelStore(d, r0)
                    zBarRelStore(d + 8u64, r1)
                    zBarRelStore(d + 16u64, r2)
                    zBarRelStore(d + 24u64, r3)
                } else {
                    zArrayCopyRef4SlowFwd(h, d, s, false, loadBad, storeBad, storeGood, colorNull)
                }
                d += 32u64
                s += 32u64
                chunk -= 4u64
            }
        }
        while (chunk > 0u64) {
            zArrayCopySlotHeapSlow(h, d, s, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
            d += 8u64
            s += 8u64
            chunk -= 1u64
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zArrayCopyRefHeapBackward(h: UInt64, dstStart: UInt64, srcStart: UInt64, count: UInt64): Unit {
    let base = zLd(h + ZH_HEAP_BASE)
    let pageTable = zLd(h + ZH_PAGE_TABLE)
    let shift = zGranuleShift(h) & 63u64
    let granuleMask = (1u64 << shift) - 1u64
    let loadBad = zLd(h + ZH_LOAD_BAD)
    let storeBad = zLd(h + ZH_STORE_BAD)
    let storeGood = zLd(h + ZH_STORE_GOOD)
    let colorNull = zLd(h + ZH_COLOR_NULL)
    let canBatch4 = (dstStart - srcStart) >= 32u64

    let copyBytes = count << 3u64
    var d = dstStart + copyBytes
    var s = srcStart + copyBytes
    var rem = count
    while (rem > 0u64) {
        let lastOff = (d - 8u64) - base
        let dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + ((lastOff >> shift) << 3u64)))
        let inGranule = ((lastOff & granuleMask) >> 3u64) + 1u64
        var chunk = if (rem < inGranule) { rem } else { inGranule }
        rem -= chunk

        if (canBatch4) {
            if (dstIsYoung) {
                while (chunk >= 4u64) {
                    d -= 32u64
                    s -= 32u64
                    let r0 = zBarAcqLoad(s)
                    let r1 = zBarAcqLoad(s + 8u64)
                    let r2 = zBarAcqLoad(s + 16u64)
                    let r3 = zBarAcqLoad(s + 24u64)
                    let p0 = zBarAcqLoad(d)
                    let p1 = zBarAcqLoad(d + 8u64)
                    let p2 = zBarAcqLoad(d + 16u64)
                    let p3 = zBarAcqLoad(d + 24u64)
                    let rDiff = ((r0 ^ storeGood) | (r1 ^ storeGood) | (r2 ^ storeGood) | (r3 ^ storeGood)) & 0xFFFFu64
                    let pBad = (p0 | p1 | p2 | p3) & storeBad
                    let under = (r0 - 0x1_0000u64) | (r1 - 0x1_0000u64) | (r2 - 0x1_0000u64) | (r3 - 0x1_0000u64)
                    if ((rDiff | pBad | (under >> 63u64)) == 0u64) {
                        zBarRelStore(d + 24u64, r3)
                        zBarRelStore(d + 16u64, r2)
                        zBarRelStore(d + 8u64, r1)
                        zBarRelStore(d, r0)
                    } else {
                        zArrayCopyRef4SlowBwd(h, d, s, true, loadBad, storeBad, storeGood, colorNull)
                    }
                    chunk -= 4u64
                }
            } else {
                while (chunk >= 4u64) {
                    d -= 32u64
                    s -= 32u64
                    let r0 = zBarAcqLoad(s)
                    let r1 = zBarAcqLoad(s + 8u64)
                    let r2 = zBarAcqLoad(s + 16u64)
                    let r3 = zBarAcqLoad(s + 24u64)
                    let p0 = zBarAcqLoad(d)
                    let p1 = zBarAcqLoad(d + 8u64)
                    let p2 = zBarAcqLoad(d + 16u64)
                    let p3 = zBarAcqLoad(d + 24u64)
                    let cDiff = ((r0 ^ storeGood) | (r1 ^ storeGood) | (r2 ^ storeGood) | (r3 ^ storeGood) |
                        (p0 ^ storeGood) | (p1 ^ storeGood) | (p2 ^ storeGood) | (p3 ^ storeGood)) & 0xFFFFu64
                    let under = (r0 - 0x1_0000u64) | (r1 - 0x1_0000u64) | (r2 - 0x1_0000u64) | (r3 - 0x1_0000u64)
                    if ((cDiff | (under >> 63u64)) == 0u64) {
                        zBarRelStore(d + 24u64, r3)
                        zBarRelStore(d + 16u64, r2)
                        zBarRelStore(d + 8u64, r1)
                        zBarRelStore(d, r0)
                    } else {
                        zArrayCopyRef4SlowBwd(h, d, s, false, loadBad, storeBad, storeGood, colorNull)
                    }
                    chunk -= 4u64
                }
            }
        }
        while (chunk > 0u64) {
            d -= 8u64
            s -= 8u64
            zArrayCopySlotHeapSlow(h, d, s, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
            chunk -= 1u64
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zArrayCopyStruct24MidSlow(h: UInt64, d: UInt64, s: UInt64, dstIsYoung: Bool,
    loadBad: UInt64, storeBad: UInt64, storeGood: UInt64, colorNull: UInt64): Unit {
    let w0 = zLd(s)
    let w2 = zLd(s + 16u64)
    zArrayCopySlotHeapSlow(h, d + 8u64, s + 8u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
    zSt(d, w0)
    zSt(d + 16u64, w2)
}

// Fast 24-byte `{word, ref, word}` struct-array forward copy with hoisted
// granule generation lookup and zero stack spills on the fast path.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zArrayCopyStruct24MidForward(h: UInt64, dstField: UInt64, srcField: UInt64, totalBytes: UInt64): Unit {
    let base = zLd(h + ZH_HEAP_BASE)
    let pageTable = zLd(h + ZH_PAGE_TABLE)
    let shift = zGranuleShift(h) & 63u64
    let granuleBytes = 1u64 << shift
    let granuleMask = granuleBytes - 1u64
    let loadBad = zLd(h + ZH_LOAD_BAD)
    let storeBad = zLd(h + ZH_STORE_BAD)
    let storeGood = zLd(h + ZH_STORE_GOOD)
    let colorNull = zLd(h + ZH_COLOR_NULL)

    var d = dstField
    var s = srcField
    var rem = totalBytes
    while (rem >= 24u64) {
        let refOff = (d + 8u64) - base
        let dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + ((refOff >> shift) << 3u64)))
        let toBoundary = granuleBytes - (refOff & granuleMask)
        var end = if (rem < toBoundary) { d + rem } else { d + toBoundary }
        if (end < d + 24u64) {
            // Single element straddling a granule boundary.
            zArrayCopyStruct24MidSlow(h, d, s, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
            d += 24u64
            s += 24u64
            rem -= 24u64
            continue
        }
        let dStart = d
        if (dstIsYoung) {
            while (d + 48u64 <= end) {
                let r0 = zBarAcqLoad(s + 8u64)
                let p0 = zBarAcqLoad(d + 8u64)
                let r1 = zBarAcqLoad(s + 32u64)
                let p1 = zBarAcqLoad(d + 32u64)
                let rDiff = ((r0 ^ storeGood) | (r1 ^ storeGood)) & 0xFFFFu64
                let pBad = (p0 | p1) & storeBad
                let under = (r0 - 0x1_0000u64) | (r1 - 0x1_0000u64)
                if ((rDiff | pBad | (under >> 63u64)) == 0u64) {
                    let a0 = zLd(s)
                    let a2 = zLd(s + 16u64)
                    let b0 = zLd(s + 24u64)
                    let b2 = zLd(s + 40u64)
                    zSt(d, a0)
                    zBarRelStore(d + 8u64, r0)
                    zSt(d + 16u64, a2)
                    zSt(d + 24u64, b0)
                    zBarRelStore(d + 32u64, r1)
                    zSt(d + 40u64, b2)
                } else {
                    zArrayCopyStruct24MidSlow(h, d, s, true, loadBad, storeBad, storeGood, colorNull)
                    zArrayCopyStruct24MidSlow(h, d + 24u64, s + 24u64, true, loadBad, storeBad, storeGood, colorNull)
                }
                d += 48u64
                s += 48u64
            }
            while (d + 24u64 <= end) {
                let r0 = zBarAcqLoad(s + 8u64)
                let p0 = zBarAcqLoad(d + 8u64)
                if ((((r0 ^ storeGood) & 0xFFFFu64) | (p0 & storeBad) | ((r0 - 0x1_0000u64) >> 63u64)) == 0u64) {
                    let a0 = zLd(s)
                    let a2 = zLd(s + 16u64)
                    zSt(d, a0)
                    zBarRelStore(d + 8u64, r0)
                    zSt(d + 16u64, a2)
                } else {
                    zArrayCopyStruct24MidSlow(h, d, s, true, loadBad, storeBad, storeGood, colorNull)
                }
                d += 24u64
                s += 24u64
            }
        } else {
            while (d + 48u64 <= end) {
                let r0 = zBarAcqLoad(s + 8u64)
                let p0 = zBarAcqLoad(d + 8u64)
                let r1 = zBarAcqLoad(s + 32u64)
                let p1 = zBarAcqLoad(d + 32u64)
                let cDiff = ((r0 ^ storeGood) | (r1 ^ storeGood) | (p0 ^ storeGood) | (p1 ^ storeGood)) & 0xFFFFu64
                let under = (r0 - 0x1_0000u64) | (r1 - 0x1_0000u64)
                if ((cDiff | (under >> 63u64)) == 0u64) {
                    let a0 = zLd(s)
                    let a2 = zLd(s + 16u64)
                    let b0 = zLd(s + 24u64)
                    let b2 = zLd(s + 40u64)
                    zSt(d, a0)
                    zBarRelStore(d + 8u64, r0)
                    zSt(d + 16u64, a2)
                    zSt(d + 24u64, b0)
                    zBarRelStore(d + 32u64, r1)
                    zSt(d + 40u64, b2)
                } else {
                    zArrayCopyStruct24MidSlow(h, d, s, false, loadBad, storeBad, storeGood, colorNull)
                    zArrayCopyStruct24MidSlow(h, d + 24u64, s + 24u64, false, loadBad, storeBad, storeGood, colorNull)
                }
                d += 48u64
                s += 48u64
            }
            while (d + 24u64 <= end) {
                let r0 = zBarAcqLoad(s + 8u64)
                let p0 = zBarAcqLoad(d + 8u64)
                if (((((r0 ^ storeGood) | (p0 ^ storeGood)) & 0xFFFFu64) | ((r0 - 0x1_0000u64) >> 63u64)) == 0u64) {
                    let a0 = zLd(s)
                    let a2 = zLd(s + 16u64)
                    zSt(d, a0)
                    zBarRelStore(d + 8u64, r0)
                    zSt(d + 16u64, a2)
                } else {
                    zArrayCopyStruct24MidSlow(h, d, s, false, loadBad, storeBad, storeGood, colorNull)
                }
                d += 24u64
                s += 24u64
            }
        }
        rem -= (d - dStart)
    }
}

// CJ_MCC_ArrayCopyRef(dstObj, dstField, dstSize, srcObj, srcField, srcSize) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccArrayCopyRef(dstObj: UInt64, dstField: UInt64, dstSize: UInt64,
    srcObj: UInt64, srcField: UInt64, srcSize: UInt64): UInt64 {
    let minBytes = if (srcSize < dstSize) { srcSize } else { dstSize }
    let count = minBytes >> 3u64
    if (count == 0u64 || dstField == srcField || dstField == 0u64 || srcField == 0u64) {
        return 0u64
    }
    let copyBytes = count << 3u64
    let backward = dstField > srcField && (dstField - srcField) < copyBytes
    let isLocal = zIsLocalAddress(dstObj) || zIsLocalAddress(srcObj)
    // Classify both complete spans once. Aggregate heap bounds can include
    // gaps or a bootstrap arena, so use only the bound heap's own range.
    if (!isLocal && ((dstField | srcField) & 7u64) == 0u64) {
        let h = zRuntimeBoundHeap()
        if (zRangeInBoundHeap(h, dstField, copyBytes) && zRangeInBoundHeap(h, srcField, copyBytes)) {
            if (backward) {
                zArrayCopyRefHeapBackward(h, dstField, srcField, count)
            } else {
                zArrayCopyRefHeapForward(h, dstField, srcField, count)
            }
            return 0u64
        }
    }
    return zCopyRefArrayGeneral(dstObj, dstField, srcObj, srcField, count, backward, isLocal)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCopyRefArrayGeneral(dstObj: UInt64, dstField: UInt64, srcObj: UInt64, srcField: UInt64,
    count: UInt64, backward: Bool, isLocal: Bool): UInt64 {
    var i: UInt64 = 0u64
    while (i < count) {
        let idx = if (backward) { count - 1u64 - i } else { i }
        let off = idx << 3u64
        let v = zMccReadRefField(srcObj, srcField + off)
        if (isLocal) {
            let _ = zMccMaybeLocalWriteRef(v, dstObj, dstField + off)
        } else {
            let _ = zMccWriteRefFieldStrong(v, dstObj, dstField + off)
        }
        i = i + 1u64
    }
    return 0u64
}

// Specialized heap-to-heap struct-array copy with hoisted masks, hoisted inline
// GCTIB bitmap and cached per-granule generation lookup.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zArrayCopyStructHeapInline(h: UInt64, dstField: UInt64, srcField: UInt64,
    totalBytes: UInt64, stride: UInt64, bits: UInt64, backward: Bool): Unit {
    if (!backward && stride == 24u64 && bits == 2u64) {
        zArrayCopyStruct24MidForward(h, dstField, srcField, totalBytes)
        return
    }
    let base = zLd(h + ZH_HEAP_BASE)
    let pageTable = zLd(h + ZH_PAGE_TABLE)
    let shift = zGranuleShift(h) & 63u64
    let loadBad = zLd(h + ZH_LOAD_BAD)
    let storeBad = zLd(h + ZH_STORE_BAD)
    let storeGood = zLd(h + ZH_STORE_GOOD)
    let colorNull = zLd(h + ZH_COLOR_NULL)

    var cachedGranule = Z_NO_OFFSET
    var dstIsYoung = false

    // Fast path for the dominant 16B aligned inline struct layouts when copying forward.
    if (!backward) {
        if (stride == 16u64 && bits == 1u64) {
            // {ref, word} layout (16 bytes, ref at +0).
            var off = 0u64
            while (off + 16u64 <= totalBytes) {
                let d = dstField + off
                let s = srcField + off
                let g = (d - base) >> shift
                if (g != cachedGranule) {
                    cachedGranule = g
                    dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + (g << 3u64)))
                }
                let r = zBarAcqLoad(s)
                let p = zBarAcqLoad(d)
                let fast = if (dstIsYoung) {
                    (((r ^ storeGood) & 0xFFFFu64) | (p & storeBad) | ((r - 0x1_0000u64) >> 63u64)) == 0u64
                } else {
                    ((((r ^ storeGood) | (p ^ storeGood)) & 0xFFFFu64) | ((r - 0x1_0000u64) >> 63u64)) == 0u64
                }
                if (fast) {
                    let w1 = zLd(s + 8u64)
                    zBarRelStore(d, r)
                    zSt(d + 8u64, w1)
                } else {
                    let w1 = zLd(s + 8u64)
                    zArrayCopySlotHeapSlow(h, d, s, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
                    zSt(d + 8u64, w1)
                }
                off += 16u64
            }
            return
        }
        if (stride == 16u64 && bits == 2u64) {
            // {word, ref} layout (16 bytes, ref at +8).
            var off = 0u64
            while (off + 16u64 <= totalBytes) {
                let d = dstField + off
                let s = srcField + off
                let g = (d + 8u64 - base) >> shift
                if (g != cachedGranule) {
                    cachedGranule = g
                    dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + (g << 3u64)))
                }
                let r = zBarAcqLoad(s + 8u64)
                let p = zBarAcqLoad(d + 8u64)
                let fast = if (dstIsYoung) {
                    (((r ^ storeGood) & 0xFFFFu64) | (p & storeBad) | ((r - 0x1_0000u64) >> 63u64)) == 0u64
                } else {
                    ((((r ^ storeGood) | (p ^ storeGood)) & 0xFFFFu64) | ((r - 0x1_0000u64) >> 63u64)) == 0u64
                }
                if (fast) {
                    let w0 = zLd(s)
                    zSt(d, w0)
                    zBarRelStore(d + 8u64, r)
                } else {
                    let w0 = zLd(s)
                    zArrayCopySlotHeapSlow(h, d + 8u64, s + 8u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
                    zSt(d, w0)
                }
                off += 16u64
            }
            return
        }
        if (stride == 16u64 && bits == 3u64) {
            // {ref, ref} layout (16 bytes, refs at +0 and +8).
            var off = 0u64
            while (off + 16u64 <= totalBytes) {
                let d = dstField + off
                let s = srcField + off
                let g = (d - base) >> shift
                if (g != cachedGranule) {
                    cachedGranule = g
                    dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + (g << 3u64)))
                }
                zArrayCopySlotHeapSlow(h, d, s, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
                let g2 = (d + 8u64 - base) >> shift
                if (g2 != cachedGranule) {
                    cachedGranule = g2
                    dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + (g2 << 3u64)))
                }
                zArrayCopySlotHeapSlow(h, d + 8u64, s + 8u64, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
                off += 16u64
            }
            return
        }
        // General forward inline-GCTIB struct loop.
        var off = 0u64
        while (off + stride <= totalBytes) {
            let d = dstField + off
            let s = srcField + off
            var mask = bits
            var cursor = 0u64
            while (mask != 0u64) {
                let slotOff = zxCtz(mask) << 3u64
                if (slotOff > cursor) { zCopyForwardGap(d + cursor, s + cursor, slotOff - cursor) }
                let slot = d + slotOff
                let g = (slot - base) >> shift
                if (g != cachedGranule) {
                    cachedGranule = g
                    dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + (g << 3u64)))
                }
                zArrayCopySlotHeapSlow(h, slot, s + slotOff, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
                cursor = slotOff + 8u64
                mask = mask & (mask - 1u64)
            }
            if (cursor < stride) { zCopyForwardGap(d + cursor, s + cursor, stride - cursor) }
            off += stride
        }
        return
    }

    // Backward overlapping inline-GCTIB struct loop (high-to-low per element and per slot).
    var lastOff: UInt64 = 0u64
    let maxLast = totalBytes - stride
    while (maxLast - lastOff >= stride) {
        lastOff = lastOff + stride
    }
    var off = lastOff
    let maxIdx = if (stride < 504u64) { stride >> 3u64 } else { 63u64 }
    while (true) {
        let d = dstField + off
        let s = srcField + off
        var cursor = stride
        var index = maxIdx
        while (index != 0u64) {
            index -= 1u64
            if ((bits & (1u64 << (index & 63u64))) == 0u64) { continue }
            let slotOff = index << 3u64
            let end = slotOff + 8u64
            if (end < cursor) { zRawMemMove(d + end, s + end, cursor - end) }
            let slot = d + slotOff
            let g = (slot - base) >> shift
            if (g != cachedGranule) {
                cachedGranule = g
                dstIsYoung = zIsYoungPage(zBarAcqLoad(pageTable + (g << 3u64)))
            }
            zArrayCopySlotHeapSlow(h, slot, s + slotOff, dstIsYoung, loadBad, storeBad, storeGood, colorNull)
            cursor = slotOff
        }
        if (cursor != 0u64) { zRawMemMove(d, s, cursor) }
        if (off < stride) { break }
        off -= stride
    }
}

// CJ_MCC_ArrayCopyStruct(dstObj, dstField, dstSize, srcObj, srcField, srcSize) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccArrayCopyStruct(dstObj: UInt64, dstField: UInt64, dstSize: UInt64,
    srcObj: UInt64, srcField: UInt64, srcSize: UInt64): UInt64 {
    if (srcSize == 0u64 || srcSize > dstSize || dstField == srcField || dstField == 0u64 || srcField == 0u64) {
        return 0u64
    }
    let dstHeap = zGlobalsIsHeapAddress(dstField)
    let srcHeap = zGlobalsIsHeapAddress(srcField)
    let dstLocal = !dstHeap && zIsLocalAddress(dstObj)
    let srcLocal = !srcHeap && zIsLocalAddress(srcObj)
    let layout = if (dstHeap || dstLocal) { dstObj } else if (srcObj != 0u64) { srcObj } else { dstObj }
    if (layout == 0u64) {
        zRawMemMove(dstField, srcField, srcSize)
        return 0u64
    }
    let arrTi = zTypeInfoOf(layout)
    let comp = if (arrTi != 0u64) { zLd(arrTi + UInt64(TI64_SUPER_OFFSET)) } else { 0u64 }
    if (comp == 0u64 || !zTypeHasRefs(comp)) {
        zRawMemMove(dstField, srcField, srcSize)
        return 0u64
    }
    let stride = zLd32(comp + UInt64(TI64_INSTANCE_SIZE_OFFSET))
    let gctib = zLd(comp + UInt64(TI64_GCTIB_OFFSET))
    if (stride == 0u64 || gctib == 0u64) {
        zRawMemMove(dstField, srcField, srcSize)
        return 0u64
    }
    let backward = dstField > srcField && (dstField - srcField) < srcSize
    if (dstHeap && srcHeap && !dstLocal && !srcLocal && (gctib & GCTIB_INLINE_SIGN_BIT) != 0u64 &&
        ((dstField | srcField | stride) & 7u64) == 0u64 && srcSize >= stride) {
        let h = zRuntimeBoundHeap()
        if (zRangeInBoundHeap(h, dstField, srcSize) && zRangeInBoundHeap(h, srcField, srcSize)) {
            let endWords = stride >> 3u64
            var bits = gctib & !GCTIB_INLINE_SIGN_BIT
            if (endWords < 63u64) { bits &= (1u64 << (endWords & 63u64)) - 1u64 }
            if (bits == 0u64) {
                zRawMemMove(dstField, srcField, srcSize)
                return 0u64
            }
            zArrayCopyStructHeapInline(h, dstField, srcField, srcSize, stride, bits, backward)
            return 0u64
        }
    }
    let dstKind = if (dstHeap) { ZVK_HEAP } else { ZVK_PLAIN }
    let srcKind = if (srcHeap) { ZVK_HEAP } else { ZVK_PLAIN }
    if (backward) {
        // Match the forward path: only complete elements belong to the copy.
        var off = srcSize - srcSize % stride
        while (off != 0u64) {
            off -= stride
            if (dstLocal || srcLocal) {
                zCopyMaybeLocalStructImpl(dstObj, dstField + off, stride, srcObj, srcField + off, stride, gctib)
            } else {
                zCopyRefs(dstField + off, dstKind, srcField + off, srcKind, stride, gctib)
            }
        }
        return 0u64
    }
    var off: UInt64 = 0u64
    while (off + stride <= srcSize) {
        if (dstLocal || srcLocal) {
            zCopyMaybeLocalStructImpl(dstObj, dstField + off, stride, srcObj, srcField + off, stride, gctib)
        } else {
            zCopyRefs(dstField + off, dstKind, srcField + off, srcKind, stride, gctib)
        }
        off = off + stride
    }
    return 0u64
}

// CJ_MCC_ArrayCopyGeneric(dstObj, dstField, dstSize, srcObj, srcField, srcSize) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccArrayCopyGeneric(dstObj: UInt64, dstField: UInt64, dstSize: UInt64,
    srcObj: UInt64, srcField: UInt64, srcSize: UInt64): UInt64 {
    if (dstSize == 0u64 || srcSize == 0u64 || srcObj == 0u64) {
        return 0u64
    }
    let arrTi = zTypeInfoOf(srcObj)
    if (arrTi == 0u64) {
        return 0u64
    }
    let comp = zLd(arrTi + UInt64(TI64_SUPER_OFFSET))
    if (comp == 0u64) {
        zRawMemMove(dstField, srcField, if (srcSize < dstSize) { srcSize } else { dstSize })
        return 0u64
    }
    let kind = zTypeKind(comp)
    if (isRefTypeKind(kind)) {
        return zMccArrayCopyRef(dstObj, dstField, dstSize, srcObj, srcField, srcSize)
    }
    if (kind == TYPE_KIND_STRUCT || kind == TYPE_KIND_TUPLE || kind == TYPE_KIND_ENUM || kind == TYPE_KIND_VARRAY) {
        if (zTypeHasRefs(comp)) {
            return zMccArrayCopyStruct(dstObj, dstField, dstSize, srcObj, srcField, srcSize)
        }
    }
    let len = if (srcSize < dstSize) { srcSize } else { dstSize }
    zRawMemMove(dstField, srcField, len)
    return 0u64
}

// =============================================================================
// 5. Atomic Reference Barriers (`MCC_Atomic{Read,Write,Swap,CompareSwap}Reference`)
// =============================================================================

// MCC_AtomicReadReference(obj, field, order) -> ObjectPtr
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccAtomicReadReference(_: UInt64, field: UInt64, order: Int32): UInt64 {
    if (field == 0u64) {
        return 0u64
    }
    let mo = zNormalizeOrder(order)
    let raw = atomicLoadU64(zU64ToU64Ptr(field), mo)
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return raw
    }
    if (zGlobalsIsHeapAddress(field)) {
        return zMccLoadBarrierOnOopFieldPreloaded(raw, field)
    }
    if (raw == 0u64 || zGlobalsIsHeapAddress(raw)) {
        return raw
    }
    return zMccLoadBarrierOnOopFieldPreloaded(raw, field)
}

// MCC_AtomicWriteReference(ref, obj, field, order) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccAtomicWriteReference(ref: UInt64, _: UInt64, field: UInt64, order: Int32): UInt64 {
    if (field == 0u64) {
        return 0u64
    }
    let mo = zNormalizeOrder(order)
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        atomicStoreU64(zU64ToU64Ptr(field), ref, mo)
        return 0u64
    }
    let cfg = zColor(h)
    if (zGlobalsIsHeapAddress(field)) {
        let _ = zMccStoreBarrierOnHeapField(field)
        let colored = if (ref == 0u64) { cfg.colorNull().raw } else { cfg.storeGood(ZAddress.make(ref)).raw }
        atomicStoreU64(zU64ToU64Ptr(field), colored, mo)
        return 0u64
    }
    zStoreNativeSlot(h, field, ref)
    if (mo == MEMORY_ORDER_SEQ_CST) {
        atomicFenceSeqCst()
    }
    return 0u64
}

// MCC_AtomicSwapReference(ref, obj, field, order) -> ObjectPtr
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccAtomicSwapReference(ref: UInt64, _: UInt64, field: UInt64, _: Int32): UInt64 {
    if (field == 0u64) {
        return 0u64
    }
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return atomicExchangeU64(zU64ToU64Ptr(field), ref)
    }
    let cfg = zColor(h)
    let inHeap = zGlobalsIsHeapAddress(field)
    if (inHeap) {
        let _ = zMccStoreBarrierOnHeapField(field)
    } else if (ref != 0u64 && zGlobalsIsHeapAddress(ref)) {
        zStaticRootRegister(field)
    }
    let colored = if (ref == 0u64) {
        cfg.colorNull().raw
    } else if (inHeap || zGlobalsIsHeapAddress(ref)) {
        cfg.storeGood(ZAddress.make(ref)).raw
    } else {
        ref
    }
    let prevRaw = atomicExchangeU64(zU64ToU64Ptr(field), colored)
    if (prevRaw == 0u64) {
        return 0u64
    }
    let prevAddr = if (!inHeap && zGlobalsIsHeapAddress(prevRaw)) {
        prevRaw
    } else {
        zMakeLoadGood(h, prevRaw, cfg)
    }
    // Keep previous value alive during active marking (SATB).
    let marking = zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK || zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK
    if (marking && prevAddr != 0u64) {
        let m = zRuntimeCurrentMutator(h)
        if (m != 0u64) {
            zMarkObject(h, prevAddr, m + ZM_TLS)
        } else {
            zMarkObjectGlobal(h, prevAddr)
        }
    }
    return prevAddr
}

// MCC_AtomicCompareSwapReference / CJ_MCC_AtomicCompareAndSwapReference:
// Compares uncolored object identities while writing `storeGood(newRef)` into `*field`.
// Retries across concurrent color-healing or phase-flip races (zBarrier.inline.hpp).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccAtomicCompareSwapReference(oldRef: UInt64, newRef: UInt64, _: UInt64, field: UInt64,
    _: Int32, _: Int32): Bool {
    if (field == 0u64) {
        return false
    }
    let slotPtr = zU64ToU64Ptr(field)
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return atomicCasValU64(slotPtr, oldRef, newRef) == oldRef
    }
    let inHeap = zGlobalsIsHeapAddress(field)
    while (true) {
        let cfg = zColor(h)
        let curRaw = atomicLoadU64(slotPtr, MEMORY_ORDER_ACQUIRE)
        let curAddr = if (curRaw == 0u64) {
            0u64
        } else if (!inHeap && zGlobalsIsHeapAddress(curRaw)) {
            curRaw
        } else {
            zMakeLoadGood(h, curRaw, cfg)
        }
        if (curAddr != oldRef) {
            return false
        }
        if (inHeap) {
            let _ = zMccStoreBarrierOnHeapField(field)
        } else {
            if (curAddr != 0u64 && zGlobalsIsHeapAddress(curAddr)) {
                let marking = zLdAcq(h + ZH_YOUNG_PHASE) == Z_PHASE_MARK || zLdAcq(h + ZH_OLD_PHASE) == Z_PHASE_MARK
                if (marking) {
                    let m = zRuntimeCurrentMutator(h)
                    if (m != 0u64) {
                        zMarkObject(h, curAddr, m + ZM_TLS)
                    } else {
                        zMarkObjectGlobal(h, curAddr)
                    }
                }
            }
            if (newRef != 0u64 && zGlobalsIsHeapAddress(newRef)) {
                zStaticRootRegister(field)
            }
        }
        let freshCfg = zColor(h)
        let desired = if (newRef == 0u64) {
            freshCfg.colorNull().raw
        } else if (inHeap || zGlobalsIsHeapAddress(newRef)) {
            freshCfg.storeGood(ZAddress.make(newRef)).raw
        } else {
            newRef
        }
        let observed = atomicCasValU64(slotPtr, curRaw, desired)
        if (observed == curRaw) {
            return true
        }
    }
    return false
}
