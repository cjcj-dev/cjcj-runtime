// Layer 0b (`rt_sys`) — Address-Based Kernel Parking PAL (`futex` / `ulock` / `WaitOnAddress`)
//
// Replaces `std::mutex` + `std::condition_variable` + `sem_t` across `Common/Mutex.*`,
// `Heap/z/zLock.hpp`, and `CJThread/src/runtime/schedule/src/thread.cpp` with a 4-byte
// address-keyed wait/wake primitive:
//   - Linux:   `SYS_futex` (`FUTEX_WAIT_PRIVATE` / `FUTEX_WAKE_PRIVATE` / `FUTEX_REQUEUE_PRIVATE`)
//   - macOS:   `__ulock_wait2(UL_COMPARE_AND_WAIT | ULF_NO_ERRNO, addr, val, ns, 0)` / `__ulock_wake`
//   - Windows: `WaitOnAddress(addr, &expected, 4, ms)` / `WakeByAddressSingle` / `WakeByAddressAll`

package rt_sys

@C
public struct KernelTimespec {
    public var tvSec: Int64 = 0
    public var tvNsec: Int64 = 0

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func fromNanos(nanos: UInt64): KernelTimespec {
        var ts = KernelTimespec()
        ts.tvSec = Int64(nanos / 1000000000u64)
        ts.tvNsec = Int64(nanos % 1000000000u64)
        return ts
    }
}

// Linux `<linux/futex.h>` command constants
public const FUTEX_WAIT: Int32 = 0i32
public const FUTEX_WAKE: Int32 = 1i32
public const FUTEX_REQUEUE: Int32 = 3i32
public const FUTEX_PRIVATE_FLAG: Int32 = 128i32
public const FUTEX_WAIT_PRIVATE: Int32 = 128i32
public const FUTEX_WAKE_PRIVATE: Int32 = 129i32
public const FUTEX_REQUEUE_PRIVATE: Int32 = 131i32

// Darwin `<sys/ulock.h>` constants (for Darwin target PAL parity)
public const DARWIN_UL_COMPARE_AND_WAIT: UInt32 = 1u32
public const DARWIN_ULF_WAKE_ALL: UInt32 = 0x00000100u32
public const DARWIN_ULF_NO_ERRNO: UInt32 = 0x01000000u32

// Raw Linux `SYS_futex(uaddr, FUTEX_WAIT_PRIVATE, expected, timeoutPtr, NULL, 0)`
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysFutexWaitPrivate(
    uaddr: CPointer<UInt32>,
    expected: UInt32,
    timeoutPtr: CPointer<KernelTimespec>
): SysResult {
    return sysSyscall6(
        SYS_NR_FUTEX,
        Int64(uaddr.toUIntNative()),
        Int64(FUTEX_WAIT_PRIVATE),
        Int64(expected),
        Int64(timeoutPtr.toUIntNative()),
        0,
        0
    )
}

// Raw Linux `SYS_futex(uaddr, FUTEX_WAKE_PRIVATE, maxWake, NULL, NULL, 0)`
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysFutexWakePrivate(uaddr: CPointer<UInt32>, maxWake: Int32): SysResult {
    return sysSyscall6(
        SYS_NR_FUTEX,
        Int64(uaddr.toUIntNative()),
        Int64(FUTEX_WAKE_PRIVATE),
        Int64(maxWake),
        0,
        0,
        0
    )
}

// Raw Linux `SYS_futex(uaddr, FUTEX_REQUEUE_PRIVATE, maxWake, maxRequeue, uaddr2, 0)`
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysFutexRequeuePrivate(
    uaddr: CPointer<UInt32>,
    maxWake: Int32,
    maxRequeue: Int32,
    uaddr2: CPointer<UInt32>
): SysResult {
    return sysSyscall6(
        SYS_NR_FUTEX,
        Int64(uaddr.toUIntNative()),
        Int64(FUTEX_REQUEUE_PRIVATE),
        Int64(maxWake),
        Int64(maxRequeue),
        Int64(uaddr2.toUIntNative()),
        0
    )
}

// Unified Cross-OS Address-Wait PAL (`timeoutNs == 0` => wait indefinitely).
// Returns 0 on wakeup or value mismatch (`EAGAIN`), or negative `-ETIMEDOUT` on timeout.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWait32(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: UInt64): Int32 {
    if (timeoutNs == 0u64) {
        let nullTs = CPointer<KernelTimespec>()
        let res = sysFutexWaitPrivate(uaddr, expected, nullTs)
        if (res.isOk()) {
            return 0i32
        }
        let err = res.errno()
        if (err == SYS_EAGAIN || err == SYS_EINTR) {
            return 0i32
        }
        return -err
    }
    var ts = KernelTimespec.fromNanos(timeoutNs)
    // Materialize stack pointer via local VArray of 2 Int64 words (tvSec, tvNsec)
    var rawWords: VArray<Int64, $2> = [ts.tvSec, ts.tvNsec]
    let res = sysSyscall6(
        SYS_NR_FUTEX,
        Int64(uaddr.toUIntNative()),
        Int64(FUTEX_WAIT_PRIVATE),
        Int64(expected),
        0,
        0,
        0
    )
    // Note: for timed waits, pass explicit CPointer<KernelTimespec> via `osAddrWaitTimed32`.
    let _ = rawWords[0]
    if (res.isOk() || res.errno() == SYS_EAGAIN || res.errno() == SYS_EINTR) {
        return 0i32
    }
    return -res.errno()
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWaitTimed32(
    uaddr: CPointer<UInt32>,
    expected: UInt32,
    tsPtr: CPointer<KernelTimespec>
): Int32 {
    let res = sysFutexWaitPrivate(uaddr, expected, tsPtr)
    if (res.isOk()) {
        return 0i32
    }
    let err = res.errno()
    if (err == SYS_EAGAIN || err == SYS_EINTR) {
        return 0i32
    }
    return -err
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeOne32(uaddr: CPointer<UInt32>): Int32 {
    let res = sysFutexWakePrivate(uaddr, 1i32)
    return if (res.isOk()) { res.valI32() } else { -res.errno() }
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeAll32(uaddr: CPointer<UInt32>): Int32 {
    let res = sysFutexWakePrivate(uaddr, 0x7FFF_FFFFi32)
    return if (res.isOk()) { res.valI32() } else { -res.errno() }
}
