// rt_zgc_cycle - cycle-control entries the C++ runtime calls live under CJCJ_SELFHOST_ZGC_CYCLE.
//
// HotSpot anchors (jdk/src/hotspot/share/gc/z):
//   ZRelocationSetSelectorGroup::semi_sort      zRelocationSetSelector.cpp:77
//   ZRelocationSetSelectorGroup::select_inner   zRelocationSetSelector.cpp:114
//   ZMark::calculate_nstripes                   zMark.cpp:94
//   ZMarkStripeSet::stripe_for_worker           zMarkStack.cpp:260
//   ZHeuristics::set_medium_page_size           zHeuristics.cpp:36
//   ZHeuristics::use_per_cpu_shared_small_pages zHeuristics.cpp:69
//   ZStatHeap::at_relocate_start / _end         zStat.cpp:1800, :1818
//
// Every parameter and result is one UInt64: a Unit result would take a hidden sret pointer. Shared blocks are
// arrays of 64-bit words whose C++ offsets are locked with static_assert. No division or remainder is used,
// because it would pull in the divide-by-zero throw.

package rt_zgc_cycle

// --- ZRelocationSetSelectorGroup ---------------------------------------------

// One row per live page: page, live bytes, forwarding entries, age, page size.
const ZSEL_ROW_LIVE: UInt64 = 8u64
const ZSEL_ROW_ENTRIES: UInt64 = 16u64
const ZSEL_ROW_AGE: UInt64 = 24u64
const ZSEL_ROW_SIZE: UInt64 = 32u64
const ZSEL_ROW_BYTES: UInt64 = 40u64

const ZSEL_CTX_ROWS: UInt64 = 0u64
const ZSEL_CTX_SORTED: UInt64 = 8u64
const ZSEL_CTX_PARTITIONS: UInt64 = 16u64
const ZSEL_CTX_NPAGES: UInt64 = 24u64
const ZSEL_CTX_USABLE: UInt64 = 32u64
const ZSEL_CTX_KEEP: UInt64 = 40u64
const ZSEL_CTX_ENTRIES: UInt64 = 48u64
const ZSEL_CTX_RELOCATE: UInt64 = 56u64
const ZSEL_CTX_SELECTED: UInt64 = 184u64

const ZSEL_PARTITIONS: UInt64 = 2048u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zSelPartition(row: UInt64): UInt64 {
    let size = zLd(row + ZSEL_ROW_SIZE)
    var step = ZSEL_PARTITIONS
    var index = zLd(row + ZSEL_ROW_LIVE)
    while (step < size) {
        step = step + step
        index = index >> 1u64
    }
    return if (index < ZSEL_PARTITIONS) { index } else { ZSEL_PARTITIONS - 1u64 }
}

// semi_sort: counting sort by live bytes, stable inside a partition. The partition words arrive zeroed.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zSelSemiSort(rows: UInt64, sorted: UInt64, partitions: UInt64, npages: UInt64): Unit {
    let end = rows + npages * ZSEL_ROW_BYTES
    var row = rows
    while (row < end) {
        let slot = partitions + zSelPartition(row) * 8u64
        zSt(slot, zLd(slot) + 1u64)
        row += ZSEL_ROW_BYTES
    }
    var finger = 0u64
    var i = 0u64
    while (i < ZSEL_PARTITIONS) {
        let slot = partitions + i * 8u64
        let slots = zLd(slot)
        zSt(slot, finger)
        finger += slots
        i += 1u64
    }
    row = rows
    while (row < end) {
        let slot = partitions + zSelPartition(row) * 8u64
        let dest = zLd(slot)
        zSt(slot, dest + 1u64)
        var word = 0u64
        while (word < ZSEL_ROW_BYTES) {
            zSt(sorted + dest * ZSEL_ROW_BYTES + word, zLd(row + word))
            word += 8u64
        }
        row += ZSEL_ROW_BYTES
    }
}

// select_inner: sorts the rows, then picks the longest prefix whose last extension still reclaims more than the
// fragmentation limit. Returns the number of selected pages; forwarding entries and per-age sums go to the context.
// `keep` is (100 - limit) in thousandths of a percent, so the test is exact in integers:
//   100 - to / from * 100 > limit   <=>   keep * from > 100000 * to
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveSelect(ctx: UInt64): UInt64 {
    let sorted = zLd(ctx + ZSEL_CTX_SORTED)
    let npages = zLd(ctx + ZSEL_CTX_NPAGES)
    let usable = zLd(ctx + ZSEL_CTX_USABLE)
    let keep = zLd(ctx + ZSEL_CTX_KEEP)
    zSelSemiSort(zLd(ctx + ZSEL_CTX_ROWS), sorted, zLd(ctx + ZSEL_CTX_PARTITIONS), npages)
    var selectedFrom = 0u64
    var selectedTo = 0u64
    var selectedEntries = 0u64
    var live = 0u64
    var entries = 0u64
    var to = 0u64
    var toBytes = 0u64
    var from = 1u64
    while (from <= npages) {
        let row = sorted + (from - 1u64) * ZSEL_ROW_BYTES
        live += zLd(row + ZSEL_ROW_LIVE)
        entries += zLd(row + ZSEL_ROW_ENTRIES)
        if (usable == 0u64) {
            to = from
        } else {
            // to = ceil(live / usable), advanced incrementally because live only grows.
            while (toBytes < live) {
                toBytes += usable
                to += 1u64
            }
        }
        if (keep * (from - selectedFrom) > 100000u64 * (to - selectedTo)) {
            selectedFrom = from
            selectedTo = to
            selectedEntries = entries
        }
        from += 1u64
    }
    var i = 0u64
    while (i < selectedFrom) {
        let row = sorted + i * ZSEL_ROW_BYTES
        let age = zLd(row + ZSEL_ROW_AGE) * 8u64
        let bytes = ctx + ZSEL_CTX_RELOCATE + age
        let pages = ctx + ZSEL_CTX_SELECTED + age
        zSt(bytes, zLd(bytes) + zLd(row + ZSEL_ROW_LIVE))
        zSt(pages, zLd(pages) + 1u64)
        i += 1u64
    }
    zSt(ctx + ZSEL_CTX_ENTRIES, selectedEntries)
    return selectedFrom
}

// --- ZMark -------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCycleRoundDownPow2(value: UInt64): UInt64 {
    if (value <= 1u64) {
        return value
    }
    let half = value >> 1u64
    var result = 1u64
    while (result <= half) {
        result = result + result
    }
    return result
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCycleMin(a: UInt64, b: UInt64): UInt64 {
    return if (a < b) { a } else { b }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zCycleMax(a: UInt64, b: UInt64): UInt64 {
    return if (a > b) { a } else { b }
}

// calculate_nstripes: largest power of two within the worker count and the stripe capacity.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveMarkNStripes(nworkers: UInt64, capacity: UInt64): UInt64 {
    let count = zCycleRoundDownPow2(zCycleMin(nworkers, capacity))
    return zCycleMax(count, 1u64)
}

// stripe_for_worker: home stripe index. Workers beyond the last full round are spread evenly over the stripes.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveMarkStripeIndex(nworkers: UInt64, workerId: UInt64, mask: UInt64): UInt64 {
    let spilloverWorkers = nworkers & mask
    let spilloverLimit = nworkers - spilloverWorkers
    if (workerId < spilloverLimit) {
        return workerId & mask
    }
    // floor(spilloverId * active / spilloverWorkers), at most `mask`.
    let scaled = (workerId - spilloverLimit) * (mask + 1u64)
    var index = 0u64
    var reach = spilloverWorkers
    while (reach <= scaled && index < mask) {
        reach += spilloverWorkers
        index += 1u64
    }
    return index
}

// --- ZHeuristics -------------------------------------------------------------

const Z_CYCLE_MIB: UInt64 = 1048576u64

// set_medium_page_size: 1/32 of the maximum heap, clamped to 1..16 granules, rounded down to a power of two.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveHeurMediumPageSize(maxHeap: UInt64, granule: UInt64): UInt64 {
    return zCycleRoundDownPow2(zCycleMin(granule * 16u64, zCycleMax(granule, maxHeap >> 5u64)))
}

// Medium page size for the current soft capacity.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveHeurEffectiveMedium(capacity: UInt64, minSize: UInt64, maxSize: UInt64): UInt64 {
    return zCycleMax(minSize, zCycleMin(maxSize, zCycleRoundDownPow2(capacity >> 5u64)))
}

// First sampling window: 1/32 of the capacity within 64..512 MiB, granule aligned.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveHeurInitialSoftMax(maxCapacity: UInt64, granule: UInt64): UInt64 {
    let window = zCycleMin(512u64 * Z_CYCLE_MIB, zCycleMax(64u64 * Z_CYCLE_MIB, maxCapacity >> 5u64))
    return zCycleMax(granule, zCycleMin(maxCapacity, window) & !(granule - 1u64))
}

// Shared small-page shards under a dynamic soft maximum: a power of two up to 16.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveHeurShardCount(softCapacity: UInt64, cpus: UInt64, maxSlots: UInt64): UInt64 {
    if (softCapacity <= 48u64 * Z_CYCLE_MIB) {
        return 1u64
    }
    let cpuPow2 = zCycleRoundDownPow2(zCycleMax(1u64, cpus))
    let capPow2 = zCycleRoundDownPow2(zCycleMax(1u64, softCapacity >> 24u64))
    let bounded = zCycleMin(16u64, zCycleMin(capPow2, cpuPow2))
    let target = if (softCapacity >= 64u64 * Z_CYCLE_MIB) {
        zCycleMax(bounded, zCycleMin(4u64, cpuPow2))
    } else {
        bounded
    }
    return zCycleMax(1u64, zCycleMin(target, maxSlots))
}

// zArguments.cpp:162-170: ages whose relocation targets fit the young overhead budget.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveHeurTenuringLimit(perAge: UInt64, budget: UInt64, maxAges: UInt64): UInt64 {
    var ages = 0u64
    var charged = 0u64
    while (ages < maxAges && charged < budget) {
        ages += 1u64
        charged += perAge
    }
    return ages
}

// --- ZStatHeap ---------------------------------------------------------------

// Derives the relocation statistics that feed the director and the tenuring inputs. `io` is ZStatHeapDerived:
// fifteen input words, then nine results.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zCycleLiveStatHeapDerive(io: UInt64): UInt64 {
    let usedGeneration = zLd(io)
    let freed = zLd(io + 8u64)
    let compacted = zLd(io + 16u64)
    let promoted = zLd(io + 24u64)
    let maxCapacity = zLd(io + 56u64)
    let markEndGarbage = zLd(io + 80u64)
    let cap0 = zLd(io + 88u64)
    let cap1 = zLd(io + 96u64)
    let cap2 = zLd(io + 104u64)
    let cap3 = zLd(io + 112u64)
    let reclaimed = freed - compacted - promoted
    zSt(io + 120u64, maxCapacity - zLd(io + 32u64))
    zSt(io + 128u64, maxCapacity - zLd(io + 48u64))
    zSt(io + 136u64, maxCapacity - zLd(io + 40u64))
    zSt(io + 144u64, zLd(io + 72u64) - promoted)
    zSt(io + 152u64, if (markEndGarbage > reclaimed) { markEndGarbage - reclaimed } else { 0u64 })
    zSt(io + 160u64, usedGeneration - zLd(io + 64u64) + freed - compacted)
    zSt(io + 168u64, reclaimed)
    zSt(io + 176u64, zCycleMax(zCycleMax(cap0, cap1), zCycleMax(cap2, cap3)))
    zSt(io + 184u64, zCycleMin(zCycleMin(cap0, cap1), zCycleMin(cap2, cap3)))
    return reclaimed
}
