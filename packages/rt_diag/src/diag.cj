// Layer 5 (`rt_diag`) -- freestanding diagnostic state, CPU profiler & fd writers.
//
// The diagnostic format is deliberately small and stable. It is written through
// rt_sys directly, so the runtime does not depend on libc, iostreams, threads,
// or the managed allocator for its diagnostic entrypoints.
//
// Freestanding invariant: under `cjc --freestanding`, package init hooks are
// stubbed, so all state slots live in zero-initialized `.bss` words (with
// `g_diagBufferAddr` / `g_diagProfiling` kept synced for existing callers).

package rt_diag

import rt_mem.*
import rt_sys.{sysClockMonotonicNanos, sysGetPid, sysWrite, vmemCommitAnon, vmemRelease, SYS_EINTR, KernelTimespec}

const DIAG_BUFFER_BYTES: UInt64 = 4096u64
const DIAG_STATE_BYTES: UInt64 = 16u64
const DIAG_BUFFER_TS_OFFSET: UInt64 = 256u64
const DIAG_BUFFER_STATE_OFFSET: UInt64 = 264u64

// CPU sample ring buffer: up to 1024 samples * 16 bytes (pc@0, tid@8) = 16 KiB
public const DIAG_MAX_CPU_SAMPLES: UInt64 = 1024u64
const DIAG_SAMPLE_ENTRY_BYTES: UInt64 = 16u64
const DIAG_SAMPLE_BUF_BYTES: UInt64 = 16384u64

// Zero-initialized `.bss` state words (always valid under `--freestanding`, even
// when `_CGP7rt_diagiiHv` is stubbed to `ret`).
var g_diagBufferWord: UInt64 = 0u64
var g_diagProfilingWord: UInt64 = 0u64
var g_diagSampleBufWord: UInt64 = 0u64
var g_diagSampleCountWord: UInt64 = 0u64

// Preserved pointer globals for hosted callers & existing `rt_diag_test.cj`.
let g_diagStateBase: UInt64 = vmemCommitAnon(DIAG_STATE_BYTES)
public let g_diagBufferAddr: CPointer<UInt64> = if (g_diagStateBase == 0u64) {
    CPointer<UInt64>()
} else {
    unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(g_diagStateBase)) }
}
public let g_diagProfiling: CPointer<UInt64> = if (g_diagStateBase == 0u64) {
    CPointer<UInt64>()
} else {
    unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(g_diagStateBase + 8u64)) }
}

func diagStateInit(): Unit {
    if (g_diagStateBase != 0u64) {
        atomicStoreU64(g_diagBufferAddr, 0u64, MEMORY_ORDER_RELEASE)
        atomicStoreU64(g_diagProfiling, 0u64, MEMORY_ORDER_RELEASE)
    }
}

let g_diagStateInitialized: Unit = diagStateInit()

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func diagBufferSlotPtr(): CPointer<UInt64> {
    if (!g_diagBufferAddr.isNull()) {
        return g_diagBufferAddr
    }
    return unsafe { CPointer<UInt64>(inout g_diagBufferWord) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func diagProfilingSlotPtr(): CPointer<UInt64> {
    if (!g_diagProfiling.isNull()) {
        return g_diagProfiling
    }
    return unsafe { CPointer<UInt64>(inout g_diagProfilingWord) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagBuffer(): UInt64 {
    let slot = diagBufferSlotPtr()
    let published = atomicLoadU64(slot, MEMORY_ORDER_ACQUIRE)
    if (published != 0u64) {
        return published
    }

    let candidate = vmemCommitAnon(DIAG_BUFFER_BYTES)
    if (candidate == 0u64) {
        return 0u64
    }
    if (atomicCasBoolU64(slot, 0u64, candidate)) {
        return candidate
    }

    // Another caller published first. Do not leak the losing mapping.
    let _ = vmemRelease(candidate, DIAG_BUFFER_BYTES)
    return atomicLoadU64(slot, MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagSampleBuffer(): UInt64 {
    let slot = unsafe { CPointer<UInt64>(inout g_diagSampleBufWord) }
    let published = atomicLoadU64(slot, MEMORY_ORDER_ACQUIRE)
    if (published != 0u64) {
        return published
    }
    let candidate = vmemCommitAnon(DIAG_SAMPLE_BUF_BYTES)
    if (candidate == 0u64) {
        return 0u64
    }
    if (atomicCasBoolU64(slot, 0u64, candidate)) {
        return candidate
    }
    let _ = vmemRelease(candidate, DIAG_SAMPLE_BUF_BYTES)
    return atomicLoadU64(slot, MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagBytePtr(addr: UInt64): CPointer<UInt8> {
    return unsafe { CPointer<UInt8>() + Int64(addr) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagWrite(fd: Int32, addr: UInt64, bytes: UInt64): Bool {
    if (fd < 0i32 || addr == 0u64 || bytes == 0u64) {
        return false
    }

    var cursor = addr
    var remaining = bytes
    while (remaining > 0u64) {
        let result = sysWrite(fd, diagBytePtr(cursor), remaining)
        if (result.isErr()) {
            if (result.errno() == SYS_EINTR) {
                continue
            }
            return false
        }

        let written = result.valU64()
        if (written == 0u64 || written > remaining) {
            return false
        }
        cursor = cursor + written
        remaining = remaining - written
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagWriteU64(fd: Int32, addr: UInt64, value: UInt64): Bool {
    unsafe { CPointer<UInt64>(diagBytePtr(addr)).write(value) }
    return diagWrite(fd, addr, 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagWriteHeader(fd: Int32, kind: UInt8): Bool {
    let buf = diagBuffer()
    if (buf == 0u64) {
        return false
    }
    let tsPtr = diagBytePtr(buf + DIAG_BUFFER_TS_OFFSET)
    let now = sysClockMonotonicNanos(unsafe { CPointer<KernelTimespec>(tsPtr) })
    let pid = UInt64(sysGetPid())

    // [magic:4][version:1][kind:1][reserved:2][timestamp:8][pid:8]
    unsafe {
        let bytes = diagBytePtr(buf)
        bytes.write(0, 0x43u8)
        bytes.write(1, 0x4Au8)
        bytes.write(2, 0x44u8)
        bytes.write(3, 0x47u8)
        bytes.write(4, 1u8)
        bytes.write(5, kind)
        bytes.write(6, 0u8)
        bytes.write(7, 0u8)
    }
    if (!diagWrite(fd, buf, 8u64)) { return false }
    if (!diagWriteU64(fd, buf + 8u64, now)) { return false }
    return diagWriteU64(fd, buf + 16u64, pid)
}

// Replaces `CjHeapData::DumpHeap` / `CJ_MCC_DumpCJHeapData`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagDumpHeap(fd: Int32): Bool {
    if (!diagWriteHeader(fd, 1u8)) { return false }
    let buf = diagBuffer()
    return diagWriteU64(fd, buf + 24u64, 0u64)
}

// `CJ_MCC_StartCpuProfiling` (`CompilerCalls.cpp:764`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagStartCpuProfiling(): Bool {
    let slot = diagProfilingSlotPtr()
    if (!atomicCasBoolU64(slot, 0u64, 1u64)) {
        return false
    }
    atomicStoreU64(unsafe { CPointer<UInt64>(inout g_diagSampleCountWord) }, 0u64, MEMORY_ORDER_RELEASE)
    return true
}

// Records a `(pc, tid)` CPU profile sample while profiling is active.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagRecordCpuSample(pc: UInt64, tid: UInt64): Bool {
    if (!diagIsCpuProfiling()) {
        return false
    }
    let sbuf = diagSampleBuffer()
    if (sbuf == 0u64) {
        return false
    }
    let idx = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_diagSampleCountWord) }, 1u64)
    if (idx >= DIAG_MAX_CPU_SAMPLES) {
        return false
    }
    let dst = sbuf + idx * DIAG_SAMPLE_ENTRY_BYTES
    rawWriteU64(dst, pc)
    rawWriteU64(dst + 8u64, tid)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagGetCpuSampleCount(): UInt64 {
    let raw = atomicLoadU64(unsafe { CPointer<UInt64>(inout g_diagSampleCountWord) }, MEMORY_ORDER_ACQUIRE)
    return if (raw > DIAG_MAX_CPU_SAMPLES) { DIAG_MAX_CPU_SAMPLES } else { raw }
}

// `CJ_MCC_StopCpuProfiling` (`CompilerCalls.cpp:769`):
// Atomically stops profiling and serializes `[header:24][sampleCount:8][samples:count*16]` to `fd`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagStopCpuProfiling(fd: Int32): Bool {
    let slot = diagProfilingSlotPtr()
    if (!atomicCasBoolU64(slot, 1u64, 0u64)) {
        return false
    }
    if (fd < 0i32) { return false }
    if (!diagWriteHeader(fd, 2u8)) { return false }
    let buf = diagBuffer()
    let count = diagGetCpuSampleCount()
    if (!diagWriteU64(fd, buf + 24u64, count)) { return false }
    if (count > 0u64) {
        let sbuf = atomicLoadU64(unsafe { CPointer<UInt64>(inout g_diagSampleBufWord) }, MEMORY_ORDER_ACQUIRE)
        if (sbuf != 0u64) {
            return diagWrite(fd, sbuf, count * DIAG_SAMPLE_ENTRY_BYTES)
        }
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagIsCpuProfiling(): Bool {
    return atomicLoadU64(diagProfilingSlotPtr(), MEMORY_ORDER_ACQUIRE) != 0u64
}
