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
// function-range array. Writers hold the registry mutex. Unwinders read a published
// list of slots with immutable ranges, or a cached copy of a previous result.

package rt_loader

import rt_asm.{asmRtRootSlot, asmCallFn3, RT_ROOT_SLOT_LOADER}
import rt_sys.{sysMmap, sysMunmap, VMEM_PROT_RW, VMEM_MAP_PRIVATE, VMEM_MAP_ANONYMOUS, SYS_DEFAULT_PAGE_SIZE}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasValU64,
    atomicFetchAddU64, atomicFetchSubU64, atomicFenceSeqCst, cpuPause, RawAddr,
    rawReadU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero
}

public const LOADER_MAX_IMAGES: Int64 = 1024
public const LOADER_SLOT_BYTES: UInt64 = 256u64
public const LOADER_TABLE_HDR_BYTES: UInt64 = 512u64
public const LOADER_FUNC_RANGE_BYTES: UInt64 = 24u64

// Image binary format identifiers shared across ELF64 (Linux/Android/OHOS),
// Mach-O 64 (macOS/iOS via `macho_image.cj`), and PE32+ (Windows via `pe_image.cj`).
public const IMAGE_FORMAT_UNKNOWN: UInt32 = 0u32
public const IMAGE_FORMAT_ELF64: UInt32 = 1u32
public const IMAGE_FORMAT_MACHO64: UInt32 = 2u32
public const IMAGE_FORMAT_PE32PLUS: UInt32 = 3u32
public const IMAGE_FORMAT_MAX: UInt32 = 4u32

// Common parsed-section descriptor for format-agnostic metadata discovery.
@C
public struct ParsedImageSection {
    public var addr: UInt64 = 0u64       // runtime virtual address (slide/RVA-adjusted)
    public var size: UInt64 = 0u64       // byte length
    public var fileOffset: UInt64 = 0u64 // file offset when parsed from mapped file
    public var flags: UInt32 = 0u32      // format-specific section attributes
    public var found: Bool = false
}

// Common parsed-image descriptor registered by ELF64, Mach-O, and PE/COFF backends.
@C
public struct ParsedImageDesc {
    public var format: UInt32 = 0u32
    public var reserved: UInt32 = 0u32
    public var imageBase: UInt64 = 0u64
    public var loadBias: UInt64 = 0u64
    public var entryAddr: UInt64 = 0u64
    public var metadataHeader: UInt64 = 0u64
    public var codeBegin: UInt64 = 0u64
    public var codeEnd: UInt64 = 0u64
    public var metaBegin: UInt64 = 0u64
    public var metaEnd: UInt64 = 0u64
    public var nativeHandle: UInt64 = 0u64
    public var retainerFn: UInt64 = 0u64
}

// Pluggable runtime bridge hook indices (invoked via zero-C2N `asmCallFn3`).
public const LOADER_HOOK_ALLOC_OBJECT: UInt64 = 0u64      // (ti, size, flags) -> objAddr
public const LOADER_HOOK_ALLOC_ARRAY: UInt64 = 1u64       // (rawArrayTi, elemCnt, elemBytes) -> rawArrAddr
public const LOADER_HOOK_OOP_LOAD: UInt64 = 2u64          // (obj, fieldAddr, 0) -> refAddr
public const LOADER_HOOK_OOP_STORE: UInt64 = 3u64         // (obj, fieldAddr, newVal) -> 0
public const LOADER_HOOK_VALUE_COPY: UInt64 = 4u64        // (dst, src, valueTi) -> 0
public const LOADER_HOOK_DLOPEN: UInt64 = 5u64            // (pathAddr, flags, 0) -> handle
public const LOADER_HOOK_DLSYM: UInt64 = 6u64             // (handle, symNameAddr, 0) -> symAddr
public const LOADER_HOOK_DLCLOSE: UInt64 = 7u64           // (handle, 0, 0) -> rc
public const LOADER_HOOK_CURRENT_THREAD: UInt64 = 8u64    // (0, 0, 0) -> logicalThreadId
public const LOADER_HOOK_EXEC_INIT_FUNC: UInt64 = 9u64    // (initFn, imageHeader, index) -> errCode (0=ok)
public const LOADER_HOOK_EXEC_ANNOT_FUNC: UInt64 = 10u64  // (annotFn, sretBuf, 0) -> errCode (0=ok)
public const LOADER_HOOK_PIN_ARRAY: UInt64 = 11u64        // (arrayAddr, enter1Exit0, 0) -> 0
public const LOADER_HOOK_THROW_EXCEPTION: UInt64 = 12u64  // (kind, imageHeader, gcStatus) -> 0
public const LOADER_HOOK_IS_HEAP_ADDR: UInt64 = 13u64     // (addr, 0, 0) -> 0/1
public const LOADER_HOOK_EXEC_GENERIC_FN: UInt64 = 14u64  // (fnAddr, argSize, argsPtr) -> result
public const LOADER_HOOK_ABORT: UInt64 = 15u64            // (pkg, unit, (phase<<32)|res) -> 0
public const LOADER_HOOK_UNREGISTER_ROOTS: UInt64 = 16u64
public const LOADER_HOOK_ENTER_SAFE: UInt64 = 17u64       // (0, 0, 0) -> saferegion token
public const LOADER_HOOK_LEAVE_SAFE: UInt64 = 18u64       // (token, 0, 0) -> 0
public const LOADER_HOOK_COUNT: UInt64 = 19u64

// Slot-table header fields (0..511).
let REG_OFF_LOCK: UInt64 = 0u64
let REG_OFF_LIVE: UInt64 = 8u64
let REG_OFF_GENERATION: UInt64 = 16u64
let REG_OFF_LOADS: UInt64 = 24u64
let REG_OFF_UNLOADS: UInt64 = 32u64
let REG_OFF_ARENA_LOCK: UInt64 = 40u64
let REG_OFF_ARENA_POS: UInt64 = 48u64
let REG_OFF_ARENA_END: UInt64 = 56u64
let REG_OFF_TI_MGR: UInt64 = 64u64
let REG_OFF_PKG_INIT: UInt64 = 72u64
let REG_OFF_DYN_LIB: UInt64 = 80u64
// 4 format backend callbacks (ELF64, Mach-O64, PE32+, reserved): offsets 96..127.
let REG_OFF_FORMAT_BACKENDS: UInt64 = 96u64
// 17 runtime bridge hooks: offsets 128..263.
let REG_OFF_HOOKS: UInt64 = 128u64

// Two fixed snapshots after the ABI slot table. Each has a reader count,
// a length and a dense vector of slot addresses in registration slot order.
const REG_PC_EPOCH = 320u64
const PC_CACHE_SIZE = 128u64
const PC_CACHE_STRIDE = 64u64

const LOADER_ARENA_CHUNK_BYTES: UInt64 = 1048576u64 // 1 MiB

// Per-slot fields (0..255). Offsets 0..88 match the original ABI.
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
public const SLOT_OFF_FORMAT: UInt64 = 96u64
public const SLOT_OFF_IMAGE_BASE: UInt64 = 104u64
public const SLOT_OFF_CODE_BEGIN: UInt64 = 112u64
public const SLOT_OFF_CODE_END: UInt64 = 120u64
public const SLOT_OFF_RETAINER_FN: UInt64 = 128u64
public const SLOT_OFF_NATIVE_HANDLE: UInt64 = 136u64
public const SLOT_OFF_FLAGS: UInt64 = 144u64
public const SLOT_OFF_PATH_PTR: UInt64 = 152u64
public const SLOT_OFF_PKG_COUNT: UInt64 = 160u64
public const SLOT_OFF_LOAD_BIAS: UInt64 = 168u64
public const SLOT_OFF_META_BEGIN: UInt64 = 176u64
public const SLOT_OFF_META_END: UInt64 = 184u64

const SLOT_OFF_ROOTS: UInt64 = 192u64
const SLOT_OFF_ROOT_COUNT: UInt64 = 200u64
// Thread running this image's global initializers (0 = none); guarded by the registry lock.
const SLOT_OFF_INIT_OWNER: UInt64 = 208u64

// Per-slot lifecycle flag bits (`SLOT_OFF_FLAGS`).
public const SLOT_FLAG_RETAINED: UInt64 = 1u64
public const SLOT_FLAG_LOAD_FAILED: UInt64 = 2u64
public const SLOT_FLAG_INITIALIZED: UInt64 = 4u64
public const SLOT_FLAG_CLOSING: UInt64 = 8u64
public const SLOT_FLAG_COMPATIBLE: UInt64 = 16u64
public const SLOT_FLAG_INIT_PENDING: UInt64 = 32u64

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
    let bytes = pageRound(pcCache(0u64) + PC_CACHE_SIZE * PC_CACHE_STRIDE)
    let base = anonMap(bytes)
    if (base == 0u64) {
        return 0u64
    }
    futexMutexInit(registryLock(base))
    futexMutexInit(arenaLock(base))
    let prev = atomicCasValU64(rootSlot, 0u64, base)
    if (prev == 0u64) {
        return base
    }
    let _ = sysMunmap(base, bytes)
    return prev
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func arenaLock(reg: UInt64): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(reg + REG_OFF_ARENA_LOCK)) }
}

// 8-byte aligned bump allocator backed by anonymous mmap chunks (matches
// `TypeInfoManager::Allocate`, keeping all metadata pointers 8-byte aligned).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderArenaAlloc(size: UInt64): UInt64 {
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return 0u64
    }
    let req = if (size == 0u64) { 8u64 } else { (size + 7u64) & !7u64 }
    let lock = arenaLock(reg)
    futexMutexLock(lock)
    var pos = rawReadU64(reg + REG_OFF_ARENA_POS)
    var end = rawReadU64(reg + REG_OFF_ARENA_END)
    if (pos == 0u64 || pos > end || req > end - pos) {
        let chunkSize = if (req > LOADER_ARENA_CHUNK_BYTES) { pageRound(req) } else { LOADER_ARENA_CHUNK_BYTES }
        let mem = anonMap(chunkSize)
        if (mem == 0u64) {
            futexMutexUnlock(lock)
            return 0u64
        }
        pos = mem
        end = mem + chunkSize
        rawWriteU64(reg + REG_OFF_ARENA_END, end)
    }
    rawWriteU64(reg + REG_OFF_ARENA_POS, pos + req)
    futexMutexUnlock(lock)
    return pos
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderSetRuntimeHook(hookIdx: UInt64, fnAddr: UInt64): UInt64 {
    if (hookIdx >= LOADER_HOOK_COUNT) {
        return 0u64
    }
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return 0u64
    }
    let slotPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(reg + REG_OFF_HOOKS + hookIdx * 8u64)) }
    let prev = atomicLoadAcquireU64(slotPtr)
    atomicStoreReleaseU64(slotPtr, fnAddr)
    return prev
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderGetRuntimeHook(hookIdx: UInt64): UInt64 {
    if (hookIdx >= LOADER_HOOK_COUNT) {
        return 0u64
    }
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    let slotPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(reg + REG_OFF_HOOKS + hookIdx * 8u64)) }
    return atomicLoadAcquireU64(slotPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderCallHook3(hookIdx: UInt64, a0: UInt64, a1: UInt64, a2: UInt64): UInt64 {
    let fnAddr = loaderGetRuntimeHook(hookIdx)
    if (fnAddr == 0u64) {
        return 0u64
    }
    return asmCallFn3(fnAddr, a0, a1, a2)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderEnterSafe(): (Bool, UInt64) {
    let hook = loaderGetRuntimeHook(LOADER_HOOK_ENTER_SAFE)
    if (hook == 0u64) {
        return (false, 0u64)
    }
    return (true, asmCallFn3(hook, 0u64, 0u64, 0u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderLeaveSafe(entered: Bool, token: UInt64): Unit {
    if (!entered) {
        return
    }
    let hook = loaderGetRuntimeHook(LOADER_HOOK_LEAVE_SAFE)
    if (hook != 0u64) {
        let _ = asmCallFn3(hook, token, 0u64, 0u64)
    }
}

// Plugs a format-specific metadata locator `(scratch: UInt64) -> hdr: UInt64`
// into the registry (`IMAGE_FORMAT_ELF64`, `IMAGE_FORMAT_MACHO64`, `IMAGE_FORMAT_PE32PLUS`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderRegisterFormatBackend(format: UInt32, locateHdrFn: UInt64): UInt64 {
    if (format >= IMAGE_FORMAT_MAX) {
        return 0u64
    }
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return 0u64
    }
    let slotPtr = unsafe {
        CPointer<UInt64>(CPointer<UInt8>() + Int64(reg + REG_OFF_FORMAT_BACKENDS + UInt64(format) * 8u64))
    }
    let prev = atomicLoadAcquireU64(slotPtr)
    atomicStoreReleaseU64(slotPtr, locateHdrFn)
    return prev
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderLocateMainMetadataHeader(format: UInt32, scratch: UInt64): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg != 0u64 && format < IMAGE_FORMAT_MAX) {
        let slotPtr = unsafe {
            CPointer<UInt64>(CPointer<UInt8>() + Int64(reg + REG_OFF_FORMAT_BACKENDS + UInt64(format) * 8u64))
        }
        let fnAddr = atomicLoadAcquireU64(slotPtr)
        if (fnAddr != 0u64) {
            return asmCallFn3(fnAddr, scratch, 0u64, 0u64)
        }
    }
    if (format == IMAGE_FORMAT_ELF64 || format == IMAGE_FORMAT_UNKNOWN) {
        return elfLocateMainMetadataHeader(scratch)
    }
    return 0u64
}

// Format-agnostic containment test: checks code range, metadata range, header,
// and function ranges for a registered image slot.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderSlotContainsAddr(slot: UInt64, addr: UInt64): Bool {
    if (slot == 0u64 || addr == 0u64) {
        return false
    }
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return false
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    let hdr = rawReadU64(slot + SLOT_OFF_HEADER)
    if (hdr == 0u64) {
        futexMutexUnlock(lock)
        return false
    }
    if (addr >= hdr && addr < hdr + CJ_HDR_SIZE_V2) {
        futexMutexUnlock(lock)
        return true
    }
    let cb = rawReadU64(slot + SLOT_OFF_CODE_BEGIN)
    let ce = rawReadU64(slot + SLOT_OFF_CODE_END)
    if (cb != 0u64 && cb <= addr && addr < ce) {
        futexMutexUnlock(lock)
        return true
    }
    let mb = rawReadU64(slot + SLOT_OFF_META_BEGIN)
    let me = rawReadU64(slot + SLOT_OFF_META_END)
    if (mb != 0u64 && mb <= addr && addr < me) {
        futexMutexUnlock(lock)
        return true
    }
    if (lookupInSlot(slot, addr) != 0u64) {
        futexMutexUnlock(lock)
        return true
    }
    let sdk = cjHeaderSdkVersion(hdr)
    if (sdk.contains(addr)) {
        futexMutexUnlock(lock)
        return true
    }
    var i: Int64 = 0
    while (i < CJ_TABLE_COUNT) {
        if (cjHeaderTable(hdr, i).contains(addr)) {
            futexMutexUnlock(lock)
            return true
        }
        i = i + 1
    }
    futexMutexUnlock(lock)
    return false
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
    let legacyBegin = cjHeaderFuncMapBegin(hdr, CJ_FUNC_MAP_SLOT_LEGACY)
    let legacyEnd = cjHeaderFuncMapEnd(hdr, CJ_FUNC_MAP_SLOT_LEGACY)
    let compactBegin = cjHeaderFuncMapBegin(hdr, CJ_FUNC_MAP_SLOT_COMPACT)
    let compactEnd = cjHeaderFuncMapEnd(hdr, CJ_FUNC_MAP_SLOT_COMPACT)
    let legacyOk = legacyBegin != 0u64 && legacyEnd > legacyBegin &&
        (legacyBegin & 7u64) == 0u64 && ((legacyEnd - legacyBegin) & (CJ_FUNC_MAP_LEGACY_ENTRY_BYTES - 1u64)) == 0u64
    let compactOk = compactBegin != 0u64 && compactEnd > compactBegin &&
        (compactBegin & 7u64) == 0u64 && ((compactEnd - compactBegin) & (CJ_FUNC_MAP_COMPACT_ENTRY_BYTES - 1u64)) == 0u64
    let nLegacy = if (legacyOk) { (legacyEnd - legacyBegin) >> 4u64 } else { 0u64 }
    let nCompact = if (compactOk) { (compactEnd - compactBegin) >> 3u64 } else { 0u64 }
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
    let descBegin = cjHeaderTableBegin(hdr, CJ_TABLE_FUNC_DESC)
    let descEnd = descBegin + UInt64(cjHeaderTableSize(hdr, CJ_TABLE_FUNC_DESC))
    var n = 0u64
    var rejected = 0u64
    var outside = 0u64
    var i = 0u64
    while (i < nLegacy) {
        let rec = legacyBegin + i * CJ_FUNC_MAP_LEGACY_ENTRY_BYTES
        let start = rawReadU64(rec)
        let desc = rawReadU64(rec + 8u64)
        let kept = frAppendCandidate(arr, n, start, desc)
        if (kept == 0u64) {
            rejected = rejected + 1u64
        } else if (descBegin == 0u64 || desc < descBegin || desc >= descEnd) {
            outside = outside + 1u64
        }
        n = n + kept
        i = i + 1u64
    }
    i = 0u64
    while (i < nCompact) {
        let entryAddr = compactBegin + i * CJ_FUNC_MAP_COMPACT_ENTRY_BYTES
        let startRel = Int64(Int32(rawReadU32(entryAddr)))
        let descRel = Int64(Int32(rawReadU32(entryAddr + 4u64)))
        if (startRel != 0 || descRel != 0) {
            let startPC = entryAddr + UInt64(startRel)
            let descPC = entryAddr + UInt64(descRel)
            let kept = frAppendCandidate(arr, n, startPC, descPC)
            if (kept == 0u64) {
                rejected = rejected + 1u64
            } else if (descBegin == 0u64 || descPC < descBegin || descPC >= descEnd) {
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

// Format-agnostic image registration shared by ELF64, Mach-O 64, and PE32+ backends.
// The registry lock protects the slot until publishPcList publishes the new epoch.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func loaderRegisterImagePrepared(
    hdr: UInt64,
    format: UInt32,
    imageBase: UInt64,
    loadBias: UInt64,
    codeBegin: UInt64,
    codeEnd: UInt64,
    metaBegin: UInt64,
    metaEnd: UInt64,
    nativeHandle: UInt64,
    retainerFn: UInt64
): Int64 {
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
        let slot = loaderSlotAddr(reg, existing)
        if (format != IMAGE_FORMAT_UNKNOWN) {
            rawWriteU64(slot + SLOT_OFF_FORMAT, UInt64(format))
        }
        if (imageBase != 0u64) { rawWriteU64(slot + SLOT_OFF_IMAGE_BASE, imageBase) }
        if (loadBias != 0u64) { rawWriteU64(slot + SLOT_OFF_LOAD_BIAS, loadBias) }
        if (codeBegin != 0u64 && codeEnd > codeBegin) {
            rawWriteU64(slot + SLOT_OFF_CODE_BEGIN, codeBegin)
            rawWriteU64(slot + SLOT_OFF_CODE_END, codeEnd)
        }
        if (metaBegin != 0u64 && metaEnd > metaBegin) {
            rawWriteU64(slot + SLOT_OFF_META_BEGIN, metaBegin)
            rawWriteU64(slot + SLOT_OFF_META_END, metaEnd)
        }
        if (nativeHandle != 0u64) { rawWriteU64(slot + SLOT_OFF_NATIVE_HANDLE, nativeHandle) }
        if (retainerFn != 0u64) {
            rawWriteU64(slot + SLOT_OFF_RETAINER_FN, retainerFn)
            rawWriteU64(slot + SLOT_OFF_FLAGS, rawReadU64(slot + SLOT_OFF_FLAGS) | SLOT_FLAG_RETAINED)
        }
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
    rawWriteU64(slot + SLOT_OFF_FORMAT, UInt64(format))
    rawWriteU64(slot + SLOT_OFF_IMAGE_BASE, imageBase)
    rawWriteU64(slot + SLOT_OFF_LOAD_BIAS, loadBias)
    if (codeBegin != 0u64 && codeEnd > codeBegin) {
        rawWriteU64(slot + SLOT_OFF_CODE_BEGIN, codeBegin)
        rawWriteU64(slot + SLOT_OFF_CODE_END, codeEnd)
    }
    if (metaBegin != 0u64 && metaEnd > metaBegin) {
        rawWriteU64(slot + SLOT_OFF_META_BEGIN, metaBegin)
        rawWriteU64(slot + SLOT_OFF_META_END, metaEnd)
    }
    rawWriteU64(slot + SLOT_OFF_NATIVE_HANDLE, nativeHandle)
    rawWriteU64(slot + SLOT_OFF_RETAINER_FN, retainerFn)
    if (retainerFn != 0u64) { rawWriteU64(slot + SLOT_OFF_FLAGS, SLOT_FLAG_RETAINED) }
    // CJFileHeaderV2.tables[6] is a range of NativeSlot* (not NativeSlot).
    rawWriteU64(slot + SLOT_OFF_ROOTS, cjHeaderTableBegin(hdr, CJ_TABLE_GC_ROOT))
    rawWriteU64(slot + SLOT_OFF_ROOT_COUNT, cjImageGcRootCount(hdr))
    // Lock-free readers synchronize on the PC-list epoch. They also load
    // the header atomically because unregister can clear it during a lookup.
    atomicStoreReleaseU64(RawAddr.make(slot + SLOT_OFF_HEADER).toU64Ptr(), hdr)
    rawWriteU64(reg + REG_OFF_LIVE, rawReadU64(reg + REG_OFF_LIVE) + 1u64)
    rawWriteU64(reg + REG_OFF_LOADS, rawReadU64(reg + REG_OFF_LOADS) + 1u64)
    publishPcList(reg)
    futexMutexUnlock(lock)
    return free
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderRegisterImageWithFormat(
    hdr: UInt64,
    format: UInt32,
    imageBase: UInt64,
    loadBias: UInt64,
    codeBegin: UInt64,
    codeEnd: UInt64
): Int64 {
    return loaderRegisterImagePrepared(hdr, format, imageBase, loadBias, codeBegin, codeEnd, 0u64, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderRegisterImageDesc(desc: ParsedImageDesc): Int64 {
    return loaderRegisterImagePrepared(
        desc.metadataHeader, desc.format, desc.imageBase, desc.loadBias,
        desc.codeBegin, desc.codeEnd, desc.metaBegin, desc.metaEnd,
        desc.nativeHandle, desc.retainerFn
    )
}

// `MRT_LibraryOnLoad(address, enableGC)`. Returns the slot index (>= 0) or a negative error.
// Images whose GC flags the C++ loader would reject are still registered (so that stack traces
// keep working) but carry a non-zero `SLOT_OFF_GCFLAGS_STATUS`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderRegisterImage(hdr: UInt64): Int64 {
    return loaderRegisterImagePrepared(hdr, IMAGE_FORMAT_UNKNOWN, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64)
}

// Hold the registry lock through the callback so dlclose cannot invalidate
// the table or its slots during a mark or remap. The visitor must not reenter
// the loader. This includes images registered before the heap was bound.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func loaderVisitStaticRoots(visitor: UInt64, heap: UInt64, mark: UInt64): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64 || visitor == 0u64) { return 0u64 }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    var i = 0
    while (i < LOADER_MAX_IMAGES) {
        let slot = loaderSlotAddr(reg, i)
        let roots = rawReadU64(slot + SLOT_OFF_ROOTS)
        let count = rawReadU64(slot + SLOT_OFF_ROOT_COUNT)
        if (roots != 0u64 && count != 0u64) {
            let _ = asmCallFn3(visitor, roots, count, heap | mark)
        }
        i += 1
    }
    futexMutexUnlock(lock)
    return 0u64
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
    // Drop any duplicate barrier registrations before the slots are unmapped.
    let _ = loaderCallHook3(LOADER_HOOK_UNREGISTER_ROOTS, rawReadU64(slot + SLOT_OFF_ROOTS),
        rawReadU64(slot + SLOT_OFF_ROOT_COUNT), 0u64)
    atomicStoreReleaseU64(RawAddr.make(slot + SLOT_OFF_HEADER).toU64Ptr(), 0u64)
    publishPcList(reg)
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

// Updates `SLOT_OFF_FLAGS` keyed by `hdr` under `registryLock(reg)` so
// concurrent unregister+register cannot tag a different image's slot.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderSlotUpdateFlags(hdr: UInt64, setMask: UInt64, clearMask: UInt64): Bool {
    let reg = loaderRegistryPeek()
    if (reg == 0u64 || hdr == 0u64) {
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
    let cur = rawReadU64(slot + SLOT_OFF_FLAGS)
    rawWriteU64(slot + SLOT_OFF_FLAGS, (cur & !clearMask) | setMask)
    futexMutexUnlock(lock)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderSlotGetFlags(hdr: UInt64): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64 || hdr == 0u64) {
        return 0u64
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    let idx = findSlotLocked(reg, hdr)
    let flags = if (idx >= 0) { rawReadU64(loaderSlotAddr(reg, idx) + SLOT_OFF_FLAGS) } else { 0u64 }
    futexMutexUnlock(lock)
    return flags
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func loaderSlotField(slot: UInt64, off: UInt64): UInt64 {
    return rawReadU64(slot + off)
}

// Returns the range record, valid only under the registry lock or a pinned
// snapshot. Binary search for last start <= pc, then check pc < end.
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
        return e
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func pcWord(addr: UInt64): CPointer<UInt64> { return RawAddr.make(addr).toU64Ptr() }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pcList(reg: UInt64, index: UInt64): UInt64 {
    let start = loaderSlotAddr(reg, LOADER_MAX_IMAGES)
    return start + index * (64u64 + UInt64(LOADER_MAX_IMAGES) * 8u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pcCache(reg: UInt64): UInt64 {
    // Cache storage follows both snapshots.
    return pcList(reg, 2u64)
}

// Publish before draining the previous list. New readers can always make
// progress, including while an unload is waiting to unmap its ranges.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func publishPcList(reg: UInt64): Unit {
    let version = pcWord(reg + REG_PC_EPOCH)
    let old = atomicLoadAcquireU64(version)
    let list = pcList(reg, (old + 1u64) & 1u64)
    var n = 0u64
    var i = 0i64
    while (i < LOADER_MAX_IMAGES) {
        let slot = loaderSlotAddr(reg, i)
        if (rawReadU64(slot + SLOT_OFF_HEADER) != 0u64 && rawReadU64(slot + SLOT_OFF_RANGE_COUNT) != 0u64) {
            rawWriteU64(list + 16u64 + n * 8u64, slot)
            n += 1u64
        }
        i += 1
    }
    rawWriteU64(list + 8u64, n)
    atomicStoreReleaseU64(version, old + 1u64)
    atomicFenceSeqCst()
    let readers = pcWord(pcList(reg, old & 1u64))
    while (atomicLoadAcquireU64(readers) != 0u64) { cpuPause() }
}

// Each line holds {sequence, epoch, pc, start, desc, imageHeader}. A racing fill can
// be skipped. Even negative results are useful for native stack frames.
// No cache hit ever dereferences a potentially retired range mapping.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cachePc(line: UInt64, epoch: UInt64, pc: UInt64, start: UInt64, desc: UInt64, hdr: UInt64): Unit {
    let seq = atomicLoadAcquireU64(pcWord(line))
    if ((seq & 1u64) != 0u64 || atomicCasValU64(pcWord(line), seq, seq + 1u64) != seq) { return }
    atomicStoreReleaseU64(pcWord(line + 8u64), epoch)
    atomicStoreReleaseU64(pcWord(line + 16u64), pc)
    atomicStoreReleaseU64(pcWord(line + 24u64), start)
    atomicStoreReleaseU64(pcWord(line + 32u64), desc)
    atomicStoreReleaseU64(pcWord(line + 40u64), hdr)
    atomicStoreReleaseU64(pcWord(line), seq + 2u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func findPcSlow(reg: UInt64, line: UInt64, pc: UInt64): (UInt64, UInt64, UInt64) {
    let version = pcWord(reg + REG_PC_EPOCH)
    while (true) {
        let epoch = atomicLoadAcquireU64(version)
        let list = pcList(reg, epoch & 1u64)
        let readers = pcWord(list)
        let _ = atomicFetchAddU64(readers, 1u64)
        // Paired store/load fences prevent both sides missing the other's
        // publication. Validate the full epoch before touching the list.
        atomicFenceSeqCst()
        if (atomicLoadAcquireU64(version) != epoch) {
            let _ = atomicFetchSubU64(readers, 1u64)
            continue
        }
        let n = rawReadU64(list + 8u64)
        var i = 0u64
        var start = 0u64
        var desc = 0u64
        var hdr = 0u64
        while (i < n) {
            let slot = rawReadU64(list + 16u64 + i * 8u64)
            let e = lookupInSlot(slot, pc)
            if (e != 0u64) {
                start = rawReadU64(e)
                desc = rawReadU64(e + 16u64)
                hdr = atomicLoadAcquireU64(pcWord(slot + SLOT_OFF_HEADER))
                break
            }
            i += 1u64
        }
        let _ = atomicFetchSubU64(readers, 1u64)
        cachePc(line, epoch, pc, start, desc, hdr)
        return (start, desc, hdr)
    }
    return (0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderFindFunc(pc: UInt64): (UInt64, UInt64) {
    let reg = loaderRegistryPeek()
    if (reg == 0u64 || pc == 0u64) { return (0u64, 0u64) }
    let index = (pc ^ (pc >> 7u64) ^ (pc >> 14u64)) & (PC_CACHE_SIZE - 1u64)
    let line = pcCache(reg) + index * PC_CACHE_STRIDE
    let seq = atomicLoadAcquireU64(pcWord(line))
    if ((seq & 1u64) == 0u64 && atomicLoadAcquireU64(pcWord(line + 16u64)) == pc &&
        atomicLoadAcquireU64(pcWord(line + 8u64)) == atomicLoadAcquireU64(pcWord(reg + REG_PC_EPOCH))) {
        let start = atomicLoadAcquireU64(pcWord(line + 24u64))
        let desc = atomicLoadAcquireU64(pcWord(line + 32u64))
        if (atomicLoadAcquireU64(pcWord(line)) == seq) { return (start, desc) }
    }
    let found = findPcSlow(reg, line, pc)
    return (found[0], found[1])
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderFindFuncDesc(pc: UInt64): UInt64 { return loaderFindFunc(pc)[1] }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderFindFuncStart(pc: UInt64): UInt64 { return loaderFindFunc(pc)[0] }

// Header of the live image whose metadata/function ranges cover `pc` (0 if none).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderImageForPC(pc: UInt64): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64 || pc == 0u64) {
        return 0u64
    }
    let index = (pc ^ (pc >> 7u64) ^ (pc >> 14u64)) & (PC_CACHE_SIZE - 1u64)
    let line = pcCache(reg) + index * PC_CACHE_STRIDE
    let seq = atomicLoadAcquireU64(pcWord(line))
    if ((seq & 1u64) == 0u64 && atomicLoadAcquireU64(pcWord(line + 16u64)) == pc &&
        atomicLoadAcquireU64(pcWord(line + 8u64)) == atomicLoadAcquireU64(pcWord(reg + REG_PC_EPOCH))) {
        let hdr = atomicLoadAcquireU64(pcWord(line + 40u64))
        if (atomicLoadAcquireU64(pcWord(line)) == seq) { return hdr }
    }
    return findPcSlow(reg, line, pc)[2]
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderVisitStaticRootsAddr(): UInt64 {
    let visit: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = loaderVisitStaticRoots
    return UInt64(CPointer<Unit>(visit).toUIntNative())
}
