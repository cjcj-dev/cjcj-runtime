// Layer 3b (`rt_sync`) — Off-heap mmap slab pool for 64-byte futex wait nodes.
//
// Each `SyncWaitNode` is cache-line aligned (64 bytes) to eliminate false sharing:
//   +0   futexWord : UInt32  (semaphore count for Mutex, generation seq for CondVar/Future)
//   +4   waiters   : UInt32  (semaphore waiters or native generation waiters)
//   +8   next      : UInt64  (freelist link)
//   +16  tsSec     : Int64   (KernelTimespec.tvSec for timed futex wait / nanosleep)
//   +24  tsNsec    : Int64   (KernelTimespec.tvNsec)
//   +32  nowSec    : Int64   (scratch KernelTimespec for CLOCK_MONOTONIC)
//   +40  nowNsec   : Int64
//   +48  busy      : UInt32  (active parked-waiter pin count; Sync.h:24,31)
//   +52  flags     : UInt32  (reserved node flags)
//   +56  ownerSlot : UInt64  (optional off-heap GC handle slot; Sync.h:23,30)
//
// Zero managed heap allocation, zero libc, 100% `@NoHeapAlloc` & `--freestanding`-clean.

package rt_sync

import rt_asm.{asmRtRootSlot, RT_ROOT_SLOT_SYNC_POOL}
import rt_sys.{
    KernelTimespec,
    sysMmap,
    sysMunmap,
    VMEM_PROT_RW,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS
}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32,
    atomicCasValU64,
    atomicLoadAcquireU64,
    rawReadU64,
    rawWriteU64,
    rawMemZero
}

public const SYNC_NODE_BYTES: UInt64 = 64u64
public const SYNC_NODE_OFF_FUTEX: UInt64 = 0u64
public const SYNC_NODE_OFF_WAITERS: UInt64 = 4u64
public const SYNC_NODE_OFF_NEXT: UInt64 = 8u64
public const SYNC_NODE_OFF_TS: UInt64 = 16u64
public const SYNC_NODE_OFF_NOW: UInt64 = 32u64
public const SYNC_NODE_OFF_BUSY: UInt64 = 48u64
public const SYNC_NODE_OFF_FLAGS: UInt64 = 52u64
public const SYNC_NODE_OFF_OWNER_HANDLE: UInt64 = 56u64

// Slab size: 64 KiB = 1024 nodes per slab (grows on demand via anonymous mmap).
const SYNC_SLAB_BYTES: UInt64 = 65536u64
const SYNC_SLAB_NODES: UInt64 = 1024u64

// Pool header layout (in a dedicated 4096-byte anonymous page):
//   +0  lock       : FutexMutex (4B)
//   +8  freelist   : UInt64
//   +16 totalAllocated : UInt64
//   +24 totalInUse     : UInt64
//   +64 saferegionCtrl : UInt64 (lazy CAS-published off-heap SyncSaferegionControl page)
const POOL_OFF_LOCK: UInt64 = 0u64
const POOL_OFF_FREELIST: UInt64 = 8u64
const POOL_OFF_ALLOCATED: UInt64 = 16u64
const POOL_OFF_INUSE: UInt64 = 24u64
const POOL_OFF_SAFEREGION: UInt64 = 64u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func syncAddrToU32Ptr(addr: UInt64): CPointer<UInt32> {
    return unsafe { CPointer<UInt32>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func syncAddrToU64Ptr(addr: UInt64): CPointer<UInt64> {
    return unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func syncAddrToTsPtr(addr: UInt64): CPointer<KernelTimespec> {
    return unsafe { CPointer<KernelTimespec>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func poolLockPtr(pool: UInt64): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(pool + POOL_OFF_LOCK)) }
}

// Lazily initializes the global off-heap pool header (lock-free CAS publish on `.bss` slot;
// losing racer unmaps its candidate mapping, zero split pool, full Acquire/Release visibility).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func syncPoolGet(): UInt64 {
    let rootSlot = asmRtRootSlot(RT_ROOT_SLOT_SYNC_POOL)
    let cur = atomicLoadAcquireU64(rootSlot)
    if (cur != 0u64) {
        return cur
    }
    let mapRes = sysMmap(0u64, 4096u64, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    if (mapRes.isErr()) {
        return 0u64
    }
    let candidate = mapRes.valU64()
    futexMutexInit(poolLockPtr(candidate))
    let prev = atomicCasValU64(rootSlot, 0u64, candidate)
    if (prev == 0u64) {
        return candidate
    }
    let _ = sysMunmap(candidate, 4096u64)
    return prev
}

// Refills the pool freelist with a fresh 64 KiB slab. Caller holds poolLockPtr(pool).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func syncPoolGrowLocked(pool: UInt64): Bool {
    let mapRes = sysMmap(0u64, SYNC_SLAB_BYTES, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    if (mapRes.isErr()) {
        return false
    }
    let base = mapRes.valU64()
    var head = rawReadU64(pool + POOL_OFF_FREELIST)
    var i = 0u64
    while (i < SYNC_SLAB_NODES) {
        let node = base + i * SYNC_NODE_BYTES
        rawWriteU64(node + SYNC_NODE_OFF_NEXT, head)
        head = node
        i = i + 1u64
    }
    rawWriteU64(pool + POOL_OFF_FREELIST, head)
    rawWriteU64(pool + POOL_OFF_ALLOCATED, rawReadU64(pool + POOL_OFF_ALLOCATED) + SYNC_SLAB_NODES)
    return true
}

// Allocates a zeroed 64-byte `SyncWaitNode` from the off-heap slab pool. Returns 0 on OOM.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncNodeAlloc(): UInt64 {
    let pool = syncPoolGet()
    if (pool == 0u64) {
        return 0u64
    }
    let lock = poolLockPtr(pool)
    futexMutexLock(lock)
    var head = rawReadU64(pool + POOL_OFF_FREELIST)
    if (head == 0u64) {
        if (!syncPoolGrowLocked(pool)) {
            futexMutexUnlock(lock)
            return 0u64
        }
        head = rawReadU64(pool + POOL_OFF_FREELIST)
    }
    let next = rawReadU64(head + SYNC_NODE_OFF_NEXT)
    rawWriteU64(pool + POOL_OFF_FREELIST, next)
    rawWriteU64(pool + POOL_OFF_INUSE, rawReadU64(pool + POOL_OFF_INUSE) + 1u64)
    futexMutexUnlock(lock)
    rawMemZero(head, SYNC_NODE_BYTES)
    return head
}

// Returns a `SyncWaitNode` to the off-heap slab pool.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncNodeFree(node: UInt64): Unit {
    if (node == 0u64) {
        return
    }
    let pool = atomicLoadAcquireU64(asmRtRootSlot(RT_ROOT_SLOT_SYNC_POOL))
    if (pool == 0u64) {
        return
    }
    let lock = poolLockPtr(pool)
    futexMutexLock(lock)
    let head = rawReadU64(pool + POOL_OFF_FREELIST)
    rawWriteU64(node + SYNC_NODE_OFF_NEXT, head)
    rawWriteU64(pool + POOL_OFF_FREELIST, node)
    rawWriteU64(pool + POOL_OFF_INUSE, rawReadU64(pool + POOL_OFF_INUSE) - 1u64)
    futexMutexUnlock(lock)
}

// Atomically installs a lazily allocated `SyncWaitNode` into `*slotAddr` (CAS-once).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func syncGetOrAllocNode(slotAddr: UInt64): UInt64 {
    let slotPtr = syncAddrToU64Ptr(slotAddr)
    let existing = atomicLoadAcquireU64(slotPtr)
    if (existing != 0u64) {
        return existing
    }
    let fresh = syncNodeAlloc()
    if (fresh == 0u64) {
        return 0u64
    }
    let prev = atomicCasValU64(slotPtr, 0u64, fresh)
    if (prev == 0u64) {
        return fresh
    }
    syncNodeFree(fresh)
    return prev
}

// Returns the active parked-waiter pin count on an off-heap `SyncWaitNode` (`Sync.h:24,31`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func syncNodeBusyCount(node: UInt64): UInt32 {
    if (node == 0u64) {
        return 0u32
    }
    return atomicLoadAcquireU32(syncAddrToU32Ptr(node + SYNC_NODE_OFF_BUSY))
}
