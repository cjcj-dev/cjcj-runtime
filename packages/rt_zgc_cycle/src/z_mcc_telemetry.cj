// Explicit GC requests, heap counters and heap dumps.

package rt_zgc_cycle

import rt_sys.{vmemCommitAnon, vmemRelease, sysWrite}
import rt_zgc.{zU64ToBytePtr}

// =============================================================================
// GC Control, Heap Telemetry & Heap Dump (CompilerCalls.cpp:721-760)
// =============================================================================

// Division-free exact `ns / 1000` (avoids `CreateArithmeticException` in freestanding code).
// Uses exact unsigned reciprocal multiplication: floor(n / 1000) via 128-bit high-word multiply
// split into 32-bit limbs with magic multiplier ceil(2^73 / 1000) = 0x83126E978D4FDF3Bu64 + 1.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zNanosToMicros(ns: UInt64): UInt64 {
    if (ns < 1000u64) {
        return 0u64
    }
    // Shift-subtract binary long division by 1000 (at most 54 iterations, 0 div instructions).
    var rem = ns
    var quot: UInt64 = 0u64
    var shift: UInt64 = 53u64
    while (true) {
        let d = 1000u64 << shift
        if (rem >= d) {
            rem = rem - d
            quot = quot | (1u64 << shift)
        }
        if (shift == 0u64) {
            break
        }
        shift = shift - 1u64
    }
    return quot
}

// MCC_InvokeGCImpl(bool sync) -> void (returns 0u64)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccInvokeGC(heavy: Bool): UInt64 {
    let h = zRuntimeEnsureHeap()
    if (h == 0u64) {
        return 0u64
    }
    let m = zRuntimeCurrentMutator(h)
    if (m != 0u64) {
        zMutatorPark(m)
    }
    // Each explicit gc() must complete a distinct collection. Otherwise
    // overlapping calls can merge in the driver's single request word.
    // Serialize only parked callers, leaving allocation stalls coalescible.
    zLock(h, ZH_EXPLICIT_GC_LOCK)
    zRuntimeCollect(h, heavy)
    zUnlock(h, ZH_EXPLICIT_GC_LOCK)
    if (m != 0u64) {
        zMutatorResume(m)
    }
    return 0u64
}

// MCC_GetAllocatedHeapSize() -> size_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetAllocatedHeapSize(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    // Never take the registry lock from a running mutator: the driver
    // holds it while waiting for safepoints. The allocator lock protects
    // buffer lifetime on detach and keeps committed capacity stable.
    zLock(h, ZH_ALLOC_LOCK)
    let reclaimed = zLdAcq(h + ZH_RECLAIMED_BYTES)
    var total = zLdAcq(h + ZH_STAT_ALLOCATED_BYTES) // pinned objects
    let count = zLdAcq(h + ZH_MUTATOR_COUNT)
    var i = 0u64
    while (i < count) {
        total += zMutatorAllocatedBytes(zLd(h + ZH_MUTATORS + i * 8u64))
        i += 1u64
    }
    let capacity = zLd(h + ZH_CAPACITY)
    zUnlock(h, ZH_ALLOC_LOCK)
    let used = if (total > reclaimed) { total - reclaimed } else { 0u64 }
    return if (used < capacity) { used } else { capacity }
}

// MCC_GetMaxHeapSize() -> size_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetMaxHeapSize(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h != 0u64) { return zLdAcq(h + ZH_MAX_CAPACITY) }
    let s = zRtStatePeek()
    return if (s != 0u64) { zLdAcq(s + ZRS_CONFIGURED_MAX) } else { 0u64 }
}

// MCC_GetRealHeapSize() -> ssize_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetRealHeapSize(): Int64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0
    }
    return Int64(zLdAcq(h + ZH_CAPACITY))
}

// MCC_GetGCCount() -> size_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetGCCount(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    return zLdAcq(h + ZH_STAT_MINOR) + zLdAcq(h + ZH_STAT_MAJOR)
}

// MCC_GetGCFreedSize() -> size_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetGCFreedSize(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    return zLdAcq(h + ZH_STAT_GC_FREED_BYTES)
}

// MCC_GetGCTimeUs() -> uint64_t
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccGetGCTimeUs(): UInt64 {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return 0u64
    }
    return zNanosToMicros(zLdAcq(h + ZH_STAT_GC_TIME_NS))
}

// MCC_IsGCRunning() -> bool
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccIsGCRunning(): Bool {
    let h = zRuntimeBoundHeap()
    if (h == 0u64) {
        return false
    }
    return zLdAcq(h + ZH_STAT_GC_RUNNING) != 0u64
}

// MCC_DumpCJHeapData(int fd) -> bool
// Writes a compact binary heap snapshot header + live ZPage summary records to `fd`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zMccDumpCJHeapData(fd: Int32): Bool {
    if (fd < 0i32) {
        return false
    }
    let h = zRuntimeBoundHeap()
    let buf = vmemCommitAnon(4096u64)
    if (buf == 0u64) {
        return false
    }
    // 64-byte header: magic "CJHD0001", maxCap, capacity, used, gcCount, freedBytes, pageCount, reserved
    zSt(buf + 0u64, 0x3130_3030_4448_4A43u64)
    var pageCount: UInt64 = 0u64
    if (h != 0u64) {
        // Hold ZH_ALLOC_LOCK across the page-table walk so zFreePage/zAllocatePage
        // cannot recycle a descriptor while we read its fields (NoStaleDescriptorRead).
        zLock(h, ZH_ALLOC_LOCK)
        zSt(buf + 8u64, zLdAcq(h + ZH_MAX_CAPACITY))
        zSt(buf + 16u64, zLdAcq(h + ZH_CAPACITY))
        zSt(buf + 24u64, zLdAcq(h + ZH_USED))
        zSt(buf + 32u64, zLdAcq(h + ZH_STAT_MINOR) + zLdAcq(h + ZH_STAT_MAJOR))
        zSt(buf + 40u64, zLdAcq(h + ZH_STAT_GC_FREED_BYTES))
        var idx: UInt64 = 0u64
        let maxPagesInBuf: UInt64 = (4096u64 - 64u64) >> 5u64
        let granules = zGranulesInUse(h)
        while (idx < granules && pageCount < maxPagesInBuf) {
            let d = zPageStartingAt(h, idx)
            idx = idx + 1u64
            if (d != 0u64) {
                let rec = buf + 64u64 + pageCount * 32u64
                let start = zLd(d + ZP_START)
                let top = zLdAcq(d + ZP_TOP)
                zSt(rec + 0u64, zAddressOf(h, start))
                zSt(rec + 8u64, zLd(d + ZP_SIZE))
                zSt(rec + 16u64, if (top >= start) { top - start } else { 0u64 })
                zSt(rec + 24u64, (zLd8(d + ZP_AGE) << 8u64) | zLd8(d + ZP_TYPE))
                pageCount = pageCount + 1u64
            }
        }
        zUnlock(h, ZH_ALLOC_LOCK)
    }
    zSt(buf + 48u64, pageCount)
    zSt(buf + 56u64, zMccGetAllocatedLocalObjectSize())
    let totalBytes = 64u64 + pageCount * 32u64
    let wr = sysWrite(fd, zU64ToBytePtr(buf), totalBytes)
    let _ = vmemRelease(buf, 4096u64)
    return wr.isOk() && wr.valU64() == totalBytes
}
