// Layer 1a (`rt_mem`) — Hardware Lock-Free Atomics, Fences & 3-Tier `SpinBackoff`
//
// Coordinates shared atomic API across:
//   - L2 `rt_zgc` (`z_forwarding.cj`, `z_granule_map.cj`, `z_mark_stack.cj`, `z_page.cj`)
//   - L3 `rt_sched` (`work_deque.cj` Chase-Lev deque, `handshake.cj`, `safepoint.cj`)
//   - L1 `rt_obj` (`TypeInfo` mTableDesc & `IsSuperReady` acquire/release publication)
//
// The rt_asm wrappers call the shared LLVM atomic primitives in
// rt_asm/src/ir/atomics_and_hooks.ll. Linux LTO can inline them into callers.

package rt_mem

import rt_asm.*
import rt_sys.*

// C11 / LLVM / `rt_sched` canonical memory ordering constants
public const MEMORY_ORDER_RELAXED: Int32 = 0i32
public const MEMORY_ORDER_CONSUME: Int32 = 1i32
public const MEMORY_ORDER_ACQUIRE: Int32 = 2i32
public const MEMORY_ORDER_RELEASE: Int32 = 3i32
public const MEMORY_ORDER_ACQ_REL: Int32 = 4i32
public const MEMORY_ORDER_SEQ_CST: Int32 = 5i32

// Inline value-type atomic cells (embeddable inside `@C` structs with zero GC heap allocation)
@C
public struct AtomicWord32 {
    public var raw: UInt32 = 0u32
}

@C
public struct AtomicWord64 {
    public var raw: UInt64 = 0u64
}

// =============================================================================
// 1. 32-Bit Lock-Free Raw-Pointer Atomics (`UInt32` & `Int32`)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadU32(ptr: CPointer<UInt32>, order: Int32): UInt32 {
    return asmAtomicLoadU32(ptr, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadAcquireU32(ptr: CPointer<UInt32>): UInt32 {
    return asmAtomicLoadU32(ptr, MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreU32(ptr: CPointer<UInt32>, val: UInt32, order: Int32): Unit {
    asmAtomicStoreU32(ptr, val, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreReleaseU32(ptr: CPointer<UInt32>, val: UInt32): Unit {
    asmAtomicStoreU32(ptr, val, MEMORY_ORDER_RELEASE)
}

// Strong CAS returning previous value in `*ptr` (ideal for state-machine loops)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasValU32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): UInt32 {
    return asmAtomicCasU32(ptr, expected, desired)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasBoolU32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): Bool {
    return asmAtomicCasU32(ptr, expected, desired) == expected
}

// Pending counters must never wrap to zero. Return the previous count even
// when a notification coalesces at capacity.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func atomicSaturatingIncrementU32(ptr: CPointer<UInt32>): UInt32 {
    var count = atomicLoadAcquireU32(ptr)
    while (count != 0xFFFF_FFFFu32) {
        let prev = atomicCasValU32(ptr, count, count + 1u32)
        if (prev == count) { break }
        count = prev
    }
    return count
}

// A failed CAS gives the next sample. Only an observed zero permits a
// caller scanning pending counters to move on to the next slot.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func atomicTryDecrementU32(ptr: CPointer<UInt32>, sample: UInt32): Bool {
    var count = sample
    while (count != 0u32) {
        let prev = atomicCasValU32(ptr, count, count - 1u32)
        if (prev == count) { return true }
        count = prev
    }
    return false
}

// C11 `compare_exchange_strong` updating `*expectedPtr` on failure (`rt_sched` compatible)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCompareExchangeU32(
    ptr: CPointer<UInt32>,
    expectedPtr: CPointer<UInt32>,
    desired: UInt32
): Bool {
    let exp = unsafe { expectedPtr.read() }
    let prev = asmAtomicCasU32(ptr, exp, desired)
    if (prev == exp) {
        return true
    }
    unsafe { expectedPtr.write(prev) }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicExchangeU32(ptr: CPointer<UInt32>, val: UInt32): UInt32 {
    return asmAtomicXchgU32(ptr, val)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchAddU32(ptr: CPointer<UInt32>, delta: UInt32): UInt32 {
    return asmAtomicFetchAddU32(ptr, delta)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchSubU32(ptr: CPointer<UInt32>, delta: UInt32): UInt32 {
    return asmAtomicFetchAddU32(ptr, 0u32 - delta)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchOrU32(ptr: CPointer<UInt32>, mask: UInt32): UInt32 {
    return asmAtomicFetchOrU32(ptr, mask)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchAndU32(ptr: CPointer<UInt32>, mask: UInt32): UInt32 {
    return asmAtomicFetchAndU32(ptr, mask)
}

// =============================================================================
// 2. 64-Bit Lock-Free Raw-Pointer Atomics (`UInt64` & `Int64`)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadU64(ptr: CPointer<UInt64>, order: Int32): UInt64 {
    return asmAtomicLoadU64(ptr, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadAcquireU64(ptr: CPointer<UInt64>): UInt64 {
    return asmAtomicLoadU64(ptr, MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreU64(ptr: CPointer<UInt64>, val: UInt64, order: Int32): Unit {
    asmAtomicStoreU64(ptr, val, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreReleaseU64(ptr: CPointer<UInt64>, val: UInt64): Unit {
    asmAtomicStoreU64(ptr, val, MEMORY_ORDER_RELEASE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasValU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    return asmAtomicCasU64(ptr, expected, desired)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasBoolU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): Bool {
    return asmAtomicCasU64(ptr, expected, desired) == expected
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCompareExchangeU64(
    ptr: CPointer<UInt64>,
    expectedPtr: CPointer<UInt64>,
    desired: UInt64
): Bool {
    let exp = unsafe { expectedPtr.read() }
    let prev = asmAtomicCasU64(ptr, exp, desired)
    if (prev == exp) {
        return true
    }
    unsafe { expectedPtr.write(prev) }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicExchangeU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    return asmAtomicXchgU64(ptr, val)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchAddU64(ptr: CPointer<UInt64>, delta: UInt64): UInt64 {
    return asmAtomicFetchAddU64(ptr, delta)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchSubU64(ptr: CPointer<UInt64>, delta: UInt64): UInt64 {
    return asmAtomicFetchAddU64(ptr, 0u64 - delta)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchOrU64(ptr: CPointer<UInt64>, mask: UInt64): UInt64 {
    return asmAtomicFetchOrU64(ptr, mask)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchAndU64(ptr: CPointer<UInt64>, mask: UInt64): UInt64 {
    return asmAtomicFetchAndU64(ptr, mask)
}

// Signed `Int64` wrappers for `rt_sched` Chase-Lev `top` / `bottom` deque cursors
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadI64(ptr: CPointer<Int64>, order: Int32): Int64 {
    return Int64(asmAtomicLoadU64(CPointer<UInt64>(ptr), order))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreI64(ptr: CPointer<Int64>, val: Int64, order: Int32): Unit {
    asmAtomicStoreU64(CPointer<UInt64>(ptr), UInt64(val), order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasBoolI64(ptr: CPointer<Int64>, expected: Int64, desired: Int64): Bool {
    return asmAtomicCasU64(CPointer<UInt64>(ptr), UInt64(expected), UInt64(desired)) == UInt64(expected)
}

// =============================================================================
// 3. Hardware Memory Fences, CPU Pause & HotSpot-Aligned `SpinBackoff`
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFenceAcquire(): Unit {
    asmAtomicFenceAcquire()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFenceRelease(): Unit {
    asmAtomicFenceRelease()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFenceSeqCst(): Unit {
    asmAtomicFenceSeqCst()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cpuPause(): Unit {
    asmCpuPause()
}

// HotSpot `SpinYield` (`hotspot/share/utilities/spinYield.hpp:35-70`)
public const SPIN_BACKOFF_DEFAULT_SPINS: UInt32 = 256u32
public const SPIN_BACKOFF_DEFAULT_YIELDS: UInt32 = 32u32

@C
public struct SpinBackoff {
    public var spins: UInt32 = 0u32
    public var yields: UInt32 = 0u32
    public var spinLimit: UInt32 = SPIN_BACKOFF_DEFAULT_SPINS
    public var yieldLimit: UInt32 = SPIN_BACKOFF_DEFAULT_YIELDS

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public mut func step(): Unit {
        if (spins < spinLimit) {
            spins = spins + 1u32
            asmCpuPause()
        } else {
            yields = yields + 1u32
            sysSchedYield()
        }
    }
}
