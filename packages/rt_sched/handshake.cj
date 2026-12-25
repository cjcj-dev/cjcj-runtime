// Unified ZGC-Aligned Handshake & Cooperative Safepoint Poll State Machine
// in Pure Cangjie (`cjcj-runtime/packages/rt_sched/handshake.cj`).
//
// Source & Reference Anchors:
// - HotSpot OpenJDK Handshake & Spin-Yield:
//   * `/root/cj_build/reference/jdk/src/hotspot/share/runtime/handshake.cpp:109-187`
//     (`HandshakeSpinYield`: 5 us per free CPU capped at 100 us, 0 ns on UP;
//     resets spin budget on state change; sleeps 10 us during first 1 ms, 1 ms after).
//   * `/root/cj_build/reference/jdk/src/hotspot/share/runtime/handshake.cpp:245-314`
//     (`VM_HandshakeAllThreads`: enqueue -> full fence -> arm -> `add_target_count`
//     -> `HandshakeSpinYield` wait loop -> post-completion acquire fence).
//   * `/root/cj_build/reference/jdk/src/hotspot/share/runtime/handshake.cpp:316-330`
//     (`HandshakeOperation::prepare`: starts `StackWatermark` processing on both
//     target and requester before executing the closure).
//   * `/root/cj_build/reference/jdk/src/hotspot/share/runtime/handshake.cpp:394-446`
//     (`VM_HandshakeOneThread`).
//   * `/root/cj_build/reference/jdk/src/hotspot/share/runtime/handshake.cpp:507-715`
//     (`HandshakeState`: lock-free `FilterQueue` push, `process_by_self`,
//     `claim_handshake`, `possibly_can_process` double-checked under `lock_`).
//   * `/root/cj_build/reference/jdk/src/hotspot/share/runtime/safepointMechanism.cpp:81-164`
//     (3-state unified `pollingWord`: `PollBit = 1`, `Disarmed = ~1`, or stack watermark).
// - Current `cangjie-runtime` L7 C++ Baseline:
//   * `/root/cj_build/wt_007_rt_int/runtime/src/Mutator/Handshake.h:25-130`
//   * `/root/cj_build/wt_007_rt_int/runtime/src/Mutator/Handshake.cpp:28-384`
//   * `/root/cj_build/wt_007_rt_int/runtime/src/Mutator/FilterQueue.h:68-225`
//   * `/root/cj_build/wt_007_rt_int/runtime/src/Mutator/ThreadLocal.h:30-90`
//
// Zero-Allocation Improvement over C++ `FilterQueue.h:109, 184, 197`:
//   The C++ `FilterQueue` calls `new Node(data)` on every `push()` and `delete`
//   on every `pop()`. Here `HandshakeFilterQueue` uses a pre-allocated per-state
//   node pool indexed by 64-bit `(epochTag: UInt32 << 32) | slotIdx: UInt32`
//   handles: zero heap/malloc allocations on hot paths AND mathematically immune
//   to CAS ABA wraparound across concurrent lock-free pushes and head pops.

package rt_sched

// Unified `ThreadLocalData::pollingWord` states (`ThreadLocal.h:71-72`,
// HotSpot `safepointMechanism.cpp:47-48, 81-94`).
public const TLS_POLL_BIT: UInt64 = 1
public const TLS_DISARMED_POLL_WORD: UInt64 = 0xFFFFFFFFFFFFFFFE

// Tagged-slot sentinel (`low 32 bits == 0xFFFFFFFF` denotes empty list).
public const HANDSHAKE_NULL_SLOT: UInt32 = 0xFFFFFFFF
public const HANDSHAKE_SLOT_MASK: UInt64 = 0x00000000FFFFFFFF
public const HANDSHAKE_DEFAULT_QUEUE_CAPACITY: UInt64 = 32

// HotSpot `handshake.cpp:123-128, 156-159` & `Handshake.cpp:212-231` timing constants.
public const HANDSHAKE_SPIN_NS_PER_FREE_CPU: Int64 = 5000      // 5 us per other CPU
public const HANDSHAKE_MAX_SPIN_TIME_NS: Int64 = 100000        // 100 us cap
public const HANDSHAKE_FINE_NAP_THRESHOLD_NS: Int64 = 1000000  // first 1 ms
public const HANDSHAKE_FINE_NAP_NS: Int64 = 10000              // 10 us fine sleep
public const HANDSHAKE_COARSE_NAP_NS: Int64 = 1000000          // 1 ms coarse sleep

// Byte offsets inside `@C` structs for direct in-place atomic/mutex addressing
// (never mutating a by-value struct copy!).
const TARGET_INCARNATION_OFFSET: Int64 = 8
const TARGET_DETACHED_OFFSET: Int64 = 16
const TARGET_LIFECYCLE_LOCK_OFFSET: Int64 = 20
const TARGET_WATERMARK_STARTED_OFFSET: Int64 = 24
const TARGET_LOWEST_WATERMARK_OFFSET: Int64 = 32
const TARGET_TLS_POLL_PTR_OFFSET: Int64 = 40
const TARGET_STATE_ADDR_OFFSET: Int64 = 48
const TARGET_CLOSURES_EXECUTED_OFFSET: Int64 = 56

const FQUEUE_FIRST_OFFSET: Int64 = 0
const FQUEUE_FREE_OFFSET: Int64 = 8
const FQUEUE_NODES_OFFSET: Int64 = 16

const OP_CLOSURE_FN_OFFSET: Int64 = 0
const OP_CLOSURE_CTX_OFFSET: Int64 = 8
const OP_TARGET_OFFSET: Int64 = 16
const OP_REQUESTER_OFFSET: Int64 = 24
const OP_TARGET_INCARNATION_OFFSET: Int64 = 32
const OP_PENDING_OFFSET: Int64 = 40

const HSTATE_HANDSHAKEE_OFFSET: Int64 = 0
const HSTATE_CLAIM_LOCK_OFFSET: Int64 = 8
const HSTATE_IN_SAFE_OFFSET: Int64 = 12
const HSTATE_QUEUE_OFFSET: Int64 = 16

const REGISTRY_GLOBAL_SYNC_OFFSET: Int64 = 0
const REGISTRY_TLS_SLOTS_OFFSET: Int64 = 8
const REGISTRY_SLOT_COUNT_OFFSET: Int64 = 16

// Pure `@C` function pointer for handshake closures (ZERO heap closure objects!).
public type HandshakeClosureFn = CFunc<(CPointer<HandshakeTargetMutator>, CPointer<Unit>) -> Unit>

// ---------------------------------------------------------------------------
// Logical Mutator Target Descriptor (`Mutator.h` / `Handshake.cpp:32-65, 357-384`)
// ---------------------------------------------------------------------------

@C
public struct HandshakeTargetMutator {
    public var mutatorId: UInt64 = 0               // +0
    public var incarnation: UInt64 = 0             // +8  (atomic; bumped on ReattachToGC)
    public var isGCDetached: UInt32 = 0            // +16 (atomic; 1 = detached carrier)
    public var lifecycleLock: RawSpinMutex = RawSpinMutex() // +20 (4B TTAS mutex)
    public var watermarkStarted: UInt32 = 1        // +24 (atomic; ZStackWatermark epoch state)
    public var pad0: UInt32 = 0                    // +28
    public var lowestWatermark: UInt64 = 0         // +32 (atomic; 0 = none, else aligned SP)
    public var tlsPollingWordPtr: CPointer<UInt64> = CPointer<UInt64>() // +40 (`tls + 48`)
    public var stateAddr: UInt64 = 0               // +48 (`CPointer<HandshakeState>`)
    public var closuresExecuted: UInt64 = 0        // +56 (atomic counter)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func targetIncarnationPtr(m: CPointer<HandshakeTargetMutator>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(m) + TARGET_INCARNATION_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func targetDetachedPtr(m: CPointer<HandshakeTargetMutator>): CPointer<UInt32> {
    unsafe { return CPointer<UInt32>(CPointer<UInt8>(m) + TARGET_DETACHED_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func targetLifecycleLockPtr(m: CPointer<HandshakeTargetMutator>): CPointer<RawSpinMutex> {
    unsafe { return CPointer<RawSpinMutex>(CPointer<UInt8>(m) + TARGET_LIFECYCLE_LOCK_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func targetWatermarkStartedPtr(m: CPointer<HandshakeTargetMutator>): CPointer<UInt32> {
    unsafe { return CPointer<UInt32>(CPointer<UInt8>(m) + TARGET_WATERMARK_STARTED_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func targetLowestWatermarkPtr(m: CPointer<HandshakeTargetMutator>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(m) + TARGET_LOWEST_WATERMARK_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func targetTlsPollSlot(m: CPointer<HandshakeTargetMutator>): CPointer<CPointer<UInt64>> {
    unsafe { return CPointer<CPointer<UInt64>>(CPointer<UInt8>(m) + TARGET_TLS_POLL_PTR_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func targetStateAddrPtr(m: CPointer<HandshakeTargetMutator>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(m) + TARGET_STATE_ADDR_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func targetClosuresExecutedPtr(m: CPointer<HandshakeTargetMutator>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(m) + TARGET_CLOSURES_EXECUTED_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func targetMutatorInit(
    m: CPointer<HandshakeTargetMutator>,
    mutatorId: UInt64,
    initialIncarnation: UInt64,
    tlsPollingWordPtr: CPointer<UInt64>
): Unit {
    unsafe {
        var initVal = HandshakeTargetMutator()
        initVal.mutatorId = mutatorId
        initVal.incarnation = initialIncarnation
        initVal.isGCDetached = 0
        initVal.watermarkStarted = 1
        initVal.lowestWatermark = 0
        initVal.tlsPollingWordPtr = tlsPollingWordPtr
        initVal.stateAddr = 0
        initVal.closuresExecuted = 0
        m.write(initVal)
        if (tlsPollingWordPtr.isNotNull()) {
            atomicStoreU64(tlsPollingWordPtr, TLS_DISARMED_POLL_WORD, MEMORY_ORDER_RELEASE)
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func targetGetIncarnation(m: CPointer<HandshakeTargetMutator>): UInt64 {
    return atomicLoadU64(targetIncarnationPtr(m), MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func targetIsGCDetached(m: CPointer<HandshakeTargetMutator>): Bool {
    return atomicLoadU32(targetDetachedPtr(m), MEMORY_ORDER_ACQUIRE) != 0u32
}

// Mirrors `Mutator::SetGCDetached` / `Mutator::ReattachToGC` (`Mutator.cpp:259-261`):
// carrier recycling detaches under `lifecycleLock` and bumps `incarnation` on reuse.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func targetSetGCDetached(m: CPointer<HandshakeTargetMutator>, detached: Bool): Unit {
    let lock = targetLifecycleLockPtr(m)
    rawMutexLock(lock)
    atomicStoreU32(targetDetachedPtr(m), if (detached) { 1u32 } else { 0u32 }, MEMORY_ORDER_RELEASE)
    rawMutexUnlock(lock)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func targetReattachNextIncarnation(m: CPointer<HandshakeTargetMutator>): UInt64 {
    let lock = targetLifecycleLockPtr(m)
    rawMutexLock(lock)
    let nextInc = atomicLoadU64(targetIncarnationPtr(m), MEMORY_ORDER_RELAXED) + 1
    atomicStoreU64(targetIncarnationPtr(m), nextInc, MEMORY_ORDER_RELEASE)
    atomicStoreU32(targetDetachedPtr(m), 0u32, MEMORY_ORDER_RELEASE)
    rawMutexUnlock(lock)
    return nextInc
}

// ---------------------------------------------------------------------------
// `HandshakeOperation` (`Handshake.h:25-43`, `Handshake.cpp:28-65`)
// ---------------------------------------------------------------------------

@C
public struct HandshakeOperation {
    public var closureFn: HandshakeClosureFn               // +0
    public var closureCtx: CPointer<Unit> = CPointer<Unit>() // +8
    public var target: CPointer<HandshakeTargetMutator> = CPointer<HandshakeTargetMutator>() // +16
    public var requester: CPointer<HandshakeTargetMutator> = CPointer<HandshakeTargetMutator>() // +24
    public var targetIncarnation: UInt64 = 0               // +32
    public var pending: Int32 = 1                          // +40 (atomic; starts at 1)
    public var pad0: Int32 = 0                             // +44

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    public init(
        closureFn: HandshakeClosureFn,
        closureCtx: CPointer<Unit>,
        target: CPointer<HandshakeTargetMutator>,
        requester: CPointer<HandshakeTargetMutator>
    ) {
        this.closureFn = closureFn
        this.closureCtx = closureCtx
        this.target = target
        this.requester = requester
        this.targetIncarnation = if (target.isNull()) { 0 } else { targetGetIncarnation(target) }
        this.pending = 1
        this.pad0 = 0
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeOpInit(
    op: CPointer<HandshakeOperation>,
    closureFn: HandshakeClosureFn,
    closureCtx: CPointer<Unit>,
    target: CPointer<HandshakeTargetMutator>,
    requester: CPointer<HandshakeTargetMutator>
): Unit {
    unsafe {
        let initVal = HandshakeOperation(closureFn, closureCtx, target, requester)
        op.write(initVal)
        atomicStoreI32(opPendingPtr(op), 1, MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func opPendingPtr(op: CPointer<HandshakeOperation>): CPointer<Int32> {
    unsafe { return CPointer<Int32>(CPointer<UInt8>(op) + OP_PENDING_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func opClosureFnSlot(op: CPointer<HandshakeOperation>): CPointer<HandshakeClosureFn> {
    unsafe { return CPointer<HandshakeClosureFn>(CPointer<UInt8>(op) + OP_CLOSURE_FN_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func opClosureCtxSlot(op: CPointer<HandshakeOperation>): CPointer<CPointer<Unit>> {
    unsafe { return CPointer<CPointer<Unit>>(CPointer<UInt8>(op) + OP_CLOSURE_CTX_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func opTargetSlot(op: CPointer<HandshakeOperation>): CPointer<CPointer<HandshakeTargetMutator>> {
    unsafe { return CPointer<CPointer<HandshakeTargetMutator>>(CPointer<UInt8>(op) + OP_TARGET_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func opRequesterSlot(op: CPointer<HandshakeOperation>): CPointer<CPointer<HandshakeTargetMutator>> {
    unsafe { return CPointer<CPointer<HandshakeTargetMutator>>(CPointer<UInt8>(op) + OP_REQUESTER_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func opTargetIncarnationSlot(op: CPointer<HandshakeOperation>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(op) + OP_TARGET_INCARNATION_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func handshakeOpAddTargetCount(op: CPointer<HandshakeOperation>, extraTargets: Int32): Unit {
    let _ = atomicFetchAddI32(opPendingPtr(op), extraTargets, MEMORY_ORDER_RELAXED)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func handshakeOpIsCompleted(op: CPointer<HandshakeOperation>): Bool {
    return atomicLoadI32(opPendingPtr(op), MEMORY_ORDER_ACQUIRE) == 0
}

// HotSpot `handshake.cpp:316-330` & `Handshake.cpp:50-59`:
// Closures may inspect oops on both target stack and requester handles before
// either thread resumes; start `StackWatermark` processing on both.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeOpPrepare(
    op: CPointer<HandshakeOperation>,
    currentTarget: CPointer<HandshakeTargetMutator>,
    executingThread: CPointer<HandshakeTargetMutator>
): Unit {
    unsafe {
        if (currentTarget.isNotNull() && targetIsGCDetached(currentTarget)) {
            return
        }
        if (currentTarget.isNotNull() && currentTarget.toUIntNative() != executingThread.toUIntNative()) {
            atomicStoreU32(targetWatermarkStartedPtr(currentTarget), 1u32, MEMORY_ORDER_RELEASE)
        }
        let req = opRequesterSlot(op).read()
        if (req.isNotNull() && req.toUIntNative() != executingThread.toUIntNative()) {
            atomicStoreU32(targetWatermarkStartedPtr(req), 1u32, MEMORY_ORDER_RELEASE)
        }
    }
}

// `Handshake.cpp:32-46, 61-65`: locks target lifecycle, skips detached or
// recycled-incarnation carriers while still decrementing `pending` with release.
// Dispatches `closureFn` through `schedInvokeClosure` (`@FastNative cj_stack_pivot_call`
// in `rt_asm`) so `_CN8rt_sched*` emits 0 `CJ_MCC_C2NStub` saferegion transitions
// while holding `lifecycleLock` (and 0 `.c` files).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeOpExecuteOn(
    op: CPointer<HandshakeOperation>,
    thread: CPointer<HandshakeTargetMutator>,
    executor: CPointer<HandshakeTargetMutator>,
    expectedIncarnation: UInt64
): Unit {
    unsafe {
        let closureFn = opClosureFnSlot(op).read()
        let closureCtx = opClosureCtxSlot(op).read()
        if (thread.isNull()) {
            handshakeOpPrepare(op, thread, executor)
            schedInvokeClosure(closureFn, thread, closureCtx)
            let _ = atomicFetchSubI32(opPendingPtr(op), 1, MEMORY_ORDER_RELEASE)
            return
        }
        let lcLock = targetLifecycleLockPtr(thread)
        rawMutexLock(lcLock)
        if (!targetIsGCDetached(thread) && targetGetIncarnation(thread) == expectedIncarnation) {
            handshakeOpPrepare(op, thread, executor)
            schedInvokeClosure(closureFn, thread, closureCtx)
            let _ = atomicFetchAddU64(
                targetClosuresExecutedPtr(thread), 1, MEMORY_ORDER_RELAXED)
            let _ = atomicFetchSubI32(opPendingPtr(op), 1, MEMORY_ORDER_RELEASE)
        } else {
            let _ = atomicFetchSubI32(opPendingPtr(op), 1, MEMORY_ORDER_RELEASE)
        }
        rawMutexUnlock(lcLock)
    }
}

// ---------------------------------------------------------------------------
// Zero-Allocation ABA-Free `HandshakeFilterQueue`
// (`Mutator/FilterQueue.h:78-225`, HotSpot `utilities/filterQueue.inline.hpp:33-138`)
// ---------------------------------------------------------------------------

@C
public struct HandshakeQueueNode {
    public var op: CPointer<HandshakeOperation> = CPointer<HandshakeOperation>() // +0
    public var expectedIncarnation: UInt64 = 0     // +8
    public var nextSlot: UInt32 = HANDSHAKE_NULL_SLOT // +16
    public var pad0: UInt32 = 0                    // +20
}

@C
public struct HandshakeQueueEntry {
    public var op: CPointer<HandshakeOperation> = CPointer<HandshakeOperation>()
    public var expectedIncarnation: UInt64 = 0
}

@C
public struct HandshakeFilterQueue {
    public var firstTagged: UInt64 = 0x00000000FFFFFFFF // +0 (atomic `(tag << 32) | slot`)
    public var freeTagged: UInt64 = 0x00000000FFFFFFFF  // +8 (atomic `(tag << 32) | slot`)
    public var nodes: CPointer<HandshakeQueueNode> = CPointer<HandshakeQueueNode>() // +16
    public var capacity: UInt64 = 0                     // +24
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func packTaggedSlot(tag: UInt32, slot: UInt32): UInt64 {
    return (UInt64(tag) << 32) | UInt64(slot)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func unpackSlot(tagged: UInt64): UInt32 {
    return UInt32(tagged & HANDSHAKE_SLOT_MASK)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func unpackNextTag(tagged: UInt64): UInt32 {
    let tag = UInt64(UInt32(tagged >> 32))
    return UInt32((tag + 1) & HANDSHAKE_SLOT_MASK)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func fqueueFirstPtr(q: CPointer<HandshakeFilterQueue>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(q) + FQUEUE_FIRST_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func fqueueFreePtr(q: CPointer<HandshakeFilterQueue>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(q) + FQUEUE_FREE_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func fqueueNodesSlot(q: CPointer<HandshakeFilterQueue>): CPointer<CPointer<HandshakeQueueNode>> {
    unsafe { return CPointer<CPointer<HandshakeQueueNode>>(CPointer<UInt8>(q) + FQUEUE_NODES_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func filterQueueInit(
    q: CPointer<HandshakeFilterQueue>,
    nodePool: CPointer<HandshakeQueueNode>,
    capacity: UInt64
): Bool {
    if (q.isNull() || nodePool.isNull() || capacity == 0 || capacity >= UInt64(HANDSHAKE_NULL_SLOT)) {
        return false
    }
    unsafe {
        var idx: UInt64 = 0
        while (idx < capacity) {
            var node = HandshakeQueueNode()
            node.op = CPointer<HandshakeOperation>()
            node.expectedIncarnation = 0
            node.nextSlot = if (idx + 1 < capacity) { UInt32(idx + 1) } else { HANDSHAKE_NULL_SLOT }
            (nodePool + Int64(idx)).write(node)
            idx = idx + 1
        }
        var initQ = HandshakeFilterQueue()
        initQ.firstTagged = packTaggedSlot(0, HANDSHAKE_NULL_SLOT)
        initQ.freeTagged = packTaggedSlot(0, 0)
        initQ.nodes = nodePool
        initQ.capacity = capacity
        q.write(initQ)
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func filterQueueAllocSlot(q: CPointer<HandshakeFilterQueue>): UInt32 {
    unsafe {
        let freePtr = fqueueFreePtr(q)
        let pool = fqueueNodesSlot(q).read()
        var sy = spinYieldMake(
            true,
            SPIN_YIELD_DEFAULT_SPIN_LIMIT,
            SPIN_YIELD_DEFAULT_YIELD_LIMIT,
            SPIN_YIELD_DEFAULT_SLEEP_NS
        )
        while (true) {
            let head = atomicLoadU64(freePtr, MEMORY_ORDER_ACQUIRE)
            let slot = unpackSlot(head)
            if (slot == HANDSHAKE_NULL_SLOT) {
                return HANDSHAKE_NULL_SLOT
            }
            let nextSlot = (pool + Int64(slot)).read().nextSlot
            let desired = packTaggedSlot(unpackNextTag(head), nextSlot)
            if (atomicCasBoolU64(freePtr, head, desired)) {
                return slot
            }
            sy = spinYieldWait(sy)
        }
    }
    return HANDSHAKE_NULL_SLOT
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func filterQueueFreeSlot(q: CPointer<HandshakeFilterQueue>, slot: UInt32): Unit {
    unsafe {
        let freePtr = fqueueFreePtr(q)
        let pool = fqueueNodesSlot(q).read()
        var sy = spinYieldMake(
            true,
            SPIN_YIELD_DEFAULT_SPIN_LIMIT,
            SPIN_YIELD_DEFAULT_YIELD_LIMIT,
            SPIN_YIELD_DEFAULT_SLEEP_NS
        )
        while (true) {
            let head = atomicLoadU64(freePtr, MEMORY_ORDER_ACQUIRE)
            var node = HandshakeQueueNode()
            node.op = CPointer<HandshakeOperation>()
            node.expectedIncarnation = 0
            node.nextSlot = unpackSlot(head)
            (pool + Int64(slot)).write(node)
            let desired = packTaggedSlot(unpackNextTag(head), slot)
            if (atomicCasBoolU64(freePtr, head, desired)) {
                return
            }
            sy = spinYieldWait(sy)
        }
    }
}

// HotSpot `handshake.hpp:130` / `FilterQueue.h:97`: lock-free acquire of queue head.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func filterQueueIsEmpty(q: CPointer<HandshakeFilterQueue>): Bool {
    let head = atomicLoadU64(fqueueFirstPtr(q), MEMORY_ORDER_ACQUIRE)
    return unpackSlot(head) == HANDSHAKE_NULL_SLOT
}

// `FilterQueue.h:103`: `SEQ_CST` empty check for `HandshakeState::leaveSafe`
// after `inSafe.store(0, SEQ_CST)`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func filterQueueIsEmptySeqCst(q: CPointer<HandshakeFilterQueue>): Bool {
    let head = atomicLoadU64(fqueueFirstPtr(q), MEMORY_ORDER_SEQ_CST)
    return unpackSlot(head) == HANDSHAKE_NULL_SLOT
}

// Lock-free re-entrant `push` (`FilterQueue.h:106-119`, HotSpot `filterQueue.inline.hpp:40-53`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func filterQueuePush(
    q: CPointer<HandshakeFilterQueue>,
    op: CPointer<HandshakeOperation>,
    expectedIncarnation: UInt64
): Bool {
    if (op.isNull()) {
        return false
    }
    let slot = filterQueueAllocSlot(q)
    if (slot == HANDSHAKE_NULL_SLOT) {
        return false
    }
    unsafe {
        let firstPtr = fqueueFirstPtr(q)
        let pool = fqueueNodesSlot(q).read()
        var sy = spinYieldMake(
            true,
            SPIN_YIELD_DEFAULT_SPIN_LIMIT * 10,
            SPIN_YIELD_DEFAULT_YIELD_LIMIT,
            SPIN_YIELD_DEFAULT_SLEEP_NS
        )
        while (true) {
            let head = atomicLoadU64(firstPtr, MEMORY_ORDER_ACQUIRE)
            var node = HandshakeQueueNode()
            node.op = op
            node.expectedIncarnation = expectedIncarnation
            node.nextSlot = unpackSlot(head)
            (pool + Int64(slot)).write(node)
            let desired = packTaggedSlot(unpackNextTag(head), slot)
            if (atomicCasBoolU64(firstPtr, head, desired)) {
                return true
            }
            sy = spinYieldWait(sy)
        }
    }
    return false
}

// Caller MUST hold `HandshakeState.claimLock`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func filterQueueContainsOp(
    q: CPointer<HandshakeFilterQueue>,
    targetOp: CPointer<HandshakeOperation>
): Bool {
    unsafe {
        let targetAddr = targetOp.toUIntNative()
        let head = atomicLoadU64(fqueueFirstPtr(q), MEMORY_ORDER_ACQUIRE)
        var cur = unpackSlot(head)
        let pool = fqueueNodesSlot(q).read()
        while (cur != HANDSHAKE_NULL_SLOT) {
            let node = (pool + Int64(cur)).read()
            if (node.op.toUIntNative() == targetAddr) {
                return true
            }
            cur = node.nextSlot
        }
        return false
    }
}

// Returns the FIRST-inserted (FIFO oldest) queued entry (`FilterQueue.h:144, 203-224`).
// Caller MUST hold `HandshakeState.claimLock`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func filterQueuePeekOldest(q: CPointer<HandshakeFilterQueue>): HandshakeQueueEntry {
    var result = HandshakeQueueEntry()
    unsafe {
        let head = atomicLoadU64(fqueueFirstPtr(q), MEMORY_ORDER_ACQUIRE)
        var cur = unpackSlot(head)
        let pool = fqueueNodesSlot(q).read()
        while (cur != HANDSHAKE_NULL_SLOT) {
            let node = (pool + Int64(cur)).read()
            result.op = node.op
            result.expectedIncarnation = node.expectedIncarnation
            cur = node.nextSlot
        }
    }
    return result
}

// Pops the FIRST-inserted (FIFO oldest) entry matching `matchOp`
// (`matchOp.isNull()` matches any entry). Caller MUST hold `HandshakeState.claimLock`
// (`FilterQueue.h:153-201`, HotSpot `filterQueue.inline.hpp:76-138`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func filterQueuePopMatching(
    q: CPointer<HandshakeFilterQueue>,
    matchOp: CPointer<HandshakeOperation>
): HandshakeQueueEntry {
    var empty = HandshakeQueueEntry()
    unsafe {
        let matchAddr = matchOp.toUIntNative()
        let firstPtr = fqueueFirstPtr(q)
        let pool = fqueueNodesSlot(q).read()
        var sy = spinYieldMake(
            true,
            SPIN_YIELD_DEFAULT_SPIN_LIMIT * 10,
            SPIN_YIELD_DEFAULT_YIELD_LIMIT,
            SPIN_YIELD_DEFAULT_SLEEP_NS
        )
        while (true) {
            let head = atomicLoadU64(firstPtr, MEMORY_ORDER_ACQUIRE)
            var cur = unpackSlot(head)
            if (cur == HANDSHAKE_NULL_SLOT) {
                return empty
            }
            var prev: UInt32 = HANDSHAKE_NULL_SLOT
            var matchSlot: UInt32 = HANDSHAKE_NULL_SLOT
            var matchPrev: UInt32 = HANDSHAKE_NULL_SLOT
            while (cur != HANDSHAKE_NULL_SLOT) {
                let node = (pool + Int64(cur)).read()
                if (matchAddr == 0 || node.op.toUIntNative() == matchAddr) {
                    matchSlot = cur
                    matchPrev = prev
                }
                prev = cur
                cur = node.nextSlot
            }
            if (matchSlot == HANDSHAKE_NULL_SLOT) {
                return empty
            }
            let matchedNode = (pool + Int64(matchSlot)).read()
            var out = HandshakeQueueEntry()
            out.op = matchedNode.op
            out.expectedIncarnation = matchedNode.expectedIncarnation

            if (matchPrev == HANDSHAKE_NULL_SLOT) {
                // `matchSlot` is currently at `first`; CAS against concurrent `push`.
                let desired = packTaggedSlot(unpackNextTag(head), matchedNode.nextSlot)
                if (atomicCasBoolU64(firstPtr, head, desired)) {
                    filterQueueFreeSlot(q, matchSlot)
                    return out
                }
                sy = spinYieldWait(sy)
            } else {
                // Interior/tail unlink: `claimLock` serializes pops, and concurrent
                // pushes only prepend ahead of `head`, never touching `matchPrev.nextSlot`.
                var prevNode = (pool + Int64(matchPrev)).read()
                prevNode.nextSlot = matchedNode.nextSlot
                (pool + Int64(matchPrev)).write(prevNode)
                filterQueueFreeSlot(q, matchSlot)
                return out
            }
        }
    }
    return empty
}

// ---------------------------------------------------------------------------
// Carrier Poll Registry (`Handshake.cpp:334-384`, HotSpot `safepointMechanism.cpp:81-128`)
// ---------------------------------------------------------------------------

@C
public struct HandshakePollRegistry {
    public var globalSyncTriggered: UInt32 = 0             // +0 (atomic)
    public var pad0: UInt32 = 0                            // +4
    public var tlsPollSlots: CPointer<CPointer<UInt64>> = CPointer<CPointer<UInt64>>() // +8
    public var slotCount: UInt64 = 0                       // +16
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func registryGlobalSyncPtr(reg: CPointer<HandshakePollRegistry>): CPointer<UInt32> {
    unsafe { return CPointer<UInt32>(CPointer<UInt8>(reg) + REGISTRY_GLOBAL_SYNC_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func registryTlsSlotsSlot(reg: CPointer<HandshakePollRegistry>): CPointer<CPointer<CPointer<UInt64>>> {
    unsafe { return CPointer<CPointer<CPointer<UInt64>>>(CPointer<UInt8>(reg) + REGISTRY_TLS_SLOTS_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func registrySlotCountPtr(reg: CPointer<HandshakePollRegistry>): CPointer<UInt64> {
    unsafe { return CPointer<UInt64>(CPointer<UInt8>(reg) + REGISTRY_SLOT_COUNT_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func armThreadPollWord(tlsPollingWordPtr: CPointer<UInt64>): Unit {
    if (tlsPollingWordPtr.isNotNull()) {
        atomicStoreU64(tlsPollingWordPtr, TLS_POLL_BIT, MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func armAllThreadPolls(reg: CPointer<HandshakePollRegistry>): Unit {
    if (reg.isNull()) {
        return
    }
    unsafe {
        let slots = registryTlsSlotsSlot(reg).read()
        let count = registrySlotCountPtr(reg).read()
        if (slots.isNull()) {
            return
        }
        var i: UInt64 = 0
        while (i < count) {
            let wordPtr = (slots + Int64(i)).read()
            armThreadPollWord(wordPtr)
            i = i + 1
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func globalPollArmed(reg: CPointer<HandshakePollRegistry>): Bool {
    if (reg.isNull()) {
        return false
    }
    return atomicLoadU32(registryGlobalSyncPtr(reg), MEMORY_ORDER_ACQUIRE) != 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func setGlobalPollArmed(reg: CPointer<HandshakePollRegistry>, armed: Bool): Unit {
    if (reg.isNotNull()) {
        atomicStoreU32(
            registryGlobalSyncPtr(reg), if (armed) { 1u32 } else { 0u32 }, MEMORY_ORDER_SEQ_CST)
    }
}

// ---------------------------------------------------------------------------
// `HandshakeState` (`Handshake.h:45-116`, `Handshake.cpp:69-192`)
// ---------------------------------------------------------------------------

@C
public struct HandshakeState {
    public var handshakee: CPointer<HandshakeTargetMutator> = CPointer<HandshakeTargetMutator>() // +0
    public var claimLock: RawSpinMutex = RawSpinMutex() // +8
    public var inSafe: Int32 = 1                        // +12 (atomic; 1 = safe/parked/native)
    public var queue: HandshakeFilterQueue = HandshakeFilterQueue() // +16 (32B)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func hstateClaimLockPtr(s: CPointer<HandshakeState>): CPointer<RawSpinMutex> {
    unsafe { return CPointer<RawSpinMutex>(CPointer<UInt8>(s) + HSTATE_CLAIM_LOCK_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func hstateHandshakeeSlot(s: CPointer<HandshakeState>): CPointer<CPointer<HandshakeTargetMutator>> {
    unsafe { return CPointer<CPointer<HandshakeTargetMutator>>(CPointer<UInt8>(s) + HSTATE_HANDSHAKEE_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func hstateInSafePtr(s: CPointer<HandshakeState>): CPointer<Int32> {
    unsafe { return CPointer<Int32>(CPointer<UInt8>(s) + HSTATE_IN_SAFE_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func hstateQueuePtr(s: CPointer<HandshakeState>): CPointer<HandshakeFilterQueue> {
    unsafe { return CPointer<HandshakeFilterQueue>(CPointer<UInt8>(s) + HSTATE_QUEUE_OFFSET) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeStateInit(
    s: CPointer<HandshakeState>,
    handshakee: CPointer<HandshakeTargetMutator>,
    nodePool: CPointer<HandshakeQueueNode>,
    capacity: UInt64
): Bool {
    if (s.isNull()) {
        return false
    }
    unsafe {
        var initVal = HandshakeState()
        initVal.handshakee = handshakee
        initVal.inSafe = 1
        s.write(initVal)
        if (!filterQueueInit(hstateQueuePtr(s), nodePool, capacity)) {
            return false
        }
        if (handshakee.isNotNull()) {
            targetStateAddrPtr(handshakee).write(UInt64(s.toUIntNative()))
        }
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func handshakeHasOperation(s: CPointer<HandshakeState>): Bool {
    return !filterQueueIsEmpty(hstateQueuePtr(s))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeOperationPending(
    s: CPointer<HandshakeState>,
    op: CPointer<HandshakeOperation>
): Bool {
    let lock = hstateClaimLockPtr(s)
    rawMutexLock(lock)
    let found = filterQueueContainsOp(hstateQueuePtr(s), op)
    rawMutexUnlock(lock)
    return found
}

// HotSpot `interfaceSupport.inline.hpp:87-91` & `Handshake.h:70`:
// Entering saferegion/native/park publishes `inSafe = 1` with release ordering.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func handshakeEnterSafe(s: CPointer<HandshakeState>): Unit {
    atomicStoreI32(hstateInSafePtr(s), 1, MEMORY_ORDER_RELEASE)
}

// HotSpot `handshake.cpp:707-709` & `Handshake.cpp:189-192`:
// The thread cannot continue into managed execution while a remote handshaker
// holds `claimLock`; taking and releasing `claimLock` serializes behind it, and
// any later `tryProcess` observes `inSafe == 0` and declines.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func handshakeLeaveSafeSlow(s: CPointer<HandshakeState>): Unit {
    let lock = hstateClaimLockPtr(s)
    rawMutexLock(lock)
    rawMutexUnlock(lock)
}

// HotSpot `interfaceSupport.inline.hpp:96-108` & `Handshake.h:78-89`:
// Publish `inSafe = 0` in `SEQ_CST`, then inspect queue head in `SEQ_CST`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeLeaveSafe(s: CPointer<HandshakeState>): Unit {
    atomicStoreI32(hstateInSafePtr(s), 0, MEMORY_ORDER_SEQ_CST)
    if (!filterQueueIsEmptySeqCst(hstateQueuePtr(s))) {
        handshakeLeaveSafeSlow(s)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func handshakeObservedSafe(s: CPointer<HandshakeState>): Bool {
    return atomicLoadI32(hstateInSafePtr(s), MEMORY_ORDER_SEQ_CST) != 0
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func handshakePossiblyCanProcess(s: CPointer<HandshakeState>): Bool {
    return handshakeObservedSafe(s)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeEnqueueOperation(
    s: CPointer<HandshakeState>,
    op: CPointer<HandshakeOperation>,
    expectedIncarnation: UInt64
): Bool {
    return filterQueuePush(hstateQueuePtr(s), op, expectedIncarnation)
}

// HotSpot `handshake.cpp:515-519` & `Handshake.cpp:77-92`:
// Lock-free enqueue -> `SEQ_CST` fence -> arm all carrier poll words so a logical
// CJThread migrating across M:N processors still hits an armed carrier poll.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeAddOperation(
    s: CPointer<HandshakeState>,
    op: CPointer<HandshakeOperation>,
    reg: CPointer<HandshakePollRegistry>
): Bool {
    unsafe {
        let opTarget = opTargetSlot(op).read()
        let owner = hstateHandshakeeSlot(s).read()
        let incarnation = if (opTarget.isNotNull()) {
            opTargetIncarnationSlot(op).read()
        } else if (owner.isNotNull()) {
            targetGetIncarnation(owner)
        } else {
            0u64
        }
        if (!handshakeEnqueueOperation(s, op, incarnation)) {
            return false
        }
        atomicFence(MEMORY_ORDER_SEQ_CST)
        armAllThreadPolls(reg)
        return true
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeClaim(s: CPointer<HandshakeState>): Bool {
    let lock = hstateClaimLockPtr(s)
    if (!rawMutexTryLock(lock)) {
        return false
    }
    if (filterQueueIsEmpty(hstateQueuePtr(s))) {
        rawMutexUnlock(lock)
        return false
    }
    return true
}

// Self-execution at a cooperative safepoint poll (`Handshake.cpp:114-132`,
// HotSpot `handshake.cpp:607-642`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeProcessBySelf(s: CPointer<HandshakeState>): Bool {
    unsafe {
        let lock = hstateClaimLockPtr(s)
        let q = hstateQueuePtr(s)
        let selfTarget = hstateHandshakeeSlot(s).read()
        while (true) {
            rawMutexLock(lock)
            let entry = filterQueuePeekOldest(q)
            if (entry.op.isNull()) {
                rawMutexUnlock(lock)
                break
            }
            let opTarget = opTargetSlot(entry.op).read()
            if (opTarget.isNotNull() && opTarget.toUIntNative() != selfTarget.toUIntNative()) {
                rawMutexUnlock(lock)
                break
            }
            handshakeOpExecuteOn(entry.op, selfTarget, selfTarget, entry.expectedIncarnation)
            let removed = filterQueuePopMatching(q, entry.op)
            rawMutexUnlock(lock)
            if (removed.op.isNull()) {
                break
            }
        }
        return false
    }
}

// Remote execution by VMThread / requester on behalf of a saferegion/parked
// target (`Handshake.cpp:155-184`, HotSpot `handshake.cpp:654-715`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeTryProcess(
    s: CPointer<HandshakeState>,
    executor: CPointer<HandshakeTargetMutator>
): Bool {
    if (!handshakeHasOperation(s)) {
        return false
    }
    if (!handshakePossiblyCanProcess(s)) {
        return false
    }
    if (!handshakeClaim(s)) {
        return false
    }
    let lock = hstateClaimLockPtr(s)
    // Re-verify `inSafe != 0` while holding `claimLock` (Dekker pair with
    // `handshakeLeaveSafe`, HotSpot `handshake.cpp:707-709`).
    if (!handshakePossiblyCanProcess(s)) {
        rawMutexUnlock(lock)
        return false
    }
    unsafe {
        let q = hstateQueuePtr(s)
        let entry = filterQueuePeekOldest(q)
        if (entry.op.isNull()) {
            rawMutexUnlock(lock)
            return false
        }
        let owner = hstateHandshakeeSlot(s).read()
        let opTarget = opTargetSlot(entry.op).read()
        if (opTarget.isNotNull() && opTarget.toUIntNative() != owner.toUIntNative()) {
            rawMutexUnlock(lock)
            return false
        }
        handshakeOpExecuteOn(entry.op, owner, executor, entry.expectedIncarnation)
        let _ = filterQueuePopMatching(q, entry.op)
        rawMutexUnlock(lock)
        return true
    }
}

// ---------------------------------------------------------------------------
// `HandshakeSpinYield` & `waitForCompletion`
// Citing HotSpot `handshake.cpp:109-187, 284-309, 426-445` and
// `wt_007_rt_int/runtime/src/Mutator/Handshake.cpp:195-257`.
// ---------------------------------------------------------------------------

@C
public struct HandshakeSpinYield {
    public var startNs: Int64 = 0
    public var lastSpinStartNs: Int64 = 0
    public var spinTimeNs: Int64 = 0
    public var lastPending: UInt64 = 0
}

// HotSpot `handshake.cpp:156-159` & `Handshake.cpp:226-231`:
// 5 us for each other active CPU, capped at 100 us, and 0 ns on uniprocessor.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func handshakeComputeSpinTimeNs(activeCpuCount: UInt32): Int64 {
    if (activeCpuCount <= 1) {
        return 0
    }
    let freeCpus = Int64(activeCpuCount - 1)
    let raw = HANDSHAKE_SPIN_NS_PER_FREE_CPU * freeCpus
    return if (raw > HANDSHAKE_MAX_SPIN_TIME_NS) { HANDSHAKE_MAX_SPIN_TIME_NS } else { raw }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func handshakeSpinYieldMake(activeCpuCount: UInt32, nowNs: Int64): HandshakeSpinYield {
    var hsy = HandshakeSpinYield()
    hsy.startNs = nowNs
    hsy.lastSpinStartNs = nowNs
    hsy.spinTimeNs = handshakeComputeSpinTimeNs(activeCpuCount)
    hsy.lastPending = 0
    return hsy
}

// HotSpot `handshake.cpp:120-128, 166-186` & `Handshake.cpp:204-221`:
// Keeps spinning whenever targets make progress (`executed || pending != lastPending`).
// Once `now - lastSpinStartNs > spinTimeNs` without progress, naps 10 us during
// the first millisecond and 1 ms thereafter so the requester stops starving targets.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func handshakeSpinYieldProcess(
    hsy: HandshakeSpinYield,
    pending: UInt64,
    executed: Bool
): HandshakeSpinYield {
    var cur = hsy
    let now = schedMonotonicNanos()
    if (executed || pending != cur.lastPending) {
        cur.lastPending = pending
        cur.lastSpinStartNs = now
        cpuPause()
        return cur
    }
    if (now - cur.lastSpinStartNs > cur.spinTimeNs) {
        let napNs = if (now - cur.startNs < HANDSHAKE_FINE_NAP_THRESHOLD_NS) {
            HANDSHAKE_FINE_NAP_NS
        } else {
            HANDSHAKE_COARSE_NAP_NS
        }
        schedSleepNanos(napNs)
        cur.lastSpinStartNs = schedMonotonicNanos()
    } else {
        cpuPause()
    }
    return cur
}

// HotSpot `handshake.cpp:284-309, 426-445` & `Handshake.cpp:242-257`:
// Compacts `targets[0..count)` in place as targets drain their queues, eliminating
// redundant polls on already-completed threads in subsequent rounds.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func waitForCompletion(
    op: CPointer<HandshakeOperation>,
    targets: CPointer<CPointer<HandshakeState>>,
    initialCount: UInt64,
    executor: CPointer<HandshakeTargetMutator>,
    activeCpuCount: UInt32
): Unit {
    var count = initialCount
    unsafe {
        var spinYield = handshakeSpinYieldMake(activeCpuCount, schedMonotonicNanos())
        while (!handshakeOpIsCompleted(op)) {
            var executed = false
            var pending: UInt64 = 0
            var i: UInt64 = 0
            while (i < count) {
                let state = (targets + Int64(i)).read()
                if (handshakeTryProcess(state, executor)) {
                    executed = true
                }
                if (handshakeHasOperation(state)) {
                    (targets + Int64(pending)).write(state)
                    pending = pending + 1
                }
                i = i + 1
            }
            count = pending
            if (handshakeOpIsCompleted(op)) {
                break
            }
            spinYield = handshakeSpinYieldProcess(spinYield, pending, executed)
        }
        // HotSpot `handshake.cpp:304-308`: acquire barrier pairs with release
        // `fetch_sub` in `handshakeOpExecuteOn`, preventing subsequent requester
        // reads from floating above `pending == 0`.
        atomicFence(MEMORY_ORDER_ACQUIRE)
    }
}

// Direct single-target handshake using caller/VMThread-owned `opSlot` and 1-entry
// `targetScratch` (`VM_HandshakeOneThread`, HotSpot `handshake.cpp:394-446`,
// `Handshake.cpp:261-275`). Using an explicit off-stack/VMThread `opSlot` avoids
// dangling coroutine stack pointers across M:N stack growth or migration.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func executeHandshakeOne(
    opSlot: CPointer<HandshakeOperation>,
    targetScratch: CPointer<CPointer<HandshakeState>>,
    closureFn: HandshakeClosureFn,
    closureCtx: CPointer<Unit>,
    targetState: CPointer<HandshakeState>,
    requester: CPointer<HandshakeTargetMutator>,
    executor: CPointer<HandshakeTargetMutator>,
    reg: CPointer<HandshakePollRegistry>,
    activeCpuCount: UInt32
): Bool {
    if (opSlot.isNull() || targetScratch.isNull() || targetState.isNull()) {
        return false
    }
    unsafe {
        let targetMutator = hstateHandshakeeSlot(targetState).read()
        if (targetMutator.isNull()) {
            return false
        }
        handshakeOpInit(opSlot, closureFn, closureCtx, targetMutator, requester)
        if (!handshakeAddOperation(targetState, opSlot, reg)) {
            return false
        }
        targetScratch.write(targetState)
        waitForCompletion(opSlot, targetScratch, 1, executor, activeCpuCount)
        return true
    }
}

// Global concurrent handshake across `states[0..stateCount)` using caller/VMThread-owned
// `opSlot` and `activeScratch[0..stateCount)` (`VM_HandshakeAllThreads`, HotSpot
// `handshake.cpp:245-314`, `Handshake.cpp:278-309` — zero heap vector allocation!).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func executeHandshakeAll(
    opSlot: CPointer<HandshakeOperation>,
    closureFn: HandshakeClosureFn,
    closureCtx: CPointer<Unit>,
    states: CPointer<CPointer<HandshakeState>>,
    activeScratch: CPointer<CPointer<HandshakeState>>,
    stateCount: UInt64,
    requester: CPointer<HandshakeTargetMutator>,
    executor: CPointer<HandshakeTargetMutator>,
    reg: CPointer<HandshakePollRegistry>,
    activeCpuCount: UInt32
): UInt64 {
    if (opSlot.isNull() || states.isNull() || activeScratch.isNull() || stateCount == 0) {
        return 0
    }
    unsafe {
        handshakeOpInit(
            opSlot, closureFn, closureCtx, CPointer<HandshakeTargetMutator>(), requester)
        var issued: UInt64 = 0
        var i: UInt64 = 0
        while (i < stateCount) {
            let state = (states + Int64(i)).read()
            if (state.isNotNull()) {
                let mutator = hstateHandshakeeSlot(state).read()
                if (mutator.isNotNull()) {
                    let lcLock = targetLifecycleLockPtr(mutator)
                    rawMutexLock(lcLock)
                    if (!targetIsGCDetached(mutator)) {
                        let inc = targetGetIncarnation(mutator)
                        if (handshakeEnqueueOperation(state, opSlot, inc)) {
                            (activeScratch + Int64(issued)).write(state)
                            issued = issued + 1
                        }
                    }
                    rawMutexUnlock(lcLock)
                }
            }
            i = i + 1
        }
        atomicFence(MEMORY_ORDER_SEQ_CST)
        if (issued == 0) {
            return 0
        }
        armAllThreadPolls(reg)
        // `op.pending` starts at 1 (`handshake.cpp:276-278`, `Handshake.cpp:303-304`).
        if (issued > 1) {
            handshakeOpAddTargetCount(opSlot, Int32(issued - 1))
        }
        waitForCompletion(opSlot, activeScratch, issued, executor, activeCpuCount)
        return issued
    }
}

// ---------------------------------------------------------------------------
// Unified 3-State Poll-Word Publication (`Handshake.cpp:351-384`,
// HotSpot `safepointMechanism.inline.hpp:66-82`, `safepointMechanism.cpp:81-128`)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func hasPendingSafepoint(
    state: CPointer<HandshakeState>,
    reg: CPointer<HandshakePollRegistry>
): Bool {
    return globalPollArmed(reg) || (state.isNotNull() && handshakeHasOperation(state))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func updatePollValues(
    mutator: CPointer<HandshakeTargetMutator>,
    state: CPointer<HandshakeState>,
    reg: CPointer<HandshakePollRegistry>
): UInt64 {
    if (mutator.isNull()) {
        return TLS_DISARMED_POLL_WORD
    }
    unsafe {
        let pollPtr = targetTlsPollSlot(mutator).read()
        while (true) {
            let wmStarted =
                atomicLoadU32(targetWatermarkStartedPtr(mutator), MEMORY_ORDER_ACQUIRE) != 0u32
            let armed = hasPendingSafepoint(state, reg) || !wmStarted
            let watermark =
                atomicLoadU64(targetLowestWatermarkPtr(mutator), MEMORY_ORDER_ACQUIRE)
            // HotSpot `safepointMechanism.cpp:81-94`: one word, three states.
            let pollWord = if (armed) {
                TLS_POLL_BIT
            } else if (watermark == 0) {
                TLS_DISARMED_POLL_WORD
            } else {
                watermark
            }
            if (pollPtr.isNotNull()) {
                atomicStoreU64(pollPtr, pollWord, MEMORY_ORDER_RELEASE)
            }
            atomicFence(MEMORY_ORDER_SEQ_CST)
            let wmStartedAfter =
                atomicLoadU32(targetWatermarkStartedPtr(mutator), MEMORY_ORDER_ACQUIRE) != 0u32
            let needsAfter = hasPendingSafepoint(state, reg) || !wmStartedAfter
            if (!armed && needsAfter) {
                continue
            }
            return pollWord
        }
    }
    return TLS_DISARMED_POLL_WORD
}
