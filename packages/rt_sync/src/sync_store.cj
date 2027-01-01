// Native wait nodes behind `CJMutex`, `CJFuture`, `CJMonitor` and `CJWaitQueue`:
// allocation, the pool of borrowed wait sets, the lists the collector retires
// from, and mutex pins. Active when `rt_sched` is the live scheduler. Otherwise
// every entry here forwards to the installed sync hook table.
//
// The owner of a node is held in a weak slot of the collector's weak-reference
// storage. Slot access needs GC barriers, so it goes through the GC hook slots
// installed during runtime initialization (`rt_zgc_cycle` / `rt_api`).
//
// Node layout (128 bytes, zeroed on allocation):
//   +0    Waitqueue or Sema, owned by rt_sched (at most 88 bytes)
//   +88   weak slot address
//   +96   busy    : UInt32 atomic
//   +104  next    : list, pool or freelist link
//   +112  shard   : UInt32, home shard of a pooled wait set
//   +116  dead    : UInt32, set and cleared by the retire pass
//   +120  pending : link used by the retire pass
//
// The store state shares the header page of `sync_pool.cj`, from offset 1024.
package rt_sync

import rt_sys.{sysMmap, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS}
import rt_mem.{
    FutexMutex,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32,
    atomicCasValU64,
    atomicFetchAddU32,
    atomicFetchSubU32,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero
}
import rt_sched.{
    schedLiveIsActive,
    schedLiveThreadId,
    schedLiveWaitqueueNew,
    schedLiveWaitqueueDelete,
    schedLiveSemaNew,
    schedLiveSemaDelete
}

// GC weak-slot and safepoint-transition hooks installed alongside the core hooks in `sync_live.cj`.
const HOOK_WEAK_NEW: UInt64 = 23u64
const HOOK_WEAK_STORE: UInt64 = 24u64
const HOOK_WEAK_LOAD: UInt64 = 25u64
const HOOK_WEAK_FREE: UInt64 = 26u64
const HOOK_WEAK_IS_DEAD: UInt64 = 27u64
const HOOK_STS_ENTER: UInt64 = 28u64
const HOOK_STS_LEAVE: UInt64 = 29u64
const HOOK_FRAME_PUSH: UInt64 = 30u64
const HOOK_FRAME_LOAD: UInt64 = 31u64
const HOOK_FRAME_POP: UInt64 = 32u64

const REPORT_MUTEX_SEMA: UInt64 = 3u64

const NODE_BYTES: UInt64 = 128u64
const NODE_SLOT: UInt64 = 88u64
const NODE_BUSY: UInt64 = 96u64
const NODE_NEXT: UInt64 = 104u64
const NODE_SHARD: UInt64 = 112u64
const NODE_DEAD: UInt64 = 116u64
const NODE_PENDING: UInt64 = 120u64

const NODE_SLAB_BYTES: UInt64 = 65536u64

const STORE_LIST_LOCK: UInt64 = 1024u64
const STORE_WAIT_SETS: UInt64 = 1032u64
const STORE_MUTEX_WAITS: UInt64 = 1040u64
const STORE_RETIRE_LOCK: UInt64 = 1088u64
const STORE_FREE_LOCK: UInt64 = 1152u64
const STORE_FREE_LIST: UInt64 = 1160u64
// Each shard is a 64-byte line: lock, list head, count.
const STORE_SHARDS: UInt64 = 2048u64
const SHARD_SHIFT: UInt64 = 6u64
const SHARD_MASK: UInt64 = 31u64
const SHARD_HEAD: UInt64 = 8u64
const SHARD_COUNT: UInt64 = 16u64
// A burst of concurrent waits must not pin its peak number of weak slots.
const SHARD_MAX_IDLE: UInt64 = 32u64

// Low bit of a pin token: the pin is a native frame root, not a wait node.
const PIN_FRAME_ROOT: UInt64 = 1u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func storeLock(addr: UInt64): Unit {
    futexMutexLock(unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(addr)) })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func storeUnlock(addr: UInt64): Unit {
    futexMutexUnlock(unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(addr)) })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func nodeNew(): UInt64 {
    let store = syncPoolGet()
    if (store == 0u64) {
        return 0u64
    }
    storeLock(store + STORE_FREE_LOCK)
    var node = rawReadU64(store + STORE_FREE_LIST)
    if (node == 0u64) {
        let slab = sysMmap(0u64, NODE_SLAB_BYTES, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
        if (slab.isErr()) {
            storeUnlock(store + STORE_FREE_LOCK)
            return 0u64
        }
        let base = slab.valU64()
        var off = 0u64
        while (off < NODE_SLAB_BYTES) {
            rawWriteU64(base + off + NODE_NEXT, node)
            node = base + off
            off = off + NODE_BYTES
        }
    }
    rawWriteU64(store + STORE_FREE_LIST, rawReadU64(node + NODE_NEXT))
    storeUnlock(store + STORE_FREE_LOCK)
    rawMemZero(node, NODE_BYTES)
    return node
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func nodeFree(node: UInt64): Unit {
    let store = syncPoolGet()
    storeLock(store + STORE_FREE_LOCK)
    rawWriteU64(node + NODE_NEXT, rawReadU64(store + STORE_FREE_LIST))
    rawWriteU64(store + STORE_FREE_LIST, node)
    storeUnlock(store + STORE_FREE_LOCK)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func nodeLoadOwner(node: UInt64): UInt64 {
    return liveHook(HOOK_WEAK_LOAD, rawReadU64(node + NODE_SLOT), 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func nodeBusy(node: UInt64): UInt32 {
    return atomicLoadAcquireU32(syncAddrToU32Ptr(node + NODE_BUSY))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func nodeLink(node: UInt64, listOff: UInt64): Unit {
    let store = syncPoolGet()
    storeLock(store + STORE_LIST_LOCK)
    rawWriteU64(node + NODE_NEXT, rawReadU64(store + listOff))
    rawWriteU64(store + listOff, node)
    storeUnlock(store + STORE_LIST_LOCK)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func waitSetNew(owner: UInt64): UInt64 {
    let node = nodeNew()
    if (node == 0u64) {
        return 0u64
    }
    if (schedLiveWaitqueueNew(node) != 0i32) {
        nodeFree(node)
        return 0u64
    }
    rawWriteU64(node + NODE_SLOT, liveHook(HOOK_WEAK_NEW, owner, 0u64, 0u64))
    return node
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func waitSetDestroy(node: UInt64): Unit {
    let _ = schedLiveWaitqueueDelete(node)
    let _ = liveHook(HOOK_WEAK_FREE, rawReadU64(node + NODE_SLOT), 0u64, 0u64)
    nodeFree(node)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func mutexWaitDestroy(node: UInt64): Unit {
    syncLockdepRetire(node)
    let _ = schedLiveSemaDelete(node)
    let _ = liveHook(HOOK_WEAK_FREE, rawReadU64(node + NODE_SLOT), 0u64, 0u64)
    nodeFree(node)
}

// ---------------------------------------------------------------------------
// Entries used by `sync_live.cj`
// ---------------------------------------------------------------------------

// The wait node of `mutex`, created on first use.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveMutexWaitNode(mutex: UInt64): UInt64 {
    if (!schedLiveIsActive()) {
        return liveHook(HOOK_MUTEX_WAIT, mutex, 0u64, 0u64)
    }
    let current = liveLoad64(mutex + LM_WAIT_NATIVE)
    if (current != 0u64) {
        return current
    }
    let node = nodeNew()
    if (node == 0u64 || schedLiveSemaNew(node, 0u32) != 0i32) {
        return liveHook(HOOK_REPORT, REPORT_MUTEX_SEMA, 0u64, 0u64)
    }
    rawWriteU64(node + NODE_SLOT, liveHook(HOOK_WEAK_NEW, mutex, 0u64, 0u64))
    let winner = atomicCasValU64(syncAddrToU64Ptr(mutex + LM_WAIT_NATIVE), 0u64, node)
    if (winner != 0u64) {
        mutexWaitDestroy(node)
        return winner
    }
    nodeLink(node, STORE_MUTEX_WAITS)
    return node
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveNodeOwner(node: UInt64): UInt64 {
    if (!schedLiveIsActive()) {
        return liveHook(HOOK_WAIT_SET_OWNER, node, 0u64, 0u64)
    }
    return nodeLoadOwner(node)
}

// Adds `delta` (two's complement) to the busy count and returns the old count.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveNodeBusyAdd(node: UInt64, delta: UInt64): UInt64 {
    if (!schedLiveIsActive()) {
        return liveHook(HOOK_WAIT_SET_BUSY_ADD, node, delta, 0u64)
    }
    return UInt64(atomicFetchAddU32(syncAddrToU32Ptr(node + NODE_BUSY), UInt32(delta & 0xFFFFFFFFu64)))
}

// A wait set for the lifetime of `owner`; the collector retires it.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveNodeAlloc(owner: UInt64): UInt64 {
    if (!schedLiveIsActive()) {
        return liveHook(HOOK_WAIT_SET_ALLOC, owner, 0u64, 0u64)
    }
    let node = waitSetNew(owner)
    if (node != 0u64) {
        nodeLink(node, STORE_WAIT_SETS)
    }
    return node
}

// A wait set for the duration of one native call. An idle pool entry owns a
// cleared slot and an initialized queue, and is on no retirement list.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveNodeBorrow(owner: UInt64): UInt64 {
    if (!schedLiveIsActive()) {
        return liveHook(HOOK_WAIT_SET_BORROW, owner, 0u64, 0u64)
    }
    let store = syncPoolGet()
    if (store == 0u64) {
        return 0u64
    }
    let index = schedLiveThreadId() & SHARD_MASK
    let shard = store + STORE_SHARDS + (index << SHARD_SHIFT)
    storeLock(shard)
    let idle = rawReadU64(shard + SHARD_HEAD)
    if (idle != 0u64) {
        rawWriteU64(shard + SHARD_HEAD, rawReadU64(idle + NODE_NEXT))
        rawWriteU64(shard + SHARD_COUNT, rawReadU64(shard + SHARD_COUNT) - 1u64)
    }
    storeUnlock(shard)
    if (idle != 0u64) {
        rawWriteU64(idle + NODE_NEXT, 0u64)
        let _ = liveHook(HOOK_WEAK_STORE, rawReadU64(idle + NODE_SLOT), owner, 0u64)
        return idle
    }
    let node = waitSetNew(owner)
    if (node != 0u64) {
        rawWriteU32(node + NODE_SHARD, UInt32(index))
    }
    return node
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveNodeReturn(node: UInt64): Unit {
    if (!schedLiveIsActive()) {
        let _ = liveHook(HOOK_WAIT_SET_RETURN, node, 0u64, 0u64)
        return
    }
    let _ = liveHook(HOOK_WEAK_STORE, rawReadU64(node + NODE_SLOT), 0u64, 0u64)
    let shard = syncPoolGet() + STORE_SHARDS + (UInt64(rawReadU32(node + NODE_SHARD)) << SHARD_SHIFT)
    storeLock(shard)
    let count = rawReadU64(shard + SHARD_COUNT)
    if (count < SHARD_MAX_IDLE) {
        rawWriteU64(node + NODE_NEXT, rawReadU64(shard + SHARD_HEAD))
        rawWriteU64(shard + SHARD_HEAD, node)
        rawWriteU64(shard + SHARD_COUNT, count + 1u64)
        storeUnlock(shard)
        return
    }
    storeUnlock(shard)
    waitSetDestroy(node)
}

// Keeps a mutex reachable and findable across a park. The token is its wait
// node, or a native frame root when the mutex never had a waiter.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func livePinMutex(mutex: UInt64): UInt64 {
    if (!schedLiveIsActive()) {
        return liveHook(HOOK_PIN_MUTEX, mutex, 0u64, 0u64)
    }
    let node = liveLoad64(mutex + LM_WAIT_NATIVE)
    if (node == 0u64) {
        return liveHook(HOOK_FRAME_PUSH, mutex, 0u64, 0u64) | PIN_FRAME_ROOT
    }
    let _ = atomicFetchAddU32(syncAddrToU32Ptr(node + NODE_BUSY), 1u32)
    return node
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func livePinnedMutex(pin: UInt64): UInt64 {
    if (!schedLiveIsActive()) {
        return liveHook(HOOK_PINNED_MUTEX, pin, 0u64, 0u64)
    }
    if ((pin & PIN_FRAME_ROOT) != 0u64) {
        return liveHook(HOOK_FRAME_LOAD, pin ^ PIN_FRAME_ROOT, 0u64, 0u64)
    }
    return nodeLoadOwner(pin)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func liveUnpinMutex(pin: UInt64): Unit {
    if (!schedLiveIsActive()) {
        let _ = liveHook(HOOK_UNPIN_MUTEX, pin, 0u64, 0u64)
        return
    }
    if ((pin & PIN_FRAME_ROOT) != 0u64) {
        let _ = liveHook(HOOK_FRAME_POP, pin ^ PIN_FRAME_ROOT, 0u64, 0u64)
        return
    }
    let _ = atomicFetchSubU32(syncAddrToU32Ptr(pin + NODE_BUSY), 1u32)
}

// ---------------------------------------------------------------------------
// Retirement
// ---------------------------------------------------------------------------

// Pushes the idle nodes of one list onto the `pending` chain. List lock held.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func retireSnapshot(first: UInt64, chain: UInt64): UInt64 {
    var head = chain
    var node = first
    while (node != 0u64) {
        if (nodeBusy(node) == 0u32) {
            rawWriteU64(node + NODE_PENDING, head)
            head = node
        }
        node = rawReadU64(node + NODE_NEXT)
    }
    return head
}

// Unlinks dead nodes that are still idle and chains them through `pending`.
// List lock held.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func retireUnlink(headAddr: UInt64): UInt64 {
    var retired = 0u64
    var link = headAddr
    while (true) {
        let node = rawReadU64(link)
        if (node == 0u64) {
            return retired
        }
        let dead = rawReadU32(node + NODE_DEAD) != 0u32
        rawWriteU32(node + NODE_DEAD, 0u32)
        if (dead && nodeBusy(node) == 0u32) {
            rawWriteU64(link, rawReadU64(node + NODE_NEXT))
            rawWriteU64(node + NODE_PENDING, retired)
            retired = node
        } else {
            link = node + NODE_NEXT
        }
    }
    return retired
}

// Frees the nodes whose owner the collector found dead. Runs on the GC driver
// after weak processing.
//
// The list lock is never held across membership of the suspendible thread set:
// mutators take it outside a safe region, so holding it while joining could
// stall a pause behind a mutator that waits for the lock. The barriers of the
// middle phase run inside the set, so no pause can split a liveness check from
// the colour it writes. The retire lock serializes passes, so a node in the
// snapshot is only freed by this pass.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncLiveRetireDead(): UInt64 {
    let store = syncPoolGet()
    if (store == 0u64) {
        return 0u64
    }
    storeLock(store + STORE_RETIRE_LOCK)

    storeLock(store + STORE_LIST_LOCK)
    var chain = retireSnapshot(rawReadU64(store + STORE_WAIT_SETS), 0u64)
    chain = retireSnapshot(rawReadU64(store + STORE_MUTEX_WAITS), chain)
    storeUnlock(store + STORE_LIST_LOCK)

    var deadCount = 0u64
    if (chain != 0u64) {
        let joined = liveHook(HOOK_STS_ENTER, 0u64, 0u64, 0u64)
        while (chain != 0u64) {
            if (liveHook(HOOK_WEAK_IS_DEAD, rawReadU64(chain + NODE_SLOT), 0u64, 0u64) != 0u64) {
                rawWriteU32(chain + NODE_DEAD, 1u32)
                deadCount = deadCount + 1u64
            }
            chain = rawReadU64(chain + NODE_PENDING)
        }
        let _ = liveHook(HOOK_STS_LEAVE, joined, 0u64, 0u64)
    }
    if (deadCount != 0u64) {
        storeLock(store + STORE_LIST_LOCK)
        var waitSets = retireUnlink(store + STORE_WAIT_SETS)
        var mutexWaits = retireUnlink(store + STORE_MUTEX_WAITS)
        storeUnlock(store + STORE_LIST_LOCK)
        while (waitSets != 0u64) {
            let next = rawReadU64(waitSets + NODE_PENDING)
            waitSetDestroy(waitSets)
            waitSets = next
        }
        while (mutexWaits != 0u64) {
            let next = rawReadU64(mutexWaits + NODE_PENDING)
            mutexWaitDestroy(mutexWaits)
            mutexWaits = next
        }
    }
    storeUnlock(store + STORE_RETIRE_LOCK)
    return 0u64
}
