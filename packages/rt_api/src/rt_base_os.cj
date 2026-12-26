// Layer 4 (`rt_api`) — Pure-Cangjie Core Base, Common & OS Substrate
//
// Cuts over `Base/` (`SysCall.cpp`, `TimeUtils.cpp`, `MemUtils.cpp`, `CString.cpp`
// env/string parsers & search, `Log.cpp`/`LogFile.cpp`/`LogManager.cpp` state &
// formatters, `SingleWriterSynchronizer.cpp`), `Common/` (`RunType.cpp`,
// `NativeAllocator.cpp` page mapping), and `os/` (`Processor.cpp`,
// `os/Linux/Path.cpp`, `os/Linux/LoadAverage.cpp`) to live pure-Cangjie code.
//
// Zero libc malloc, zero managed heap allocations, 100% `--freestanding`-clean.
// Every exported function is `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`.

package rt_api

import rt_asm.{RT_ROOT_SLOT_CORE_API, asmRtRootSlot}
import rt_sys.{
    KernelTimespec,
    SYS_EINTR,
    SYS_CLOCK_MONOTONIC,
    sysGetPid,
    sysGetTid,
    sysFutexRaw,
    sysClockGettime,
    sysNanosleep,
    sysSchedYield,
    sysSchedGetAffinity,
    sysSysinfo,
    sysWrite,
    vmemCommitAnon,
    vmemRelease
}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    atomicLoadU32,
    atomicLoadAcquireU32,
    atomicStoreU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicCasBoolU32,
    atomicLoadU64,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasBoolU64,
    atomicFenceSeqCst,
    cpuPause,
    rawReadU8,
    rawWriteU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemSet,
    rawMemZero,
    rawMemCopy,
    MEMORY_ORDER_RELAXED
}

// =============================================================================
// 1. Lazily-Mapped 64 KiB Off-Heap Control Slab (Root Slot `RT_ROOT_SLOT_CORE_API`)
// =============================================================================
// Independent of the standalone Stage-B PoC `g_ctrlSlabAddr` used by `rtApiInit` /
// `rtApiShutdown`, so live `libcangjie-runtime.so` calls and `rt_api_e2e_test` never collide.

const LIVE_SLAB_BYTES: UInt64 = 65536u64

// Control fields inside the 64 KiB off-heap slab (cache-line separated):
const LOFF_INITED: UInt64 = 0u64                 // UInt32 (0/1)
const LOFF_FINISHED: UInt64 = 4u64               // UInt32 (0/1)
const LOFF_SCHED_READY: UInt64 = 8u64            // UInt32 (0/1 futex wait word)
const LOFF_PROC_STATE: UInt64 = 12u64            // UInt32 (0=uninit, 1=initing, 2=ready)
const LOFF_PROC_COUNT: UInt64 = 16u64            // UInt32 (>=1)
const LOFF_LOG_MIN_LEVEL: UInt64 = 20u64         // UInt32 (default RTLOG_ERROR=5)
const LOFF_LOG_FILE_LEVEL: UInt64 = 24u64        // UInt32 (default RTLOG_ERROR=5)
const LOFF_LOG_LEVEL_INITED: UInt64 = 28u64      // UInt32 (0/1)
const LOFF_SYSMEM_BYTES: UInt64 = 32u64          // UInt64 (default 1 GiB)
const LOFF_GC_THRESHOLD_BYTES: UInt64 = 40u64    // UInt64

// Command-line args state (offset 64)
const LOFF_CMD_LOCK: UInt64 = 64u64              // FutexMutex (4B)
const LOFF_CMD_ARGC: UInt64 = 68u64              // Int32
const LOFF_CMD_ARGV_PTR: UInt64 = 72u64          // UInt64 (const char**)
const LOFF_CMD_SLAB_ADDR: UInt64 = 80u64         // UInt64
const LOFF_CMD_SLAB_BYTES: UInt64 = 88u64        // UInt64

// Task handle pool state (offset 128)
const LOFF_TASK_LOCK: UInt64 = 128u64            // FutexMutex (4B)
const LOFF_TASK_ACTIVE: UInt64 = 136u64          // UInt64
const LOFF_TASK_POOL_ADDR: UInt64 = 144u64       // UInt64 (array of ApiTaskSlot)
const LOFF_TASK_POOL_CAP: UInt64 = 152u64        // UInt64
const LOFF_TASK_FREE_HEAD: UInt64 = 160u64       // UInt64 (0 = empty)

// Lock-free 128-slot x 128B syscall scratch bitmasks (offset 192)
const LOFF_SCRATCH_MASK0: UInt64 = 192u64        // UInt64 (slots 0..63)
const LOFF_SCRATCH_MASK1: UInt64 = 200u64        // UInt64 (slots 64..127)

// Per-LogType state tables (max 32 types; offset 256..1023):
public const RT_API_MAX_LOG_TYPES: Int32 = 32i32
public const RT_API_DEFAULT_MAX_LOG_FILE_SIZE: UInt64 = 10u64 * 1024u64 * 1024u64 // 10 MiB (`Log.h`)
const LOFF_LOG_ENABLED_BASE: UInt64 = 256u64     // UInt32[32] (128B)
const LOFF_LOG_MAXSIZE_BASE: UInt64 = 384u64     // UInt64[32] (256B)
const LOFF_LOG_CURPOS_BASE: UInt64 = 640u64      // UInt64[32] (256B)

// 128 scratch slots x 128 bytes = 16 KiB at offset 4096..20479
const LOFF_SCRATCH_SLOTS: UInt64 = 4096u64
const LIVE_SCRATCH_SLOT_BYTES: UInt64 = 128u64

// `RTLogLevel` enum values (`Cangjie.h:175-185`)
public const RTLOG_LEVEL_VERBOSE: Int32 = 0i32
public const RTLOG_LEVEL_DEBUG: Int32 = 1i32
public const RTLOG_LEVEL_INFO: Int32 = 2i32
public const RTLOG_LEVEL_REPORT: Int32 = 3i32
public const RTLOG_LEVEL_WARNING: Int32 = 4i32
public const RTLOG_LEVEL_ERROR: Int32 = 5i32
public const RTLOG_LEVEL_FAIL: Int32 = 6i32
public const RTLOG_LEVEL_FATAL: Int32 = 7i32
public const RTLOG_LEVEL_OFF: Int32 = 8i32

// `LogType::CJTHREAD` index (`Base/LogFile.h:49`)
public const LOG_TYPE_CJTHREAD_IDX: Int32 = 14i32

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveBytePtr(addr: UInt64): CPointer<UInt8> {
    unsafe { return CPointer<UInt8>() + Int64(addr) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveU32Ptr(addr: UInt64): CPointer<UInt32> {
    return CPointer<UInt32>(liveBytePtr(addr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveU64Ptr(addr: UInt64): CPointer<UInt64> {
    return CPointer<UInt64>(liveBytePtr(addr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveF64Ptr(addr: UInt64): CPointer<Float64> {
    return CPointer<Float64>(liveBytePtr(addr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveTsPtr(addr: UInt64): CPointer<KernelTimespec> {
    return CPointer<KernelTimespec>(liveBytePtr(addr))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func liveMutexPtr(addr: UInt64): CPointer<FutexMutex> {
    return CPointer<FutexMutex>(liveBytePtr(addr))
}

// Lock-free singleton initialization of the 64 KiB off-heap live core API control slab.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func apiLiveSlab(): UInt64 {
    let slot = asmRtRootSlot(RT_ROOT_SLOT_CORE_API)
    let cur = atomicLoadAcquireU64(slot)
    if (cur != 0u64) {
        return cur
    }
    let fresh = vmemCommitAnon(LIVE_SLAB_BYTES)
    if (fresh == 0u64) {
        return 0u64
    }
    rawMemZero(fresh, LIVE_SLAB_BYTES)
    // Initialize defaults before publishing via release CAS.
    rawWriteU32(fresh + LOFF_LOG_MIN_LEVEL, UInt32(RTLOG_LEVEL_ERROR))
    rawWriteU32(fresh + LOFF_LOG_FILE_LEVEL, UInt32(RTLOG_LEVEL_ERROR))
    rawWriteU64(fresh + LOFF_SYSMEM_BYTES, 1024u64 * 1024u64 * 1024u64)
    futexMutexInit(liveMutexPtr(fresh + LOFF_CMD_LOCK))
    futexMutexInit(liveMutexPtr(fresh + LOFF_TASK_LOCK))
    var i: Int32 = 0i32
    while (i < RT_API_MAX_LOG_TYPES) {
        rawWriteU64(fresh + LOFF_LOG_MAXSIZE_BASE + UInt64(i) * 8u64, RT_API_DEFAULT_MAX_LOG_FILE_SIZE)
        i = i + 1i32
    }
    if (atomicCasBoolU64(slot, 0u64, fresh)) {
        return fresh
    }
    let winner = atomicLoadAcquireU64(slot)
    let _ = vmemRelease(fresh, LIVE_SLAB_BYTES)
    return winner
}

// Acquires one of 128 lock-free 128-byte scratch slots (returns 0 on failure).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func apiScratchAcquire(slab: UInt64): UInt64 {
    if (slab == 0u64) {
        return 0u64
    }
    let m0Ptr = liveU64Ptr(slab + LOFF_SCRATCH_MASK0)
    let m1Ptr = liveU64Ptr(slab + LOFF_SCRATCH_MASK1)
    var spin: UInt32 = 0u32
    while (spin < 1024u32) {
        let m0 = atomicLoadU64(m0Ptr, MEMORY_ORDER_RELAXED)
        if (m0 != 0xFFFF_FFFF_FFFF_FFFFu64) {
            var bit: UInt64 = 0u64
            while (bit < 64u64) {
                let bmask = 1u64 << bit
                if ((m0 & bmask) == 0u64) {
                    if (atomicCasBoolU64(m0Ptr, m0, m0 | bmask)) {
                        return slab + LOFF_SCRATCH_SLOTS + bit * LIVE_SCRATCH_SLOT_BYTES
                    }
                    break
                }
                bit = bit + 1u64
            }
        }
        let m1 = atomicLoadU64(m1Ptr, MEMORY_ORDER_RELAXED)
        if (m1 != 0xFFFF_FFFF_FFFF_FFFFu64) {
            var bit: UInt64 = 0u64
            while (bit < 64u64) {
                let bmask = 1u64 << bit
                if ((m1 & bmask) == 0u64) {
                    if (atomicCasBoolU64(m1Ptr, m1, m1 | bmask)) {
                        return slab + LOFF_SCRATCH_SLOTS + (64u64 + bit) * LIVE_SCRATCH_SLOT_BYTES
                    }
                    break
                }
                bit = bit + 1u64
            }
        }
        cpuPause()
        spin = spin + 1u32
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func apiScratchRelease(slab: UInt64, slotAddr: UInt64): Unit {
    if (slab == 0u64 || slotAddr < slab + LOFF_SCRATCH_SLOTS) {
        return
    }
    let idx = (slotAddr - (slab + LOFF_SCRATCH_SLOTS)) >> 7u64
    if (idx < 64u64) {
        let m0Ptr = liveU64Ptr(slab + LOFF_SCRATCH_MASK0)
        let bmask = !(1u64 << idx)
        while (true) {
            let cur = atomicLoadU64(m0Ptr, MEMORY_ORDER_RELAXED)
            if (atomicCasBoolU64(m0Ptr, cur, cur & bmask)) {
                return
            }
        }
    } else if (idx < 128u64) {
        let m1Ptr = liveU64Ptr(slab + LOFF_SCRATCH_MASK1)
        let bmask = !(1u64 << (idx - 64u64))
        while (true) {
            let cur = atomicLoadU64(m1Ptr, MEMORY_ORDER_RELAXED)
            if (atomicCasBoolU64(m1Ptr, cur, cur & bmask)) {
                return
            }
        }
    }
}

// =============================================================================
// 2. Base/SysCall.cpp + Base/TimeUtils.cpp + Base/MemUtils.cpp
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiOsGetPid(): Int32 {
    return sysGetPid()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiOsGetTid(): Int32 {
    return sysGetTid()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiOsFutex(uaddr: UInt64, op: Int32, val: Int32): Int32 {
    return sysFutexRaw(uaddr, op, val)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTimeMonoNanos(): UInt64 {
    let slab = apiLiveSlab()
    let scratch = apiScratchAcquire(slab)
    if (scratch == 0u64) {
        return 0u64
    }
    rawWriteU64(scratch, 0u64)
    rawWriteU64(scratch + 8u64, 0u64)
    let res = sysClockGettime(SYS_CLOCK_MONOTONIC, liveTsPtr(scratch))
    var ns: UInt64 = 0u64
    if (res.isOk()) {
        let sec = rawReadU64(scratch)
        let nsec = rawReadU64(scratch + 8u64)
        ns = sec * 1000000000u64 + nsec
    }
    apiScratchRelease(slab, scratch)
    return ns
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTimeMonoMicros(): UInt64 {
    return rtApiTimeMonoNanos() / 1000u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTimeMonoMillis(): UInt64 {
    return rtApiTimeMonoNanos() / 1000000u64
}

// Sleeps for `ns` nanoseconds via raw `SYS_nanosleep`, retrying on `EINTR`.
// Returns 0u64 so C `void` callers (`TimeUtil::SleepForNano`) match SysV/AAPCS64 ABI directly.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTimeSleepNano(ns: UInt64): UInt64 {
    if (ns == 0u64) {
        sysSchedYield()
        return 0u64
    }
    let slab = apiLiveSlab()
    let scratch = apiScratchAcquire(slab)
    if (scratch == 0u64) {
        sysSchedYield()
        return 0u64
    }
    rawWriteU64(scratch, ns / 1000000000u64)
    rawWriteU64(scratch + 8u64, ns % 1000000000u64)
    rawWriteU64(scratch + 16u64, 0u64)
    rawWriteU64(scratch + 24u64, 0u64)
    let reqPtr = liveTsPtr(scratch)
    let remPtr = liveTsPtr(scratch + 16u64)
    while (true) {
        let res = sysNanosleep(reqPtr, remPtr)
        if (res.isOk() || res.errno() != SYS_EINTR) {
            break
        }
        rawWriteU64(scratch, rawReadU64(scratch + 16u64))
        rawWriteU64(scratch + 8u64, rawReadU64(scratch + 24u64))
    }
    apiScratchRelease(slab, scratch)
    return 0u64
}

// Bounds-checked memory set & copy replacing `Base/MemUtils.cpp` (`MemorySet` / `MemoryCopy`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiMemSet(dest: UInt64, destMax: UInt64, c: Int32, count: UInt64): Bool {
    if (count == 0u64) {
        return true
    }
    if (dest == 0u64 || count > destMax) {
        return false
    }
    rawMemSet(dest, UInt8(c & 0xFFi32), count)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiMemCopy(dest: UInt64, destMax: UInt64, src: UInt64, count: UInt64): Bool {
    if (count == 0u64) {
        return true
    }
    if (dest == 0u64 || src == 0u64 || count > destMax) {
        return false
    }
    rawMemCopy(dest, src, count)
    return true
}

// =============================================================================
// 3. Common/NativeAllocator.cpp (MapPages/UnmapPages) + Common/RunType.cpp
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiMapPages(bytes: UInt64): UInt64 {
    if (bytes == 0u64) {
        return 0u64
    }
    return vmemCommitAnon(bytes)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiUnmapPages(addr: UInt64, bytes: UInt64): Bool {
    return vmemRelease(addr, bytes)
}

// Pure-Cangjie `RunType::InitRunTypeMap()` (`Common/RunType.cpp:86-120`).
// Populates `size2IdxPtr[0..maxTypes-1]` mapping `(size >> 3) - 1` to the smallest
// RunType config whose `.size` field (at `typesPtr + idx * typeStride + sizeFieldOff`) >= size.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiInitRunTypeMap(
    typesPtr: UInt64,
    typeStride: UInt64,
    sizeFieldOff: UInt64,
    numTypes: UInt32,
    size2IdxPtr: UInt64,
    maxTypes: UInt32
): Bool {
    if (typesPtr == 0u64 || size2IdxPtr == 0u64 || numTypes == 0u32 || numTypes > maxTypes) {
        return false
    }
    var idx: UInt32 = numTypes
    var nextSize: UInt32 = rawReadU32(typesPtr + UInt64(numTypes - 1u32) * typeStride + sizeFieldOff)
    if (nextSize > (maxTypes << 3u32)) {
        return false
    }
    var i: UInt32 = maxTypes - 1u32
    while (true) {
        let curSize = (i + 1u32) << 3u32
        if (curSize > nextSize) {
            if (idx < numTypes) {
                rawWriteU32(size2IdxPtr + UInt64(i) * 4u64, idx)
            }
        } else {
            if (curSize != nextSize || idx == 0u32) {
                return false
            }
            idx = idx - 1u32
            rawWriteU32(size2IdxPtr + UInt64(i) * 4u64, idx)
            if (idx > 0u32 && idx < numTypes) {
                let prevSize = rawReadU32(typesPtr + UInt64(idx - 1u32) * typeStride + sizeFieldOff)
                if (prevSize >= nextSize) {
                    return false
                }
                nextSize = prevSize
            } else {
                nextSize = 0u32
            }
        }
        if (i == 0u32) {
            break
        }
        i = i - 1u32
    }
    return true
}

// =============================================================================
// 4. os/Processor.cpp + os/Linux/LoadAverage.cpp + os/Linux/Path.cpp
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func popcountU64(v: UInt64): UInt32 {
    var x = v
    var c: UInt32 = 0u32
    while (x != 0u64) {
        x = x & (x - 1u64)
        c = c + 1u32
    }
    return c
}

// Direct Linux `SYS_sched_getaffinity(0, 128, mask)` + bit popcount (replaces `os/Processor.cpp`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiOsInitProcessorCount(): UInt32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 1u32
    }
    let statePtr = liveU32Ptr(slab + LOFF_PROC_STATE)
    if (atomicLoadAcquireU32(statePtr) == 2u32) {
        return atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_PROC_COUNT))
    }
    let prev = atomicCasValU32(statePtr, 0u32, 1u32)
    if (prev == 0u32) {
        var count: UInt32 = 1u32
        let scratch = apiScratchAcquire(slab)
        if (scratch != 0u64) {
            rawMemZero(scratch, 128u64)
            let res = sysSchedGetAffinity(0i32, 128u64, liveBytePtr(scratch))
            if (res.isOk()) {
                var total: UInt32 = 0u32
                var w: UInt64 = 0u64
                while (w < 16u64) {
                    total = total + popcountU64(rawReadU64(scratch + w * 8u64))
                    w = w + 1u64
                }
                if (total > 0u32) {
                    count = total
                }
            }
            apiScratchRelease(slab, scratch)
        }
        atomicStoreReleaseU32(liveU32Ptr(slab + LOFF_PROC_COUNT), count)
        atomicStoreReleaseU32(statePtr, 2u32)
        return count
    }
    while (atomicLoadAcquireU32(statePtr) != 2u32) {
        cpuPause()
    }
    return atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_PROC_COUNT))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiOsInitialProcessorCount(): UInt32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 1u32
    }
    if (atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_PROC_STATE)) != 2u32) {
        return rtApiOsInitProcessorCount()
    }
    return atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_PROC_COUNT))
}

// Direct Linux `SYS_sysinfo` total RAM calculation (`totalram@32 * mem_unit@104`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiOsGetTotalRamBytes(): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 1024u64 * 1024u64 * 1024u64
    }
    let scratch = apiScratchAcquire(slab)
    if (scratch == 0u64) {
        return rawReadU64(slab + LOFF_SYSMEM_BYTES)
    }
    rawMemZero(scratch, 128u64)
    let res = sysSysinfo(liveBytePtr(scratch))
    var bytes = rawReadU64(slab + LOFF_SYSMEM_BYTES)
    if (res.isOk()) {
        let totalRam = rawReadU64(scratch + 32u64)
        let memUnit = UInt64(rawReadU32(scratch + 104u64))
        let unit = if (memUnit == 0u64) { 1u64 } else { memUnit }
        let computed = totalRam * unit
        if (computed > 0u64) {
            bytes = computed
            atomicStoreReleaseU64(liveU64Ptr(slab + LOFF_SYSMEM_BYTES), bytes)
        }
    }
    apiScratchRelease(slab, scratch)
    return bytes
}

// Direct Linux `SYS_sysinfo` load average (replaces `os/Linux/LoadAverage.cpp`).
// Kernel `struct sysinfo::loads[3]` at offset +8 stores fixed-point 16.16 values.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiOsGetLoadAverage(outPtr: UInt64, nelem: Int32): Int32 {
    if (outPtr == 0u64 || nelem <= 0i32) {
        return 0i32
    }
    let n = if (nelem > 3i32) { 3i32 } else { nelem }
    let slab = apiLiveSlab()
    let scratch = apiScratchAcquire(slab)
    if (scratch == 0u64) {
        return -1i32
    }
    rawMemZero(scratch, 128u64)
    let res = sysSysinfo(liveBytePtr(scratch))
    if (res.isErr()) {
        apiScratchRelease(slab, scratch)
        return -1i32
    }
    let invShift: Float64 = 0.0000152587890625 // 1.0 / 65536.0 (SI_LOAD_SHIFT=16)
    var i: Int32 = 0i32
    while (i < n) {
        let rawLoad = rawReadU64(scratch + 8u64 + UInt64(i) * 8u64)
        unsafe { liveF64Ptr(outPtr + UInt64(i) * 8u64).write(Float64(rawLoad) * invShift) }
        i = i + 1i32
    }
    apiScratchRelease(slab, scratch)
    return n
}

// POSIX `basename(3)` semantics in pure Cangjie (replaces `os/Linux/Path.cpp:GetBaseName`).
// Writes null-terminated basename into `outBuf` (`outCap` bytes) and returns its length, or -1 on error.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiOsPathBaseName(pathPtr: UInt64, outBuf: UInt64, outCap: UInt64): Int64 {
    if (outBuf == 0u64 || outCap < 2u64) {
        return -1
    }
    if (pathPtr == 0u64 || rawReadU8(pathPtr) == 0u8) {
        rawWriteU8(outBuf, 46u8) // '.'
        rawWriteU8(outBuf + 1u64, 0u8)
        return 1
    }
    let len = rtApiCStrLen(pathPtr)
    if (len == 0u64) {
        rawWriteU8(outBuf, 46u8)
        rawWriteU8(outBuf + 1u64, 0u8)
        return 1
    }
    // Strip trailing '/'
    var end = len
    while (end > 0u64 && rawReadU8(pathPtr + end - 1u64) == 47u8) {
        end = end - 1u64
    }
    if (end == 0u64) {
        rawWriteU8(outBuf, 47u8) // '/'
        rawWriteU8(outBuf + 1u64, 0u8)
        return 1
    }
    var start = end
    while (start > 0u64 && rawReadU8(pathPtr + start - 1u64) != 47u8) {
        start = start - 1u64
    }
    let copyLen = end - start
    if (copyLen + 1u64 > outCap) {
        return -1
    }
    rawMemCopy(outBuf, pathPtr + start, copyLen)
    rawWriteU8(outBuf + copyLen, 0u8)
    return Int64(copyLen)
}

// =============================================================================
// 5. Base/CString.cpp Pure-Cangjie String Search & Env Config Parsers
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCStrLen(cstr: UInt64): UInt64 {
    if (cstr == 0u64) {
        return 0u64
    }
    var n: UInt64 = 0u64
    while (rawReadU8(cstr + n) != 0u8) {
        n = n + 1u64
    }
    return n
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCStrFindChar(cstr: UInt64, len: UInt64, ch: UInt8, begin: UInt64): Int64 {
    if (cstr == 0u64 || begin >= len) {
        return -1
    }
    var i = begin
    while (i < len) {
        if (rawReadU8(cstr + i) == ch) {
            return Int64(i)
        }
        i = i + 1u64
    }
    return -1
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCStrFindSubstr(hay: UInt64, hayLen: UInt64, needle: UInt64, begin: UInt64): Int64 {
    if (hay == 0u64 || needle == 0u64 || begin >= hayLen) {
        return -1
    }
    let nLen = rtApiCStrLen(needle)
    if (nLen == 0u64) {
        return Int64(begin)
    }
    if (nLen > hayLen || begin > hayLen - nLen) {
        return -1
    }
    let limit = hayLen - nLen
    let first = rawReadU8(needle)
    var i = begin
    while (i <= limit) {
        if (rawReadU8(hay + i) == first) {
            var j: UInt64 = 1u64
            while (j < nLen && rawReadU8(hay + i + j) == rawReadU8(needle + j)) {
                j = j + 1u64
            }
            if (j == nLen) {
                return Int64(i)
            }
        }
        i = i + 1u64
    }
    return -1
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCStrRFindSubstr(hay: UInt64, hayLen: UInt64, needle: UInt64): Int64 {
    if (hay == 0u64 || needle == 0u64 || hayLen == 0u64) {
        return -1
    }
    let nLen = rtApiCStrLen(needle)
    if (nLen == 0u64) {
        return 0
    }
    if (nLen > hayLen) {
        return -1
    }
    var idx: Int64 = -1
    var ret = rtApiCStrFindSubstr(hay, hayLen, needle, 0u64)
    while (ret != -1) {
        idx = ret
        let nextBegin = UInt64(ret) + nLen
        if (nextBegin >= hayLen) {
            break
        }
        ret = rtApiCStrFindSubstr(hay, hayLen, needle, nextBegin)
    }
    return idx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCStrRemoveSpaces(src: UInt64, srcLen: UInt64, dst: UInt64): UInt64 {
    if (dst == 0u64) {
        return 0u64
    }
    if (src == 0u64 || srcLen == 0u64) {
        rawWriteU8(dst, 0u8)
        return 0u64
    }
    var outIdx: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (i < srcLen) {
        let b = rawReadU8(src + i)
        if (b != 32u8) { // ' '
            rawWriteU8(dst + outIdx, b)
            outIdx = outIdx + 1u64
        }
        i = i + 1u64
    }
    rawWriteU8(dst + outIdx, 0u8)
    return outIdx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func asciiLower(b: UInt8): UInt8 {
    if (b >= 65u8 && b <= 90u8) {
        return b + 32u8
    }
    return b
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiIsPosNumber(cstr: UInt64, len: UInt64): Bool {
    if (cstr == 0u64 || len == 0u64) {
        return false
    }
    if (len == 1u64) {
        let c0 = rawReadU8(cstr)
        if (c0 == 43u8 || c0 == 48u8) { // '+' or '0'
            return false
        }
    }
    var i: UInt64 = 0u64
    if (rawReadU8(cstr) == 43u8) { // '+'
        i = 1u64
    }
    if (i >= len) {
        return false
    }
    while (i < len) {
        let ch = rawReadU8(cstr + i)
        if (ch < 48u8 || ch > 57u8) {
            return false
        }
        i = i + 1u64
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiIsNumber(cstr: UInt64, len: UInt64): Bool {
    if (cstr == 0u64 || len == 0u64) {
        return false
    }
    var i: UInt64 = 0u64
    if (rawReadU8(cstr) == 45u8) { // '-'
        i = 1u64
    }
    if (i >= len) {
        return false
    }
    while (i < len) {
        let ch = rawReadU8(cstr + i)
        if (ch < 48u8 || ch > 57u8) {
            return false
        }
        i = i + 1u64
    }
    return true
}

// Parses decimal unsigned integer from `[ptr, ptr + len)` (optional leading '+').
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func parseUnsignedDec(ptr: UInt64, len: UInt64): UInt64 {
    var i: UInt64 = 0u64
    if (i < len && rawReadU8(ptr + i) == 43u8) {
        i = i + 1u64
    }
    var acc: UInt64 = 0u64
    while (i < len) {
        let ch = rawReadU8(ptr + i)
        if (ch < 48u8 || ch > 57u8) {
            break
        }
        acc = acc * 10u64 + UInt64(ch - 48u8)
        i = i + 1u64
    }
    return acc
}

// Matches `CString::ParseFlagFromEnv`: true iff `"1"` or `"true"` or `"TRUE"`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiParseFlagFromEnv(cstr: UInt64): Bool {
    if (cstr == 0u64) {
        return false
    }
    let len = rtApiCStrLen(cstr)
    if (len == 1u64) {
        return rawReadU8(cstr) == 49u8 // '1'
    }
    if (len == 4u64) {
        let b0 = rawReadU8(cstr)
        let b1 = rawReadU8(cstr + 1u64)
        let b2 = rawReadU8(cstr + 2u64)
        let b3 = rawReadU8(cstr + 3u64)
        if (b0 == 116u8 && b1 == 114u8 && b2 == 117u8 && b3 == 101u8) { // "true"
            return true
        }
        if (b0 == 84u8 && b1 == 82u8 && b2 == 85u8 && b3 == 69u8) { // "TRUE"
            return true
        }
    }
    return false
}

// Strips ASCII spaces into scratch slot (`max 127B`) and checks/parses signed int32.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiParseNumFromEnv(cstr: UInt64): Int32 {
    if (cstr == 0u64) {
        return 0i32
    }
    let rawLen = rtApiCStrLen(cstr)
    if (rawLen == 0u64 || rawLen >= 120u64) {
        return 0i32
    }
    let slab = apiLiveSlab()
    let buf = apiScratchAcquire(slab)
    if (buf == 0u64) {
        return 0i32
    }
    let len = rtApiCStrRemoveSpaces(cstr, rawLen, buf)
    var res: Int32 = 0i32
    if (rtApiIsNumber(buf, len)) {
        var neg = false
        var i: UInt64 = 0u64
        if (rawReadU8(buf) == 45u8) {
            neg = true
            i = 1u64
        }
        var acc: Int64 = 0
        while (i < len) {
            acc = acc * 10 + Int64(rawReadU8(buf + i) - 48u8)
            i = i + 1u64
        }
        res = if (neg) { Int32(-acc) } else { Int32(acc) }
    }
    apiScratchRelease(slab, buf)
    return res
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiParsePosNumFromEnv(cstr: UInt64): UInt64 {
    if (cstr == 0u64) {
        return 0u64
    }
    let rawLen = rtApiCStrLen(cstr)
    if (rawLen == 0u64 || rawLen >= 120u64) {
        return 0u64
    }
    let slab = apiLiveSlab()
    let buf = apiScratchAcquire(slab)
    if (buf == 0u64) {
        return 0u64
    }
    let len = rtApiCStrRemoveSpaces(cstr, rawLen, buf)
    var res: UInt64 = 0u64
    if (rtApiIsPosNumber(buf, len)) {
        res = parseUnsignedDec(buf, len)
    }
    apiScratchRelease(slab, buf)
    return res
}

// Matches `CString::ParseSizeFromEnv` (`Base/CString.cpp:402-432`): returns size in KB!
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiParseSizeFromEnv(cstr: UInt64): UInt64 {
    if (cstr == 0u64) {
        return 0u64
    }
    let rawLen = rtApiCStrLen(cstr)
    if (rawLen <= 2u64 || rawLen >= 120u64) {
        return 0u64
    }
    let slab = apiLiveSlab()
    let buf = apiScratchAcquire(slab)
    if (buf == 0u64) {
        return 0u64
    }
    let len = rtApiCStrRemoveSpaces(cstr, rawLen, buf)
    var res: UInt64 = 0u64
    if (len > 2u64) {
        let numLen = len - 2u64
        if (rtApiIsPosNumber(buf, numLen)) {
            let val = parseUnsignedDec(buf, numLen)
            let u0 = asciiLower(rawReadU8(buf + numLen))
            let u1 = asciiLower(rawReadU8(buf + numLen + 1u64))
            if (u0 == 107u8 && u1 == 98u8) { // "kb"
                res = val
            } else if (u0 == 109u8 && u1 == 98u8) { // "mb"
                res = val * 1024u64
            } else if (u0 == 103u8 && u1 == 98u8) { // "gb"
                res = val * 1024u64 * 1024u64
            }
        }
    }
    apiScratchRelease(slab, buf)
    return res
}

// Matches `CString::ParseTimeFromEnv` (`Base/CString.cpp:434-471`): returns time in ns!
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiParseTimeFromEnv(cstr: UInt64): UInt64 {
    if (cstr == 0u64) {
        return 0u64
    }
    let rawLen = rtApiCStrLen(cstr)
    if (rawLen <= 1u64 || rawLen >= 120u64) {
        return 0u64
    }
    let slab = apiLiveSlab()
    let buf = apiScratchAcquire(slab)
    if (buf == 0u64) {
        return 0u64
    }
    let len = rtApiCStrRemoveSpaces(cstr, rawLen, buf)
    var res: UInt64 = 0u64
    if (len > 1u64) {
        let last = rawReadU8(buf + len - 1u64)
        if (last == 115u8 && rtApiIsPosNumber(buf, len - 1u64)) { // exact 's'
            res = parseUnsignedDec(buf, len - 1u64) * 1000000000u64
        } else if (len > 2u64) {
            let numLen = len - 2u64
            if (rtApiIsPosNumber(buf, numLen)) {
                let val = parseUnsignedDec(buf, numLen)
                let u0 = asciiLower(rawReadU8(buf + numLen))
                let u1 = asciiLower(rawReadU8(buf + numLen + 1u64))
                if (u0 == 110u8 && u1 == 115u8) { // "ns"
                    res = val
                } else if (u0 == 117u8 && u1 == 115u8) { // "us"
                    res = val * 1000u64
                } else if (u0 == 109u8 && u1 == 115u8) { // "ms"
                    res = val * 1000000u64
                }
            }
        }
    }
    apiScratchRelease(slab, buf)
    return res
}

// =============================================================================
// 6. Base/Log.cpp + Base/LogFile.cpp + LogManager.cpp Pure-Cangjie State & Helpers
// =============================================================================

// Parses `MRT_LOG_LEVEL` env string (`['v','d','i','w','e','f','s']`).
// Returns:
//   -1 => invalid length (caller logs length error & defaults to RTLOG_ERROR)
//   -2 => invalid char   (caller logs char error & defaults to RTLOG_ERROR)
//   >=0 => valid `RTLogLevel` (empty/null => RTLOG_ERROR=5)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiParseLogLevel(cstr: UInt64): Int32 {
    if (cstr == 0u64) {
        return RTLOG_LEVEL_ERROR
    }
    let rawLen = rtApiCStrLen(cstr)
    if (rawLen == 0u64) {
        return RTLOG_LEVEL_ERROR
    }
    // Count non-space chars and capture the single char without needing a large buffer.
    var nonSpace: UInt64 = 0u64
    var ch: UInt8 = 0u8
    var i: UInt64 = 0u64
    while (i < rawLen) {
        let b = rawReadU8(cstr + i)
        if (b != 32u8) {
            nonSpace = nonSpace + 1u64
            ch = b
        }
        i = i + 1u64
    }
    if (nonSpace != 1u64) {
        return -1i32
    }
    if (ch == 118u8) { return RTLOG_LEVEL_VERBOSE } // 'v'
    if (ch == 100u8) { return RTLOG_LEVEL_DEBUG }   // 'd'
    if (ch == 105u8) { return RTLOG_LEVEL_INFO }    // 'i'
    if (ch == 119u8) { return RTLOG_LEVEL_WARNING } // 'w'
    if (ch == 101u8) { return RTLOG_LEVEL_ERROR }   // 'e'
    if (ch == 102u8) { return RTLOG_LEVEL_FATAL }   // 'f'
    if (ch == 115u8) { return RTLOG_LEVEL_FAIL }    // 's'
    return -2i32
}

// Matches `IsHaveCommandInjection` (`Base/Log.cpp:124-137`): checks `| ; & $ > < \` \ ! \n`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiHasCommandInjection(cstr: UInt64): Bool {
    if (cstr == 0u64) {
        return false
    }
    var i: UInt64 = 0u64
    while (true) {
        let b = rawReadU8(cstr + i)
        if (b == 0u8) {
            return false
        }
        if (b == 124u8 || b == 59u8 || b == 38u8 || b == 36u8 ||
            b == 62u8 || b == 60u8 || b == 96u8 || b == 92u8 ||
            b == 33u8 || b == 10u8) {
            return true
        }
        i = i + 1u64
    }
    return false
}

// Async-signal-safe direct `SYS_write` helper (replaces `Base/Log.cpp:WriteStr` signal path).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiWriteFd(fd: Int32, cstr: UInt64, len: UInt64): Int64 {
    if (fd < 0i32 || cstr == 0u64 || len == 0u64) {
        return 0
    }
    let res = sysWrite(fd, liveBytePtr(cstr), len)
    if (res.isErr()) {
        return -1
    }
    return res.raw
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogGetMinLevel(): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RTLOG_LEVEL_ERROR
    }
    return Int32(atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_LOG_MIN_LEVEL)))
}

// Matches `Logger::SetMinimumLogLevel` (`Base/Log.cpp:229-234`): lowers minimum threshold.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogSetMinLevel(level: Int32): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RTLOG_LEVEL_ERROR
    }
    let ptr = liveU32Ptr(slab + LOFF_LOG_MIN_LEVEL)
    while (true) {
        let cur = Int32(atomicLoadAcquireU32(ptr))
        if (level >= cur) {
            return cur
        }
        if (atomicCasBoolU32(ptr, UInt32(cur), UInt32(level))) {
            return level
        }
    }
    return RTLOG_LEVEL_ERROR
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogCheckMinLevel(level: Int32): Bool {
    return level >= rtApiLogGetMinLevel()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogFileIsEnabled(logType: Int32): Bool {
    if (logType < 0i32 || logType >= RT_API_MAX_LOG_TYPES) {
        return false
    }
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return false
    }
    return atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_LOG_ENABLED_BASE + UInt64(logType) * 4u64)) != 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogFileSetEnabled(logType: Int32, enabled: Bool): UInt64 {
    if (logType < 0i32 || logType >= RT_API_MAX_LOG_TYPES) {
        return 0u64
    }
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    let v: UInt32 = if (enabled) { 1u32 } else { 0u32 }
    atomicStoreReleaseU32(liveU32Ptr(slab + LOFF_LOG_ENABLED_BASE + UInt64(logType) * 4u64), v)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogFileGetMaxSize(logType: Int32): UInt64 {
    if (logType < 0i32 || logType >= RT_API_MAX_LOG_TYPES) {
        return RT_API_DEFAULT_MAX_LOG_FILE_SIZE
    }
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RT_API_DEFAULT_MAX_LOG_FILE_SIZE
    }
    return atomicLoadAcquireU64(liveU64Ptr(slab + LOFF_LOG_MAXSIZE_BASE + UInt64(logType) * 8u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogFileSetMaxSize(logType: Int32, maxSize: UInt64): UInt64 {
    if (logType < 0i32 || logType >= RT_API_MAX_LOG_TYPES) {
        return 0u64
    }
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    atomicStoreReleaseU64(liveU64Ptr(slab + LOFF_LOG_MAXSIZE_BASE + UInt64(logType) * 8u64), maxSize)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogFileGetCurPos(logType: Int32): UInt64 {
    if (logType < 0i32 || logType >= RT_API_MAX_LOG_TYPES) {
        return 0u64
    }
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    return atomicLoadAcquireU64(liveU64Ptr(slab + LOFF_LOG_CURPOS_BASE + UInt64(logType) * 8u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogFileSetCurPos(logType: Int32, curPos: UInt64): UInt64 {
    if (logType < 0i32 || logType >= RT_API_MAX_LOG_TYPES) {
        return 0u64
    }
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    atomicStoreReleaseU64(liveU64Ptr(slab + LOFF_LOG_CURPOS_BASE + UInt64(logType) * 8u64), curPos)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogFileGetLogLevel(): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RTLOG_LEVEL_ERROR
    }
    return Int32(atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_LOG_FILE_LEVEL)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLogFileSetLogLevel(level: Int32): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    atomicStoreReleaseU32(liveU32Ptr(slab + LOFF_LOG_FILE_LEVEL), UInt32(level))
    atomicStoreReleaseU32(liveU32Ptr(slab + LOFF_LOG_LEVEL_INITED), 1u32)
    return 0u64
}

// Formats an unsigned 64-bit integer with thousands comma separators (`Base/LogFile.cpp:Pretty`).
// Returns bytes written (excluding null terminator).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiFormatPrettyU64(number: UInt64, outBuf: UInt64, outCap: UInt64): UInt64 {
    if (outBuf == 0u64 || outCap < 2u64) {
        return 0u64
    }
    // Extract digits in reverse into scratch (max 20 digits + 6 commas = 26 bytes).
    let slab = apiLiveSlab()
    let tmp = apiScratchAcquire(slab)
    if (tmp == 0u64) {
        rawWriteU8(outBuf, 48u8)
        rawWriteU8(outBuf + 1u64, 0u8)
        return 1u64
    }
    var n = number
    var dCount: UInt64 = 0u64
    if (n == 0u64) {
        rawWriteU8(tmp, 48u8)
        dCount = 1u64
    } else {
        while (n > 0u64) {
            let rem = n % 10u64
            rawWriteU8(tmp + dCount, UInt8(48u64 + rem))
            dCount = dCount + 1u64
            n = n / 10u64
        }
    }
    var outIdx: UInt64 = 0u64
    var remDigits = dCount
    while (remDigits > 0u64 && outIdx + 1u64 < outCap) {
        remDigits = remDigits - 1u64
        rawWriteU8(outBuf + outIdx, rawReadU8(tmp + remDigits))
        outIdx = outIdx + 1u64
        if (remDigits > 0u64 && (remDigits % 3u64) == 0u64 && outIdx + 1u64 < outCap) {
            rawWriteU8(outBuf + outIdx, 44u8) // ','
            outIdx = outIdx + 1u64
        }
    }
    rawWriteU8(outBuf + outIdx, 0u8)
    apiScratchRelease(slab, tmp)
    return outIdx
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func writeU64Dec(number: UInt64, outBuf: UInt64, outCap: UInt64): UInt64 {
    let slab = apiLiveSlab()
    let tmp = apiScratchAcquire(slab)
    if (tmp == 0u64) {
        return 0u64
    }
    var n = number
    var dCount: UInt64 = 0u64
    if (n == 0u64) {
        rawWriteU8(tmp, 48u8)
        dCount = 1u64
    } else {
        while (n > 0u64) {
            rawWriteU8(tmp + dCount, UInt8(48u64 + (n % 10u64)))
            dCount = dCount + 1u64
            n = n / 10u64
        }
    }
    var outIdx: UInt64 = 0u64
    var rem = dCount
    while (rem > 0u64 && outIdx + 1u64 < outCap) {
        rem = rem - 1u64
        rawWriteU8(outBuf + outIdx, rawReadU8(tmp + rem))
        outIdx = outIdx + 1u64
    }
    rawWriteU8(outBuf + outIdx, 0u8)
    apiScratchRelease(slab, tmp)
    return outIdx
}

// Formats binary informatic units (`KiB`, `MiB`, `GiB`, ...; `Base/LogFile.cpp:PrettyOrderInfo`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiFormatPrettyOrderInfo(number: UInt64, unitPtr: UInt64, outBuf: UInt64, outCap: UInt64): UInt64 {
    if (outBuf == 0u64 || outCap < 4u64) {
        return 0u64
    }
    var n = number
    var order: UInt32 = 0u32
    while (n > 1024u64 && order < 6u32) {
        n = n >> 10u64
        order = order + 1u32
    }
    var pos = writeU64Dec(n, outBuf, outCap)
    if (order > 0u32 && pos + 2u64 < outCap) {
        let pfx: UInt8 = if (order == 1u32) { 75u8 }      // 'K'
                         else if (order == 2u32) { 77u8 } // 'M'
                         else if (order == 3u32) { 71u8 } // 'G'
                         else if (order == 4u32) { 84u8 } // 'T'
                         else if (order == 5u32) { 80u8 } // 'P'
                         else { 69u8 }                    // 'E'
        rawWriteU8(outBuf + pos, pfx)
        pos = pos + 1u64
        rawWriteU8(outBuf + pos, 105u8) // 'i'
        pos = pos + 1u64
    }
    if (unitPtr != 0u64) {
        var u: UInt64 = 0u64
        while (pos + 1u64 < outCap) {
            let b = rawReadU8(unitPtr + u)
            if (b == 0u8) {
                break
            }
            rawWriteU8(outBuf + pos, b)
            pos = pos + 1u64
            u = u + 1u64
        }
    }
    rawWriteU8(outBuf + pos, 0u8)
    return pos
}

// Formats metric nanosecond units (`ns`, `us`, `ms`, `s`; `Base/LogFile.cpp:PrettyOrderMathNano`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiFormatPrettyOrderMathNano(number: UInt64, unitPtr: UInt64, outBuf: UInt64, outCap: UInt64): UInt64 {
    if (outBuf == 0u64 || outCap < 4u64) {
        return 0u64
    }
    var n = number
    var order: UInt32 = 0u32
    while (n > 1000u64 && order < 3u32) {
        n = n / 1000u64
        order = order + 1u32
    }
    var pos = writeU64Dec(n, outBuf, outCap)
    if (order < 3u32 && pos + 1u64 < outCap) {
        let pfx: UInt8 = if (order == 0u32) { 110u8 }     // 'n'
                         else if (order == 1u32) { 117u8 } // 'u'
                         else { 109u8 }                    // 'm'
        rawWriteU8(outBuf + pos, pfx)
        pos = pos + 1u64
    }
    if (unitPtr != 0u64) {
        var u: UInt64 = 0u64
        while (pos + 1u64 < outCap) {
            let b = rawReadU8(unitPtr + u)
            if (b == 0u8) {
                break
            }
            rawWriteU8(outBuf + pos, b)
            pos = pos + 1u64
            u = u + 1u64
        }
    }
    rawWriteU8(outBuf + pos, 0u8)
    return pos
}

// =============================================================================
// 7. Base/SingleWriterSynchronizer.cpp (`SingleWriterSynchronizer::Synchronize`)
// =============================================================================
// HotSpot `utilities/singleWriterSynchronizer.cpp:44-95`.
// Uses `API_HOOK_SEM_WAIT` / `API_HOOK_SEM_TRYWAIT` to wait on the embedded `Semaphore`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiSwsSynchronize(
    enterPtr: UInt64,
    exitsPtr: UInt64,
    waitingForPtr: UInt64,
    semPtr: UInt64
): UInt64 {
    if (enterPtr == 0u64 || exitsPtr == 0u64 || waitingForPtr == 0u64 || semPtr == 0u64) {
        return 0u64
    }
    atomicFenceSeqCst()
    let enterP = liveU32Ptr(enterPtr)
    var value = atomicLoadU32(enterP, MEMORY_ORDER_RELAXED)
    let newExitP = liveU32Ptr(exitsPtr + UInt64((value + 1u32) & 1u32) * 4u64)
    var old: UInt32 = 0u32
    while (true) {
        old = value
        atomicStoreU32(newExitP, value + 1u32, MEMORY_ORDER_RELAXED)
        let observed = atomicCasValU32(enterP, old, old + 1u32)
        if (observed == old) {
            break
        }
        value = observed
    }
    let oldExitP = liveU32Ptr(exitsPtr + UInt64(old & 1u32) * 4u64)
    atomicStoreU32(liveU32Ptr(waitingForPtr), old, MEMORY_ORDER_RELAXED)
    atomicFenceSeqCst()
    while (old != atomicLoadAcquireU32(oldExitP)) {
        let _ = apiHook(API_HOOK_SEM_WAIT, semPtr, 0u64, 0u64, 0u64)
    }
    while (apiHook(API_HOOK_SEM_TRYWAIT, semPtr, 0u64, 0u64, 0u64) != 0u64) {
    }
    return 0u64
}
