// Raw allocation, pointer conversions, synchronization and intrusive lists.

package rt_sched

import rt_asm.asmCpuPause
import rt_sys.{sysSchedYield, sysFutexWaitRelNanos, sysFutexWakeAddr}
import rt_mem.{
    rawReadU64,
    rawWriteU64,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32
}

// Allocator bindings for unmanaged scheduler storage.

@FastNative
foreign func calloc(nmemb: UIntNative, size: UIntNative): CPointer<UInt8>

@FastNative
foreign func free(ptr: CPointer<UInt8>): Unit

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCalloc(bytes: UInt64): UInt64 {
    let p = unsafe { calloc(UIntNative(1u64), UIntNative(bytes)) }
    return UInt64(p.toUIntNative())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCallocAligned(bytes: UInt64, alignment: UInt64): (UInt64, UInt64) {
    if (bytes == 0u64 || alignment == 0u64 || bytes > !0u64 - (alignment - 1u64)) { return (0u64, 0u64) }
    let base = schedCalloc(bytes + alignment - 1u64)
    if (base == 0u64) { return (0u64, 0u64) }
    let aligned = (base + alignment - 1u64) & !(alignment - 1u64)
    return (aligned, base)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedFree(addr: UInt64): Unit {
    if (addr != 0u64) {
        let zero = CPointer<UInt8>()
        unsafe { free(zero + Int64(addr)) }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func u64ToU32Ptr(addr: UInt64): CPointer<UInt32> {
    let zero = CPointer<UInt8>()
    return CPointer<UInt32>(unsafe { zero + Int64(addr) })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func u64ToU64Ptr(addr: UInt64): CPointer<UInt64> {
    let zero = CPointer<UInt8>()
    return CPointer<UInt64>(unsafe { zero + Int64(addr) })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func u64ToU8Ptr(addr: UInt64): CPointer<UInt8> {
    let zero = CPointer<UInt8>()
    return unsafe { zero + Int64(addr) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func u64ToUnitPtr(addr: UInt64): CPointer<Unit> {
    let zero = CPointer<UInt8>()
    return CPointer<Unit>(unsafe { zero + Int64(addr) })
}

// Internal Raw Spinlock & Counting Futex Semaphore (Zero libc)

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func spinLockAddr(lockAddr: UInt64): Unit {
    let p = u64ToU32Ptr(lockAddr)
    if (memLdU32(p, MEMORY_ORDER_RELAXED) == 0u32 && memCasU32(p, 0u32, 1u32) == 0u32) {
        return
    }
    var spins: UInt32 = 0u32
    while (true) {
        if (memLdU32(p, MEMORY_ORDER_RELAXED) == 0u32 && memCasU32(p, 0u32, 1u32) == 0u32) {
            return
        }
        if (spins < 1024u32) {
            asmCpuPause()
            spins = spins + 1u32
        } else {
            sysSchedYield()
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func spinTryLockAddr(lockAddr: UInt64): Bool {
    let p = u64ToU32Ptr(lockAddr)
    if (memLdU32(p, MEMORY_ORDER_RELAXED) != 0u32) {
        return false
    }
    return memCasU32(p, 0u32, 1u32) == 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func spinUnlockAddr(lockAddr: UInt64): Unit {
    memStU32(u64ToU32Ptr(lockAddr), 0u32, MEMORY_ORDER_RELEASE)
}

// Each carrier has one waiter. Only an empty semaphore can be marked
// sleeping. The first post replaces that marker with a durable permit.
const SEM_SLEEPING: UInt32 = 0x8000_0000u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func futexSemPost(semAddr: UInt64): Unit {
    let p = u64ToU32Ptr(semAddr)
    while (true) {
        let cur = memLdU32(p, MEMORY_ORDER_ACQUIRE)
        let next = if (cur == SEM_SLEEPING) { 1u32 } else { cur + 1u32 }
        if (memCasU32(p, cur, next) == cur) {
            if (cur == SEM_SLEEPING) { let _ = sysFutexWakeAddr(semAddr, 1i32) }
            return
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func futexSemWait(semAddr: UInt64): Unit {
    let p = u64ToU32Ptr(semAddr)
    while (true) {
        let cur = memLdU32(p, MEMORY_ORDER_ACQUIRE)
        if (cur == 0u32) {
            if (memCasU32(p, 0u32, SEM_SLEEPING) != 0u32) { continue }
        } else if (cur != SEM_SLEEPING) {
            if (memCasU32(p, cur, cur - 1u32) == cur) { return }
            continue
        }
        // A racing post changes the expected word before the kernel can
        // park us. On EINTR/spurious return retry against the same marker.
        let token = workerCall(MN_ENTER_SAFE, 0u64, 0u64)
        let _ = sysFutexWaitRelNanos(semAddr, SEM_SLEEPING, 0u64)
        let _ = workerCall(MN_LEAVE_SAFE, token, 0u64)
    }
}

// Intrusive Doubly-Linked List Helpers (`Dulink` at `headPrev/+0, headNext/+8`)

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlInit(head: UInt64): Unit {
    rawWriteU64(head, head)
    rawWriteU64(head + 8u64, head)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlIsEmpty(head: UInt64): Bool {
    return rawReadU64(head + 8u64) == head
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlPushTail(head: UInt64, node: UInt64): Unit {
    let tail = rawReadU64(head)
    rawWriteU64(node, tail)
    rawWriteU64(node + 8u64, head)
    rawWriteU64(tail + 8u64, node)
    rawWriteU64(head, node)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlPushHead(head: UInt64, node: UInt64): Unit {
    let first = rawReadU64(head + 8u64)
    rawWriteU64(node, head)
    rawWriteU64(node + 8u64, first)
    rawWriteU64(first, node)
    rawWriteU64(head + 8u64, node)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlRemove(node: UInt64): Unit {
    let prev = rawReadU64(node)
    let next = rawReadU64(node + 8u64)
    if (prev != 0u64 && next != 0u64) {
        rawWriteU64(prev + 8u64, next)
        rawWriteU64(next, prev)
    }
    rawWriteU64(node, node)
    rawWriteU64(node + 8u64, node)
}
