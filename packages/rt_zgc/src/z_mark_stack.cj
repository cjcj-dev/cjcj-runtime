// Pure-Cangjie ZGC Striped Mark Stack Entries, Contiguous Chunks & Per-Thread Stacks
//
// HotSpot ZGC anchors:
//   - reference/jdk/src/hotspot/share/gc/z/zMarkStackEntry.hpp:30-140
//   - reference/jdk/src/hotspot/share/gc/z/zMarkStack.hpp:34-135
//   - reference/jdk/src/hotspot/share/gc/z/zMarkStack.cpp:33-125
//   - reference/jdk/src/hotspot/share/gc/z/zGlobals.hpp:73-84
//
// Cangjie C++ ZGC runtime anchors:
//   - runtime/src/Heap/z/zMarkStackEntry.hpp:18-153
//     (Note Cangjie extension: bits 30..31 encode ArrayLayout for pair-word slice arrays,
//      leaving bits 2..29 as 28-bit partial array length vs HotSpot's 30-bit length.)
//   - runtime/src/Heap/z/zMarkStack.hpp:32-191
//   - runtime/src/Heap/z/zMarkStack.inline.hpp:12-167
//   - runtime/src/Heap/z/zMarkStack.cpp:27-120

package rt_zgc

import rt_mem.*

// =============================================================================
// ZMarkStackEntry: 64-bit Bitfield Layout (zMarkStackEntry.hpp:23-153)
//
// Object entry:
//   bit  0     : finalizable (1b)
//   bit  1     : partial_array = 0 (1b)
//   bit  2     : follow (1b)
//   bit  3     : inc_live (1b)
//   bit  4     : mark (1b)
//   bits 5..63 : object_address (59b, carries ZAddress::offset)
//
// Partial array entry:
//   bit  0     : finalizable (1b)
//   bit  1     : partial_array = 1 (1b)
//   bits 2..29 : partial_array_length (28b)
//   bits 30..31: partial_array_layout (2b: Contiguous=0, PairFirstWord=1, PairSecondWord=2)
//   bits 32..63: partial_array_offset (32b)
// =============================================================================

public const Z_MARK_ARRAY_CONTIGUOUS: UInt8 = 0u8
public const Z_MARK_ARRAY_PAIR_FIRST_WORD: UInt8 = 1u8
public const Z_MARK_ARRAY_PAIR_SECOND_WORD: UInt8 = 2u8

public const Z_MARK_ENTRY_FINALIZABLE_BIT: UInt64 = 1u64 << 0u64
public const Z_MARK_ENTRY_PARTIAL_ARRAY_BIT: UInt64 = 1u64 << 1u64
public const Z_MARK_ENTRY_FOLLOW_BIT: UInt64 = 1u64 << 2u64
public const Z_MARK_ENTRY_INC_LIVE_BIT: UInt64 = 1u64 << 3u64
public const Z_MARK_ENTRY_MARK_BIT: UInt64 = 1u64 << 4u64

public const Z_MARK_ENTRY_OBJ_ADDR_SHIFT: UInt64 = 5u64
public const Z_MARK_ENTRY_OBJ_ADDR_MASK: UInt64 = (1u64 << 59u64) - 1u64

public const Z_MARK_ENTRY_PARR_LEN_SHIFT: UInt64 = 2u64
public const Z_MARK_ENTRY_PARR_LEN_MASK: UInt64 = (1u64 << 28u64) - 1u64
public const Z_MARK_ENTRY_PARR_LAYOUT_SHIFT: UInt64 = 30u64
public const Z_MARK_ENTRY_PARR_LAYOUT_MASK: UInt64 = 3u64
public const Z_MARK_ENTRY_PARR_OFF_SHIFT: UInt64 = 32u64
public const Z_MARK_ENTRY_PARR_OFF_MASK: UInt64 = (1u64 << 32u64) - 1u64

public const Z_MARK_MAX_PARTIAL_ARRAY_LENGTH: UInt64 = Z_MARK_ENTRY_PARR_LEN_MASK

public struct ZMarkStackEntry {
    public var entry: UInt64 = 0u64

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func fromRaw(rawVal: UInt64): ZMarkStackEntry {
        var e = ZMarkStackEntry()
        e.entry = rawVal
        return e
    }

    // Object entry constructor (zMarkStackEntry.hpp:91-97)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func forObject(
        objectOffset: UInt64,
        mark: Bool,
        incLive: Bool,
        follow: Bool,
        finalizable: Bool
    ): ZMarkStackEntry {
        var bits: UInt64 = (objectOffset & Z_MARK_ENTRY_OBJ_ADDR_MASK) << Z_MARK_ENTRY_OBJ_ADDR_SHIFT
        if (mark) { bits = bits | Z_MARK_ENTRY_MARK_BIT }
        if (incLive) { bits = bits | Z_MARK_ENTRY_INC_LIVE_BIT }
        if (follow) { bits = bits | Z_MARK_ENTRY_FOLLOW_BIT }
        if (finalizable) { bits = bits | Z_MARK_ENTRY_FINALIZABLE_BIT }
        return ZMarkStackEntry.fromRaw(bits)
    }

    // Partial array entry constructor (zMarkStackEntry.hpp:99-105)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public static func forPartialArray(
        arrayOffset: UInt64,
        arrayLength: UInt64,
        finalizable: Bool,
        layout: UInt8
    ): ZMarkStackEntry {
        var bits: UInt64 = ((arrayOffset & Z_MARK_ENTRY_PARR_OFF_MASK) << Z_MARK_ENTRY_PARR_OFF_SHIFT) |
            ((UInt64(layout) & Z_MARK_ENTRY_PARR_LAYOUT_MASK) << Z_MARK_ENTRY_PARR_LAYOUT_SHIFT) |
            ((arrayLength & Z_MARK_ENTRY_PARR_LEN_MASK) << Z_MARK_ENTRY_PARR_LEN_SHIFT) |
            Z_MARK_ENTRY_PARTIAL_ARRAY_BIT
        if (finalizable) { bits = bits | Z_MARK_ENTRY_FINALIZABLE_BIT }
        return ZMarkStackEntry.fromRaw(bits)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func raw(): UInt64 { return entry }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isFinalizable(): Bool { return (entry & Z_MARK_ENTRY_FINALIZABLE_BIT) != 0u64 }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isPartialArray(): Bool { return (entry & Z_MARK_ENTRY_PARTIAL_ARRAY_BIT) != 0u64 }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isFollow(): Bool { return (entry & Z_MARK_ENTRY_FOLLOW_BIT) != 0u64 }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isIncLive(): Bool { return (entry & Z_MARK_ENTRY_INC_LIVE_BIT) != 0u64 }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isMark(): Bool { return (entry & Z_MARK_ENTRY_MARK_BIT) != 0u64 }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func objectAddress(): UInt64 {
        return (entry >> Z_MARK_ENTRY_OBJ_ADDR_SHIFT) & Z_MARK_ENTRY_OBJ_ADDR_MASK
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func partialArrayOffset(): UInt64 {
        return (entry >> Z_MARK_ENTRY_PARR_OFF_SHIFT) & Z_MARK_ENTRY_PARR_OFF_MASK
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func partialArrayLength(): UInt64 {
        return (entry >> Z_MARK_ENTRY_PARR_LEN_SHIFT) & Z_MARK_ENTRY_PARR_LEN_MASK
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func partialArrayLayout(): UInt8 {
        return UInt8((entry >> Z_MARK_ENTRY_PARR_LAYOUT_SHIFT) & Z_MARK_ENTRY_PARR_LAYOUT_MASK)
    }
}

// =============================================================================
// ZMarkStripeStack: Single-Allocation Contiguous Chunk (Header + Attached Entries)
// (zMarkStack.hpp:34-60, zMarkStack.cpp:27-60; HotSpot zMarkStack.cpp:33-47)
// =============================================================================

public const Z_MARK_STACK_FIRST_CAPACITY: UInt64 = 128u64
public const Z_MARK_STACK_REGULAR_CAPACITY: UInt64 = 512u64
public const Z_MARK_STACK_HEADER_BYTES: UInt64 = 16u64 // top(8B) + capacity(8B)

@C
public struct ZMarkStripeStack {
    public var top: UInt64 = 0u64
    public var capacity: UInt64 = 0u64
    // Attached ZMarkStackEntry[capacity] array starts immediately at byte offset 16.
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackPtrToU64(s: CPointer<ZMarkStripeStack>): UInt64 {
    return UInt64(s.toUIntNative())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zU64ToMarkStackPtr(raw: UInt64): CPointer<ZMarkStripeStack> {
    if (raw == 0u64) {
        return CPointer<ZMarkStripeStack>()
    }
    return CPointer<ZMarkStripeStack>(zU64ToBytePtr(raw))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackEntriesPtr(stackPtr: CPointer<ZMarkStripeStack>): CPointer<UInt64> {
    return CPointer<UInt64>(unsafe { CPointer<UInt8>(stackPtr) + Int64(Z_MARK_STACK_HEADER_BYTES) })
}

const Z_MARK_STRIPE_STACK_HDR_BYTES: UInt64 = 16u64
const Z_MARK_STACK_LIST_NODE_BYTES: UInt64 = 16u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackCreate(firstStack: Bool): CPointer<ZMarkStripeStack> {
    let cap = if (firstStack) { Z_MARK_STACK_FIRST_CAPACITY } else { Z_MARK_STACK_REGULAR_CAPACITY }
    let hdrBytes = Z_MARK_STRIPE_STACK_HDR_BYTES
    let totalBytes = hdrBytes + cap * 8u64
    let raw = zRawCallocBytes(1u64, totalBytes)
    if (raw.isNull()) {
        return CPointer<ZMarkStripeStack>()
    }
    let stackPtr = CPointer<ZMarkStripeStack>(raw)
    var hdr = ZMarkStripeStack()
    hdr.top = 0u64
    hdr.capacity = cap
    unsafe { stackPtr.write(0, hdr) }
    return stackPtr
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackDestroy(stackPtr: CPointer<ZMarkStripeStack>): Unit {
    if (!stackPtr.isNull()) {
        // Keep the C ABI pointer value intact across the typed-pointer boundary.
        zRawFreeBytes(zU64ToBytePtr(zMarkStackPtrToU64(stackPtr)))
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackIsEmpty(stackPtr: CPointer<ZMarkStripeStack>): Bool {
    return stackPtr.isNull() || unsafe { CPointer<UInt64>(stackPtr).read(0) } == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackIsFull(stackPtr: CPointer<ZMarkStripeStack>): Bool {
    if (stackPtr.isNull()) { return true }
    let words = CPointer<UInt64>(stackPtr)
    return unsafe { words.read(0) >= words.read(1) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackSize(stackPtr: CPointer<ZMarkStripeStack>): UInt64 {
    return if (stackPtr.isNull()) { 0u64 } else { unsafe { CPointer<UInt64>(stackPtr).read(0) } }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackCapacity(stackPtr: CPointer<ZMarkStripeStack>): UInt64 {
    return if (stackPtr.isNull()) { 0u64 } else { unsafe { CPointer<UInt64>(stackPtr).read(1) } }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackPush(stackPtr: CPointer<ZMarkStripeStack>, entry: ZMarkStackEntry): Bool {
    if (stackPtr.isNull()) { return false }
    var hdr = unsafe { stackPtr.read() }
    if (hdr.top >= hdr.capacity) {
        return false
    }
    let entries = zMarkStackEntriesPtr(stackPtr)
    unsafe { entries.write(Int64(hdr.top), entry.raw()) }
    hdr.top = hdr.top + 1u64
    unsafe { stackPtr.write(0, hdr) }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackPop(stackPtr: CPointer<ZMarkStripeStack>): (Bool, ZMarkStackEntry) {
    if (stackPtr.isNull()) { return (false, ZMarkStackEntry()) }
    var hdr = unsafe { stackPtr.read() }
    if (hdr.top == 0u64) {
        return (false, ZMarkStackEntry())
    }
    hdr.top = hdr.top - 1u64
    let entries = zMarkStackEntriesPtr(stackPtr)
    let rawVal = unsafe { entries.read(Int64(hdr.top)) }
    unsafe { stackPtr.write(0, hdr) }
    return (true, ZMarkStackEntry.fromRaw(rawVal))
}

// Scalar ABI forms for the C++ MarkStripeStack hot path. Tuple returns are
// convenient inside Cangjie but are not a stable C++ call boundary.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackPushRaw(stackPtr: CPointer<ZMarkStripeStack>, rawEntry: UInt64): Bool {
    if (stackPtr.isNull()) { return false }
    let words = CPointer<UInt64>(stackPtr)
    let top = unsafe { words.read(0) }
    if (top >= unsafe { words.read(1) }) { return false }
    unsafe {
        zMarkStackEntriesPtr(stackPtr).write(Int64(top), rawEntry)
        words.write(0, top + 1u64)
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackPopRaw(stackPtr: CPointer<ZMarkStripeStack>, outEntry: CPointer<UInt64>): Bool {
    if (stackPtr.isNull()) { return false }
    let words = CPointer<UInt64>(stackPtr)
    let top = unsafe { words.read(0) }
    if (top == 0u64) { return false }
    let raw = unsafe { zMarkStackEntriesPtr(stackPtr).read(Int64(top - 1u64)) }
    unsafe { words.write(0, top - 1u64) }
    if (!outEntry.isNull()) { unsafe { outEntry.write(0, raw) } }
    return true
}

// Scalar-address ABI shims for C++ callers. CPointer<ZMarkStripeStack> carries
// a two-word Cangjie ABI representation; expose only the raw address across the
// native boundary so C++ cannot accidentally pass or consume the metadata word.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackCreateAbi(firstStack: Bool): UInt64 {
    return zMarkStackPtrToU64(zMarkStackCreate(firstStack))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackDestroyAbi(stackRaw: UInt64): UInt64 {
    if (stackRaw != 0u64) {
        unsafe { free(zU64ToBytePtr(stackRaw)) }
    }
    return stackRaw
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackIsEmptyAbi(stackRaw: UInt64): UInt64 {
    return if (zMarkStackIsEmpty(zU64ToMarkStackPtr(stackRaw))) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackIsFullAbi(stackRaw: UInt64): UInt64 {
    return if (zMarkStackIsFull(zU64ToMarkStackPtr(stackRaw))) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackSizeAbi(stackRaw: UInt64): UInt64 {
    return zMarkStackSize(zU64ToMarkStackPtr(stackRaw))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackCapacityAbi(stackRaw: UInt64): UInt64 {
    return zMarkStackCapacity(zU64ToMarkStackPtr(stackRaw))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackPushAbi(stackRaw: UInt64, rawEntry: UInt64): UInt64 {
    return if (zMarkStackPushRaw(zU64ToMarkStackPtr(stackRaw), rawEntry)) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackPopAbi(stackRaw: UInt64, outEntry: CPointer<UInt64>): UInt64 {
    return if (zMarkStackPopRaw(zU64ToMarkStackPtr(stackRaw), outEntry)) { 1u64 } else { 0u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackEntryObjectRaw(objectAddress: UInt64, mark: Bool, incLive: Bool,
    follow: Bool, finalizable: Bool): UInt64 {
    return ZMarkStackEntry.forObject(objectAddress, mark, incLive, follow, finalizable).raw()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackEntryPartialRaw(arrayOffset: UInt64, arrayLength: UInt64,
    finalizable: Bool, layout: UInt8): UInt64 {
    return ZMarkStackEntry.forPartialArray(arrayOffset, arrayLength, finalizable, layout).raw()
}

// =============================================================================
// Lock-Free Chunk List & Per-Stripe Published / Overflowed Lists
// (zMarkStack.hpp:62-110, zMarkStack.cpp:62-120; HotSpot zMarkStack.cpp:75-125)
// =============================================================================

@C
public struct ZMarkStackListNode {
    public var stackRaw: UInt64 = 0u64
    public var nextRaw: UInt64 = 0u64
}

public const Z_MARK_STACK_LIST_LOCK_OFFSET: Int64 = 16
public const Z_MARK_STRIPE_OVERFLOWED_OFFSET: Int64 = 24

@C
public struct ZMarkStripeStackList {
    public var headRaw: UInt64 = 0u64       // offset 0 (8B)
    public var length: Int64 = 0            // offset 8 (8B)
    public var lock: SpinLock = SpinLock()  // offset 16 (4B, rt_mem TTAS SpinLock)
    public var _pad: UInt32 = 0u32          // offset 20 (4B)

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isEmpty(): Bool {
        return headRaw == 0u64
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func count(): UInt64 {
        if (length <= 0) { return 0u64 }
        return UInt64(length)
    }

    // zMarkStack.cpp:68-82
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func push(stackPtr: CPointer<ZMarkStripeStack>): Bool {
        if (stackPtr.isNull()) { return false }
        let rawNode = zRawCallocBytes(1u64, Z_MARK_STACK_LIST_NODE_BYTES)
        if (rawNode.isNull()) { return false }
        let nodePtr = CPointer<ZMarkStackListNode>(rawNode)
        var node = ZMarkStackListNode()
        node.stackRaw = zMarkStackPtrToU64(stackPtr)
        node.nextRaw = headRaw
        unsafe { nodePtr.write(node) }
        headRaw = UInt64(rawNode.toUIntNative())
        length = length + 1
        return true
    }

    // zMarkStack.cpp:84-115 (caller holds the owning list spinlock during node reclamation)
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func pop(): CPointer<ZMarkStripeStack> {
        if (headRaw == 0u64) {
            return CPointer<ZMarkStripeStack>()
        }
        let nodePtr = CPointer<ZMarkStackListNode>(zU64ToBytePtr(headRaw))
        let node = unsafe { nodePtr.read() }
        headRaw = node.nextRaw
        length = length - 1
        zRawFreeBytes(CPointer<UInt8>(nodePtr))
        return zU64ToMarkStackPtr(node.stackRaw)
    }
}

// Concurrent SpinLock-guarded operations on `CPointer<ZMarkStripeStackList>`
// (headRaw @ 0, length @ 8, rt_mem.SpinLock @ 16; size = 24B).
// Serializing list head/node reclamation under the per-list 4B TTAS SpinLock
// completely eliminates concurrent pop-vs-free UAF and ABA hazards without
// requiring GC heap allocation (and preserves lock-free acquire `isEmpty`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackListIsEmptyAtomic(listPtr: CPointer<ZMarkStripeStackList>): Bool {
    if (listPtr.isNull()) { return true }
    let headPtr = CPointer<UInt64>(CPointer<UInt8>(listPtr))
    return atomicLoadAcquireU64(headPtr) == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackListCountAtomic(listPtr: CPointer<ZMarkStripeStackList>): UInt64 {
    if (listPtr.isNull()) { return 0u64 }
    let lenPtr = CPointer<Int64>(unsafe { CPointer<UInt8>(listPtr) + 8 })
    let v = atomicLoadI64(lenPtr, MEMORY_ORDER_ACQUIRE)
    if (v <= 0) { return 0u64 }
    return UInt64(v)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackListPushAtomic(
    listPtr: CPointer<ZMarkStripeStackList>,
    stackPtr: CPointer<ZMarkStripeStack>
): Bool {
    if (listPtr.isNull() || stackPtr.isNull()) { return false }
    let rawNode = zRawCallocBytes(1u64, Z_MARK_STACK_LIST_NODE_BYTES)
    if (rawNode.isNull()) { return false }
    let nodeAddr = UInt64(rawNode.toUIntNative())
    let stackAddr = zMarkStackPtrToU64(stackPtr)
    let listBytes = CPointer<UInt8>(listPtr)
    let headPtr = CPointer<UInt64>(listBytes)
    let lenPtr = CPointer<Int64>(unsafe { listBytes + 8 })
    let lockPtr = CPointer<SpinLock>(unsafe { listBytes + Z_MARK_STACK_LIST_LOCK_OFFSET })
    let nodeU64 = CPointer<UInt64>(rawNode)
    unsafe { nodeU64.write(0, stackAddr) }

    spinLockAcquire(lockPtr)
    let oldHead = atomicLoadU64(headPtr, MEMORY_ORDER_RELAXED)
    unsafe { nodeU64.write(1, oldHead) }
    atomicStoreReleaseU64(headPtr, nodeAddr)
    let oldLen = atomicLoadI64(lenPtr, MEMORY_ORDER_RELAXED)
    atomicStoreI64(lenPtr, oldLen + 1, MEMORY_ORDER_RELEASE)
    spinLockRelease(lockPtr)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStackListPopAtomic(
    listPtr: CPointer<ZMarkStripeStackList>
): CPointer<ZMarkStripeStack> {
    if (listPtr.isNull()) { return CPointer<ZMarkStripeStack>() }
    let listBytes = CPointer<UInt8>(listPtr)
    let headPtr = CPointer<UInt64>(listBytes)
    // Lock-free empty fast path before acquiring SpinLock
    if (atomicLoadAcquireU64(headPtr) == 0u64) {
        return CPointer<ZMarkStripeStack>()
    }
    let lenPtr = CPointer<Int64>(unsafe { listBytes + 8 })
    let lockPtr = CPointer<SpinLock>(unsafe { listBytes + Z_MARK_STACK_LIST_LOCK_OFFSET })

    spinLockAcquire(lockPtr)
    let observed = atomicLoadU64(headPtr, MEMORY_ORDER_RELAXED)
    if (observed == 0u64) {
        spinLockRelease(lockPtr)
        return CPointer<ZMarkStripeStack>()
    }
    let nodeU64 = zU64ToU64Ptr(observed)
    let stackAddr = unsafe { nodeU64.read(0) }
    let nextAddr = unsafe { nodeU64.read(1) }
    atomicStoreReleaseU64(headPtr, nextAddr)
    let oldLen = atomicLoadI64(lenPtr, MEMORY_ORDER_RELAXED)
    atomicStoreI64(lenPtr, oldLen - 1, MEMORY_ORDER_RELEASE)
    spinLockRelease(lockPtr)

    // Safe to free outside lock: node is exclusively unlinked while lock was held
    zRawFreeBytes(zU64ToBytePtr(observed))
    return zU64ToMarkStackPtr(stackAddr)
}

@C
public struct ZMarkStripe {
    public var published: ZMarkStripeStackList = ZMarkStripeStackList()   // offset 0 (24B)
    public var overflowed: ZMarkStripeStackList = ZMarkStripeStackList()  // offset 24 (24B)

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func isEmpty(): Bool {
        return published.isEmpty() && overflowed.isEmpty()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func population(): UInt64 {
        return published.count() + overflowed.count()
    }

    // zMarkStack.inline.hpp:59-68
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func publishStack(stackPtr: CPointer<ZMarkStripeStack>, isPublish: Bool): Bool {
        if (zMarkStackIsEmpty(stackPtr)) {
            return false
        }
        if (isPublish) {
            return published.push(stackPtr)
        }
        return overflowed.push(stackPtr)
    }

    // zMarkStack.cpp:117-120: prefer worker overflowed chunks before published chunks
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func stealStack(): CPointer<ZMarkStripeStack> {
        let ov = overflowed.pop()
        if (!ov.isNull()) {
            return ov
        }
        return published.pop()
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public mut func drainAndDestroyAll(): Unit {
        while (true) {
            let s = stealStack()
            if (s.isNull()) {
                return
            }
            zMarkStackDestroy(s)
        }
    }
}

// =============================================================================
// ZMarkStripeSet: Up to 16 Inline Stripes (Zero Heap Allocation)
// (zMarkStack.hpp:112-143, zMarkStack.inline.hpp:15-32, 88-91)
//
// Layout (784 bytes):
//   offset  0: stripeCount (8B)
//   offset  8: nstripesMask (8B)
//   offset 16: stripes[16] (16 x 48B = 768B)
// Operated via CPointer<ZMarkStripeSet> to avoid VArray bounds-check exception
// allocation inside @NoHeapAlloc and avoid copying 784B by value.
// =============================================================================

public const Z_MARK_STRIPE_SET_STRIPES_OFFSET: Int64 = 16
public const Z_MARK_STRIPE_SET_STRUCT_BYTES: UInt64 = 784u64

@C
public struct ZMarkStripeSet {
    public var stripeCount: UInt64 = 1u64
    public var nstripesMask: UInt64 = 0u64
    public var stripes: VArray<ZMarkStripe, $16> = [
        ZMarkStripe(), ZMarkStripe(), ZMarkStripe(), ZMarkStripe(),
        ZMarkStripe(), ZMarkStripe(), ZMarkStripe(), ZMarkStripe(),
        ZMarkStripe(), ZMarkStripe(), ZMarkStripe(), ZMarkStripe(),
        ZMarkStripe(), ZMarkStripe(), ZMarkStripe(), ZMarkStripe()
    ]

    // zMarkStack.hpp:130: (address >> MARK_STRIPE_SHIFT) & nstripesMask
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func stripeIndexForAddress(addr: UInt64): UInt64 {
        return (addr >> (Z_MARK_STRIPE_SHIFT & 63u64)) & nstripesMask
    }

    // HotSpot zMarkStack.cpp:260-280: natural stripe below spillover_limit,
    // evenly distributed spillover without hardware integer division (zero ArithmeticException).
    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public func stripeIndexForWorker(workerCount: UInt64, workerId: UInt64): UInt64 {
        if (workerCount == 0u64) {
            return 0u64
        }
        let spilloverLimit = workerCount & (!nstripesMask)
        if (workerId < spilloverLimit) {
            return workerId & nstripesMask
        }
        let spilloverWorkers = workerCount - spilloverLimit
        let spilloverId = workerId - spilloverLimit
        var rem = spilloverId * stripeCount
        var q: UInt64 = 0u64
        while (rem >= spilloverWorkers) {
            rem = rem - spilloverWorkers
            q = q + 1u64
        }
        return q & nstripesMask
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStripeSetCreate(nStripes: UInt64): CPointer<ZMarkStripeSet> {
    let raw = zRawCallocBytes(1u64, Z_MARK_STRIPE_SET_STRUCT_BYTES)
    if (raw.isNull()) {
        return CPointer<ZMarkStripeSet>()
    }
    var n = if (nStripes == 0u64) { 1u64 } else { nStripes }
    if (n > Z_MARK_STRIPES_MAX) {
        n = Z_MARK_STRIPES_MAX
    }
    var p: UInt64 = 1u64
    while ((p << 1u64) <= n) {
        p = p << 1u64
    }
    let headerU64 = CPointer<UInt64>(raw)
    unsafe {
        headerU64.write(0, p)
        headerU64.write(1, p - 1u64)
    }
    return CPointer<ZMarkStripeSet>(raw)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStripeSetAt(setPtr: CPointer<ZMarkStripeSet>, stripeId: UInt64): CPointer<ZMarkStripe> {
    if (setPtr.isNull()) {
        return CPointer<ZMarkStripe>()
    }
    let count = unsafe { CPointer<UInt64>(CPointer<UInt8>(setPtr)).read(0) }
    if (stripeId >= count) {
        return CPointer<ZMarkStripe>()
    }
    let base = CPointer<ZMarkStripe>(unsafe { CPointer<UInt8>(setPtr) + Z_MARK_STRIPE_SET_STRIPES_OFFSET })
    return unsafe { base + Int64(stripeId) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStripeSetStripeIndexForAddress(setPtr: CPointer<ZMarkStripeSet>, addr: UInt64): UInt64 {
    if (setPtr.isNull()) { return 0u64 }
    let mask = unsafe { CPointer<UInt64>(CPointer<UInt8>(setPtr)).read(1) }
    return (addr >> (Z_MARK_STRIPE_SHIFT & 63u64)) & mask
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStripeSetIsEmpty(setPtr: CPointer<ZMarkStripeSet>): Bool {
    if (setPtr.isNull()) { return true }
    let count = unsafe { CPointer<UInt64>(CPointer<UInt8>(setPtr)).read(0) }
    let base = CPointer<ZMarkStripe>(unsafe { CPointer<UInt8>(setPtr) + Z_MARK_STRIPE_SET_STRIPES_OFFSET })
    var i: Int64 = 0
    while (i < Int64(count)) {
        let stBytes = CPointer<UInt8>(unsafe { base + i })
        let pubPtr = CPointer<ZMarkStripeStackList>(stBytes)
        let ovPtr = CPointer<ZMarkStripeStackList>(unsafe { stBytes + Z_MARK_STRIPE_OVERFLOWED_OFFSET })
        if (!zMarkStackListIsEmptyAtomic(pubPtr) || !zMarkStackListIsEmptyAtomic(ovPtr)) {
            return false
        }
        i = i + 1
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStripeSetPopulation(setPtr: CPointer<ZMarkStripeSet>): UInt64 {
    if (setPtr.isNull()) { return 0u64 }
    let count = unsafe { CPointer<UInt64>(CPointer<UInt8>(setPtr)).read(0) }
    let base = CPointer<ZMarkStripe>(unsafe { CPointer<UInt8>(setPtr) + Z_MARK_STRIPE_SET_STRIPES_OFFSET })
    var total: UInt64 = 0u64
    var i: Int64 = 0
    while (i < Int64(count)) {
        let stBytes = CPointer<UInt8>(unsafe { base + i })
        let pubPtr = CPointer<ZMarkStripeStackList>(stBytes)
        let ovPtr = CPointer<ZMarkStripeStackList>(unsafe { stBytes + Z_MARK_STRIPE_OVERFLOWED_OFFSET })
        total = total + zMarkStackListCountAtomic(pubPtr) + zMarkStackListCountAtomic(ovPtr)
        i = i + 1
    }
    return total
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStripeSetPublish(
    setPtr: CPointer<ZMarkStripeSet>,
    stripeId: UInt64,
    stackPtr: CPointer<ZMarkStripeStack>,
    isPublish: Bool
): Bool {
    let stPtr = zMarkStripeSetAt(setPtr, stripeId)
    if (stPtr.isNull() || zMarkStackIsEmpty(stackPtr)) { return false }
    let stBytes = CPointer<UInt8>(stPtr)
    let listPtr = if (isPublish) {
        CPointer<ZMarkStripeStackList>(stBytes)
    } else {
        CPointer<ZMarkStripeStackList>(unsafe { stBytes + Z_MARK_STRIPE_OVERFLOWED_OFFSET })
    }
    return zMarkStackListPushAtomic(listPtr, stackPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStripeSetSteal(
    setPtr: CPointer<ZMarkStripeSet>,
    stripeId: UInt64
): CPointer<ZMarkStripeStack> {
    let stPtr = zMarkStripeSetAt(setPtr, stripeId)
    if (stPtr.isNull()) { return CPointer<ZMarkStripeStack>() }
    let stBytes = CPointer<UInt8>(stPtr)
    let ovPtr = CPointer<ZMarkStripeStackList>(unsafe { stBytes + Z_MARK_STRIPE_OVERFLOWED_OFFSET })
    let ov = zMarkStackListPopAtomic(ovPtr)
    if (!ov.isNull()) {
        return ov
    }
    let pubPtr = CPointer<ZMarkStripeStackList>(stBytes)
    return zMarkStackListPopAtomic(pubPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkStripeSetDestroy(setPtr: CPointer<ZMarkStripeSet>): Unit {
    if (setPtr.isNull()) { return }
    let count = unsafe { CPointer<UInt64>(CPointer<UInt8>(setPtr)).read(0) }
    var i: UInt64 = 0u64
    while (i < count) {
        while (true) {
            let s = zMarkStripeSetSteal(setPtr, i)
            if (s.isNull()) { break }
            zMarkStackDestroy(s)
        }
        i = i + 1u64
    }
    zRawFreeBytes(CPointer<UInt8>(setPtr))
}

// =============================================================================
// ZMarkThreadLocalStacks: Per-Thread Inline 16-Stripe Local Stack Slots
// (zMarkStack.hpp:150-191, zMarkStack.inline.hpp:103-167)
//
// Layout (144 bytes):
//   offset   0: localRaw[16] (16 x 8B = 128B)
//   offset 128: activeMask (8B)
//   offset 136: stripeCount (8B)
// =============================================================================

public const Z_MARK_TLS_ACTIVE_MASK_OFFSET: Int64 = 128
public const Z_MARK_TLS_STRIPE_COUNT_OFFSET: Int64 = 136
public const Z_MARK_TLS_STRUCT_BYTES: UInt64 = 144u64

@C
public struct ZMarkThreadLocalStacks {
    public var localRaw: VArray<UInt64, $16> = [
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
        0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64
    ]
    public var activeMask: UInt64 = 0u64
    public var stripeCount: UInt64 = Z_MARK_STRIPES_MAX
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkTlsCreate(nStripes: UInt64): CPointer<ZMarkThreadLocalStacks> {
    let raw = zRawCallocBytes(1u64, Z_MARK_TLS_STRUCT_BYTES)
    if (raw.isNull()) {
        return CPointer<ZMarkThreadLocalStacks>()
    }
    let count = if (nStripes > Z_MARK_STRIPES_MAX) { Z_MARK_STRIPES_MAX } else { nStripes }
    let countPtr = CPointer<UInt64>(unsafe { raw + Z_MARK_TLS_STRIPE_COUNT_OFFSET })
    unsafe { countPtr.write(count) }
    return CPointer<ZMarkThreadLocalStacks>(raw)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkTlsIsEmpty(tlsPtr: CPointer<ZMarkThreadLocalStacks>): Bool {
    if (tlsPtr.isNull()) { return true }
    let maskPtr = CPointer<UInt64>(unsafe { CPointer<UInt8>(tlsPtr) + Z_MARK_TLS_ACTIVE_MASK_OFFSET })
    return unsafe { maskPtr.read() } == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkTlsPush(
    tlsPtr: CPointer<ZMarkThreadLocalStacks>,
    stripesPtr: CPointer<ZMarkStripeSet>,
    stripeId: UInt64,
    entry: ZMarkStackEntry,
    isPublish: Bool
): Bool {
    if (tlsPtr.isNull()) { return false }
    let baseBytes = CPointer<UInt8>(tlsPtr)
    let count = unsafe { CPointer<UInt64>(baseBytes + Z_MARK_TLS_STRIPE_COUNT_OFFSET).read() }
    if (stripeId >= count) { return false }

    let slots = CPointer<UInt64>(baseBytes)
    let maskPtr = CPointer<UInt64>(unsafe { baseBytes + Z_MARK_TLS_ACTIVE_MASK_OFFSET })
    let idx = Int64(stripeId)
    let curPtr = zU64ToMarkStackPtr(unsafe { slots.read(idx) })
    if (!curPtr.isNull() && !zMarkStackIsFull(curPtr)) {
        let wasEmpty = zMarkStackIsEmpty(curPtr)
        let pushed = zMarkStackPush(curPtr, entry)
        if (pushed && wasEmpty) {
            unsafe { maskPtr.write(maskPtr.read() | (1u64 << (stripeId & 63u64))) }
        }
        return pushed
    }

    // Slow path: publish full previous chunk & allocate fresh chunk (zMarkStack.inline.hpp:109-125)
    let isFirst = curPtr.isNull()
    if (!isFirst) {
        // Ownership transfers only after the list node is linked.
        if (!zMarkStripeSetPublish(stripesPtr, stripeId, curPtr, isPublish)) { return false }
        unsafe {
            slots.write(idx, 0u64)
            maskPtr.write(maskPtr.read() & (!(1u64 << stripeId)))
        }
    }
    let fresh = zMarkStackCreate(isFirst)
    if (fresh.isNull()) { return false }
    unsafe {
        slots.write(idx, zMarkStackPtrToU64(fresh))
        maskPtr.write(maskPtr.read() | (1u64 << (stripeId & 63u64)))
    }
    return zMarkStackPush(fresh, entry)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkTlsPop(
    tlsPtr: CPointer<ZMarkThreadLocalStacks>,
    stripesPtr: CPointer<ZMarkStripeSet>,
    stripeId: UInt64
): (Bool, ZMarkStackEntry) {
    if (tlsPtr.isNull()) { return (false, ZMarkStackEntry()) }
    let baseBytes = CPointer<UInt8>(tlsPtr)
    let count = unsafe { CPointer<UInt64>(baseBytes + Z_MARK_TLS_STRIPE_COUNT_OFFSET).read() }
    if (stripeId >= count) { return (false, ZMarkStackEntry()) }

    let slots = CPointer<UInt64>(baseBytes)
    let maskPtr = CPointer<UInt64>(unsafe { baseBytes + Z_MARK_TLS_ACTIVE_MASK_OFFSET })
    let idx = Int64(stripeId)
    var curPtr = zU64ToMarkStackPtr(unsafe { slots.read(idx) })
    if (curPtr.isNull() || zMarkStackIsEmpty(curPtr)) {
        if (stripesPtr.isNull()) {
            return (false, ZMarkStackEntry())
        }
        let stolen = zMarkStripeSetSteal(stripesPtr, stripeId)
        if (stolen.isNull()) {
            return (false, ZMarkStackEntry())
        }
        if (!curPtr.isNull()) {
            zMarkStackDestroy(curPtr)
        }
        curPtr = stolen
        unsafe {
            slots.write(idx, zMarkStackPtrToU64(curPtr))
            maskPtr.write(maskPtr.read() | (1u64 << (stripeId & 63u64)))
        }
    }
    let (ok, entry) = zMarkStackPop(curPtr)
    if (zMarkStackIsEmpty(curPtr)) {
        unsafe { maskPtr.write(maskPtr.read() & (!(1u64 << (stripeId & 63u64)))) }
        // Retain one empty first-capacity chunk per stripe to avoid calloc/free
        // churn when a stripe alternates between 0 and 1 queued entries.
        // Release larger overflow chunks promptly to bound retained memory.
        if (zMarkStackCapacity(curPtr) != Z_MARK_STACK_FIRST_CAPACITY) {
            unsafe { slots.write(idx, 0u64) }
            zMarkStackDestroy(curPtr)
        }
    }
    return (ok, entry)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkTlsFlush(
    tlsPtr: CPointer<ZMarkThreadLocalStacks>,
    stripesPtr: CPointer<ZMarkStripeSet>
): Bool {
    if (tlsPtr.isNull() || stripesPtr.isNull()) { return false }
    let baseBytes = CPointer<UInt8>(tlsPtr)
    let maskPtr = CPointer<UInt64>(unsafe { baseBytes + Z_MARK_TLS_ACTIVE_MASK_OFFSET })
    var mask = unsafe { maskPtr.read() }
    if (mask == 0u64) { return false }

    let count = unsafe { CPointer<UInt64>(baseBytes + Z_MARK_TLS_STRIPE_COUNT_OFFSET).read() }
    let slots = CPointer<UInt64>(baseBytes)
    var flushedAny = false
    var i: UInt64 = 0u64
    while (i < count) {
        if ((mask & (1u64 << (i & 63u64))) != 0u64) {
            let ptr = zU64ToMarkStackPtr(unsafe { slots.read(Int64(i)) })
            if (!ptr.isNull()) {
                if (!zMarkStackIsEmpty(ptr)) {
                    if (!zMarkStripeSetPublish(stripesPtr, i, ptr, true)) {
                        // Earlier stripes transferred ownership. Retain this and
                        // all later chunks so failure is distinguishable from empty.
                        unsafe { maskPtr.write(mask) }
                        return false
                    }
                    flushedAny = true
                } else {
                    zMarkStackDestroy(ptr)
                }
                unsafe { slots.write(Int64(i), 0u64) }
            }
            mask = mask & (!(1u64 << i))
        }
        i = i + 1u64
    }
    unsafe { maskPtr.write(mask) }
    return flushedAny
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMarkTlsDestroy(tlsPtr: CPointer<ZMarkThreadLocalStacks>): Unit {
    if (tlsPtr.isNull()) { return }
    let baseBytes = CPointer<UInt8>(tlsPtr)
    let count = unsafe { CPointer<UInt64>(baseBytes + Z_MARK_TLS_STRIPE_COUNT_OFFSET).read() }
    let slots = CPointer<UInt64>(baseBytes)
    var i: UInt64 = 0u64
    while (i < count) {
        let ptr = zU64ToMarkStackPtr(unsafe { slots.read(Int64(i)) })
        if (!ptr.isNull()) {
            zMarkStackDestroy(ptr)
            unsafe { slots.write(Int64(i), 0u64) }
        }
        i = i + 1u64
    }
    zRawFreeBytes(baseBytes)
}
