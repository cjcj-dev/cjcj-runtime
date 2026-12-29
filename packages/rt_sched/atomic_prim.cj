// Bare-metal zero-allocation atomic, monotonic clock, spin-yield, and TTAS spinlock
// substrate for `cjcj-runtime` Layer 3 (`rt_sched`), wired directly onto:
//   - Layer 0a `rt_asm` (`asmCpuPause`, `asmSyscall6`)
//   - Layer 0b `rt_sys` (`KernelTimespec`, `SysResult`, `SYS_CLOCK_MONOTONIC`,
//     `SYS_NR_CLOCK_GETTIME`, `sysSchedYield`)
//   - Layer 1a `rt_mem` (`RawAddr`, hardware lock-free atomics & fences)
//
// Zero `.c` shims, zero `std.sync.Atomic*` heap classes, and zero GC barriers.
//
// Invariant I1 & I2 (`DESIGN.md:29-31`, `COMPILER_PREREQS.md:25,38`):
// - Every function carries `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`
//   (preventing both explicit heap allocations and implicit `OverflowException` raisers).
// - All atomics operate directly on raw `CPointer<T>` slots inside `@C` value structs.

package rt_sched

import rt_asm.{
    asmCpuPause,
    asmReadSp,
    asmSyscall6
}
import rt_sys.{
    KernelTimespec,
    SysResult,
    SYS_CLOCK_MONOTONIC,
    SYS_NR_CLOCK_GETTIME,
    sysSchedYield
}
import rt_mem.{
    RawAddr,
    atomicLoadU64 as memAtomicLoadU64,
    atomicStoreU64 as memAtomicStoreU64,
    atomicCasBoolU64 as memAtomicCasBoolU64,
    atomicCasValU64 as memAtomicCasValU64,
    atomicExchangeU64 as memAtomicExchangeU64,
    atomicFetchAddU64 as memAtomicFetchAddU64,
    atomicLoadI64 as memAtomicLoadI64,
    atomicStoreI64 as memAtomicStoreI64,
    atomicCasBoolI64 as memAtomicCasBoolI64,
    atomicLoadU32 as memAtomicLoadU32,
    atomicStoreU32 as memAtomicStoreU32,
    atomicCasBoolU32 as memAtomicCasBoolU32,
    atomicFetchAddU32 as memAtomicFetchAddU32,
    atomicFetchSubU32 as memAtomicFetchSubU32,
    atomicFenceAcquire as memAtomicFenceAcquire,
    atomicFenceRelease as memAtomicFenceRelease,
    atomicFenceSeqCst as memAtomicFenceSeqCst
}

// C11 / LLVM / `rt_mem` canonical memory ordering constants (`0..5`).
public const MEMORY_ORDER_RELAXED: Int32 = 0
public const MEMORY_ORDER_CONSUME: Int32 = 1
public const MEMORY_ORDER_ACQUIRE: Int32 = 2
public const MEMORY_ORDER_RELEASE: Int32 = 3
public const MEMORY_ORDER_ACQ_REL: Int32 = 4
public const MEMORY_ORDER_SEQ_CST: Int32 = 5

// Architecture-exact Linux `clock_nanosleep(2)` syscall numbers (`unistd_64.h:234`, `asm-generic/unistd.h:322`).
@When[arch == "x86_64"]
const SCHED_SYS_NR_CLOCK_NANOSLEEP: Int64 = 230
@When[arch == "aarch64"]
const SCHED_SYS_NR_CLOCK_NANOSLEEP: Int64 = 115

// Direct `@FastNative` (`gc-leaf-function`) binding to Layer 0a `cj_stack_pivot_call`
// (`packages/rt_asm/src/asm/{x86_64,aarch64}.cj`) so `handshakeOpExecuteOn` dispatches
// `@C` handshake closures with 0 `.c` shims and 0 `CJ_MCC_C2NStub` saferegion transitions
// while holding `targetLifecycleLock`.
@FastNative
foreign func cj_stack_pivot_call(
    newStackTop: UInt64,
    fnPtr: HandshakeClosureFn,
    arg0: CPointer<HandshakeTargetMutator>,
    arg1: CPointer<Unit>
): Unit

// ---------------------------------------------------------------------------
// Zero-Allocation Hardware Atomic & Fence Wrappers (backed by `rt_mem` / `rt_asm`)
// ---------------------------------------------------------------------------

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadU64(ptr: CPointer<UInt64>, order: Int32): UInt64 {
    return memAtomicLoadU64(ptr, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreU64(ptr: CPointer<UInt64>, val: UInt64, order: Int32): Unit {
    memAtomicStoreU64(ptr, val, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasBoolU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): Bool {
    return memAtomicCasBoolU64(ptr, expected, desired)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasValU64(ptr: CPointer<UInt64>, expected: UInt64, desired: UInt64): UInt64 {
    return memAtomicCasValU64(ptr, expected, desired)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicExchangeU64(ptr: CPointer<UInt64>, val: UInt64): UInt64 {
    return memAtomicExchangeU64(ptr, val)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchAddU64(ptr: CPointer<UInt64>, val: UInt64, order: Int32): UInt64 {
    let _ = order
    return memAtomicFetchAddU64(ptr, val)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func schedAtomicLoadPtr(ptr: CPointer<CPointer<Unit>>, order: Int32): CPointer<Unit> {
    let addr = memAtomicLoadU64(CPointer<UInt64>(ptr), order)
    return CPointer<Unit>(RawAddr.make(addr).toBytePtr())
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func schedAtomicStorePtr(ptr: CPointer<CPointer<Unit>>, val: CPointer<Unit>, order: Int32): Unit {
    memAtomicStoreU64(CPointer<UInt64>(ptr), UInt64(val.toUIntNative()), order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadI64(ptr: CPointer<Int64>, order: Int32): Int64 {
    return memAtomicLoadI64(ptr, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreI64(ptr: CPointer<Int64>, val: Int64, order: Int32): Unit {
    memAtomicStoreI64(ptr, val, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasBoolI64(ptr: CPointer<Int64>, expected: Int64, desired: Int64): Bool {
    return memAtomicCasBoolI64(ptr, expected, desired)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadU32(ptr: CPointer<UInt32>, order: Int32): UInt32 {
    return memAtomicLoadU32(ptr, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreU32(ptr: CPointer<UInt32>, val: UInt32, order: Int32): Unit {
    memAtomicStoreU32(ptr, val, order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicCasBoolU32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): Bool {
    return memAtomicCasBoolU32(ptr, expected, desired)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicLoadI32(ptr: CPointer<Int32>, order: Int32): Int32 {
    return Int32(memAtomicLoadU32(CPointer<UInt32>(ptr), order))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicStoreI32(ptr: CPointer<Int32>, val: Int32, order: Int32): Unit {
    memAtomicStoreU32(CPointer<UInt32>(ptr), UInt32(val), order)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchAddI32(ptr: CPointer<Int32>, val: Int32, order: Int32): Int32 {
    let _ = order
    return Int32(memAtomicFetchAddU32(CPointer<UInt32>(ptr), UInt32(val)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFetchSubI32(ptr: CPointer<Int32>, val: Int32, order: Int32): Int32 {
    let _ = order
    return Int32(memAtomicFetchSubU32(CPointer<UInt32>(ptr), UInt32(val)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func atomicFence(order: Int32): Unit {
    if (order == MEMORY_ORDER_ACQUIRE || order == MEMORY_ORDER_CONSUME) {
        memAtomicFenceAcquire()
    } else if (order == MEMORY_ORDER_RELEASE) {
        memAtomicFenceRelease()
    } else if (order == MEMORY_ORDER_ACQ_REL || order == MEMORY_ORDER_SEQ_CST) {
        memAtomicFenceSeqCst()
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func cpuPause(): Unit {
    asmCpuPause()
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func schedThreadYield(): Unit {
    sysSchedYield()
}

// Invokes `fn(target, ctx)` via Layer 0a `cj_stack_pivot_call` 128 bytes below current
// hardware SP (`asmReadSp()`), preserving caller stack frame (`push rbp` / `stp x29,x30`
// occupies <= 32 bytes) with zero `.c` shims and zero `CJ_MCC_C2NStub` relocations.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func schedInvokeClosure(
    fn: HandshakeClosureFn,
    target: CPointer<HandshakeTargetMutator>,
    ctx: CPointer<Unit>
): Unit {
    let pivotSp = (asmReadSp() - 128u64) & (!15u64)
    unsafe { cj_stack_pivot_call(pivotSp, fn, target, ctx) }
}

@When[os == "Linux"]
var g_vdsoClock = 0u64

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedSetVdsoClock(fn: UInt64): UInt64 {
    atomicStoreU64(unsafe { CPointer<UInt64>(inout g_vdsoClock) }, fn, MEMORY_ORDER_RELEASE)
    return fn
}

// A missing vDSO, early startup or a failed clock call falls back to the PAL.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func schedMonotonicNanos(): Int64 {
    var ts = KernelTimespec()
    @When[os == "Linux"]
    let fn = atomicLoadU64(unsafe { CPointer<UInt64>(inout g_vdsoClock) }, MEMORY_ORDER_ACQUIRE)
    @When[os != "Linux"]
    let fn = 0u64
    if (fn != 0u64) {
        let clock = CFunc<(Int32, CPointer<KernelTimespec>) -> Int32>(
            unsafe { CPointer<Unit>(CPointer<UInt8>() + Int64(fn)) })
        if (unsafe { clock(Int32(SYS_CLOCK_MONOTONIC), CPointer<KernelTimespec>(inout ts)) } == 0i32) {
            return ts.tvSec * 1000000000 + ts.tvNsec
        }
    }
    let nullTs = CPointer<KernelTimespec>()
    let raw = unsafe {
        asmSyscall6(
            SYS_NR_CLOCK_GETTIME,
            Int64(SYS_CLOCK_MONOTONIC),
            Int64(CPointer<KernelTimespec>(inout ts).toUIntNative()),
            Int64(nullTs.toUIntNative()),
            Int64(nullTs.toUIntNative()),
            0,
            0
        )
    }
    if (SysResult.make(raw).isErr()) {
        return 0
    }
    return ts.tvSec * 1000000000 + ts.tvNsec
}

// Direct kernel `clock_nanosleep(CLOCK_MONOTONIC, 0, &req, &rem)` via inline `asmSyscall6`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func schedSleepNanos(ns: Int64): Unit {
    if (ns <= 0) {
        return
    }
    var req = KernelTimespec.fromNanos(UInt64(ns))
    var rem = KernelTimespec()
    let flagsZero = CPointer<KernelTimespec>()
    let raw = unsafe {
        asmSyscall6(
            SCHED_SYS_NR_CLOCK_NANOSLEEP,
            Int64(SYS_CLOCK_MONOTONIC),
            Int64(flagsZero.toUIntNative()),
            Int64(CPointer<KernelTimespec>(inout req).toUIntNative()),
            Int64(CPointer<KernelTimespec>(inout rem).toUIntNative()),
            0,
            0
        )
    }
    let _ = SysResult.make(raw)
}

// ---------------------------------------------------------------------------
// HotSpot SpinYield (`hotspot/share/utilities/spinYield.hpp:35-70`,
// `wt_007_rt_int/runtime/src/Mutator/FilterQueue.h:11-66`):
// Bounded CPU pause, then OS yield, then short sleep for contended CAS/locks.
// ---------------------------------------------------------------------------

public const SPIN_YIELD_DEFAULT_SPIN_LIMIT: UInt32 = 4096
public const SPIN_YIELD_DEFAULT_YIELD_LIMIT: UInt32 = 64
public const SPIN_YIELD_DEFAULT_SLEEP_NS: Int64 = 1000

@C
public struct SpinYield {
    public var spins: UInt32 = 0
    public var yields: UInt32 = 0
    public var spinLimit: UInt32 = SPIN_YIELD_DEFAULT_SPIN_LIMIT
    public var yieldLimit: UInt32 = SPIN_YIELD_DEFAULT_YIELD_LIMIT
    public var sleepNs: Int64 = SPIN_YIELD_DEFAULT_SLEEP_NS
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func spinYieldMake(isMp: Bool, spinLimit: UInt32, yieldLimit: UInt32, sleepNs: Int64): SpinYield {
    var sy = SpinYield()
    sy.spins = 0
    sy.yields = 0
    // HotSpot os.hpp:327-336 / FilterQueue.h:19: zero spin budget on UP.
    sy.spinLimit = if (isMp) { spinLimit } else { 0 }
    sy.yieldLimit = yieldLimit
    sy.sleepNs = sleepNs
    return sy
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func spinYieldWait(sy: SpinYield): SpinYield {
    var cur = sy
    if (cur.spins < cur.spinLimit) {
        cur.spins = cur.spins + 1
        asmCpuPause()
    } else if (cur.yields < cur.yieldLimit) {
        cur.yields = cur.yields + 1
        sysSchedYield()
    } else {
        schedSleepNanos(cur.sleepNs)
    }
    return cur
}

// ---------------------------------------------------------------------------
// Zero-allocation 4-byte TTAS SpinMutex (replaces 40-byte glibc `std::mutex`
// on short-hold runtime critical sections such as `HandshakeState::lock_` and
// `Mutator::LockLifecycle`).
// ---------------------------------------------------------------------------

@C
public struct RawSpinMutex {
    public var locked: UInt32 = 0
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawMutexTryLock(mtx: CPointer<RawSpinMutex>): Bool {
    let statePtr = CPointer<UInt32>(mtx)
    if (memAtomicLoadU32(statePtr, MEMORY_ORDER_RELAXED) != 0u32) {
        return false
    }
    return memAtomicCasBoolU32(statePtr, 0u32, 1u32)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rawMutexLock(mtx: CPointer<RawSpinMutex>): Unit {
    let statePtr = CPointer<UInt32>(mtx)
    if (rawMutexTryLock(mtx)) {
        return
    }
    var sy = spinYieldMake(
        true,
        SPIN_YIELD_DEFAULT_SPIN_LIMIT,
        SPIN_YIELD_DEFAULT_YIELD_LIMIT,
        SPIN_YIELD_DEFAULT_SLEEP_NS
    )
    while (true) {
        if (memAtomicLoadU32(statePtr, MEMORY_ORDER_RELAXED) == 0u32) {
            if (memAtomicCasBoolU32(statePtr, 0u32, 1u32)) {
                return
            }
        }
        sy = spinYieldWait(sy)
    }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func rawMutexUnlock(mtx: CPointer<RawSpinMutex>): Unit {
    let statePtr = CPointer<UInt32>(mtx)
    memAtomicStoreU32(statePtr, 0u32, MEMORY_ORDER_RELEASE)
}
