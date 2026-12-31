// Pure-Cangjie ZGC Load & Store Barrier Fast Paths, Self-Healing & Store Barrier Buffer
//
// HotSpot ZGC anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zBarrier.inline.hpp:72-135 (self_heal, remap_generation)
//   - reference/jdk/src/hotspot/share/gc/z/zBarrier.inline.hpp:319-468 (barrier, fast paths, load_barrier)
//   - reference/jdk/src/hotspot/share/gc/z/zBarrier.inline.hpp:695-727 (store_barrier_on_heap_oop_field)
//   - reference/jdk/src/hotspot/share/gc/z/zStoreBarrierBuffer.hpp:35-80
//
// Cangjie C++ ZGC runtime anchors:
//   - wt_007_rt_int/runtime/src/Heap/z/zBarrier.inline.hpp:59-124, 201-432
//   - wt_007_rt_int/runtime/src/Heap/z/zStoreBarrierBuffer.hpp:21-108
//
// ZERO-RECURSION / ZERO-ALLOCATION INVARIANT:
//   Every function in this file carries `@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`
//   and `@OverflowWrapping`, statically verified by `cjc`'s ArenaNoHeapAllocChecker and
//   ArenaNoWriteBarrierRecChecker to guarantee NO GC allocation, NO stack growth, NO
//   recursive write barrier, and NO safepoint poll inside any barrier path.

package rt_zgc

import rt_mem.*

// =============================================================================
// CJBarrierLowering embeds the byte cursor displacement in generated code.
// Reserve the platform ABI's lock area even though synchronization in this
// runtime uses the mutator handshake. Each entry consists of {slot, previous}.
// =============================================================================

@When[arch != "aarch64"]
public const Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET: Int64 = 824
@When[arch == "aarch64" && os != "macOS" && os != "iOS"]
public const Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET: Int64 = 832
@When[arch == "aarch64" && (os == "macOS" || os == "iOS")]
public const Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET: Int64 = 848

public const Z_STORE_BARRIER_BUFFER_LENGTH: UInt64 = 32u64
public const Z_STORE_BARRIER_ENTRY_SIZE: UInt64 = 16u64
public const Z_STORE_BARRIER_BUFFER_BYTES: UInt64 = Z_STORE_BARRIER_BUFFER_LENGTH * Z_STORE_BARRIER_ENTRY_SIZE // 512

@C
public struct ZStoreBarrierEntry {
    public var slotPtr: UInt64 = 0u64 // offset 0: volatile zpointer* p
    public var prev: UInt64 = 0u64    // offset 8: observed previous zpointer
}

public struct ZStoreBarrierPopResult {
    public var ok: Bool = false
    public var entry: ZStoreBarrierEntry = ZStoreBarrierEntry()
}

@C
public struct ZStoreBarrierBuffer {
    // offset 0..511: 32 x 16B entries
    public var entries: VArray<ZStoreBarrierEntry, $32> = [
        ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(),
        ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(),
        ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(),
        ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(),
        ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(),
        ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(),
        ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(),
        ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry(), ZStoreBarrierEntry()
    ]
    public var lastProcessedColor: UInt64 = 0u64
    public var lastInstalledColor: UInt64 = 0u64
    @When[arch != "aarch64"]
    public var reservedLock: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
    @When[arch == "aarch64" && os != "macOS" && os != "iOS"]
    public var reservedLock: VArray<UInt64, $6> = VArray<UInt64, $6>(repeat: 0u64)
    @When[arch == "aarch64" && (os == "macOS" || os == "iOS")]
    public var reservedLock: VArray<UInt64, $8> = VArray<UInt64, $8>(repeat: 0u64)
    public var basePointers: VArray<UInt64, $32> = VArray<UInt64, $32>(repeat: 0u64)
    public var current: UInt64 = Z_STORE_BARRIER_BUFFER_BYTES

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func create(initialColor: UInt64): ZStoreBarrierBuffer {
        var b = ZStoreBarrierBuffer()
        b.current = Z_STORE_BARRIER_BUFFER_BYTES
        b.lastProcessedColor = initialColor
        b.lastInstalledColor = initialColor
        return b
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isEmpty(): Bool {
        return current >= Z_STORE_BARRIER_BUFFER_BYTES
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isFull(): Bool {
        return current == 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func pendingCount(): UInt64 {
        return (Z_STORE_BARRIER_BUFFER_BYTES - current) >> 4u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func clear(): Unit {
        current = Z_STORE_BARRIER_BUFFER_BYTES
    }
}

public const Z_STORE_BARRIER_BUFFER_STRUCT_BYTES: Int64 = Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET + 8

// Compiler-visible StoreBarrierBuffer ABI layout globals (CompilerCalls.cpp:102-106).
// Literal initializers keep every non-zero global in `.data` under `--freestanding`
// (which prunes package-init hooks).
@When[arch != "aarch64"]
public var g_cjStoreBarrierBufferCurrentOffset: UInt64 = 824u64
@When[arch == "aarch64" && os != "macOS" && os != "iOS"]
public var g_cjStoreBarrierBufferCurrentOffset: UInt64 = 832u64
@When[arch == "aarch64" && (os == "macOS" || os == "iOS")]
public var g_cjStoreBarrierBufferCurrentOffset: UInt64 = 848u64
public var g_cjStoreBarrierBufferBufferOffset: UInt64 = 0u64
public var g_cjStoreBarrierEntrySize: UInt64 = 16u64
public var g_cjStoreBarrierEntryPOffset: UInt64 = 0u64
public var g_cjStoreBarrierEntryPrevOffset: UInt64 = 8u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferCreate(initialColor: UInt64): CPointer<ZStoreBarrierBuffer> {
    let raw = zRawCallocBytes(1u64, UInt64(Z_STORE_BARRIER_BUFFER_STRUCT_BYTES))
    if (raw.isNull()) {
        return CPointer<ZStoreBarrierBuffer>()
    }
    let metaPtr = CPointer<UInt64>(unsafe { raw + 512 })
    unsafe {
        metaPtr.write(0, initialColor)
        metaPtr.write(1, initialColor)
        CPointer<UInt64>(raw + Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET).write(Z_STORE_BARRIER_BUFFER_BYTES)
    }
    return CPointer<ZStoreBarrierBuffer>(raw)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferDestroy(bufPtr: CPointer<ZStoreBarrierBuffer>): Unit {
    if (!bufPtr.isNull()) {
        zRawFreeBytes(CPointer<UInt8>(bufPtr))
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferCurrent(bufPtr: CPointer<ZStoreBarrierBuffer>): UInt64 {
    if (bufPtr.isNull()) {
        return Z_STORE_BARRIER_BUFFER_BYTES
    }
    let curPtr = CPointer<UInt64>(unsafe { CPointer<UInt8>(bufPtr) + Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET })
    return unsafe { curPtr.read(0) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferPending(bufPtr: CPointer<ZStoreBarrierBuffer>): UInt64 {
    let cur = zStoreBarrierBufferCurrent(bufPtr)
    if (cur >= Z_STORE_BARRIER_BUFFER_BYTES) {
        return 0u64
    }
    return (Z_STORE_BARRIER_BUFFER_BYTES - cur) >> 4u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferTryPush(
    bufPtr: CPointer<ZStoreBarrierBuffer>,
    slotPtr: UInt64,
    prev: ZPointer
): Bool {
    if (bufPtr.isNull()) {
        return false
    }
    let curPtr = CPointer<UInt64>(unsafe { CPointer<UInt8>(bufPtr) + Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET })
    let cur = unsafe { curPtr.read(0) }
    if (cur < Z_STORE_BARRIER_ENTRY_SIZE) {
        return false
    }
    let nextByteOffset = cur - Z_STORE_BARRIER_ENTRY_SIZE
    let idx = Int64(nextByteOffset >> 4u64)
    let entryBase = CPointer<ZStoreBarrierEntry>(CPointer<UInt8>(bufPtr))
    var e = ZStoreBarrierEntry()
    e.slotPtr = slotPtr
    e.prev = prev.raw
    unsafe {
        entryBase.write(idx, e)
        curPtr.write(0, nextByteOffset)
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferPop(bufPtr: CPointer<ZStoreBarrierBuffer>): ZStoreBarrierPopResult {
    var res = ZStoreBarrierPopResult()
    if (bufPtr.isNull()) {
        return res
    }
    let curPtr = CPointer<UInt64>(unsafe { CPointer<UInt8>(bufPtr) + Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET })
    let cur = unsafe { curPtr.read(0) }
    if (cur >= Z_STORE_BARRIER_BUFFER_BYTES) {
        return res
    }
    let idx = Int64(cur >> 4u64)
    let entryBase = CPointer<ZStoreBarrierEntry>(CPointer<UInt8>(bufPtr))
    res.ok = true
    res.entry = unsafe { entryBase.read(idx) }
    unsafe { curPtr.write(0, cur + Z_STORE_BARRIER_ENTRY_SIZE) }
    return res
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferClear(bufPtr: CPointer<ZStoreBarrierBuffer>): Unit {
    if (bufPtr.isNull()) {
        return
    }
    let curPtr = CPointer<UInt64>(unsafe { CPointer<UInt8>(bufPtr) + Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET })
    unsafe { curPtr.write(0, Z_STORE_BARRIER_BUFFER_BYTES) }
}

// Scalar access for callers holding a raw buffer pointer.
public const Z_NATIVE_STORE_BARRIER_CURRENT_OFFSET: Int64 = Z_STORE_BARRIER_BUFFER_CURRENT_OFFSET
public const Z_NATIVE_STORE_BARRIER_BUFFER_BYTES: UInt64 = 512u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferLiveCurrent(raw: CPointer<UInt8>): UInt64 {
    if (raw.isNull()) { return Z_NATIVE_STORE_BARRIER_BUFFER_BYTES }
    return unsafe { CPointer<UInt64>(raw + Z_NATIVE_STORE_BARRIER_CURRENT_OFFSET).read() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferLivePending(raw: CPointer<UInt8>): UInt64 {
    let cur = zStoreBarrierBufferLiveCurrent(raw)
    return if (cur >= Z_NATIVE_STORE_BARRIER_BUFFER_BYTES) { 0u64 } else {
        (Z_NATIVE_STORE_BARRIER_BUFFER_BYTES - cur) >> 4u64
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferLiveTryPush(raw: CPointer<UInt8>, slotPtr: UInt64, prev: UInt64): UInt64 {
    if (raw.isNull()) { return 0u64 }
    let currentPtr = CPointer<UInt64>(unsafe { raw + Z_NATIVE_STORE_BARRIER_CURRENT_OFFSET })
    let cur = unsafe { currentPtr.read() }
    if (cur < Z_STORE_BARRIER_ENTRY_SIZE || cur > Z_NATIVE_STORE_BARRIER_BUFFER_BYTES) { return 0u64 }
    let next = cur - Z_STORE_BARRIER_ENTRY_SIZE
    let entry = CPointer<UInt64>(unsafe { raw + Int64(next) })
    unsafe {
        entry.write(0, slotPtr)
        entry.write(1, prev)
        currentPtr.write(0, next)
    }
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferLivePop(raw: CPointer<UInt8>, slotOut: CPointer<UInt64>,
    prevOut: CPointer<UInt64>): UInt64 {
    if (raw.isNull() || slotOut.isNull() || prevOut.isNull()) { return 0u64 }
    let currentPtr = CPointer<UInt64>(unsafe { raw + Z_NATIVE_STORE_BARRIER_CURRENT_OFFSET })
    let cur = unsafe { currentPtr.read() }
    if (cur >= Z_NATIVE_STORE_BARRIER_BUFFER_BYTES) { return 0u64 }
    let entry = CPointer<UInt64>(unsafe { raw + Int64(cur) })
    unsafe {
        slotOut.write(0, entry.read(0))
        prevOut.write(0, entry.read(1))
        currentPtr.write(0, cur + Z_STORE_BARRIER_ENTRY_SIZE)
    }
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferLiveClear(raw: CPointer<UInt8>): UInt64 {
    if (!raw.isNull()) {
        unsafe { CPointer<UInt64>(raw + Z_NATIVE_STORE_BARRIER_CURRENT_OFFSET).write(0,
            Z_NATIVE_STORE_BARRIER_BUFFER_BYTES) }
        return 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zStoreBarrierBufferLiveInstallColor(raw: CPointer<UInt8>, color: UInt64): UInt64 {
    if (!raw.isNull()) {
        let meta = CPointer<UInt64>(unsafe { raw + 512 })
        unsafe {
            meta.write(0, color)
            meta.write(1, color)
        }
        return 1u64
    }
    return 0u64
}

// =============================================================================
// ZBarrier Fast-Path Predicates (zBarrier.inline.hpp:59-104, 201-235)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierIsLoadGoodOrNullFastPath(ptr: ZPointer, cfg: ZColorState): Bool {
    return cfg.isLoadGoodOrNull(ptr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierIsMarkGoodFastPath(ptr: ZPointer, cfg: ZColorState): Bool {
    return cfg.isMarkGood(ptr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierIsMarkYoungGoodFastPath(ptr: ZPointer, cfg: ZColorState): Bool {
    return cfg.isLoadGood(ptr) && cfg.isMarkedYoung(ptr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierIsFinalizableGoodFastPath(ptr: ZPointer, cfg: ZColorState): Bool {
    return cfg.isLoadGood(ptr) && cfg.isMarkedAnyOld(ptr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierIsStoreGoodFastPath(ptr: ZPointer, cfg: ZColorState): Bool {
    return cfg.isStoreGood(ptr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierIsStoreGoodOrNullFastPath(ptr: ZPointer, cfg: ZColorState): Bool {
    return cfg.isStoreGoodOrNull(ptr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierIsStoreGoodOrNullAnyFastPath(ptr: ZPointer, cfg: ZColorState): Bool {
    return ptr.isNullAny() || !cfg.isStoreBad(ptr)
}

// Raw-mask forms used by the C++ barrier inline fast paths. They avoid passing
// the value-type ZColorState across the ABI and preserve the C++ global color
// state as the single source of truth.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierLiveIsLoadGoodOrNull(raw: UInt64, loadBadMask: UInt64): UInt64 {
    return if ((raw & loadBadMask) == 0u64) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierLiveIsMarkGood(raw: UInt64, markBadMask: UInt64): UInt64 {
    return if (raw != 0u64 && (raw & markBadMask) == 0u64) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierLiveIsStoreGood(raw: UInt64, storeBadMask: UInt64): UInt64 {
    return if (raw != 0u64 && (raw & storeBadMask) == 0u64) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierLiveIsMarkYoungGood(raw: UInt64, loadBadMask: UInt64,
    markedYoungMask: UInt64): UInt64 {
    return if (raw != 0u64 && (raw & loadBadMask) == 0u64 && (raw & markedYoungMask) != 0u64) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierLiveIsFinalizableGood(raw: UInt64, loadBadMask: UInt64,
    markedOldFinalizableMask: UInt64): UInt64 {
    return if (raw != 0u64 && (raw & loadBadMask) == 0u64 && (raw & markedOldFinalizableMask) != 0u64) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierLiveLoadAtomic(slot: CPointer<UInt64>): UInt64 {
    return zxLoadU64(slot)
}

// =============================================================================
// ZBarrier::remap_generation (zBarrier.inline.hpp:255-274; HotSpot :110-130)
// Determines whether a load-bad pointer belongs to young or old relocation.
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierRemapGeneration(
    ptr: ZPointer,
    youngForwardingTable: ZForwardingTable,
    cfg: ZColorState
): UInt8 {
    if (cfg.isOldLoadGood(ptr)) {
        return Z_GEN_YOUNG
    }
    if (cfg.isYoungLoadGood(ptr)) {
        return Z_GEN_OLD
    }
    if ((ptr.raw & Z_POINTER_REMEMBERED_MASK) == Z_POINTER_REMEMBERED_MASK) {
        return Z_GEN_OLD
    }
    let unsafeAddr = cfg.uncolorUnsafe(ptr)
    if (!youngForwardingTable.get(unsafeAddr, cfg).isNull()) {
        return Z_GEN_YOUNG
    }
    return Z_GEN_OLD
}

// =============================================================================
// ZBarrier::self_heal (zBarrier.inline.hpp:348-371; HotSpot :72-105)
// Lock-free CAS healing loop that never overwrites a slot already healed to good.
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierSelfHealLoadGood(
    slot: CPointer<UInt64>,
    observed: ZPointer,
    healPtr: ZPointer,
    allowNull: Bool,
    cfg: ZColorState
): Bool {
    if (slot.isNull()) {
        return false
    }
    if (!allowNull && healPtr.isNullAny() && !observed.isNullAny()) {
        return false
    }
    var cur = observed
    while (true) {
        let prevRaw = zxCasU64(slot, cur.raw, healPtr.raw)
        if (prevRaw == cur.raw) {
            return true
        }
        let prev = ZPointer.make(prevRaw)
        if (zBarrierIsLoadGoodOrNullFastPath(prev, cfg)) {
            return false
        }
        cur = prev
    }
    return false
}

// Mark-good CAS self-heal (HotSpot zBarrier.inline.hpp:72-105, is_mark_good_fast_path):
// retries when another barrier only upgraded the slot to load-good (still mark-bad),
// and stops if a concurrent writer stored a mark-good value or raw/colored null.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierSelfHealMarkGood(
    slot: CPointer<UInt64>,
    observed: ZPointer,
    healPtr: ZPointer,
    allowNull: Bool,
    cfg: ZColorState
): Bool {
    if (slot.isNull()) {
        return false
    }
    if (!allowNull && healPtr.isNullAny() && !observed.isNullAny()) {
        return false
    }
    var cur = observed
    while (true) {
        let prevRaw = zxCasU64(slot, cur.raw, healPtr.raw)
        if (prevRaw == cur.raw) {
            return true
        }
        let prev = ZPointer.make(prevRaw)
        if (cfg.isMarkGoodOrNull(prev)) {
            return false
        }
        cur = prev
    }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierSelfHealStoreGood(
    slot: CPointer<UInt64>,
    observed: ZPointer,
    healPtr: ZPointer,
    cfg: ZColorState
): Bool {
    if (slot.isNull()) {
        return false
    }
    var cur = observed
    while (true) {
        let prevRaw = zxCasU64(slot, cur.raw, healPtr.raw)
        if (prevRaw == cur.raw) {
            return true
        }
        let prev = ZPointer.make(prevRaw)
        if (zBarrierIsStoreGoodFastPath(prev, cfg)) {
            return false
        }
        cur = prev
    }
    return false
}

// =============================================================================
// Load Barrier Fast Path + Remap / Self-Heal Slow Path
// (zBarrier.inline.hpp:319-431; HotSpot :319-468)
// =============================================================================

// Resolves a load-bad pointer via young/old forwarding tables (remap without copy).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierMakeLoadGoodNoRelocate(
    ptr: ZPointer,
    youngFwd: ZForwardingTable,
    oldFwd: ZForwardingTable,
    cfg: ZColorState
): ZAddress {
    if (ptr.isNullAny()) {
        return ZAddress.nullAddr()
    }
    if (cfg.isLoadGoodOrNull(ptr)) {
        return cfg.uncolor(ptr)
    }
    let gen = zBarrierRemapGeneration(ptr, youngFwd, cfg)
    let unsafeAddr = cfg.uncolorUnsafe(ptr)
    let fwdPtr = if (gen == Z_GEN_YOUNG) {
        youngFwd.get(unsafeAddr, cfg)
    } else {
        oldFwd.get(unsafeAddr, cfg)
    }
    if (!fwdPtr.isNull()) {
        let fwd = unsafe { fwdPtr.read() }
        let (toAddr, _) = fwd.findAddress(unsafeAddr, cfg)
        if (!toAddr.isNull()) {
            return toAddr
        }
    }
    return ZAddress.make(unsafeAddr.raw)
}

// Full load barrier entry: atomic load -> fast-path mask check -> remap + self-heal.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierLoadOnOopField(
    slot: CPointer<UInt64>,
    youngFwd: ZForwardingTable,
    oldFwd: ZForwardingTable,
    cfg: ZColorState
): ZAddress {
    if (slot.isNull()) {
        return ZAddress.nullAddr()
    }
    let o = ZPointer.make(atomicLoadU64(slot, MEMORY_ORDER_RELAXED))
    if (zBarrierIsLoadGoodOrNullFastPath(o, cfg)) {
        return cfg.uncolor(o)
    }
    let goodAddr = zBarrierMakeLoadGoodNoRelocate(o, youngFwd, oldFwd, cfg)
    let healPtr = cfg.loadGood(goodAddr, o)
    let _ = zBarrierSelfHealLoadGood(slot, o, healPtr, false, cfg)
    return goodAddr
}

// =============================================================================
// Store Barrier Fast Path + Buffered Slow-Path Enqueue
// (zBarrier.inline.hpp:287-317; HotSpot :695-727)
// Returns:
//   0 = fast path hit (already store-good / store-good-or-null)
//   1 = buffered into ZStoreBarrierBuffer (mutator continues without slow-path flush)
//   2 = buffer full (caller must flush ZStoreBarrierBuffer on slow path)
// =============================================================================

public const Z_STORE_BARRIER_FAST_HIT: UInt8 = 0u8
public const Z_STORE_BARRIER_BUFFERED: UInt8 = 1u8
public const Z_STORE_BARRIER_NEEDS_FLUSH: UInt8 = 2u8

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierStoreFastOnHeapOopField(
    slot: CPointer<UInt64>,
    heal: Bool,
    bufPtr: CPointer<ZStoreBarrierBuffer>,
    cfg: ZColorState
): UInt8 {
    if (slot.isNull()) {
        return Z_STORE_BARRIER_FAST_HIT
    }
    let prev = ZPointer.make(atomicLoadU64(slot, MEMORY_ORDER_RELAXED))
    let isGood = if (heal) {
        zBarrierIsStoreGoodFastPath(prev, cfg)
    } else {
        zBarrierIsStoreGoodOrNullFastPath(prev, cfg)
    }
    if (isGood) {
        return Z_STORE_BARRIER_FAST_HIT
    }
    if (bufPtr.isNull()) {
        return Z_STORE_BARRIER_NEEDS_FLUSH
    }
    if (zStoreBarrierBufferTryPush(bufPtr, zU64PtrToU64(slot), prev)) {
        return Z_STORE_BARRIER_BUFFERED
    }
    return Z_STORE_BARRIER_NEEDS_FLUSH
}

// Color helper for remembered-set scan barrier (zBarrier.inline.hpp:117-123)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zBarrierColorRemsetGood(
    addr: ZAddress,
    prev: ZPointer,
    pageTable: ZPageTable,
    cfg: ZColorState
): ZPointer {
    if (addr.isNull()) {
        return cfg.markGood(addr, prev)
    }
    let pagePtr = pageTable.get(addr, cfg)
    if (!pagePtr.isNull()) {
        let page = unsafe { pagePtr.read() }
        if (page.isYoung()) {
            return cfg.markGood(addr, prev)
        }
    }
    return cfg.markYoungGood(addr, prev)
}
