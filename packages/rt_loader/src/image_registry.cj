// Layer 1c (`rt_loader`) — Native image registry: `MRT_LibraryOnLoad` / `MRT_LibraryUnLoad`
// semantics, per-image sorted function ranges and PC -> `MFuncDesc` lookup.
//
// ZGC/C++ anchors:
//   - `CangjieRuntime.cpp:45-55,91-98`           (on-load / unload entry contract, address 0 ignored)
//   - `Loader/ElfUnloadQuiescence.cpp:1174-1212` (`LoadFunctionMaps`: legacy slot0 + compact slot1,
//      zero records skipped, sign-extended self-relative displacements)
//   - `Loader/ElfUnloadQuiescence.cpp:595-625`   (`BuildFunctionRanges`: sort, drop startPC==0 /
//      desc==0 / codeSize==0 / overflow, dedupe identical neighbours, extent = MFuncDesc::codeSize)
//   - `Loader/ElfUnloadQuiescence.cpp:1222-1224` (re-registering a live image returns the existing one)
//
// Storage: one anonymous mapping for the slot table plus one anonymous mapping per image for its
// function-range array. No managed heap, no libc. A `FutexMutex` serializes register / unregister /
// lookup. First-time creation of the slot table is not itself locked: the C++ loader relies on
// the same property (`LoaderManager.cpp:142`, on-load runs from `.init_array` under the dynamic
// linker's load lock, which serializes every image constructor in the process).

package rt_loader

import rt_asm.{asmRtRootSlot, RT_ROOT_SLOT_LOADER}
import rt_sys.{sysMmap, sysMunmap, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS, SYS_DEFAULT_PAGE_SIZE}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU64,
    atomicCasValU64,
    rawReadU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero
}

public const LOADER_MAX_IMAGES: Int64 = 256
public const LOADER_SLOT_BYTES: UInt64 = 128u64
public const LOADER_TABLE_HDR_BYTES: UInt64 = 64u64
public const LOADER_FUNC_RANGE_BYTES: UInt64 = 24u64

// Slot-table header fields.
let REG_OFF_LOCK: UInt64 = 0u64
let REG_OFF_LIVE: UInt64 = 8u64
let REG_OFF_GENERATION: UInt64 = 16u64
let REG_OFF_LOADS: UInt64 = 24u64
let REG_OFF_UNLOADS: UInt64 = 32u64

// Per-slot fields.
public const SLOT_OFF_HEADER: UInt64 = 0u64
public const SLOT_OFF_RANGES: UInt64 = 8u64
public const SLOT_OFF_RANGE_COUNT: UInt64 = 16u64
public const SLOT_OFF_RANGE_BYTES: UInt64 = 24u64
public const SLOT_OFF_MIN_PC: UInt64 = 32u64
public const SLOT_OFF_MAX_PC: UInt64 = 40u64
public const SLOT_OFF_GENERATION: UInt64 = 48u64
public const SLOT_OFF_GCFLAGS_STATUS: UInt64 = 56u64
public const SLOT_OFF_REJECTED_RECORDS: UInt64 = 64u64
public const SLOT_OFF_LEGACY_RECORDS: UInt64 = 72u64
public const SLOT_OFF_COMPACT_RECORDS: UInt64 = 80u64
public const SLOT_OFF_DESC_OUTSIDE_TABLE: UInt64 = 88u64

// Registration status codes (`loaderRegisterImage` return value when negative).
public const LOADER_ERR_NULL: Int64 = -1
public const LOADER_ERR_BAD_HEADER: Int64 = -2
public const LOADER_ERR_FULL: Int64 = -3
public const LOADER_ERR_NOMEM: Int64 = -4

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func loaderRegistryPeek(): UInt64 {
    return atomicLoadAcquireU64(asmRtRootSlot(RT_ROOT_SLOT_LOADER))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func pageRound(bytes: UInt64): UInt64 {
    return (bytes + SYS_DEFAULT_PAGE_SIZE - 1u64) & !(SYS_DEFAULT_PAGE_SIZE - 1u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func anonMap(bytes: UInt64): UInt64 {
    let r = sysMmap(0u64, pageRound(bytes), VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    if (r.isErr()) {
        return 0u64
    }
    return r.valU64()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func registryLock(reg: UInt64): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(reg + REG_OFF_LOCK)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderSlotAddr(reg: UInt64, idx: Int64): UInt64 {
    return reg + LOADER_TABLE_HDR_BYTES + UInt64(idx) * LOADER_SLOT_BYTES
}

// Returns the registry base, creating it on first use via lock-free CAS on `.bss` slot.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderRegistry(): UInt64 {
    let rootSlot = asmRtRootSlot(RT_ROOT_SLOT_LOADER)
    let cur = atomicLoadAcquireU64(rootSlot)
    if (cur != 0u64) {
        return cur
    }
    let bytes = pageRound(LOADER_TABLE_HDR_BYTES + UInt64(LOADER_MAX_IMAGES) * LOADER_SLOT_BYTES)
    let base = anonMap(bytes)
    if (base == 0u64) {
        return 0u64
    }
    futexMutexInit(registryLock(base))
    let prev = atomicCasValU64(rootSlot, 0u64, base)
    if (prev == 0u64) {
        return base
    }
    let _ = sysMunmap(base, bytes)
    return prev
}

// ---------------------------------------------------------------------------
// Function-range array helpers (entry = { start, end, desc }, 24 bytes)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func frStart(arr: UInt64, i: UInt64): UInt64 {
    return rawReadU64(arr + i * LOADER_FUNC_RANGE_BYTES)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func frSwap(arr: UInt64, i: UInt64, j: UInt64): Unit {
    let a = arr + i * LOADER_FUNC_RANGE_BYTES
    let b = arr + j * LOADER_FUNC_RANGE_BYTES
    var k = 0u64
    while (k < LOADER_FUNC_RANGE_BYTES) {
        let t = rawReadU64(a + k)
        rawWriteU64(a + k, rawReadU64(b + k))
        rawWriteU64(b + k, t)
        k = k + 8u64
    }
}

// Ordering key (start, desc) so that dedupe of identical neighbours is well defined.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func frLess(arr: UInt64, i: UInt64, j: UInt64): Bool {
    let si = frStart(arr, i)
    let sj = frStart(arr, j)
    if (si != sj) {
        return si < sj
    }
    return rawReadU64(arr + i * LOADER_FUNC_RANGE_BYTES + 16u64) < rawReadU64(arr + j * LOADER_FUNC_RANGE_BYTES + 16u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func frSiftDown(arr: UInt64, start: UInt64, n: UInt64): Unit {
    var root = start
    while (true) {
        let child = 2u64 * root + 1u64
        if (child >= n) {
            return
        }
        var big = child
        if (child + 1u64 < n && frLess(arr, child, child + 1u64)) {
            big = child + 1u64
        }
        if (!frLess(arr, root, big)) {
            return
        }
        frSwap(arr, root, big)
        root = big
    }
}

// In-place heapsort: O(n log n), O(1) extra space, no allocation.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderSortFuncRanges(arr: UInt64, n: UInt64): Unit {
    if (n < 2u64) {
        return
    }
    var s = n / 2u64
    while (s > 0u64) {
        s = s - 1u64
        frSiftDown(arr, s, n)
    }
    var end = n - 1u64
    while (end > 0u64) {
        frSwap(arr, 0u64, end)
        frSiftDown(arr, 0u64, end)
        end = end - 1u64
    }
}

// Appends one candidate (start, desc) after `BuildFunctionRanges` validation. Returns 1 if kept.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func frAppendCandidate(arr: UInt64, n: UInt64, start: UInt64, desc: UInt64): UInt64 {
    if (start == 0u64 || desc == 0u64) {
        return 0u64
    }
    let size = UInt64(rawReadU32(desc + FUNC_DESC_OFF_CODE_SIZE))
    if (size == 0u64 || start > (0xFFFF_FFFF_FFFF_FFFFu64 - size)) {
        return 0u64
    }
    let e = arr + n * LOADER_FUNC_RANGE_BYTES
    rawWriteU64(e, start)
    rawWriteU64(e + 8u64, start + size)
    rawWriteU64(e + 16u64, desc)
    return 1u64
}

// ---------------------------------------------------------------------------
// Registration
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func findSlotLocked(reg: UInt64, hdr: UInt64): Int64 {
    var i: Int64 = 0
    while (i < LOADER_MAX_IMAGES) {
        if (rawReadU64(loaderSlotAddr(reg, i) + SLOT_OFF_HEADER) == hdr) {
            return i
        }
        i = i + 1
    }
    return -1
}

// Builds the sorted function-range array for `hdr` into `slot`. Returns false on mmap failure.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func buildFunctionRanges(slot: UInt64, hdr: UInt64): Bool {
    let legacy = cjHeaderFuncMapSlot(hdr, CJ_FUNC_MAP_SLOT_LEGACY)
    let compact = cjHeaderFuncMapSlot(hdr, CJ_FUNC_MAP_SLOT_COMPACT)
    let legacyOk = cjFuncMapIsValid(legacy, CJ_FUNC_MAP_LEGACY_ENTRY_BYTES, 8u64)
    let compactOk = cjFuncMapIsValid(compact, CJ_FUNC_MAP_COMPACT_ENTRY_BYTES, 8u64)
    let nLegacy = if (legacyOk) { legacy.size() / CJ_FUNC_MAP_LEGACY_ENTRY_BYTES } else { 0u64 }
    let nCompact = if (compactOk) { compact.size() / CJ_FUNC_MAP_COMPACT_ENTRY_BYTES } else { 0u64 }
    rawWriteU64(slot + SLOT_OFF_LEGACY_RECORDS, nLegacy)
    rawWriteU64(slot + SLOT_OFF_COMPACT_RECORDS, nCompact)
    let cand = nLegacy + nCompact
    if (cand == 0u64) {
        return true
    }
    let bytes = pageRound(cand * LOADER_FUNC_RANGE_BYTES)
    let arr = anonMap(bytes)
    if (arr == 0u64) {
        return false
    }
    let descTable = cjHeaderTable(hdr, CJ_TABLE_FUNC_DESC)
    var n = 0u64
    var rejected = 0u64
    var outside = 0u64
    var i = 0u64
    while (i < nLegacy) {
        let rec = legacy.begin + i * CJ_FUNC_MAP_LEGACY_ENTRY_BYTES
        let start = rawReadU64(rec)
        let desc = rawReadU64(rec + 8u64)
        let kept = frAppendCandidate(arr, n, start, desc)
        if (kept == 0u64) {
            rejected = rejected + 1u64
        } else if (!descTable.contains(desc)) {
            outside = outside + 1u64
        }
        n = n + kept
        i = i + 1u64
    }
    i = 0u64
    while (i < nCompact) {
        let d = cjCompactFuncMapDecode(compact.begin + i * CJ_FUNC_MAP_COMPACT_ENTRY_BYTES)
        if (d.begin != 0u64 || d.end != 0u64) {
            let kept = frAppendCandidate(arr, n, d.begin, d.end)
            if (kept == 0u64) {
                rejected = rejected + 1u64
            } else if (!descTable.contains(d.end)) {
                outside = outside + 1u64
            }
            n = n + kept
        }
        i = i + 1u64
    }
    loaderSortFuncRanges(arr, n)
    // Dedupe identical (start, desc) neighbours (`ElfUnloadQuiescence.cpp:616-619`).
    var w = 0u64
    var r = 0u64
    var minPC = 0xFFFF_FFFF_FFFF_FFFFu64
    var maxPC = 0u64
    while (r < n) {
        let src = arr + r * LOADER_FUNC_RANGE_BYTES
        let s = rawReadU64(src)
        let e = rawReadU64(src + 8u64)
        let d = rawReadU64(src + 16u64)
        var dup = false
        if (w > 0u64) {
            let prev = arr + (w - 1u64) * LOADER_FUNC_RANGE_BYTES
            dup = rawReadU64(prev) == s && rawReadU64(prev + 16u64) == d
        }
        if (!dup) {
            let dst = arr + w * LOADER_FUNC_RANGE_BYTES
            rawWriteU64(dst, s)
            rawWriteU64(dst + 8u64, e)
            rawWriteU64(dst + 16u64, d)
            if (s < minPC) {
                minPC = s
            }
            if (e > maxPC) {
                maxPC = e
            }
            w = w + 1u64
        }
        r = r + 1u64
    }
    if (w == 0u64) {
        minPC = 0u64
    }
    rawWriteU64(slot + SLOT_OFF_RANGES, arr)
    rawWriteU64(slot + SLOT_OFF_RANGE_COUNT, w)
    rawWriteU64(slot + SLOT_OFF_RANGE_BYTES, bytes)
    rawWriteU64(slot + SLOT_OFF_MIN_PC, minPC)
    rawWriteU64(slot + SLOT_OFF_MAX_PC, maxPC)
    rawWriteU64(slot + SLOT_OFF_REJECTED_RECORDS, rejected)
    rawWriteU64(slot + SLOT_OFF_DESC_OUTSIDE_TABLE, outside)
    return true
}

// `MRT_LibraryOnLoad(address, enableGC)`. Returns the slot index (>= 0) or a negative error.
// Images whose GC flags the C++ loader would reject are still registered (so that stack traces
// keep working) but carry a non-zero `SLOT_OFF_GCFLAGS_STATUS`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderRegisterImage(hdr: UInt64): Int64 {
    if (hdr == 0u64) {
        return LOADER_ERR_NULL
    }
    if (!cjHeaderIsValid(hdr)) {
        return LOADER_ERR_BAD_HEADER
    }
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return LOADER_ERR_NOMEM
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    let existing = findSlotLocked(reg, hdr)
    if (existing >= 0) {
        futexMutexUnlock(lock)
        return existing
    }
    let free = findSlotLocked(reg, 0u64)
    if (free < 0) {
        futexMutexUnlock(lock)
        return LOADER_ERR_FULL
    }
    let slot = loaderSlotAddr(reg, free)
    rawMemZero(slot, LOADER_SLOT_BYTES)
    if (!buildFunctionRanges(slot, hdr)) {
        rawMemZero(slot, LOADER_SLOT_BYTES)
        futexMutexUnlock(lock)
        return LOADER_ERR_NOMEM
    }
    let gen = rawReadU64(reg + REG_OFF_GENERATION) + 1u64
    rawWriteU64(reg + REG_OFF_GENERATION, gen)
    rawWriteU64(slot + SLOT_OFF_GENERATION, gen)
    rawWriteU64(slot + SLOT_OFF_GCFLAGS_STATUS, UInt64(cjGcFlagsCheck(cjHeaderGcFlags(hdr))))
    // Publish last: lookups key on a non-zero header.
    rawWriteU64(slot + SLOT_OFF_HEADER, hdr)
    rawWriteU64(reg + REG_OFF_LIVE, rawReadU64(reg + REG_OFF_LIVE) + 1u64)
    rawWriteU64(reg + REG_OFF_LOADS, rawReadU64(reg + REG_OFF_LOADS) + 1u64)
    futexMutexUnlock(lock)
    return free
}

// `MRT_LibraryUnLoad(address)`. Returns true when a live image was removed.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderUnregisterImage(hdr: UInt64): Bool {
    if (hdr == 0u64) {
        return false
    }
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return false
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    let idx = findSlotLocked(reg, hdr)
    if (idx < 0) {
        futexMutexUnlock(lock)
        return false
    }
    let slot = loaderSlotAddr(reg, idx)
    let arr = rawReadU64(slot + SLOT_OFF_RANGES)
    let bytes = rawReadU64(slot + SLOT_OFF_RANGE_BYTES)
    rawWriteU64(slot + SLOT_OFF_HEADER, 0u64)
    if (arr != 0u64 && bytes != 0u64) {
        let _ = sysMunmap(arr, bytes)
    }
    rawMemZero(slot, LOADER_SLOT_BYTES)
    rawWriteU64(reg + REG_OFF_LIVE, rawReadU64(reg + REG_OFF_LIVE) - 1u64)
    rawWriteU64(reg + REG_OFF_UNLOADS, rawReadU64(reg + REG_OFF_UNLOADS) + 1u64)
    futexMutexUnlock(lock)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLiveImageCount(): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    return rawReadU64(reg + REG_OFF_LIVE)
}

// Slot address for a live image (0 if not registered).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderImageSlot(hdr: UInt64): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64 || hdr == 0u64) {
        return 0u64
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    let idx = findSlotLocked(reg, hdr)
    futexMutexUnlock(lock)
    if (idx < 0) {
        return 0u64
    }
    return loaderSlotAddr(reg, idx)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderSlotField(slot: UInt64, off: UInt64): UInt64 {
    return rawReadU64(slot + off)
}

// Binary search in one image's sorted ranges: last start <= pc, then pc < end.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func lookupInSlot(slot: UInt64, pc: UInt64): UInt64 {
    let n = rawReadU64(slot + SLOT_OFF_RANGE_COUNT)
    let arr = rawReadU64(slot + SLOT_OFF_RANGES)
    if (n == 0u64 || arr == 0u64) {
        return 0u64
    }
    if (pc < rawReadU64(slot + SLOT_OFF_MIN_PC) || pc >= rawReadU64(slot + SLOT_OFF_MAX_PC)) {
        return 0u64
    }
    var lo = 0u64
    var hi = n
    while (lo < hi) {
        let mid = lo + (hi - lo) / 2u64
        if (frStart(arr, mid) <= pc) {
            lo = mid + 1u64
        } else {
            hi = mid
        }
    }
    if (lo == 0u64) {
        return 0u64
    }
    let e = arr + (lo - 1u64) * LOADER_FUNC_RANGE_BYTES
    if (pc < rawReadU64(e + 8u64)) {
        return rawReadU64(e + 16u64)
    }
    return 0u64
}

// `ElfUnloadQuiescence::FindFunctionDescriptor(pc)`: the `MFuncDesc` covering `pc`, or 0.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderFindFuncDesc(pc: UInt64): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    var found = 0u64
    var i: Int64 = 0
    while (i < LOADER_MAX_IMAGES && found == 0u64) {
        let slot = loaderSlotAddr(reg, i)
        if (rawReadU64(slot + SLOT_OFF_HEADER) != 0u64) {
            found = lookupInSlot(slot, pc)
        }
        i = i + 1
    }
    futexMutexUnlock(lock)
    return found
}

// Start PC of the function covering `pc` (0 if none). Useful for frame-type classification.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderFindFuncStart(pc: UInt64): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    var found = 0u64
    var i: Int64 = 0
    while (i < LOADER_MAX_IMAGES && found == 0u64) {
        let slot = loaderSlotAddr(reg, i)
        if (rawReadU64(slot + SLOT_OFF_HEADER) != 0u64 && lookupInSlot(slot, pc) != 0u64) {
            let n = rawReadU64(slot + SLOT_OFF_RANGE_COUNT)
            let arr = rawReadU64(slot + SLOT_OFF_RANGES)
            var lo = 0u64
            var hi = n
            while (lo < hi) {
                let mid = lo + (hi - lo) / 2u64
                if (frStart(arr, mid) <= pc) {
                    lo = mid + 1u64
                } else {
                    hi = mid
                }
            }
            found = frStart(arr, lo - 1u64)
        }
        i = i + 1
    }
    futexMutexUnlock(lock)
    return found
}

// Header of the live image whose metadata/function ranges cover `pc` (0 if none).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderImageForPC(pc: UInt64): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    var found = 0u64
    var i: Int64 = 0
    while (i < LOADER_MAX_IMAGES && found == 0u64) {
        let slot = loaderSlotAddr(reg, i)
        let hdr = rawReadU64(slot + SLOT_OFF_HEADER)
        if (hdr != 0u64 && lookupInSlot(slot, pc) != 0u64) {
            found = hdr
        }
        i = i + 1
    }
    futexMutexUnlock(lock)
    return found
}
