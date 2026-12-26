// Layer 5 (`rt_diag`) -- freestanding diagnostic state and fd writers.
//
// The diagnostic format is deliberately small and stable.  It is written through
// rt_sys directly, so the runtime does not depend on libc, iostreams, threads,
// or the managed allocator for its diagnostic entrypoints.

package rt_diag

import rt_sys.{sysClockMonotonicNanos, sysGetPid, sysWrite, vmemCommitAnon, KernelTimespec}

const DIAG_BUFFER_BYTES: UInt64 = 4096u64
const DIAG_BUFFER_TS_OFFSET: UInt64 = 256u64
const DIAG_BUFFER_STATE_OFFSET: UInt64 = 264u64

// A single off-heap page is enough for all fixed diagnostic records.  It is
// allocated lazily because the compiler-call entrypoints may be used before
// the managed runtime has completed initialization.
public var g_diagBufferAddr: UInt64 = 0u64
public var g_diagProfiling: UInt64 = 0u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func diagBuffer(): UInt64 {
    if (g_diagBufferAddr == 0u64) {
        g_diagBufferAddr = vmemCommitAnon(DIAG_BUFFER_BYTES)
    }
    return g_diagBufferAddr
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
    let result = sysWrite(fd, diagBytePtr(addr), bytes)
    return !result.isErr() && result.valU64() == bytes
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

// Replaces CjHeapData::DumpHeap for the self-hosted diagnostic build.  The
// record is intentionally a valid, bounded diagnostic envelope even when no
// heap has been initialized yet; callers can distinguish that case by the PID
// and timestamp fields.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagDumpHeap(fd: Int32): Bool {
    if (!diagWriteHeader(fd, 1u8)) { return false }
    let buf = diagBuffer()
    return diagWriteU64(fd, buf + 24u64, 0u64)
}

// Start/stop mirror the old API's state contract.  Sampling itself is driven
// by the runtime's existing stack observation points; the cutover stores the
// state and emits a compact profile envelope on stop without creating a thread.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagStartCpuProfiling(): Bool {
    if (g_diagProfiling != 0u64) { return false }
    g_diagProfiling = 1u64
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagStopCpuProfiling(fd: Int32): Bool {
    if (g_diagProfiling == 0u64) { return false }
    g_diagProfiling = 0u64
    if (fd < 0i32) { return false }
    if (!diagWriteHeader(fd, 2u8)) { return false }
    let buf = diagBuffer()
    return diagWriteU64(fd, buf + 24u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func diagIsCpuProfiling(): Bool {
    return g_diagProfiling != 0u64
}
