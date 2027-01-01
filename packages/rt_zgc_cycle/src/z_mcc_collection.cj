// GC driver loop and the heuristics that decide when to collect.

package rt_zgc_cycle

import rt_sched.{schedMonotonicNanos}
import rt_sys.{KernelTimespec, osAddrWaitTimed32, osAddrWakeAll32}
import rt_mem.{atomicLoadAcquireU32, atomicStoreReleaseU32}
import rt_zgc.{Z_GRANULE_SIZE}

const Z_CACHE_DELAY_NS = 2000000000u64
const Z_WARM_CACHE = 32u64 * 1024u64 * 1024u64

// Use the existing driver mailbox for a single delayed trim. A request or
// shutdown interrupts the wait. A busy nursery keeps its pages even when
// the time between collections happens to exceed the delay.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zWaitForRequest(h: UInt64): Unit {
    let word = h + ZH_REQUEST
    var used = zLdAcq(h + ZH_USED)
    while (zLdAcq(h + ZH_CACHED) >= Z_WARM_CACHE + Z_GRANULE_SIZE) {
        let start = UInt64(schedMonotonicNanos())
        var elapsed = 0u64
        while (elapsed < Z_CACHE_DELAY_NS) {
            if (atomicLoadAcquireU32(zU32Ptr(word)) != 0u32) { return }
            var ts = KernelTimespec.fromNanos(Z_CACHE_DELAY_NS - elapsed)
            let _ = unsafe { osAddrWaitTimed32(zU32Ptr(word), 0u32, CPointer<KernelTimespec>(inout ts)) }
            elapsed = UInt64(schedMonotonicNanos()) - start
        }
        if (atomicLoadAcquireU32(zU32Ptr(word)) != 0u32) { return }
        let now = zLdAcq(h + ZH_USED)
        if (now == used) {
            // Drop the allocator lock between batches and give new
            // requests priority over draining a multi-gigabyte burst.
            while (atomicLoadAcquireU32(zU32Ptr(word)) == 0u32 && zLdAcq(h + ZH_USED) == used) {
                if (zTrimCache(h, Z_WARM_CACHE, Z_WARM_CACHE) < Z_WARM_CACHE) { break }
            }
            zSt(h + ZH_CACHE_EXCESS_SINCE, 0u64)
            break
        }
        used = now
    }
    let _ = zAwaitChange(word, 0u32)
}

// Request, active cycle and completion number are serialized independently of
// registration. A forced collection targets a cycle that starts after its request.
// Allocation stalls can share an already active cycle before retrying allocation.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zDriverMain(h: UInt64): UInt64 {
    while (true) {
        zWaitForRequest(h)
        zLock(h, ZH_REQUEST_LOCK)
        let request = atomicLoadAcquireU32(zU32Ptr(h + ZH_REQUEST))
        if (request == Z_STOP) {
            zUnlock(h, ZH_REQUEST_LOCK)
            break
        }
        atomicStoreReleaseU32(zU32Ptr(h + ZH_REQUEST), 0u32)
        zStRel(h + ZH_ACTIVE, UInt64(request))
        zUnlock(h, ZH_REQUEST_LOCK)
        zRunCollection(h, request == 2u32)
        zLock(h, ZH_REQUEST_LOCK)
        let epoch = zU32Ptr(h + ZH_COMPLETE)
        atomicStoreReleaseU32(epoch, atomicLoadAcquireU32(epoch) + 1u32)
        zStRel(h + ZH_ACTIVE, 0u64)
        zUnlock(h, ZH_REQUEST_LOCK)
        let _ = osAddrWakeAll32(epoch)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRuntimeCollect(h: UInt64, major: Bool): Unit {
    let wantMajor = major || (g_zGcStress != 0u64 && zNeedsMajor(h))
    zLock(h, ZH_REQUEST_LOCK)
    if (zLdAcq(h + ZH_DRIVER) == 0u64) {
        zRunCollection(h, wantMajor)
        zUnlock(h, ZH_REQUEST_LOCK)
        return
    }
    let epoch = h + ZH_COMPLETE
    let before = atomicLoadAcquireU32(zU32Ptr(epoch))
    let busy = zLd(h + ZH_ACTIVE) != 0u64
    if (wantMajor || !busy) {
        let request = if (wantMajor) { 2u32 } else { 1u32 }
        if (atomicLoadAcquireU32(zU32Ptr(h + ZH_REQUEST)) < request) {
            zSignal(h + ZH_REQUEST, request)
        }
    }
    zUnlock(h, ZH_REQUEST_LOCK)
    let after = zAwaitChange(epoch, before)
    if (wantMajor && busy && after == before + 1u32) {
        let _ = zAwaitChange(epoch, after)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func zRuntimeSetGCThreshold(bytes: UInt64): Unit {
    let h = zRuntimeEnsureHeap()
    if (h == 0u64) { return }
    let max = zLd(h + ZH_MAX_CAPACITY)
    let limit = if (bytes < Z_GRANULE_SIZE) { Z_GRANULE_SIZE } else { bytes }
    // Publish one effective threshold for the common refill check.
    zLock(h, ZH_ALLOC_LOCK)
    zSt(h + ZH_USER_THRESHOLD, if (limit < max) { limit } else { max })
    zPublishThreshold(h, 0u64)
    zUnlock(h, ZH_ALLOC_LOCK)
}

// Keep an explicit setting across adaptive updates. Allow at least one
// granule of growth after a cycle when survivors exceed the request.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPublishThreshold(h: UInt64, adaptive: UInt64): Unit {
    let user = zLd(h + ZH_USER_THRESHOLD)
    let floor = zLd(h + ZH_LIVE_FLOOR)
    let limit = if (user > floor) { user } else { floor }
    zStRel(h + ZH_GC_THRESHOLD, if (user == 0u64) { adaptive } else { limit })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zBytesAllocatedSinceCompletedGC(h: UInt64): UInt64 {
    let now = zDriverStat(h, ZH_STAT_ALLOCATED_BYTES)
    let baseline = zLdAcq(h + ZH_ALLOCATED_BASELINE)
    return if (now > baseline) { now - baseline } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zGcAllocationHysteresis(threshold: UInt64, max: UInt64): UInt64 {
    let scaled = threshold >> 4u64
    let hysteresis = if (scaled < 65536u64) { 65536u64 } else { scaled }
    let room = if (max > threshold) { (max - threshold) >> 1u64 } else { 0u64 }
    return if (hysteresis < room) { hysteresis } else { room }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCollectionDue(h: UInt64): Bool {
    if (zLdAcq(h + ZH_ACTIVE) != 0u64 || zLdAcq(h + ZH_STAT_GC_RUNNING) != 0u64) { return false }
    let used = zLdAcq(h + ZH_USED)
    if (g_zGcStress != 0u64) {
        let max = zLd(h + ZH_MAX_CAPACITY)
        let minRes = zGranuleSize(h) << 1u64
        let pctRes = max >> 2u64
        let reserve = if (minRes > pctRes) { minRes } else { pctRes }
        if (used != 0u64 && max > reserve && used + reserve < max) { return true }
    }
    let threshold = zLdAcq(h + ZH_GC_THRESHOLD)
    if (used < threshold) { return false }
    // Explicit thresholds are absolute. Only adaptive refills need to sum
    // mutator counters to filter out page rounding after a completed cycle.
    if (zLdAcq(h + ZH_USER_THRESHOLD) != 0u64) { return true }
    let hysteresis = zGcAllocationHysteresis(threshold, zLd(h + ZH_MAX_CAPACITY))
    return zBytesAllocatedSinceCompletedGC(h) >= hysteresis
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zNeedsMajor(h: UInt64): Bool {
    if (g_zGcStress != 0u64) {
        let cycles = zLdAcq(h + ZH_STAT_MINOR) + zLdAcq(h + ZH_STAT_MAJOR)
        return (cycles & 1u64) == 1u64
    }
    // Young allocation bursts can fill the heap while the driver runs.
    // A major is useful only when there is old space to reclaim.
    return zLdAcq(h + ZH_OLD_USED) >= zLdAcq(h + ZH_MAJOR_THRESHOLD)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zPostProactive(h: UInt64): Bool {
    if (zLdAcq(h + ZH_DRIVER) == 0u64) { return false }
    zLock(h, ZH_REQUEST_LOCK)
    if (zCollectionDue(h) && atomicLoadAcquireU32(zU32Ptr(h + ZH_REQUEST)) == 0u32) {
        zSignal(h + ZH_REQUEST, if (zNeedsMajor(h)) { 2u32 } else { 1u32 })
    }
    zUnlock(h, ZH_REQUEST_LOCK)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCollectIfDue(h: UInt64): Unit {
    if (zCollectionDue(h) && !zPostProactive(h)) { zRuntimeCollect(h, zNeedsMajor(h)) }
}

// On large heaps allow another 64 MiB per roughly 512 MB/s allocated,
// capped at 128 MiB. Decay gradually to avoid alternating short and long
// cycles near a rate boundary. Explicit collections with little allocation
// cannot inflate this budget merely by arriving close together.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRateAllowance(h: UInt64, before: UInt64): UInt64 {
    let now = UInt64(schedMonotonicNanos())
    let last = zLd(h + ZH_LAST_GC_NS)
    zSt(h + ZH_LAST_GC_NS, now)
    if (last == 0u64 || now <= last) { return 0u64 }
    let elapsed = now - last
    let after = zLdAcq(h + ZH_ALLOCATED_BASELINE)
    let delta = if (after > before) { after - before } else { 0u64 }
    let step = 64u64 * 1024u64 * 1024u64
    let rate = if (delta >= elapsed) { step * 2u64 } else if (delta >= (elapsed >> 1u64)) {
        step
    } else { 0u64 }
    let previous = zLd(h + ZH_RATE_ALLOWANCE)
    let decay = previous - (previous >> 2u64)
    let extra = if (rate > decay) { rate } else { decay }
    zSt(h + ZH_RATE_ALLOWANCE, extra)
    return extra
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zRunCollection(h: UInt64, major: Bool): Unit {
    let before = zLdAcq(h + ZH_ALLOCATED_BASELINE)
    if (major) {
        let _ = zDriverCollectMajor(h)
    } else {
        let _ = zDriverCollectMinor(h)
    }
    let max = zLd(h + ZH_MAX_CAPACITY)
    var old = 0u64
    var survivors = 0u64
    let end = zGranulesInUse(h)
    var i = 0u64
    while (i < end) {
        let d = zPageStartingAt(h, i)
        if (zIsOldPage(d)) {
            old += zLd(d + ZP_SIZE)
        } else if (d != 0u64 && zLd8(d + ZP_AGE) != 0u64) {
            survivors += zLd(d + ZP_SIZE)
        }
        i += 1u64
    }
    zStRel(h + ZH_OLD_USED, old)
    let floor = zLd(h + ZH_MIN_THRESHOLD)
    if (major) {
        // Do not keep collecting a stable old generation. Leave room
        // for promotion, even when the old live set is large.
        let room = (max - old) >> 1u64
        let slack = if ((old >> 2u64) > floor) { old >> 2u64 } else { floor }
        let growth = if (room < slack) { room } else { slack }
        let high = zMajorLimit(max)
        zStRel(h + ZH_MAJOR_THRESHOLD, if (old + growth > high) { old + growth } else { high })
    }
    let live = old + survivors
    // Eden pages allocated during collection consume capacity beyond the
    // retained pages. Reserve that much space for the next cycle.
    let used = zLdAcq(h + ZH_USED)
    let allocated = if (used > live) { used - live } else { 0u64 }
    let previous = zLd(h + ZH_ALLOC_HEADROOM)
    let decay = previous - (previous >> 2u64)
    let demand = if (allocated > decay) { allocated } else { decay }
    zSt(h + ZH_ALLOC_HEADROOM, demand)

    // Charge headroom against free space, never against retained pages.
    // A busy heap can grow its nursery while there is still room for
    // another cycle's allocations plus evacuation targets.
    let free = max - live
    let reserve = demand + (max >> 3u64)
    let room = if (reserve < free) { free - reserve } else { 0u64 }
    // Pace from the retained set and the recent peak of allocations
    // during concurrent GC. The reservation size is only a ceiling.
    let extra = if (max >= 1073741824u64) { zRateAllowance(h, before) } else { 0u64 }
    let budget = floor + (live >> 1u64) + demand + extra
    let growth = if (budget < room) { budget } else { room }
    // Preserve a little progress near exhaustion, even when the
    // evacuation reserve exceeds the remaining space.
    let progress = if (free < 1048576u64) { free >> 1u64 } else { 524288u64 }
    let next = live + (if (growth > progress) { growth } else { progress })
    let floorAfterGC = live + Z_GRANULE_SIZE
    zLock(h, ZH_ALLOC_LOCK)
    zSt(h + ZH_LIVE_FLOOR, if (floorAfterGC < max) { floorAfterGC } else { max })
    zPublishThreshold(h, next)
    let threshold = zLd(h + ZH_GC_THRESHOLD)
    zUnlock(h, ZH_ALLOC_LOCK)

    // A whole nursery plus concurrent refills can be reused immediately.
    // Trim only sustained surplus, with a 32 MiB dead band after a burst.
    let keep = (if (threshold > live) { threshold - live } else { 0u64 }) + demand + Z_WARM_CACHE
    if (zLdAcq(h + ZH_CACHED) <= keep + Z_WARM_CACHE) {
        zSt(h + ZH_CACHE_EXCESS_SINCE, 0u64)
    } else {
        let now = UInt64(schedMonotonicNanos())
        let since = zLd(h + ZH_CACHE_EXCESS_SINCE)
        if (since == 0u64) {
            zSt(h + ZH_CACHE_EXCESS_SINCE, now)
        } else if (now - since >= Z_CACHE_DELAY_NS) {
            let _ = zTrimCache(h, keep, Z_WARM_CACHE)
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCarrierPolls(h: UInt64, word: UInt64): Unit {
    var i = 0u64
    while (i < zLdAcq(h + ZH_MUTATOR_COUNT)) {
        let m = zLd(h + ZH_MUTATORS + i * 8u64)
        zLock(m, ZM_DISPATCH_LOCK)
        let poll = zLdAcq(m + ZM_CARRIER_POLL)
        if (poll != 0u64) { zStRel(poll, word) }
        zUnlock(m, ZM_DISPATCH_LOCK)
        i += 1u64
    }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func MRT_ProcessFinalizers(_: UInt64): UInt64 {
    var obj = zMccReferenceWaitPending()
    while (obj != 0u64) {
        let _ = zMccReferenceInvokeFinalize(obj)
        obj = zMccReferenceWaitPending()
    }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MRT_ForceFullGC(): UInt64 { return zMccInvokeGC(true) }

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MRT_FlushGCInfo(): UInt64 {
    let heap = zRuntimeBoundHeap()
    if (heap != 0u64) {
        let m = zRuntimeCurrentMutator(heap)
        if (m != 0u64) { zMutatorFlush(m) }
    }
    return 0u64
}

// The standalone heap has no external VM graph. Revisit the complete
// managed graph when the host requests cycle resolution.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func CJ_MRT_RolveCycleRef(): UInt64 { return zMccInvokeGC(true) }
