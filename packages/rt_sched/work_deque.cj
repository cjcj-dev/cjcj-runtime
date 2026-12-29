// Chase-Lev Lock-Free Work-Stealing Deque in Pure Cangjie (`rt_sched`).
//
// References & Source Alignment:
// - Chase & Lev, SPAA 2005: "Dynamic Circular Work-Stealing Deque".
// - Le, Pop, Cohen & Nardelli, PPoPP 2013: "Correct and Efficient Work-Stealing
//   for Weak Memory Models" (canonical C11/AArch64/x86_64 memory orderings,
//   including atomic `CircularArray` descriptor pointer publication on resize).
// - Replaces `wt_007_rt_int/runtime/src/CJThread/src/runtime/util/queue/include/queue.h:73-258`
//   and `processor.cpp:166-227` (`Processor::runq`, `PROCESSOR_QUEUE_CAPACITY = 128`,
//   `PROCESSOR_STEAL_RATIO = 2`):
//   * Preserves strict 128-byte cache-line isolation (`3 x 128 B = 384 B`):
//     - Block 0 (`+0..+127`): atomic `ringPtr: CPointer<DequeRingDesc>` @ `+0` +
//       embedded immutable `initialRing: DequeRingDesc` @ `+8..+31`.
//     - Block 1 (`+128..+255`): thief-contended `top: Int64` @ `+128`.
//     - Block 2 (`+256..+383`): owner-exclusive `bottom: Int64` @ `+256`.
//     Hot operations (`pushBottom`, `popBottom`, `stealTop`, `dequeGrowWithDesc`)
//     NEVER perform a whole-struct `dq.read()` or `dq.write(...)`: each block is
//     touched strictly through its own field pointer so `top` and `bottom` stay
//     isolated on distinct 128-byte cache lines and live growth atomically
//     publishes `ringPtr` without clobbering concurrent thief `top` updates or
//     tearing `(buffer, mask)`.
//   * Upgrades the owner path from FIFO `QueuePopHead` (which required a CAS on
//     `head` on every dispatch!) to LIFO `popBottom` with ZERO CAS whenever the
//     deque holds >= 2 items (`t < b`), while thieves steal FIFO from `top` via
//     `stealTop` / `stealHalfBatch`.
//
// Soundness Notes:
// 1. Resize & `stealTop` ordering (Le et al. PPoPP '13 Fig. 2):
//    In `stealTop`, the thief MUST load `ringPtr` with `MEMORY_ORDER_ACQUIRE`
//    *after* loading `bottom` with `MEMORY_ORDER_ACQUIRE` (never before!).
//    Because `dequeGrowWithDesc` publishes `ringPtr = newRing` (`RELEASE`)
//    before any post-grow `pushBottom` advances `bottom` (`RELEASE`), loading
//    `ringPtr` after `bottom` guarantees a thief that sees a post-grow `bottom`
//    also sees `newRing` (preventing stale-mask aliasing on `oldBuf`).
// 2. Batch stealing (`stealHalfBatch`):
//    Because the owner takes `buf[b - 1]` without a CAS whenever `t < b`, a
//    thief MUST NOT jump `top` by `k > 1` in one CAS; advancing `top` by `+1`
//    per linearizable `stealTop` step guarantees `top` meets `bottom` at `t == b`.

package rt_sched

public const PROCESSOR_DEQUE_DEFAULT_CAPACITY: UInt64 = 128
public const PROCESSOR_STEAL_RATIO: UInt64 = 2

// Outcome codes for `stealTop`.
public const DEQUE_STEAL_SUCCESS: Int32 = 0
public const DEQUE_STEAL_EMPTY: Int32 = 1
public const DEQUE_STEAL_ABORT: Int32 = 2

// Byte offsets inside `WorkStealDeque` (3 x 128B = 384B total).
public const DEQUE_RING_PTR_BYTE_OFFSET: Int64 = 0
public const DEQUE_INLINE_RING_BYTE_OFFSET: Int64 = 8
public const DEQUE_TOP_BYTE_OFFSET: Int64 = 128
public const DEQUE_BOTTOM_BYTE_OFFSET: Int64 = 256
public const DEQUE_STRUCT_BYTE_SIZE: Int64 = 384

// Immutable ring descriptor (`CircularArray` header in Chase & Lev SPAA '05 /
// Le et al. PPoPP '13). Once published via `ringPtr` (`RELEASE`), its three
// fields are read-only for the lifetime of the descriptor.
@C
public struct DequeRingDesc {
    public var buffer: CPointer<UInt64> = CPointer<UInt64>() // +0
    public var mask: UInt64 = 0                              // +8  (`capacity - 1`)
    public var capacity: UInt64 = 0                          // +16 (power of two)
}

@C
public struct DequePopResult {
    public var ok: Bool = false
    public var item: UInt64 = 0
}

@C
public struct DequeStealResult {
    public var status: Int32 = DEQUE_STEAL_EMPTY
    public var item: UInt64 = 0
}

@C
public struct DequeGrowResult {
    public var ok: Bool = false
    public var retiredRing: CPointer<DequeRingDesc> = CPointer<DequeRingDesc>()
    public var retiredBuf: CPointer<UInt64> = CPointer<UInt64>()
}

@C
public struct WorkStealDeque {
    // --- Block 0 (0..127): atomic `ringPtr` + embedded initial `DequeRingDesc` ---
    public var ringPtr: CPointer<DequeRingDesc> = CPointer<DequeRingDesc>() // +0 (8B)
    public var initialRing: DequeRingDesc = DequeRingDesc()                 // +8..+31 (24B)
    public var pad0_4: UInt64 = 0                                           // +32
    public var pad0_5: UInt64 = 0                                           // +40
    public var pad0_6: UInt64 = 0                                           // +48
    public var pad0_7: UInt64 = 0                                           // +56
    public var pad0_8: UInt64 = 0                                           // +64
    public var pad0_9: UInt64 = 0                                           // +72
    public var pad0_10: UInt64 = 0                                          // +80
    public var pad0_11: UInt64 = 0                                          // +88
    public var pad0_12: UInt64 = 0                                          // +96
    public var pad0_13: UInt64 = 0                                          // +104
    public var pad0_14: UInt64 = 0                                          // +112
    public var pad0_15: UInt64 = 0                                          // +120

    // --- Block 1 (128..255): thief-contended `top` index (offset +128) ---
    public var top: Int64 = 0
    public var pad1_1: UInt64 = 0
    public var pad1_2: UInt64 = 0
    public var pad1_3: UInt64 = 0
    public var pad1_4: UInt64 = 0
    public var pad1_5: UInt64 = 0
    public var pad1_6: UInt64 = 0
    public var pad1_7: UInt64 = 0
    public var pad1_8: UInt64 = 0
    public var pad1_9: UInt64 = 0
    public var pad1_10: UInt64 = 0
    public var pad1_11: UInt64 = 0
    public var pad1_12: UInt64 = 0
    public var pad1_13: UInt64 = 0
    public var pad1_14: UInt64 = 0
    public var pad1_15: UInt64 = 0

    // --- Block 2 (256..383): owner-exclusive `bottom` index (offset +256) ---
    public var bottom: Int64 = 0
    public var pad2_1: UInt64 = 0
    public var pad2_2: UInt64 = 0
    public var pad2_3: UInt64 = 0
    public var pad2_4: UInt64 = 0
    public var pad2_5: UInt64 = 0
    public var pad2_6: UInt64 = 0
    public var pad2_7: UInt64 = 0
    public var pad2_8: UInt64 = 0
    public var pad2_9: UInt64 = 0
    public var pad2_10: UInt64 = 0
    public var pad2_11: UInt64 = 0
    public var pad2_12: UInt64 = 0
    public var pad2_13: UInt64 = 0
    public var pad2_14: UInt64 = 0
    public var pad2_15: UInt64 = 0
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func dequeIsPowerOfTwo(x: UInt64): Bool {
    return x != 0 && (x & (x - 1)) == 0
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dequeRingSlotPtr(dq: CPointer<WorkStealDeque>): CPointer<CPointer<Unit>> {
    unsafe {
        let bytes = CPointer<UInt8>(dq) + DEQUE_RING_PTR_BYTE_OFFSET
        return CPointer<CPointer<Unit>>(bytes)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func dequeInlineRingPtr(dq: CPointer<WorkStealDeque>): CPointer<DequeRingDesc> {
    unsafe {
        let bytes = CPointer<UInt8>(dq) + DEQUE_INLINE_RING_BYTE_OFFSET
        return CPointer<DequeRingDesc>(bytes)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dequeLoadRingAcquire(dq: CPointer<WorkStealDeque>): CPointer<DequeRingDesc> {
    let raw = schedAtomicLoadPtr(dequeRingSlotPtr(dq), MEMORY_ORDER_ACQUIRE)
    return CPointer<DequeRingDesc>(raw)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dequeLoadRingRelaxed(dq: CPointer<WorkStealDeque>): CPointer<DequeRingDesc> {
    let raw = schedAtomicLoadPtr(dequeRingSlotPtr(dq), MEMORY_ORDER_RELAXED)
    return CPointer<DequeRingDesc>(raw)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dequeStoreRingRelease(dq: CPointer<WorkStealDeque>, ring: CPointer<DequeRingDesc>): Unit {
    schedAtomicStorePtr(dequeRingSlotPtr(dq), CPointer<Unit>(ring), MEMORY_ORDER_RELEASE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dequeTopPtr(dq: CPointer<WorkStealDeque>): CPointer<Int64> {
    unsafe {
        let bytes = CPointer<UInt8>(dq) + DEQUE_TOP_BYTE_OFFSET
        return CPointer<Int64>(bytes)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dequeBottomPtr(dq: CPointer<WorkStealDeque>): CPointer<Int64> {
    unsafe {
        let bytes = CPointer<UInt8>(dq) + DEQUE_BOTTOM_BYTE_OFFSET
        return CPointer<Int64>(bytes)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func dequeSlotPtr(buf: CPointer<UInt64>, idx: Int64, mask: UInt64): CPointer<UInt64> {
    unsafe {
        let slot = Int64(UInt64(idx) & mask)
        return buf + slot
    }
}

// Initializes `dq` over caller-supplied off-heap storage `backingBuf` of
// `capacity` 64-bit words (`capacity` MUST be a non-zero power of two), using
// the embedded `initialRing` descriptor at `dq + 8` (zero extra allocation!).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func dequeInit(
    dq: CPointer<WorkStealDeque>,
    backingBuf: CPointer<UInt64>,
    capacity: UInt64
): Bool {
    if (dq.isNull() || backingBuf.isNull() || !dequeIsPowerOfTwo(capacity)) {
        return false
    }
    unsafe {
        dq.write(WorkStealDeque())
        let inlineRing = dequeInlineRingPtr(dq)
        var desc = DequeRingDesc()
        desc.buffer = backingBuf
        desc.mask = capacity - 1
        desc.capacity = capacity
        inlineRing.write(desc)
        atomicStoreI64(dequeTopPtr(dq), 0, MEMORY_ORDER_RELEASE)
        atomicStoreI64(dequeBottomPtr(dq), 0, MEMORY_ORDER_RELEASE)
        dequeStoreRingRelease(dq, inlineRing)
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func dequeCapacity(dq: CPointer<WorkStealDeque>): UInt64 {
    unsafe {
        let ringPtr = dequeLoadRingAcquire(dq)
        return if (ringPtr.isNull()) { 0 } else { ringPtr.read().capacity }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func dequeApproxLen(dq: CPointer<WorkStealDeque>): UInt64 {
    let b = atomicLoadI64(dequeBottomPtr(dq), MEMORY_ORDER_ACQUIRE)
    let t = atomicLoadI64(dequeTopPtr(dq), MEMORY_ORDER_ACQUIRE)
    return if (b > t) { UInt64(b - t) } else { 0 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func dequeIsEmpty(dq: CPointer<WorkStealDeque>): Bool {
    return dequeApproxLen(dq) == 0
}

// Owner-only LIFO push (`Le et al. PPoPP '13` `push`):
// Touches ONLY `bottom` (+256), `top` (+128), and `ringPtr` (+0) -> 24B `DequeRingDesc`.
// Returns `false` if full (`b - t >= capacity`), letting the caller either grow
// via `dequeGrowWithDesc` or spill 1/4 batch into the global runqueue.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func pushBottom(dq: CPointer<WorkStealDeque>, item: UInt64): Bool {
    unsafe {
        let botPtr = dequeBottomPtr(dq)
        let topPtr = dequeTopPtr(dq)
        let b = atomicLoadI64(botPtr, MEMORY_ORDER_RELAXED)
        let t = atomicLoadI64(topPtr, MEMORY_ORDER_ACQUIRE)
        let ring = dequeLoadRingRelaxed(dq).read()
        if (b - t >= Int64(ring.capacity)) {
            return false
        }
        let slot = dequeSlotPtr(ring.buffer, b, ring.mask)
        atomicStoreU64(slot, item, MEMORY_ORDER_RELAXED)
        // Release store publishes the slot payload (and any preceding ringPtr
        // update) before advancing `bottom`.
        atomicStoreI64(botPtr, b + 1, MEMORY_ORDER_RELEASE)
        return true
    }
}

// Owner-only LIFO pop (`Le et al. PPoPP '13` `take`):
// Zero CAS when `t < b` (>= 2 elements before pop); arbitrates via `SEQ_CST`
// CAS on `top` only when racing thieves for the sole remaining item (`t == b`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func popBottom(dq: CPointer<WorkStealDeque>): DequePopResult {
    var res = DequePopResult()
    unsafe {
        let botPtr = dequeBottomPtr(dq)
        let topPtr = dequeTopPtr(dq)
        let b = atomicLoadI64(botPtr, MEMORY_ORDER_RELAXED) - 1
        let ring = dequeLoadRingRelaxed(dq).read()
        atomicStoreI64(botPtr, b, MEMORY_ORDER_RELAXED)
        // Dekker `SEQ_CST` fence orders `bottom = b` before reading `top`.
        atomicFence(MEMORY_ORDER_SEQ_CST)
        let t = atomicLoadI64(topPtr, MEMORY_ORDER_RELAXED)

        if (t <= b) {
            let item = atomicLoadU64(
                dequeSlotPtr(ring.buffer, b, ring.mask), MEMORY_ORDER_RELAXED)
            if (t < b) {
                res.ok = true
                res.item = item
                return res
            }
            let won = atomicCasBoolI64(topPtr, t, t + 1)
            atomicStoreI64(botPtr, b + 1, MEMORY_ORDER_RELAXED)
            if (won) {
                res.ok = true
                res.item = item
            }
            return res
        } else {
            atomicStoreI64(botPtr, b + 1, MEMORY_ORDER_RELAXED)
            return res
        }
    }
}

// Thief-side FIFO steal (`Le et al. PPoPP '13` `steal`, Fig. 2):
// Loads `top` (`ACQUIRE`), `SEQ_CST` Dekker fence, loads `bottom` (`ACQUIRE`),
// and THEN loads `ringPtr` (`ACQUIRE`) so any post-grow `bottom` guarantees
// visibility of the grown `DequeRingDesc` without tearing `(buffer, mask)` or
// touching owner's cache line beyond the single `bottom` load.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func stealTop(dq: CPointer<WorkStealDeque>): DequeStealResult {
    var res = DequeStealResult()
    unsafe {
        let topPtr = dequeTopPtr(dq)
        let botPtr = dequeBottomPtr(dq)
        let t = atomicLoadI64(topPtr, MEMORY_ORDER_ACQUIRE)
        atomicFence(MEMORY_ORDER_SEQ_CST)
        let b = atomicLoadI64(botPtr, MEMORY_ORDER_ACQUIRE)
        if (t >= b) {
            res.status = DEQUE_STEAL_EMPTY
            return res
        }
        // Must happen AFTER `load_acquire(bottom)` (Le et al. PPoPP '13 §3.2):
        let ring = dequeLoadRingAcquire(dq).read()
        let item = atomicLoadU64(
            dequeSlotPtr(ring.buffer, t, ring.mask), MEMORY_ORDER_RELAXED)
        if (!atomicCasBoolI64(topPtr, t, t + 1)) {
            res.status = DEQUE_STEAL_ABORT
            return res
        }
        res.status = DEQUE_STEAL_SUCCESS
        res.item = item
        return res
    }
}

// Batch half-steal matching `ProcessorQueueSteal` (`processor.cpp:184-200`,
// `PROCESSOR_STEAL_RATIO = 2`): steals up to `min(maxOut, ceil(avail / 2))`
// tasks in FIFO order, stepping `top` by `+1` per item.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func stealHalfBatch(
    dq: CPointer<WorkStealDeque>,
    outBuf: CPointer<UInt64>,
    maxOut: UInt64
): UInt64 {
    if (outBuf.isNull() || maxOut == 0) {
        return 0
    }
    let approx = dequeApproxLen(dq)
    if (approx == 0) {
        return 0
    }
    var target = (approx + 1) >> 1
    if (target > maxOut) {
        target = maxOut
    }
    var stolen: UInt64 = 0
    var sy = spinYieldMake(true, 64, 8, 1000)
    unsafe {
        while (stolen < target) {
            let sr = stealTop(dq)
            if (sr.status == DEQUE_STEAL_SUCCESS) {
                (outBuf + Int64(stolen)).write(sr.item)
                stolen = stolen + 1
            } else if (sr.status == DEQUE_STEAL_EMPTY) {
                break
            } else {
                sy = spinYieldWait(sy)
            }
        }
    }
    return stolen
}

// Owner-only `@NoHeapAlloc` lock-free ring growth (`Chase & Lev SPAA '05` /
// `Le et al. PPoPP '13` `grow`):
// Copies `[top, bottom)` into caller-supplied `(newRingDesc, newBuf)` and
// atomically publishes `ringPtr = newRingDesc` with `MEMORY_ORDER_RELEASE` —
// NEVER writing `dq.top` (`+128`) or `dq.bottom` (`+256`) and NEVER tearing
// `(buffer, mask, capacity)` across concurrent `stealTop` readers!
// Note: Caller retains `retiredRing` (if `!= dequeInlineRingPtr(dq)`) and
// `retiredBuf` in its epoch/SMR retired list while in-flight thieves finish.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func dequeGrowWithDesc(
    dq: CPointer<WorkStealDeque>,
    newRingDesc: CPointer<DequeRingDesc>,
    newBuf: CPointer<UInt64>,
    newCapacity: UInt64
): DequeGrowResult {
    var res = DequeGrowResult()
    if (dq.isNull() || newRingDesc.isNull() || newBuf.isNull() || !dequeIsPowerOfTwo(newCapacity)) {
        return res
    }
    unsafe {
        let oldRingPtr = dequeLoadRingRelaxed(dq)
        if (oldRingPtr.isNull()) {
            return res
        }
        let oldRing = oldRingPtr.read()
        if (newCapacity <= oldRing.capacity) {
            return res
        }
        let b = atomicLoadI64(dequeBottomPtr(dq), MEMORY_ORDER_RELAXED)
        let t = atomicLoadI64(dequeTopPtr(dq), MEMORY_ORDER_ACQUIRE)
        let newMask = newCapacity - 1
        var idx = t
        while (idx < b) {
            let val = atomicLoadU64(
                dequeSlotPtr(oldRing.buffer, idx, oldRing.mask), MEMORY_ORDER_RELAXED)
            atomicStoreU64(
                dequeSlotPtr(newBuf, idx, newMask), val, MEMORY_ORDER_RELAXED)
            idx = idx + 1
        }
        var nextDesc = DequeRingDesc()
        nextDesc.buffer = newBuf
        nextDesc.mask = newMask
        nextDesc.capacity = newCapacity
        newRingDesc.write(nextDesc)

        // Atomic `RELEASE` pointer publication at `dq + 0`: publishes both the
        // copied `newBuf` slots and `nextDesc` fields without touching `top` or `bottom`!
        dequeStoreRingRelease(dq, newRingDesc)

        res.ok = true
        res.retiredRing = oldRingPtr
        res.retiredBuf = oldRing.buffer
        return res
    }
}

// The live run queue has one tail producer. All consumers, including the
// owner, advance the head. Never mix these operations with popBottom:
// Chase-Lev lets an owner retreat across a speculative multi-item grab.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func runqGrab(dq: CPointer<WorkStealDeque>, dst: CPointer<UInt64>, limit: UInt64): UInt64 {
    let head = dequeTopPtr(dq)
    while (true) {
        let h = atomicLoadI64(head, MEMORY_ORDER_ACQUIRE)
        let t = atomicLoadI64(dequeBottomPtr(dq), MEMORY_ORDER_ACQUIRE)
        if (t <= h) { return 0u64 }
        let ring = unsafe { dequeLoadRingAcquire(dq).read() }
        if (UInt64(t - h) > ring.capacity) { continue }
        let half = (UInt64(t - h) + 1u64) >> 1u64
        let count = if (half < limit) { half } else { limit }
        var i = 0u64
        while (i < count) {
            let slot = dequeSlotPtr(ring.buffer, h + Int64(i), ring.mask)
            unsafe { (dst + Int64(i)).write(atomicLoadU64(slot, MEMORY_ORDER_RELAXED)) }
            i += 1u64
        }
        // Do not dereference speculative entries until this CAS commits.
        if (atomicCasBoolI64(head, h, h + Int64(count))) { return count }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func runqPutBatch(dq: CPointer<WorkStealDeque>, src: CPointer<UInt64>, count: UInt64): UInt64 {
    let t = atomicLoadI64(dequeBottomPtr(dq), MEMORY_ORDER_RELAXED)
    let h = atomicLoadI64(dequeTopPtr(dq), MEMORY_ORDER_ACQUIRE)
    let ring = unsafe { dequeLoadRingRelaxed(dq).read() }
    if (t < h || UInt64(t - h) > ring.capacity) { return 0u64 }
    let room = ring.capacity - UInt64(t - h)
    let n = if (count < room) { count } else { room }
    var i = 0u64
    while (i < n) {
        let slot = dequeSlotPtr(ring.buffer, t + Int64(i), ring.mask)
        atomicStoreU64(slot, unsafe { (src + Int64(i)).read() }, MEMORY_ORDER_RELAXED)
        i += 1u64
    }
    if (n != 0u64) { atomicStoreI64(dequeBottomPtr(dq), t + Int64(n), MEMORY_ORDER_RELEASE) }
    return n
}

// Unlike the approximate length hint, a negative retirement probe needs
// stable bottom across the runnext read. Any instability justifies a retry.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func localWork(proc: UInt64): Bool {
    let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
    let h = atomicLoadI64(dequeTopPtr(dq), MEMORY_ORDER_ACQUIRE)
    let t = atomicLoadI64(dequeBottomPtr(dq), MEMORY_ORDER_ACQUIRE)
    return h != t || atomicLoadU64(u64ToU64Ptr(proc + PROC_OFF_RUNNEXT), MEMORY_ORDER_ACQUIRE) != 0u64 ||
        t != atomicLoadI64(dequeBottomPtr(dq), MEMORY_ORDER_ACQUIRE)
}
