// Layer 0b (`rt_sys`) — Monotonic Clock, Thread IDs & Hardware TLS Slot Access
//
// Replaces `Base/TimeUtils.cpp` (`std::chrono` + `std::this_thread::sleep_for`),
// `Base/SysCall.cpp` (`GetTid`/`GetPid`), and `MRT_GetThreadLocalData@PLT` calls
// with direct bare-metal register/syscall primitives.

package rt_sys

import rt_asm.*

public const SYS_CLOCK_REALTIME: Int32 = 0i32
public const SYS_CLOCK_MONOTONIC: Int32 = 1i32
public const SYS_CLOCK_MONOTONIC_RAW: Int32 = 4i32
public const SYS_CLOCK_BOOTTIME: Int32 = 7i32

// Canonical `ThreadLocalData` byte offsets (`#371`, `Mutator/ThreadLocal.h:30-99`)
public const TLD_OFFSET_BUFFER: UInt64 = 0u64           // AllocBuffer*
public const TLD_OFFSET_MUTATOR: UInt64 = 8u64          // Mutator*
public const TLD_OFFSET_CJTHREAD: UInt64 = 16u64        // CJThread*
public const TLD_OFFSET_SCHEDULE: UInt64 = 24u64        // Schedule*
public const TLD_OFFSET_PREEMPT_FLAG: UInt64 = 32u64    // UInt8*
public const TLD_OFFSET_PROTECT_ADDR: UInt64 = 40u64    // UInt8*
public const TLD_OFFSET_POLLING_WORD: UInt64 = 48u64    // UInt64 (PollBit=1, Disarmed=~1)
public const TLD_OFFSET_TID: UInt64 = 56u64             // UInt64
public const TLD_OFFSET_FOREIGN_CJTHREAD: UInt64 = 64u64 // void*
public const TLD_OFFSET_EH_WRAPPER: UInt64 = 80u64     // reserved0 caches the carrier's ExceptionWrapper*
public const TLD_OFFSET_GC_DATA: UInt64 = 96u64         // ThreadGCData*

// Canonical `ThreadGCData` byte offsets (`#371`, `Heap/z/zThreadLocalData.hpp:20-88`)
public const TGC_OFFSET_LOAD_GOOD_MASK: UInt64 = 0u64
public const TGC_OFFSET_LOAD_BAD_MASK: UInt64 = 8u64
public const TGC_OFFSET_MARK_BAD_MASK: UInt64 = 16u64
public const TGC_OFFSET_STORE_GOOD_MASK: UInt64 = 24u64
public const TGC_OFFSET_STORE_BAD_MASK: UInt64 = 32u64
public const TGC_OFFSET_STORE_BARRIER_BUFFER: UInt64 = 40u64

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockGettime(clockId: Int32, tsPtr: CPointer<KernelTimespec>): SysResult {
    return sysSyscall2(SYS_NR_CLOCK_GETTIME, Int64(clockId), Int64(tsPtr.toUIntNative()))
}

// Reads `CLOCK_MONOTONIC` into a caller-provided stack/off-heap `KernelTimespec` slot
// and returns monotonic nanoseconds since boot (zero heap allocation).
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockMonotonicNanos(scratchTs: CPointer<KernelTimespec>): UInt64 {
    let res = sysClockGettime(SYS_CLOCK_MONOTONIC, scratchTs)
    if (res.isErr()) {
        return 0u64
    }
    let ts = unsafe { scratchTs.read() }
    if (ts.tvSec < 0 || ts.tvNsec < 0) {
        return 0u64
    }
    let sec = UInt64(ts.tvSec)
    let nsec = UInt64(ts.tvNsec)
    if (sec > 0xffff_ffff_ffff_ffffu64 / 1000000000u64) {
        return 0xffff_ffff_ffff_ffffu64
    }
    let secNs = sec * 1000000000u64
    return if (nsec >= 0xffff_ffff_ffff_ffffu64 - secNs) { 0xffff_ffff_ffff_ffffu64 } else { secNs + nsec }
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysNanosleep(reqPtr: CPointer<KernelTimespec>, remPtr: CPointer<KernelTimespec>): SysResult {
    return sysSyscall2(
        SYS_NR_NANOSLEEP,
        Int64(reqPtr.toUIntNative()),
        Int64(remPtr.toUIntNative())
    )
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSchedYield(): Unit {
    let _ = sysSyscall0(SYS_NR_SCHED_YIELD)
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetPid(): Int32 {
    return sysSyscall0(SYS_NR_GETPID).valI32()
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetTid(): Int32 {
    return sysSyscall0(SYS_NR_GETTID).valI32()
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetTidU64(): UInt64 {
    return UInt64(Int64(sysGetTid()))
}

// Standalone users can register a getter without linking rt_api.
var g_carrierTlsGetter = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysInstallCarrierTlsGetter(getter: UInt64): Unit {
    g_carrierTlsGetter = getter
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@FastNative
foreign func cj_tls_get_carrier(): UInt64

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
public func sysNativeCarrierTls(): UInt64 {
    return unsafe { cj_tls_get_carrier() }
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
func sysNativeCarrierTls(): UInt64 { return 0u64 }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@Frozen
public func sysCarrierTls(): UInt64 {
    let tls = sysNativeCarrierTls()
    if (tls != 0u64) { return tls }
    let getter = g_carrierTlsGetter
    if (getter == 0u64) { return 0u64 }
    return asmCallFn3(getter, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysCarrierTid(): Int32 {
    let tls = sysCarrierTls()
    if (tls != 0u64) {
        let tid = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(tls + TLD_OFFSET_TID)).read() }
        if (tid != 0u64) { return Int32(tid) }
    }
    return sysGetTid()
}

// Hardware OS thread-pointer base:
//   - Linux x86_64:  `%fs:0`
//   - Linux aarch64: `tpidr_el0`
//   - macOS arm64:   `tpidrro_el0 & ~7` (`_pthread_tsd` slot array)
//   - Windows x64:   `%gs:0x30` (TEB LinearAddress; TLS slots @ `TEB + 0x1480`)
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysTlsBase(): UInt64 {
    return asmTlsBase()
}

// Reads a 64-bit slot at signed byte offset `byteOffset` from the OS TLS base (`%fs:0` / `tpidr_el0`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysTlsReadSlotU64(byteOffset: Int64): UInt64 {
    let base = asmTlsBase()
    if (base == 0u64) {
        return 0u64
    }
    let addr = UInt64(Int64(base) + byteOffset)
    let zero = CPointer<UInt8>()
    let slotPtr = CPointer<UInt64>(unsafe { zero + Int64(addr) })
    return unsafe { slotPtr.read() }
}

// Fast-path managed `ThreadLocalData*` register (`%r15` on x86_64, `x28` on AArch64).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysManagedThreadLocalPtr(): UInt64 {
    return asmManagedTls()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysCpuTicks(): UInt64 {
    return asmCpuTicks()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysKill(pid: Int32, sig: Int32): SysResult {
    return sysSyscall2(SYS_NR_KILL, Int64(pid), Int64(sig))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTgkill(tgid: Int32, tid: Int32, sig: Int32): SysResult {
    return sysSyscall3(SYS_NR_TGKILL, Int64(tgid), Int64(tid), Int64(sig))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSchedGetAffinity(pid: Int32, cpusetSize: UInt64, maskPtr: CPointer<UInt8>): SysResult {
    return sysSyscall3(SYS_NR_SCHED_GETAFFINITY, Int64(pid), Int64(cpusetSize), Int64(maskPtr.toUIntNative()))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSysinfo(infoPtr: CPointer<UInt8>): SysResult {
    return sysSyscall1(SYS_NR_SYSINFO, Int64(infoPtr.toUIntNative()))
}

// Raw 3-arg Linux futex matching `Base/SysCall.cpp:Futex(uaddr, op, val)`.
// Returns syscall result (>= 0) or -1 on error.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysFutexRaw(uaddr: UInt64, op: Int32, val: Int32): Int32 {
    let res = sysSyscall6(SYS_NR_FUTEX, Int64(uaddr), Int64(op), Int64(val), 0, 0, 0)
    if (res.isErr()) {
        return -1i32
    }
    return res.valI32()
}
