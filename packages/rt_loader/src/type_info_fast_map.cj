// Layer 1c (`rt_loader`) — Generic `TypeInfo` interning fast map and residence ranges.
//
// Live replacements for the lock-free part of C++ `TypeInfoManager::GenericTiDescFastMap` (hash, key
// match, probe, slot publication, generation-checked lookup) and for the range normalisation of
// `TypeInfoManager::BuildRangeSnapshot`. `CjcjSelfhost.cmake` binds the C++ member symbols to the
// functions here and the C++ bodies are compiled out (`CJCJ_SELFHOST_LOADER_ELF`).
//
// Concurrency contract, identical to the C++ code:
//   * Readers never lock. A slot is read with acquire order and an `Entry` is immutable once published.
//   * Writers hold the C++ `writerMutex`; a slot is written with release order after the `Entry` is
//     complete, so a reader that sees the pointer sees the whole entry.
//   * `generation` is sampled before the table and re-read after the probe. An invalidation in
//     between makes the lookup miss.
// Allocation, resizing and retirement stay with the C++ owner.
//
// ABI: `this` and pointers are `UInt64`; `bool` results are `UInt32`. No function returns `Unit`,
// which would add a hidden pointer argument for C++ callers. Offsets are locked by `static_assert`
// in `TypeInfoManager.cpp`.

package rt_loader

import rt_mem.{atomicLoadAcquireU64, atomicLoadU64, atomicStoreReleaseU64, rawReadU32, rawReadU64, rawWriteU64}

// `GenericTiDescFastMap`
const TFM_MAP_OFF_ACTIVE_TABLE: UInt64 = 0u64
const TFM_MAP_OFF_GENERATION: UInt64 = 8u64
const TFM_MAX_INLINE_ARGS: UInt32 = 3u32

// `GenericTiDescFastMap::Table`
const TFM_TABLE_OFF_CAPACITY: UInt64 = 0u64
const TFM_TABLE_OFF_SIZE: UInt64 = 8u64
const TFM_TABLE_OFF_SLOTS: UInt64 = 16u64

// `GenericTiDescFastMap::Entry`
const TFM_ENTRY_OFF_HASH: UInt64 = 0u64
const TFM_ENTRY_OFF_TT: UInt64 = 8u64
const TFM_ENTRY_OFF_ARG_SIZE: UInt64 = 16u64
const TFM_ENTRY_OFF_ARGS: UInt64 = 24u64
const TFM_ENTRY_OFF_DESC: UInt64 = 48u64

const TFM_WORD: UInt64 = 8u64
const TFM_HASH_BASIS: UInt64 = 1469598103934665603u64
const TFM_HASH_PRIME: UInt64 = 1099511628211u64
const TFM_HASH_MIX1: UInt64 = 0xff51afd7ed558ccdu64
const TFM_HASH_MIX2: UInt64 = 0xc4ceb9fe1a85ec53u64
const TFM_MEMORY_ORDER_RELAXED: Int32 = 0i32

// `std::pair<uintptr_t, size_t>` in, `AddressRange { start, end }` out
const TI_RANGE_BYTES: UInt64 = 16u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func tfmWordPtr(addr: UInt64): CPointer<UInt64> {
    return timU64Ptr(addr)
}

// Round up to a power of two with a minimum of 8. Return 0 if it cannot fit in UInt64.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func tiFastMapNormalizeCapacity(capacity: UInt64): UInt64 {
    if (capacity > (1u64 << 63u64)) {
        return 0u64
    }
    var normalized = 8u64
    while (normalized < capacity) {
        normalized = normalized << 1u64
    }
    return normalized
}

// `GenericTiDescFastMap::ComputeHash`: FNV-1a over template, arity and argument identities, then the
// murmur3 finaliser so the low bits used by the slot mask depend on every input bit.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func tiFastMapComputeHash(tt: UInt64, argSize: UInt32, args: UInt64): UInt64 {
    var hash = (TFM_HASH_BASIS ^ tt) * TFM_HASH_PRIME
    hash = (hash ^ UInt64(argSize)) * TFM_HASH_PRIME
    var idx = 0u64
    while (idx < UInt64(argSize)) {
        hash = (hash ^ rawReadU64(args + idx * TFM_WORD)) * TFM_HASH_PRIME
        idx = idx + 1u64
    }
    hash = (hash ^ (hash >> 33u64)) * TFM_HASH_MIX1
    hash = (hash ^ (hash >> 33u64)) * TFM_HASH_MIX2
    return hash ^ (hash >> 33u64)
}

// `GenericTiDescFastMap::Entry::Matches`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func tiFastMapEntryMatches(entry: UInt64, hash: UInt64, tt: UInt64, argSize: UInt32, args: UInt64): UInt32 {
    if (rawReadU64(entry + TFM_ENTRY_OFF_HASH) != hash || rawReadU64(entry + TFM_ENTRY_OFF_TT) != tt ||
        rawReadU32(entry + TFM_ENTRY_OFF_ARG_SIZE) != argSize) {
        return 0u32
    }
    var idx = 0u64
    while (idx < UInt64(argSize)) {
        if (rawReadU64(entry + TFM_ENTRY_OFF_ARGS + idx * TFM_WORD) != rawReadU64(args + idx * TFM_WORD)) {
            return 0u32
        }
        idx = idx + 1u64
    }
    return 1u32
}

// `GenericTiDescFastMap::FindInTable`: linear probe; an empty slot ends the chain.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func tiFastMapFindInTable(table: UInt64, hash: UInt64, tt: UInt64, argSize: UInt32, args: UInt64): UInt64 {
    let capacity = rawReadU64(table + TFM_TABLE_OFF_CAPACITY)
    let slots = rawReadU64(table + TFM_TABLE_OFF_SLOTS)
    var slot = hash & (capacity - 1u64)
    var probe = 0u64
    while (probe < capacity) {
        let entry = atomicLoadAcquireU64(tfmWordPtr(slots + slot * TFM_WORD))
        if (entry == 0u64) {
            return 0u64
        }
        if (tiFastMapEntryMatches(entry, hash, tt, argSize, args) != 0u32) {
            return entry
        }
        slot = (slot + 1u64) & (capacity - 1u64)
        probe = probe + 1u64
    }
    return 0u64
}

// `GenericTiDescFastMap::InsertIntoTable`: the caller holds `writerMutex` or owns an unpublished
// table. Returns 0 when no slot is free; the C++ callers treat that as fatal.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func tiFastMapInsertIntoTable(table: UInt64, entry: UInt64): UInt32 {
    let capacity = rawReadU64(table + TFM_TABLE_OFF_CAPACITY)
    let slots = rawReadU64(table + TFM_TABLE_OFF_SLOTS)
    var slot = rawReadU64(entry + TFM_ENTRY_OFF_HASH) & (capacity - 1u64)
    var probe = 0u64
    while (probe < capacity) {
        let slotPtr = tfmWordPtr(slots + slot * TFM_WORD)
        if (atomicLoadU64(slotPtr, TFM_MEMORY_ORDER_RELAXED) == 0u64) {
            atomicStoreReleaseU64(slotPtr, entry)
            let sizeAddr = table + TFM_TABLE_OFF_SIZE
            rawWriteU64(sizeAddr, rawReadU64(sizeAddr) + 1u64)
            return 1u32
        }
        slot = (slot + 1u64) & (capacity - 1u64)
        probe = probe + 1u64
    }
    return 0u32
}

// `GenericTiDescFastMap::Get`: returns the `GenericTiDesc*` or 0, and stores the sampled generation in
// `*observedGeneration` for the later `Insert`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func tiFastMapGet(map: UInt64, tt: UInt64, argSize: UInt32, args: UInt64, observedGeneration: UInt64): UInt64 {
    if (argSize > TFM_MAX_INLINE_ARGS) {
        return 0u64
    }
    let generationPtr = tfmWordPtr(map + TFM_MAP_OFF_GENERATION)
    let observed = atomicLoadAcquireU64(generationPtr)
    rawWriteU64(observedGeneration, observed)
    let table = atomicLoadAcquireU64(tfmWordPtr(map + TFM_MAP_OFF_ACTIVE_TABLE))
    let entry = tiFastMapFindInTable(table, tiFastMapComputeHash(tt, argSize, args), tt, argSize, args)
    if (atomicLoadAcquireU64(generationPtr) != observed || entry == 0u64) {
        return 0u64
    }
    return rawReadU64(entry + TFM_ENTRY_OFF_DESC)
}

// Convert `count` `{base, size}` pairs at `src` into sorted, non-overlapping `{start, end}` ranges at
// `dst` (room for `count`). Empty and wrapping inputs are dropped. Returns the number of ranges.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func tiRangesBuild(src: UInt64, count: UInt64, dst: UInt64): UInt64 {
    var used = 0u64
    var i = 0u64
    while (i < count) {
        let base = rawReadU64(src + i * TI_RANGE_BYTES)
        let size = rawReadU64(src + i * TI_RANGE_BYTES + TFM_WORD)
        i = i + 1u64
        if (size == 0u64 || base > 0xFFFF_FFFF_FFFF_FFFFu64 - size) {
            continue
        }
        // Insertion sort by (start, end): the lists hold one element per arena chunk or image.
        let end = base + size
        var at = used
        while (at > 0u64) {
            let prev = dst + (at - 1u64) * TI_RANGE_BYTES
            let prevStart = rawReadU64(prev)
            let prevEnd = rawReadU64(prev + TFM_WORD)
            if (prevStart < base || (prevStart == base && prevEnd <= end)) {
                break
            }
            rawWriteU64(prev + TI_RANGE_BYTES, prevStart)
            rawWriteU64(prev + TI_RANGE_BYTES + TFM_WORD, prevEnd)
            at = at - 1u64
        }
        rawWriteU64(dst + at * TI_RANGE_BYTES, base)
        rawWriteU64(dst + at * TI_RANGE_BYTES + TFM_WORD, end)
        used = used + 1u64
    }
    var out = 0u64
    i = 0u64
    while (i < used) {
        let start = rawReadU64(dst + i * TI_RANGE_BYTES)
        let end = rawReadU64(dst + i * TI_RANGE_BYTES + TFM_WORD)
        i = i + 1u64
        if (out > 0u64) {
            let lastEndAddr = dst + (out - 1u64) * TI_RANGE_BYTES + TFM_WORD
            if (start < rawReadU64(lastEndAddr)) {
                if (end > rawReadU64(lastEndAddr)) {
                    rawWriteU64(lastEndAddr, end)
                }
                continue
            }
        }
        rawWriteU64(dst + out * TI_RANGE_BYTES, start)
        rawWriteU64(dst + out * TI_RANGE_BYTES + TFM_WORD, end)
        out = out + 1u64
    }
    return out
}

// The native manager embeds a fixed Table and slots in its process-lifetime
// allocation. Use the Entry's opaque value for the finished TypeInfo itself.
// Larger keys have all arguments appended after the fixed ABI prefix.
@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timRememberGeneric(epoch: UInt64, tt: UInt64, count: UInt32, args: UInt64, ti: UInt64): Unit {
    if (count == 1u32 || count == 2u32) {
        let a = rawReadU64(args)
        let b = if (count == 2u32) { rawReadU64(args + 8u64) } else { !0u64 }
        let hash = timShortHash(tt, a, b)
        var probe = 0u64
        while (probe < TIM_PROBES) {
            let slot = timGenericSlot(hash + probe * 64u64)
            if (timAcquire(slot) != epoch) {
                timCacheFill(slot, epoch, tt, a, ti, true, b, 0u64)
                return
            }
            if (timMatch(slot, tt, a) && timAcquire(slot + 32u64) == b) { return }
            probe += 1u64
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timGenericLookup(mgr: UInt64, tt: UInt64, count: UInt32, args: UInt64): UInt64 {
    let hash = tiFastMapComputeHash(tt, count, args)
    var slot = hash & (TIM_FAST_MAP_CAP - 1u64)
    // Every release-published entry, including its key, is arena-owned
    // and immutable. Purge clears slots under the writer lock. The acquire
    // of the matching slot linearizes the read, even across a later clear.
    while (true) {
        let entry = timAcquire(mgr + TIM_HDR_BYTES + slot * 8u64)
        if (entry == 0u64) { return 0u64 }
        if (rawReadU64(entry + TFM_ENTRY_OFF_TT) == tt && rawReadU32(entry + TFM_ENTRY_OFF_ARG_SIZE) == count) {
            let key = if (count > TFM_MAX_INLINE_ARGS) { entry + TIM_FAST_ENTRY_BYTES } else { entry + TFM_ENTRY_OFF_ARGS }
            var i = 0u64
            while (i < UInt64(count) && rawReadU64(key + i * 8u64) == rawReadU64(args + i * 8u64)) {
                i += 1u64
            }
            if (i == UInt64(count)) { return rawReadU64(entry + TFM_ENTRY_OFF_DESC) }
        }
        slot = (slot + 1u64) & (TIM_FAST_MAP_CAP - 1u64)
        if (slot == (hash & (TIM_FAST_MAP_CAP - 1u64))) { return 0u64 }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func timGenericInsert(mgr: UInt64, tt: UInt64, count: UInt32, args: UInt64, ti: UInt64): Unit {
    let table = mgr + TIM_OFF_FAST_TABLE
    if ((rawReadU64(table + TFM_TABLE_OFF_SIZE) + 1u64) * 10u64 >= TIM_FAST_MAP_CAP * 7u64) { return } // BOUNDED_CACHE_OK: misses fall back to growable TIM_OFF_DESCS
    let bytes = UInt64(count) * 8u64
    let extra = if (count > TFM_MAX_INLINE_ARGS) { bytes } else { 0u64 }
    let entry = loaderArenaAlloc(TIM_FAST_ENTRY_BYTES + extra)
    if (entry == 0u64) { return }
    rawWriteU64(entry + TFM_ENTRY_OFF_HASH, tiFastMapComputeHash(tt, count, args))
    rawWriteU64(entry + TFM_ENTRY_OFF_TT, tt)
    rawWriteU64(entry + TFM_ENTRY_OFF_ARG_SIZE, UInt64(count))
    rawWriteU64(entry + TFM_ENTRY_OFF_DESC, ti)
    let key = if (extra != 0u64) { entry + TIM_FAST_ENTRY_BYTES } else { entry + TFM_ENTRY_OFF_ARGS }
    timCopyBytes(key, args, bytes)
    let _ = tiFastMapInsertIntoTable(table, entry)
}
