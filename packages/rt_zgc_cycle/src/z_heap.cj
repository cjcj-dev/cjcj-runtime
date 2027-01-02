// rt_zgc_cycle - shared heap context (`h`), raw word access and page lookup.
//
// The context is one zeroed `rt_sys` anonymous mapping addressed by a raw UInt64 so that
// mutators, the driver and `@C` handshake closures share it without touching a managed heap.
// Scalars are 8-byte words; the lists, locks, color state and handshake records are
// embedded `@C` structs at fixed offsets.

package rt_zgc_cycle

import rt_sys.{vmemReserve, vmemCommitAnon, vmemRelease, sysMadvise, VMEM_MADV_HUGEPAGE}
import rt_mem.{
    rawMemZero, IntrusiveList, FutexMutex, futexMutexInit, futexMutexLock, futexMutexUnlock,
    atomicStoreReleaseU64, atomicFetchAddU64, atomicFetchSubU64, atomicCasValU64, zxLoadU64
}
import rt_zgc.{
    ZColorState, ZPageTable, ZForwardingTable, ZGranuleMap, zPageListInit, zU64ToU64Ptr,
    zU64ToBytePtr, zPageLiveAllocObjectAtomic, Z_GRANULE_SIZE, Z_GRANULE_SIZE_SHIFT, zMarkStripeSetCreate,
    zMarkStripeSetDestroy, zMarkTlsCreate, zMarkTlsDestroy, ZMarkStripeSet,
    ZMarkThreadLocalStacks, zGlobalsPublishMasks
}

@When[os == "Linux"]
const Z_USE_THP = true
@When[os != "Linux"]
const Z_USE_THP = false

// --- scalar words -----------------------------------------------------------
public const ZH_HEAP_BASE: UInt64 = 0u64
public const ZH_VIRTUAL_SIZE: UInt64 = 8u64
public const ZH_MAX_CAPACITY: UInt64 = 16u64
public const ZH_CAPACITY: UInt64 = 24u64      // committed bytes
public const ZH_USED: UInt64 = 32u64          // bytes in live ZPages
public const ZH_CACHED: UInt64 = 40u64        // bytes in the page cache
public const ZH_VIRTUAL_TOP: UInt64 = 48u64   // never-used virtual space starts here
public const ZH_SLOTS: UInt64 = 56u64         // granule count
public const ZH_PAGE_TABLE: UInt64 = 64u64
public const ZH_CACHE_MAP: UInt64 = 72u64
public const ZH_VMEM_MAP: UInt64 = 80u64
public const ZH_YOUNG_FWD: UInt64 = 88u64
public const ZH_OLD_FWD: UInt64 = 96u64
public const ZH_LIVE_MAP: UInt64 = 104u64     // 1 bit per 8 heap bytes
public const ZH_REMSET_0: UInt64 = 112u64     // 1 bit per 8-byte field
public const ZH_REMSET_1: UInt64 = 120u64
public const ZH_REMSET_CURRENT: UInt64 = 128u64 // 0 or 1
public const ZH_DESC_POOL: UInt64 = 136u64
public const ZH_DESC_TOP: UInt64 = 144u64
public const ZH_DESC_MAX: UInt64 = 152u64
public const ZH_DESC_FREE: UInt64 = 160u64
public const ZH_YOUNG_SEQ: UInt64 = 168u64
public const ZH_OLD_SEQ: UInt64 = 176u64
public const ZH_YOUNG_PHASE: UInt64 = 184u64
public const ZH_OLD_PHASE: UInt64 = 192u64
public const ZH_TENURING: UInt64 = 200u64
public const ZH_EDEN_MEDIUM: UInt64 = 208u64
public const ZH_MUTATOR_COUNT: UInt64 = 216u64
public const ZH_PAUSE_ARMED: UInt64 = 224u64
public const ZH_YOUNG_FWD_BLOCK: UInt64 = 232u64
public const ZH_YOUNG_FWD_BYTES: UInt64 = 240u64
public const ZH_OLD_FWD_BLOCK: UInt64 = 248u64
public const ZH_OLD_FWD_BYTES: UInt64 = 256u64
public const ZH_YOUNG_MARK_SET: UInt64 = 264u64
public const ZH_OLD_MARK_SET: UInt64 = 272u64
public const ZH_DRIVER_TLS: UInt64 = 280u64   // {young, old} ZMarkThreadLocalStacks*

// Dense pages use sparse parse checkpoints. On retained pages this
// storage holds the last completed live map, including its holes.
const ZH_PAGE_INDEX: UInt64 = 296u64

// --- statistics -------------------------------------------------------------
public const ZH_STAT_CACHE_HITS: UInt64 = 304u64
public const ZH_STAT_CACHE_MISSES: UInt64 = 312u64
public const ZH_STAT_SPLITS: UInt64 = 320u64
public const ZH_STAT_COALESCES: UInt64 = 328u64
public const ZH_STAT_UNCOMMITTED: UInt64 = 336u64
public const ZH_STAT_ALLOC_FAILED: UInt64 = 344u64
public const ZH_STAT_MINOR: UInt64 = 352u64
public const ZH_STAT_MAJOR: UInt64 = 360u64
public const ZH_STAT_PAUSES: UInt64 = 368u64
public const ZH_STAT_ARRIVALS: UInt64 = 376u64 // handshake closures executed
public const ZH_STAT_PAUSE_NS: UInt64 = 384u64
public const ZH_STAT_PAUSE_MAX_NS: UInt64 = 392u64
public const ZH_STAT_MARKED: UInt64 = 400u64
public const ZH_STAT_FREED_PAGES: UInt64 = 408u64   // emptied by marking alone
public const ZH_STAT_RELOCATED: UInt64 = 416u64
public const ZH_STAT_PROMOTED: UInt64 = 424u64
public const ZH_STAT_IN_PLACE: UInt64 = 432u64      // pages compacted in place
public const ZH_STAT_FLIP_AGED: UInt64 = 440u64
public const ZH_STAT_REMEMBERED: UInt64 = 448u64
public const ZH_STAT_REMSET_SCANNED: UInt64 = 456u64
public const ZH_STAT_BAD_REFS: UInt64 = 464u64      // marks that hit no page: must stay 0
public const ZH_STAT_MARK_CONTINUES: UInt64 = 472u64
public const ZH_STAT_MUTATOR_RELOCATED: UInt64 = 480u64
public const ZH_STAT_IN_PLACE_OLD: UInt64 = 488u64  // the old-generation part of ZH_STAT_IN_PLACE

public const ZH_TARGET_SMALL: UInt64 = 512u64   // relocation target page per age [16]
public const ZH_TARGET_MEDIUM: UInt64 = 640u64  // relocation target page per age [16]

// --- extended GC telemetry & pinned allocation slots (768..832, before ZH_COLOR@1024) ---
public const ZH_STAT_ALLOCATED_BYTES: UInt64 = 768u64
public const ZH_STAT_GC_FREED_BYTES: UInt64 = 776u64
public const ZH_STAT_GC_TIME_NS: UInt64 = 784u64
public const ZH_STAT_GC_RUNNING: UInt64 = 792u64
public const ZH_STAT_LIVE_BYTES_ALLOC: UInt64 = 800u64
public const ZH_PINNED_PAGE: UInt64 = 808u64
public const ZH_PINNED_LOCK: UInt64 = 816u64

// --- embedded structs -------------------------------------------------------
public const ZH_GC_THRESHOLD: UInt64 = 896u64
const ZH_MIN_THRESHOLD: UInt64 = 904u64
const ZH_MAJOR_THRESHOLD: UInt64 = 912u64
const ZH_OLD_USED: UInt64 = 920u64
const ZH_EDEN_PAGES: UInt64 = 928u64
public const ZH_ALLOC_HEADROOM: UInt64 = 936u64
public const ZH_STAT_PACED_REFILLS: UInt64 = 944u64
// Object accounting is separate from the page counts used for GC pacing.
const ZH_MARK_ALLOCATED: UInt64 = 952u64
const ZH_OLD_LIVE_BYTES: UInt64 = 960u64
const ZH_RECLAIMED_BYTES: UInt64 = 968u64
const ZH_USER_THRESHOLD: UInt64 = 976u64
const ZH_LIVE_FLOOR: UInt64 = 984u64
// Actual allocation baseline for adaptive GC pacing. This word was reserved
// between the threshold state and the color state in the heap header.
const ZH_ALLOCATED_BASELINE: UInt64 = 992u64
// Driver-private storage. Detached forwardings are never visible to barriers.
const ZH_SPARE_FWD = 1000u64
const ZH_SPARE_FWD_BYTES = 1008u64
const ZH_CACHE_EXCESS_SINCE = 1016u64
public const ZH_COLOR: UInt64 = 1024u64         // 7 words of ZColorState, written only inside pauses
const ZH_LOAD_BAD: UInt64 = 1080u64
const ZH_STORE_BAD: UInt64 = 1088u64
const ZH_STORE_GOOD: UInt64 = 1096u64
const ZH_COLOR_NULL: UInt64 = 1104u64
const ZH_LAST_GC_NS = 1112u64
const ZH_RATE_ALLOWANCE = 1120u64

// Driver, allocation cursors and shared eden pages.
const ZH_REQUEST_LOCK = 1152u64
const ZH_EXPLICIT_GC_LOCK = 1160u64
const ZH_DRIVER = 1216u64
const ZH_REQUEST = 1224u64
const ZH_COMPLETE = 1232u64
const ZH_ACTIVE = 1240u64
const ZH_HELPERS = 1248u64
const ZH_LOCAL_REMAP = 1256u64
const ZH_SHARED_EDEN = 1264u64
const ZH_SHARED_OVERFLOW = 1272u64
const ZH_CURSOR = 1280u64
const ZH_LIMIT = 1288u64
const ZH_SHARED_INITIAL = 1296u64
const ZH_GRANULE_SHIFT = 1304u64

// Stack snapshot. The driver changes the action only at a safepoint,
// before publishing the next epoch. No heap-sized snapshot allocation.
public const ZH_STACK_WATERMARK_EPOCH = 1344u64
const ZH_STACK_ACTION = 1352u64
const ZH_STACK_HEAD = 1360u64
const ZH_STACK_CURSOR = 1408u64

// Relocation selector scratch and dynamic tenuring.
const ZH_SEL_BUF: UInt64 = 1440u64
const ZH_SEL_BUF_BYTES: UInt64 = 1448u64
const ZH_TENURING_AUTO: UInt64 = 1456u64   // 0=default (auto on runtime heap), 1=force auto, 2=force fixed

public const ZH_STAT_STACK_MARK_RESUMES = 1472u64
public const ZH_STAT_STACK_REPIN_RESUMES = 1480u64

// Mark termination and per-shard weak table survivor counts.
const ZH_MARK_WORKING = 1536u64
const ZH_MARK_WAKE = 1544u64
const ZH_MARK_WORKERS = 1552u64
const ZH_KEEP_WEAK_WRAPPERS = 1560u64
const ZH_WEAK_SURVIVORS = 1600u64
public const ZH_STAT_PARTIAL_ARRAYS = 1664u64
public const ZH_STAT_PARTIAL_HELPERS = 1672u64

public const ZH_CACHE_LIST: UInt64 = 2048u64
public const ZH_VMEM_LIST: UInt64 = 2112u64
public const ZH_ALLOC_LOCK: UInt64 = 2176u64
public const ZH_RELOC_LOCK: UInt64 = 2240u64
public const ZH_MEDIUM_LOCK: UInt64 = 2304u64
const ZH_CARRIER_PAUSE: UInt64 = 2368u64
// Initial and regular shared slices can borrow each other's tails.
// Overflow and medium pages have independent slots and cache lines.
const ZH_SHARED_LOCK = 2432u64
const ZH_OVERFLOW_LOCK = 2496u64
public const ZH_HS_OP: UInt64 = 2560u64
public const ZH_HS_REGISTRY: UInt64 = 2688u64
public const ZH_HS_DRIVER: UInt64 = 2752u64
public const ZH_HS_DRIVER_POLL: UInt64 = 2880u64
public const ZH_HS_POLL_SLOTS: UInt64 = 3072u64
// One entry per mutator in each array. The last poll slot belongs to the driver.
public const Z_MAX_MUTATORS: UInt64 = 2048u64
public const ZH_HS_STATES: UInt64 = ZH_HS_POLL_SLOTS + Z_MAX_MUTATORS * 8u64
public const ZH_HS_SCRATCH: UInt64 = ZH_HS_STATES + Z_MAX_MUTATORS * 8u64
public const ZH_MUTATORS: UInt64 = ZH_HS_SCRATCH + Z_MAX_MUTATORS * 8u64
const Z_STRIPE_SHIFT = 3u64
const Z_STRIPES = 1u64 << Z_STRIPE_SHIFT
const ZW_SIZE = 64u64
const ZH_WORKERS = ZH_MUTATORS + Z_MAX_MUTATORS * 8u64
const ZH_WORKER_TARGETS = ZH_WORKERS + Z_STRIPES * ZW_SIZE
// Keep the worker caches off the bounded carrier stacks. Anonymous pages
// are initially zero and only the entries used by a worker are touched.
const ZH_MARK_CACHES = ZH_WORKER_TARGETS + Z_STRIPES * 128u64
const Z_MARK_CACHE_SIZE = 1024u64
const Z_MARK_CACHE_BYTES = Z_MARK_CACHE_SIZE * 32u64
const ZH_CACHE_BINS: UInt64 = ZH_MARK_CACHES + Z_STRIPES * Z_MARK_CACHE_BYTES // 288B: mask (8B) + 32 bucket heads (256B) + pad (24B)
const ZH_VMEM_BINS: UInt64 = ZH_CACHE_BINS + 288u64                           // 288B: mask (8B) + 32 bucket heads (256B) + pad (24B)
public const ZH_BLOCK_BYTES: UInt64 = (ZH_VMEM_BINS + 288u64 + 4095u64) & (!4095u64)

// Generation phases (zGeneration.hpp `Phase`)
public const Z_PHASE_IDLE: UInt64 = 0u64
public const Z_PHASE_MARK: UInt64 = 1u64
public const Z_PHASE_MARK_COMPLETE: UInt64 = 2u64
public const Z_PHASE_RELOCATE: UInt64 = 3u64

// ZPage field offsets (rt_zgc/src/z_page.cj `ZPage`) and the descriptor words after it.
public const ZP_TYPE: UInt64 = 0u64
public const ZP_GEN: UInt64 = 1u64
public const ZP_AGE: UInt64 = 2u64
public const ZP_SEQ: UInt64 = 8u64
public const ZP_ALIGN_SHIFT: UInt64 = 20u64
public const ZP_START: UInt64 = 24u64
public const ZP_SIZE: UInt64 = 32u64
public const ZP_TOP: UInt64 = 40u64
public const ZP_LIVE_OBJECTS: UInt64 = 48u64
public const ZP_LIVE_BYTES: UInt64 = 56u64
// Per generation, selection consumes the mark byte total before replacing
// it with a tag. Young selection overlaps old marking, so tag readers must
// check the page generation before reading this shared word.
public const ZP_MARK_OBJECT_BYTES: UInt64 = 80u64
public const ZP_FLIP_PENDING: UInt64 = 80u64    // selected for in-place aging (no copy)
public const ZP_FLIP_PROMOTED: UInt64 = 88u64   // became old without copy; fields need a scan
public const ZP_PINNED: UInt64 = 96u64          // non-zero => pinned page, never relocated
const ZP_STACK_PIN: UInt64 = 104u64
const ZP_ZERO_END: UInt64 = 112u64 // exclusive offset cleared for private eden bumps
// Active descriptors never use the free list link.
const ZP_RETAINED: UInt64 = 120u64
public const ZP_FREE_NEXT: UInt64 = 120u64
public const Z_DESC_BYTES: UInt64 = 128u64
public const Z_NO_OFFSET: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zLd(addr: UInt64): UInt64 {
    return unsafe { zU64ToU64Ptr(addr).read() }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zSt(addr: UInt64, value: UInt64): Unit {
    unsafe { zU64ToU64Ptr(addr).write(value) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zLd32(addr: UInt64): UInt64 {
    return UInt64(unsafe { CPointer<UInt32>(zU64ToBytePtr(addr)).read() })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zSt32(addr: UInt64, value: UInt64): Unit {
    unsafe { CPointer<UInt32>(zU64ToBytePtr(addr)).write(UInt32(value & 0xFFFF_FFFFu64)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zLd8(addr: UInt64): UInt64 {
    return UInt64(unsafe { zU64ToBytePtr(addr).read() })
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zSt8(addr: UInt64, value: UInt64): Unit {
    unsafe { zU64ToBytePtr(addr).write(UInt8(value & 0xFFu64)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zLdAcq(addr: UInt64): UInt64 {
    return zxLoadU64(zU64ToU64Ptr(addr))
}

// x86 TSO supplies release ordering. The memory clobber prevents compiler
// reordering, as for zxLoadU64. Other architectures use rt_mem (stlr on ARM).
@When[arch == "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
public func zStRel(addr: UInt64, value: UInt64): Unit {
    unsafe { asm("mov [{ptr}], {value}", ptr = in("reg") addr, value = in("reg") value, options(nostack)) }
}

@When[arch != "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
public func zStRel(addr: UInt64, value: UInt64): Unit {
    atomicStoreReleaseU64(zU64ToU64Ptr(addr), value)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zAdd(addr: UInt64, delta: UInt64): Unit {
    let _ = atomicFetchAddU64(zU64ToU64Ptr(addr), delta)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zSub(addr: UInt64, delta: UInt64): Unit {
    let _ = atomicFetchSubU64(zU64ToU64Ptr(addr), delta)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zZero(addr: UInt64, bytes: UInt64): Unit {
    rawMemZero(addr, bytes)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zLock(h: UInt64, which: UInt64): Unit {
    futexMutexLock(CPointer<FutexMutex>(zU64ToBytePtr(h + which)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zUnlock(h: UInt64, which: UInt64): Unit {
    futexMutexUnlock(CPointer<FutexMutex>(zU64ToBytePtr(h + which)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zListAt(h: UInt64, which: UInt64): CPointer<IntrusiveList> {
    return CPointer<IntrusiveList>(zU64ToBytePtr(h + which))
}

// ZColorState is not a C type, so its independent words are stored and the masks rebuilt.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zColor(h: UInt64): ZColorState {
    let c = h + ZH_COLOR
    var cfg = ZColorState.create(zLd(c), false)
    cfg.remappedYoungMask = zLd(c + 8u64)
    cfg.remappedOldMask = zLd(c + 16u64)
    cfg.markedYoung = zLd(c + 24u64)
    cfg.markedOld = zLd(c + 32u64)
    cfg.finalizable = zLd(c + 40u64)
    cfg.remembered = zLd(c + 48u64)
    cfg.setGoodMasks()
    return cfg
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zSetColor(h: UInt64, cfg: ZColorState): Unit {
    let c = h + ZH_COLOR
    zSt(c, cfg.offsetBits)
    zSt(c + 8u64, cfg.remappedYoungMask)
    zSt(c + 16u64, cfg.remappedOldMask)
    zSt(c + 24u64, cfg.markedYoung)
    zSt(c + 32u64, cfg.markedOld)
    zSt(c + 40u64, cfg.finalizable)
    zSt(c + 48u64, cfg.remembered)
    zSt(h + ZH_LOAD_BAD, cfg.loadBadMask)
    zSt(h + ZH_STORE_BAD, cfg.storeBadMask)
    zSt(h + ZH_STORE_GOOD, cfg.storeGoodMask)
    zSt(h + ZH_COLOR_NULL, cfg.colorNull().raw)
    if (h == zRuntimeBoundHeap()) {
        zGlobalsPublishMasks(cfg)
        var i = 0u64
        while (i < zLdAcq(h + ZH_MUTATOR_COUNT)) {
            zMutatorPublishMasks(zLd(h + ZH_MUTATORS + i * 8u64))
            i += 1u64
        }
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPageTableOf(h: UInt64): ZPageTable {
    var table = ZPageTable.fromBuffer(zU64ToU64Ptr(zLd(h + ZH_PAGE_TABLE)), zLd(h + ZH_SLOTS))
    table.map.shift = UInt8(zGranuleShift(h))
    return table
}

// `which` is ZH_YOUNG_FWD or ZH_OLD_FWD.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zFwdTableOf(h: UInt64, which: UInt64): ZForwardingTable {
    var table = ZForwardingTable()
    table.map = ZGranuleMap.fromBuffer(zU64ToU64Ptr(zLd(h + which)), zLd(h + ZH_SLOTS))
    table.map.shift = UInt8(zGranuleShift(h))
    return table
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zOffsetOf(h: UInt64, addr: UInt64): UInt64 {
    return addr - zLd(h + ZH_HEAP_BASE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zAddressOf(h: UInt64, off: UInt64): UInt64 {
    return off + zLd(h + ZH_HEAP_BASE)
}

// Descriptor of the page covering `addr`, or 0.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zPageOf(h: UInt64, addr: UInt64): UInt64 {
    let off = zOffsetOf(h, addr)
    if (off >= zLd(h + ZH_VIRTUAL_SIZE)) {
        return 0u64
    }
    return zLdAcq(zLd(h + ZH_PAGE_TABLE) + ((off >> (zGranuleShift(h) & 63u64)) << 3u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zIsOldPage(d: UInt64): Bool {
    return d != 0u64 && zLd8(d + ZP_GEN) == 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zIsYoungPage(d: UInt64): Bool {
    return d != 0u64 && zLd8(d + ZP_GEN) == 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zGenSeq(h: UInt64, d: UInt64): UInt64 {
    return if (zLd8(d + ZP_GEN) == 1u64) { zLd(h + ZH_OLD_SEQ) } else { zLd(h + ZH_YOUNG_SEQ) }
}

// Pages allocated since the generation's last mark start: every object is implicitly live
// (zPage.inline.hpp:132-141).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zIsAllocatingPage(h: UInt64, d: UInt64): Bool {
    return zLd32(d + ZP_SEQ) == (zGenSeq(h, d) & 0xFFFF_FFFFu64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPageAlign(d: UInt64): UInt64 {
    return 1u64 << (zLd32(d + ZP_ALIGN_SHIFT) & 63u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func zAlign(value: UInt64, align: UInt64): UInt64 {
    return (value + align - 1u64) & (!(align - 1u64))
}

// Page starting exactly at granule `index`, or 0: lets table walks visit each page once.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zPageStartingAt(h: UInt64, index: UInt64): UInt64 {
    let d = zLdAcq(zLd(h + ZH_PAGE_TABLE) + (index << 3u64))
    if (d == 0u64 || zLd(d + ZP_START) != (index << (zGranuleShift(h) & 63u64))) {
        return 0u64
    }
    return d
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zGranulesInUse(h: UInt64): UInt64 {
    return zLdAcq(h + ZH_VIRTUAL_TOP) >> (zGranuleShift(h) & 63u64)
}

// Creates a heap of at most `maxCapacity` committed bytes inside `virtualSize` reserved
// bytes. Returns the context address, or 0. Sizes are rounded up to 2 MiB granules.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zHeapCreate(maxCapacity: UInt64, virtualSize: UInt64, tenuringThreshold: UInt64): UInt64 {
    return zCreateWithGranules(maxCapacity, virtualSize, tenuringThreshold, Z_GRANULE_SIZE_SHIFT)
}

// A single ambiguous native root vetoes evacuation of its whole page.
// Bound this cost on small runtime heaps. Page and forwarding tables,
// extent coalescing, write barriers and worker scans share this shift.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func zGranuleShift(h: UInt64): UInt64 { return zLd(h + ZH_GRANULE_SHIFT) }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func zGranuleSize(h: UInt64): UInt64 { return 1u64 << (zGranuleShift(h) & 63u64) }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zCreateWithGranules(maxCapacity: UInt64, virtualSize: UInt64, tenuringThreshold: UInt64, shift: UInt64): UInt64 {
    let vsize = zAlign(virtualSize, Z_GRANULE_SIZE)
    let h = vmemCommitAnon(ZH_BLOCK_BYTES)
    if (h == 0u64) {
        return 0u64
    }
    // The heap base must be a single address bit above every offset; probe 2^42..2^45
    // first, then fall back downward 2^41..2^36 for 39-bit Android arm64 and iOS VA spaces.
    var bits: UInt64 = 42u64
    var base: UInt64 = 0u64
    while (bits <= 45u64 && base == 0u64) {
        let hint = 1u64 << (bits & 63u64)
        if (vsize <= hint) {
            let got = vmemReserve(hint, vsize)
            if (got == hint) {
                base = got
            } else if (got != 0u64) {
                let _ = vmemRelease(got, vsize)
            }
        }
        if (base == 0u64) {
            bits = bits + 1u64
        }
    }
    if (base == 0u64) {
        bits = 41u64
        while (bits >= 36u64 && base == 0u64) {
            let hint = 1u64 << (bits & 63u64)
            if (vsize <= hint) {
                let got = vmemReserve(hint, vsize)
                if (got == hint) {
                    base = got
                } else if (got != 0u64) {
                    let _ = vmemRelease(got, vsize)
                }
            }
            if (base == 0u64) {
                bits = bits - 1u64
            }
        }
    }
    if (base == 0u64) {
        let _ = vmemRelease(h, ZH_BLOCK_BYTES)
        return 0u64
    }
    zSt(h + ZH_GRANULE_SHIFT, shift)
    let slots = vsize >> (shift & 63u64)
    zSt(h + ZH_HEAP_BASE, base)
    zSt(h + ZH_VIRTUAL_SIZE, vsize)
    zSt(h + ZH_MAX_CAPACITY, zAlign(maxCapacity, Z_GRANULE_SIZE))
    let capacity = zLd(h + ZH_MAX_CAPACITY)
    // The reservation and every page boundary are granule aligned. Give
    // Linux one hint for the whole range, before faulting in any pages.
    if (Z_USE_THP && capacity >= 256u64 * 1024u64 * 1024u64) {
        let _ = sysMadvise(base, vsize, VMEM_MADV_HUGEPAGE)
    }
    // Start with a modest nursery. Concurrent allocation during the
    // first cycle determines how much more space to budget for refills.
    let baseline = 64u64 * 1024u64 * 1024u64
    let ceiling = capacity - (capacity >> 2u64)
    let threshold = if (baseline < ceiling) { baseline } else { ceiling }
    zSt(h + ZH_MIN_THRESHOLD, threshold)
    zSt(h + ZH_MAJOR_THRESHOLD, zMajorLimit(capacity))
    zSt(h + ZH_GC_THRESHOLD, threshold)
    zSt(h + ZH_SLOTS, slots)
    zSt(h + ZH_TENURING, tenuringThreshold)
    zSt(h + ZH_YOUNG_SEQ, 1u64)
    zSt(h + ZH_OLD_SEQ, 1u64)
    zSt(h + ZH_DESC_MAX, slots * 4u64 + 64u64)
    zSt(h + ZH_PAGE_TABLE, vmemCommitAnon(zMapBytes(slots)))
    zSt(h + ZH_CACHE_MAP, vmemCommitAnon(zMapBytes(slots)))
    zSt(h + ZH_VMEM_MAP, vmemCommitAnon(zMapBytes(slots)))
    zSt(h + ZH_YOUNG_FWD, vmemCommitAnon(zMapBytes(slots)))
    zSt(h + ZH_OLD_FWD, vmemCommitAnon(zMapBytes(slots)))
    zSt(h + ZH_PAGE_INDEX, vmemCommitAnon(vsize >> 6u64))
    zSt(h + ZH_LIVE_MAP, vmemCommitAnon(vsize >> 6u64))
    zSt(h + ZH_REMSET_0, vmemCommitAnon(vsize >> 6u64))
    zSt(h + ZH_REMSET_1, vmemCommitAnon(vsize >> 6u64))
    zSt(h + ZH_DESC_POOL, vmemCommitAnon(zLd(h + ZH_DESC_MAX) * Z_DESC_BYTES))
    zSt(h + ZH_YOUNG_MARK_SET, UInt64(zMarkStripeSetCreate(Z_STRIPES).toUIntNative()))
    zSt(h + ZH_OLD_MARK_SET, UInt64(zMarkStripeSetCreate(Z_STRIPES).toUIntNative()))
    zSt(h + ZH_DRIVER_TLS, UInt64(zMarkTlsCreate(Z_STRIPES).toUIntNative()))
    zSt(h + ZH_DRIVER_TLS + 8u64, UInt64(zMarkTlsCreate(Z_STRIPES).toUIntNative()))
    zPageListInit(zListAt(h, ZH_CACHE_LIST))
    zPageListInit(zListAt(h, ZH_VMEM_LIST))
    futexMutexInit(CPointer<FutexMutex>(zU64ToBytePtr(h + ZH_ALLOC_LOCK)))
    futexMutexInit(CPointer<FutexMutex>(zU64ToBytePtr(h + ZH_RELOC_LOCK)))
    futexMutexInit(CPointer<FutexMutex>(zU64ToBytePtr(h + ZH_MEDIUM_LOCK)))
    futexMutexInit(CPointer<FutexMutex>(zU64ToBytePtr(h + ZH_SHARED_LOCK)))
    futexMutexInit(CPointer<FutexMutex>(zU64ToBytePtr(h + ZH_OVERFLOW_LOCK)))
    futexMutexInit(CPointer<FutexMutex>(zU64ToBytePtr(h + ZH_PINNED_LOCK)))
    futexMutexInit(CPointer<FutexMutex>(zU64ToBytePtr(h + ZH_REQUEST_LOCK)))
    futexMutexInit(CPointer<FutexMutex>(zU64ToBytePtr(h + ZH_EXPLICIT_GC_LOCK)))
    zSetColor(h, ZColorState.create(bits, false))
    zHandshakeInit(h)
    if (!zHeapIsComplete(h)) {
        zHeapDestroy(h)
        return 0u64
    }
    // These bitmaps are dense across the committed heap. Give their
    // anonymous mappings the same hint without touching unused ranges.
    if (Z_USE_THP && capacity >= 256u64 * 1024u64 * 1024u64) {
        let _ = sysMadvise(zLd(h + ZH_PAGE_INDEX), vsize >> 6u64, VMEM_MADV_HUGEPAGE)
        let _ = sysMadvise(zLd(h + ZH_LIVE_MAP), vsize >> 6u64, VMEM_MADV_HUGEPAGE)
        let _ = sysMadvise(zLd(h + ZH_REMSET_0), vsize >> 6u64, VMEM_MADV_HUGEPAGE)
        let _ = sysMadvise(zLd(h + ZH_REMSET_1), vsize >> 6u64, VMEM_MADV_HUGEPAGE)
    }
    return h
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func zMajorLimit(capacity: UInt64): UInt64 {
    // Sparse promoted pages also count against the working set. Do not
    // wait for gigabytes of promotion before the first old collection.
    let limit = (capacity >> 1u64) + (capacity >> 4u64)
    return if (limit < 134217728u64) { limit } else { 134217728u64 }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zMapBytes(slots: UInt64): UInt64 {
    return zAlign(slots * 8u64, 4096u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func zHeapIsComplete(h: UInt64): Bool {
    if (zLd(h + ZH_PAGE_INDEX) == 0u64) { return false }
    var p = h + ZH_PAGE_TABLE
    while (p <= h + ZH_REMSET_1) {
        if (zLd(p) == 0u64) {
            return false
        }
        p = p + 8u64
    }
    return zLd(h + ZH_DESC_POOL) != 0u64 && zLd(h + ZH_YOUNG_MARK_SET) != 0u64 &&
        zLd(h + ZH_OLD_MARK_SET) != 0u64 && zLd(h + ZH_DRIVER_TLS) != 0u64 &&
        zLd(h + ZH_DRIVER_TLS + 8u64) != 0u64
}

// Unmaps everything owned by the heap, including registered mutator blocks.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zHeapDestroy(h: UInt64): Unit {
    if (h == 0u64) {
        return
    }
    zStopDriver(h)
    let count = zLd(h + ZH_MUTATOR_COUNT)
    var i: UInt64 = 0u64
    while (i < count) {
        zMutatorDestroy(zLd(h + ZH_MUTATORS + i * 8u64))
        i = i + 1u64
    }
    zReleaseForwardings(h, true)
    zReleaseForwardings(h, false)
    zDropSpareForwarding(h)
    zMarkTlsDestroy(CPointer<ZMarkThreadLocalStacks>(zU64ToBytePtr(zLd(h + ZH_DRIVER_TLS))))
    zMarkTlsDestroy(CPointer<ZMarkThreadLocalStacks>(zU64ToBytePtr(zLd(h + ZH_DRIVER_TLS + 8u64))))
    zMarkStripeSetDestroy(CPointer<ZMarkStripeSet>(zU64ToBytePtr(zLd(h + ZH_YOUNG_MARK_SET))))
    zMarkStripeSetDestroy(CPointer<ZMarkStripeSet>(zU64ToBytePtr(zLd(h + ZH_OLD_MARK_SET))))
    let vsize = zLd(h + ZH_VIRTUAL_SIZE)
    var p = h + ZH_PAGE_TABLE
    while (p <= h + ZH_OLD_FWD) {
        let _ = vmemRelease(zLd(p), zMapBytes(zLd(h + ZH_SLOTS)))
        p = p + 8u64
    }
    let _ = vmemRelease(zLd(h + ZH_PAGE_INDEX), vsize >> 6u64)
    let _ = vmemRelease(zLd(h + ZH_LIVE_MAP), vsize >> 6u64)
    let _ = vmemRelease(zLd(h + ZH_REMSET_0), vsize >> 6u64)
    let _ = vmemRelease(zLd(h + ZH_REMSET_1), vsize >> 6u64)
    let _ = vmemRelease(zLd(h + ZH_DESC_POOL), zAlign(zLd(h + ZH_DESC_MAX) * Z_DESC_BYTES, 4096u64))
    let _ = vmemRelease(zLd(h + ZH_HEAP_BASE), vsize)
    let _ = vmemRelease(h, ZH_BLOCK_BYTES)
}

// =============================================================================
// Live native allocator (CJCJ_SELFHOST_ZGC_ALLOC).
//
// Leaf entries for the C++ ZObjectAllocator, AllocBuffer and ZObjArrayAllocator.
// They read native objects by address. They never block, reach a safepoint or call
// back into C++, so page allocation and undo stay with the caller.
// ZPage::CheckSelfhostLayout and AllocBuffer::CheckSelfhostLayout pin the offsets.
// =============================================================================

const ZNP_ALIGNMENT_SHIFT: UInt64 = 3u64
const ZNP_START: UInt64 = 16u64
const ZNP_SIZE: UInt64 = 24u64
const ZNP_TOP: UInt64 = 32u64

const ZNT_TOP: UInt64 = 0u64
const ZNT_END: UInt64 = 8u64
const ZNT_START: UInt64 = 16u64
const ZNT_HARD_END: UInt64 = 24u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func zNativePageAlloc(page: UInt64, sizeBytes: UInt64, heapBase: UInt64): UInt64 {
    let start = zLd(page + ZNP_START)
    let shift = UInt64(unsafe { zU64ToBytePtr(page + ZNP_ALIGNMENT_SHIFT).read() })
    return zPageLiveAllocObjectAtomic(zU64ToU64Ptr(page + ZNP_TOP), start, start + zLd(page + ZNP_SIZE), sizeBytes,
        1u64 << (shift & 63u64), heapBase)
}

// zObjectAllocator.cpp:69-73. Stores the page it observed, null included, in `observed`:
// the install below must compare against exactly that page. Returns 0 if a page is needed.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zObjectAllocatorLiveAlloc(slot: UInt64, observed: UInt64, sizeBytes: UInt64, heapBase: UInt64): UInt64 {
    let page = zLdAcq(slot)
    zSt(observed, page)
    if (page == 0u64) {
        return 0u64
    }
    return zNativePageAlloc(page, sizeBytes, heapBase)
}

// zObjectAllocator.cpp:82-105. `fresh` already holds the caller's object. Returns 0 when it
// was installed, or the address allocated in a page that won the race; the caller then
// undoes `fresh`. A retired (null) or full winner retries the install.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zObjectAllocatorLiveInstall(slot: UInt64, observed: UInt64, fresh: UInt64, sizeBytes: UInt64,
    heapBase: UInt64): UInt64 {
    let slotPtr = zU64ToU64Ptr(slot)
    var expected = observed
    while (true) {
        let previous = atomicCasValU64(slotPtr, expected, fresh)
        if (previous == expected) {
            return 0u64
        }
        if (previous != 0u64) {
            let addr = zNativePageAlloc(previous, sizeBytes, heapBase)
            if (addr != 0u64) {
                return addr
            }
        }
        expected = previous
    }
    return 0u64
}

// ZObjectAllocator::fast_available: bytes left in the shared page, 0 without one.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zObjectAllocatorLiveRemaining(slot: UInt64): UInt64 {
    let page = zLdAcq(slot)
    if (page == 0u64) {
        return 0u64
    }
    let end = zLd(page + ZNP_START) + zLd(page + ZNP_SIZE)
    let top = zLdAcq(page + ZNP_TOP)
    return if (end > top) { end - top } else { 0u64 }
}

// threadLocalAllocBuffer.inline.hpp:38-52. Owner-only bump without a data-dependent branch:
// on a miss the mask is 0, so top is rewritten unchanged and the result is null.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zTlabLiveAllocate(tlab: UInt64, sizeBytes: UInt64): UInt64 {
    let top = zLd(tlab + ZNT_TOP)
    let fits: UInt64 = if (sizeBytes <= zLd(tlab + ZNT_END) - top) { 1u64 } else { 0u64 }
    let mask = 0u64 - fits
    zSt(tlab + ZNT_TOP, top + (sizeBytes & mask))
    return top & mask
}

// The entries that C++ calls for effect return UInt64: a Unit result is passed through a
// hidden pointer, which would shift every argument of a C call.
// ThreadLocalAllocBuffer::fill. [start + readyBytes, start + sizeBytes) is not cleared yet.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zTlabLiveFill(tlab: UInt64, start: UInt64, sizeBytes: UInt64, readyBytes: UInt64): UInt64 {
    zSt(tlab + ZNT_START, start)
    zSt(tlab + ZNT_TOP, start)
    zSt(tlab + ZNT_END, start + readyBytes)
    zSt(tlab + ZNT_HARD_END, start + sizeBytes)
    return 0u64
}

// Where `end` must move so that sizeBytes fit, clearing one step ahead but never leaving a
// short last step. Returns 0 if the ready part already covers it. The caller clears
// [end, result) before it publishes the result as `end`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zTlabLiveExtendedEnd(tlab: UInt64, sizeBytes: UInt64, step: UInt64): UInt64 {
    let top = zLd(tlab + ZNT_TOP)
    let hardEnd = zLd(tlab + ZNT_HARD_END)
    if (top > hardEnd || sizeBytes > hardEnd - top) {
        return 0u64
    }
    let spare = hardEnd - top - sizeBytes
    let ahead = if (step <= !0u64 - step / 2u64 && spare >= step + step / 2u64) { step } else { spare }
    let newEnd = top + sizeBytes + ahead
    return if (newEnd <= zLd(tlab + ZNT_END)) { 0u64 } else { newEnd }
}

// ZObjArrayAllocator: one segment of a large array of {reference, plain word} pairs. The
// array is still an invisible root, so plain stores are enough.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func zObjArrayLiveFillPairs(start: UInt64, bytes: UInt64, refOffset: UInt64, color: UInt64): UInt64 {
    let plainOffset = 8u64 - refOffset
    var pair = start
    let end = start + bytes
    while (pair < end) {
        zSt(pair + refOffset, color)
        zSt(pair + plainOffset, 0u64)
        pair = pair + 16u64
    }
    return 0u64
}
