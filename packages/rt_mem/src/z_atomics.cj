// Word operations shared by ZGC page metadata and remembered sets.
package rt_mem

// On x86-64 mov supplies acquire ordering; omitting nomem also prevents
// compiler reordering. Keep the locked compare-exchange sequentially consistent.
@When[arch == "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func zxLoadU64(ptr: CPointer<UInt64>): UInt64 {
    var out = 0u64
    unsafe { asm("mov {out}, [{ptr}]", out = out("reg") out, ptr = in("reg") ptr, options(nostack)) }
    return out
}

@When[arch != "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func zxLoadU64(ptr: CPointer<UInt64>): UInt64 {
    return atomicLoadAcquireU64(ptr)
}

@When[arch == "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func zxCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    var old = expected
    unsafe { asm("lock cmpxchg [{ptr}], {desired}", old = inout("rax") old, desired = in("reg") desired, ptr = in("reg") ptr, options(nostack)) }
    return old
}

@When[arch != "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func zxCasU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    return atomicCasValU64(ptr, expected, desired)
}

// Return the previous word without a locked access if all bits are already set.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func zxSetBits(ptr: CPointer<UInt64>, mask: UInt64): UInt64 {
    var old = zxLoadU64(ptr)
    while ((old & mask) != mask) {
        let seen = zxCasU64(ptr, old, old | mask)
        if (seen == old) { return old }
        old = seen
    }
    return old
}
