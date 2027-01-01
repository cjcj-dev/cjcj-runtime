// Darwin clocks, sleep, process IDs and thread IDs.

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// Clocks, Sleep, Process & Thread IDs
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func darwinTranslateClockId(clockId: Int32): Int32 {
    if (clockId == SYS_CLOCK_REALTIME) { return DARWIN_CLOCK_REALTIME }
    if (clockId == SYS_CLOCK_MONOTONIC) { return DARWIN_CLOCK_MONOTONIC }
    if (clockId == SYS_CLOCK_MONOTONIC_RAW) { return DARWIN_CLOCK_MONOTONIC_RAW }
    if (clockId == SYS_CLOCK_BOOTTIME) { return DARWIN_CLOCK_UPTIME_RAW }
    return clockId
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockGettime(clockId: Int32, tsPtr: CPointer<KernelTimespec>): SysResult {
    let r = unsafe { clock_gettime(darwinTranslateClockId(clockId), tsPtr) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockMonotonicNanos(scratchTs: CPointer<KernelTimespec>): UInt64 {
    let r = sysClockGettime(SYS_CLOCK_MONOTONIC, scratchTs)
    if (r.isErr()) { return 0u64 }
    let ts = unsafe { scratchTs.read() }
    if (ts.tvSec < 0 || ts.tvNsec < 0) { return 0u64 }
    let sec = UInt64(ts.tvSec)
    let nsec = UInt64(ts.tvNsec)
    if (sec > 0xffff_ffff_ffff_ffffu64 / 1000000000u64) { return 0xffff_ffff_ffff_ffffu64 }
    let secNs = sec * 1000000000u64
    return if (nsec >= 0xffff_ffff_ffff_ffffu64 - secNs) { 0xffff_ffff_ffff_ffffu64 } else { secNs + nsec }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysNanosleep(reqPtr: CPointer<KernelTimespec>, remPtr: CPointer<KernelTimespec>): SysResult {
    let r = unsafe { nanosleep(reqPtr, remPtr) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSchedYield(): Unit { let _ = unsafe { sched_yield() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetPid(): Int32 { return unsafe { getpid() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetTid(): Int32 {
    var tid = 0u64
    let r = unsafe { pthread_threadid_np(0u64, CPointer<UInt64>(inout tid)) }
    if (r != 0i32) { return -1i32 }
    let folded = UInt32((tid ^ (tid >> 31u64)) & 0x7FFF_FFFFu64)
    return if (folded == 0u32) { 1i32 } else { Int32(folded) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetTidU64(): UInt64 {
    var tid = 0u64
    let r = unsafe { pthread_threadid_np(0u64, CPointer<UInt64>(inout tid)) }
    if (r != 0i32) { return 0u64 }
    return tid
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysMachAbsoluteTicks(): UInt64 { return unsafe { mach_absolute_time() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysMachAbsoluteNanos(): UInt64 {
    var info = DarwinTimebaseInfo()
    let r = unsafe { mach_timebase_info(CPointer<DarwinTimebaseInfo>(inout info)) }
    if (r != 0i32 || info.denom == 0u32) { return 0u64 }
    let ticks = unsafe { mach_absolute_time() }
    if (info.numer == info.denom) { return ticks }
    // Avoid 64-bit multiplication overflow on long uptimes: split quotient and remainder.
    let numer = UInt64(info.numer)
    let denom = UInt64(info.denom)
    let q = ticks / denom
    let rem = ticks % denom
    if (numer > 0u64 && q > 0xffff_ffff_ffff_ffffu64 / numer) {
        return 0xffff_ffff_ffff_ffffu64
    }
    let whole = q * numer
    let frac = (rem * numer) / denom
    return if (frac >= 0xffff_ffff_ffff_ffffu64 - whole) { 0xffff_ffff_ffff_ffffu64 } else { whole + frac }
}
