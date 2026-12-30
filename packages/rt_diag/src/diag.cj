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
import rt_sys.{sysClockMonotonicNanos, sysGetPid, sysSchedYield, sysWrite, vmemCommitAnon, vmemRelease, SYS_EINTR, KernelTimespec}
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}

const DIAG_BUFFER_BYTES: UInt64 = 4096u64
const DIAG_STATE_BYTES: UInt64 = 16u64
const DIAG_BUFFER_TS_OFFSET: UInt64 = 256u64
const DIAG_BUFFER_STATE_OFFSET: UInt64 = 264u64

// CPU sample ring buffer: up to 1024 samples * 16 bytes (pc@0, tid@8) = 16 KiB,
// followed by 1024 * 8 bytes = 8 KiB of per-slot session commit tags.
public const DIAG_MAX_CPU_SAMPLES: UInt64 = 1024u64
const DIAG_SAMPLE_ENTRY_BYTES: UInt64 = 16u64
const DIAG_SAMPLE_TAG_OFFSET: UInt64 = DIAG_MAX_CPU_SAMPLES * DIAG_SAMPLE_ENTRY_BYTES
const DIAG_SAMPLE_BUF_BYTES: UInt64 = DIAG_SAMPLE_TAG_OFFSET + DIAG_MAX_CPU_SAMPLES * 8u64

// Zero-initialized `.bss` state words (always valid under `--freestanding`, even
// when `_CGP7rt_diagiiHv` is stubbed to `ret`).
var g_diagBufferWord: UInt64 = 0u64
var g_diagProfilingWord: UInt64 = 0u64
var g_diagSampleBufWord: UInt64 = 0u64
var g_diagSampleCountWord: UInt64 = 0u64
var g_diagSessionWord: UInt64 = 0u64
var g_diagActiveSamplersWord: UInt64 = 0u64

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

    // Enter GC saferegion around potentially blocking fd writes (e.g. a full pipe)
    // so diagnostic I/O never stalls a stop-the-world safepoint.
    let srTok = syncEnterSaferegion()
    var cursor = addr
    var remaining = bytes
    var ok = true
    while (remaining > 0u64) {
        let result = sysWrite(fd, diagBytePtr(cursor), remaining)
        if (result.isErr()) {
            if (result.errno() == SYS_EINTR) {
                continue
            }
            ok = false
            break
        }

        let written = result.valU64()
        if (written == 0u64 || written > remaining) {
            ok = false
            break
        }
        cursor = cursor + written
        remaining = remaining - written
    }
    syncLeaveSaferegion(srTok)
    return ok
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagWriteU64(fd: Int32, value: UInt64): Bool {
    var word = value
    let addr = UInt64(unsafe { CPointer<UInt64>(inout word).toUIntNative() })
    return diagWrite(fd, addr, 8u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagWriteHeader(fd: Int32, kind: UInt8): Bool {
    var ts = KernelTimespec()
    let now = sysClockMonotonicNanos(unsafe { CPointer<KernelTimespec>(inout ts) })
    let pid = UInt64(sysGetPid())

    // Stack-private 24-byte header: [magic:4][version:1][kind:1][reserved:2][timestamp:8][pid:8]
    // Each caller formats its own stack frame so concurrent dumps never tear each other's header.
    let word0 = 0x0000_0001_4744_4A43u64 | (UInt64(kind) << 40u64)
    var hdr: VArray<UInt64, $3> = [word0, now, pid]
    let hdrAddr = UInt64(unsafe { CPointer<UInt64>(inout hdr).toUIntNative() })
    return diagWrite(fd, hdrAddr, 24u64)
}

// Replaces `CjHeapData::DumpHeap` / `CJ_MCC_DumpCJHeapData`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagDumpHeap(fd: Int32): Bool {
    if (!diagWriteHeader(fd, 1u8)) { return false }
    return diagWriteU64(fd, 0u64)
}

// `CJ_MCC_StartCpuProfiling` (`CompilerCalls.cpp:764`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagStartCpuProfiling(): Bool {
    let slot = diagProfilingSlotPtr()
    // State 0=off, 1=active, 2=transitioning (start/stop exclusive).
    if (!atomicCasBoolU64(slot, 0u64, 2u64)) {
        return false
    }
    let sessPtr = unsafe { CPointer<UInt64>(inout g_diagSessionWord) }
    var nextSess = atomicLoadU64(sessPtr, MEMORY_ORDER_ACQUIRE) + 1u64
    if (nextSess == 0u64) {
        nextSess = 1u64
    }
    atomicStoreU64(sessPtr, nextSess, MEMORY_ORDER_RELEASE)
    atomicStoreU64(unsafe { CPointer<UInt64>(inout g_diagSampleCountWord) }, 0u64, MEMORY_ORDER_RELEASE)
    atomicStoreU64(slot, 1u64, MEMORY_ORDER_RELEASE)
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
    let activePtr = unsafe { CPointer<UInt64>(inout g_diagActiveSamplersWord) }
    let _ = atomicFetchAddU64(activePtr, 1u64)
    if (!diagIsCpuProfiling()) {
        let _ = atomicFetchSubU64(activePtr, 1u64)
        return false
    }
    let sess = atomicLoadU64(unsafe { CPointer<UInt64>(inout g_diagSessionWord) }, MEMORY_ORDER_ACQUIRE)
    let sbuf = diagSampleBuffer()
    if (sess == 0u64 || sbuf == 0u64) {
        let _ = atomicFetchSubU64(activePtr, 1u64)
        return false
    }
    let idx = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_diagSampleCountWord) }, 1u64)
    if (idx >= DIAG_MAX_CPU_SAMPLES) {
        let _ = atomicFetchSubU64(activePtr, 1u64)
        return false
    }
    let tagPtr = unsafe { CPointer<UInt64>(diagBytePtr(sbuf + DIAG_SAMPLE_TAG_OFFSET + idx * 8u64)) }
    atomicStoreU64(tagPtr, 0u64, MEMORY_ORDER_RELEASE)
    let dst = sbuf + idx * DIAG_SAMPLE_ENTRY_BYTES
    rawWriteU64(dst, pc)
    rawWriteU64(dst + 8u64, tid)
    atomicStoreU64(tagPtr, sess, MEMORY_ORDER_RELEASE)
    let _ = atomicFetchSubU64(activePtr, 1u64)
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
    if (!atomicCasBoolU64(slot, 1u64, 2u64)) {
        return false
    }
    // Wait in saferegion for any in-flight samplers to finish committing their slots.
    let activePtr = unsafe { CPointer<UInt64>(inout g_diagActiveSamplersWord) }
    if (atomicLoadU64(activePtr, MEMORY_ORDER_ACQUIRE) != 0u64) {
        let srTok = syncEnterSaferegion()
        while (atomicLoadU64(activePtr, MEMORY_ORDER_ACQUIRE) != 0u64) {
            sysSchedYield()
        }
        syncLeaveSaferegion(srTok)
    }
    var ok = false
    if (fd >= 0i32) {
        let sess = atomicLoadU64(unsafe { CPointer<UInt64>(inout g_diagSessionWord) }, MEMORY_ORDER_ACQUIRE)
        let sbuf = atomicLoadU64(unsafe { CPointer<UInt64>(inout g_diagSampleBufWord) }, MEMORY_ORDER_ACQUIRE)
        let rawCount = diagGetCpuSampleCount()
        var committedMask: VArray<UInt64, $16> = [
            0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64,
            0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64
        ]
        var committedCount = 0u64
        if (sbuf != 0u64 && sess != 0u64 && rawCount > 0u64) {
            var i = 0u64
            while (i < rawCount) {
                let tagPtr = unsafe { CPointer<UInt64>(diagBytePtr(sbuf + DIAG_SAMPLE_TAG_OFFSET + i * 8u64)) }
                if (atomicLoadU64(tagPtr, MEMORY_ORDER_ACQUIRE) == sess) {
                    let wordIdx = Int64(i >> 6u64)
                    committedMask[wordIdx] = committedMask[wordIdx] | (1u64 << (i & 63u64))
                    committedCount = committedCount + 1u64
                }
                i = i + 1u64
            }
        }
        if (diagWriteHeader(fd, 2u8) && diagWriteU64(fd, committedCount)) {
            ok = true
            if (committedCount > 0u64) {
                var i = 0u64
                while (i < rawCount) {
                    let word = committedMask[Int64(i >> 6u64)]
                    if ((word & (1u64 << (i & 63u64))) != 0u64) {
                        let src = sbuf + i * DIAG_SAMPLE_ENTRY_BYTES
                        var entry: VArray<UInt64, $2> = [rawReadU64(src), rawReadU64(src + 8u64)]
                        let entryAddr = UInt64(unsafe { CPointer<UInt64>(inout entry).toUIntNative() })
                        if (!diagWrite(fd, entryAddr, DIAG_SAMPLE_ENTRY_BYTES)) {
                            ok = false
                            break
                        }
                    }
                    i = i + 1u64
                }
            }
        }
    }
    atomicStoreU64(slot, 0u64, MEMORY_ORDER_RELEASE)
    return ok
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagIsCpuProfiling(): Bool {
    return atomicLoadU64(diagProfilingSlotPtr(), MEMORY_ORDER_ACQUIRE) == 1u64
}
