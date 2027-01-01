// Darwin address waits: `__ulock` on macOS and a pthread condition table on iOS,
// where the App Store rejects private symbols.

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// Address Parking PAL (macOS `__ulock_wait2` / iOS App-Store-Safe Condvar Table)
// =============================================================================

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWait32(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: UInt64): Int32 {
    let r = unsafe {
        __ulock_wait2(
            DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_NO_ERRNO,
            UInt64(uaddr.toUIntNative()),
            UInt64(expected),
            timeoutNs,
            0u64
        )
    }
    if (r >= 0i32 || r == -SYS_EINTR || r == -DARWIN_EAGAIN || r == -SYS_EAGAIN) {
        return 0i32
    }
    if (r == -DARWIN_ETIMEDOUT) {
        return -SYS_ETIMEDOUT
    }
    return -darwinNormalizeErrno(-r)
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeOne32(uaddr: CPointer<UInt32>): Int32 {
    // EINTR means the wake was not delivered. Callers do not retry, so do it here.
    while (true) {
        let r = unsafe {
            __ulock_wake(
                DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_NO_ERRNO,
                UInt64(uaddr.toUIntNative()),
                0u64
            )
        }
        if (r != -SYS_EINTR) {
            return if (r >= 0i32) { r } else { 0i32 }
        }
    }
    return 0i32
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeAll32(uaddr: CPointer<UInt32>): Int32 {
    // EINTR means the wake was not delivered. Callers do not retry, so do it here.
    while (true) {
        let r = unsafe {
            __ulock_wake(
                DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_WAKE_ALL | DARWIN_ULF_NO_ERRNO,
                UInt64(uaddr.toUIntNative()),
                0u64
            )
        }
        if (r != -SYS_EINTR) {
            return if (r >= 0i32) { r } else { 0i32 }
        }
    }
    return 0i32
}

// iOS App-Store-safe 64-bucket striped wait table (zero private `__ulock_*` symbols!).
// Each bucket = 128 bytes: `pthread_mutex_t` (64B @ +0) + `pthread_cond_t` (48B @ +64) + 16B pad.
// Total = 64 * 128 = 8192 bytes (mapped once via anonymous mmap and published with atomic CAS).
@When[os == "iOS"]
const IOS_FUTEX_BUCKETS: UInt64 = 64u64
@When[os == "iOS"]
const IOS_FUTEX_BUCKET_STRIDE: UInt64 = 128u64
@When[os == "iOS"]
const IOS_FUTEX_COND_OFF: UInt64 = 64u64
@When[os == "iOS"]
const IOS_FUTEX_TABLE_BYTES: UInt64 = 16384u64

@When[os == "iOS"]
var g_iosFutexTable: UInt64 = 0u64

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func iosFutexTable(): UInt64 {
    let slotPtr = unsafe { CPointer<UInt64>(inout g_iosFutexTable) }
    let existing = asmAtomicLoadU64(slotPtr, 2i32)
    if (existing != 0u64) { return existing }
    let mem = vmemCommitAnon(IOS_FUTEX_TABLE_BYTES)
    if (mem == 0u64) { return 0u64 }
    let nullAttr = CPointer<UInt8>()
    var i = 0u64
    while (i < IOS_FUTEX_BUCKETS) {
        let b = mem + i * IOS_FUTEX_BUCKET_STRIDE
        let _ = unsafe { pthread_mutex_init(darwinBytePtr(b), nullAttr) }
        let _ = unsafe { pthread_cond_init(darwinBytePtr(b + IOS_FUTEX_COND_OFF), nullAttr) }
        i = i + 1u64
    }
    let prev = asmAtomicCasU64(slotPtr, 0u64, mem)
    if (prev == 0u64) { return mem }
    let _ = vmemRelease(mem, IOS_FUTEX_TABLE_BYTES)
    return prev
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func iosFutexBucket(table: UInt64, uaddr: UInt64): UInt64 {
    // Fibonacci hash of 4-byte-aligned address into [0, 63].
    let h = ((uaddr >> 2u64) * 0x9E37_79B9_7F4A_7C15u64) >> 58u64
    return table + (h & (IOS_FUTEX_BUCKETS - 1u64)) * IOS_FUTEX_BUCKET_STRIDE
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWait32(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: UInt64): Int32 {
    let tbl = iosFutexTable()
    if (tbl == 0u64) {
        sysSchedYield()
        return 0i32
    }
    let bucket = iosFutexBucket(tbl, UInt64(uaddr.toUIntNative()))
    let mtx = darwinBytePtr(bucket)
    let cond = darwinBytePtr(bucket + IOS_FUTEX_COND_OFF)
    let _ = unsafe { pthread_mutex_lock(mtx) }
    var rc = 0i32
    if (asmAtomicLoadU32(uaddr, 2i32) == expected) {
        if (timeoutNs == 0u64) {
            let _ = unsafe { pthread_cond_wait(cond, mtx) }
        } else {
            var absTs = KernelTimespec()
            let _ = unsafe { clock_gettime(DARWIN_CLOCK_REALTIME, CPointer<KernelTimespec>(inout absTs)) }
            let addSec = timeoutNs / 1_000_000_000u64
            let addNsec = timeoutNs % 1_000_000_000u64
            let curNsec = if (absTs.tvNsec > 0) { UInt64(absTs.tvNsec) } else { 0u64 }
            let totalNsec = curNsec + addNsec
            let carrySec = totalNsec / 1_000_000_000u64
            absTs.tvNsec = Int64(totalNsec % 1_000_000_000u64)
            let totalAddSec = addSec + carrySec
            let baseSec = if (absTs.tvSec > 0) { absTs.tvSec } else { 0 }
            let maxRemSec = UInt64(0x7FFF_FFFF_FFFF_FFFFi64 - baseSec)
            if (totalAddSec >= maxRemSec) {
                absTs.tvSec = 0x7FFF_FFFF_FFFF_FFFFi64
            } else {
                absTs.tvSec = baseSec + Int64(totalAddSec)
            }
            let waitRc = unsafe { pthread_cond_timedwait(cond, mtx, CPointer<KernelTimespec>(inout absTs)) }
            if (waitRc == DARWIN_ETIMEDOUT) {
                rc = -SYS_ETIMEDOUT
            }
        }
    }
    let _ = unsafe { pthread_mutex_unlock(mtx) }
    return rc
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWakeOne32(uaddr: CPointer<UInt32>): Int32 {
    // Different addresses share a condition variable. A signal can pick
    // an unrelated waiter and leave the intended worker asleep forever.
    return osAddrWakeAll32(uaddr)
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWakeAll32(uaddr: CPointer<UInt32>): Int32 {
    let tbl = iosFutexTable()
    if (tbl == 0u64) { return 0i32 }
    let bucket = iosFutexBucket(tbl, UInt64(uaddr.toUIntNative()))
    let mtx = darwinBytePtr(bucket)
    let cond = darwinBytePtr(bucket + IOS_FUTEX_COND_OFF)
    let _ = unsafe { pthread_mutex_lock(mtx) }
    let _ = unsafe { pthread_cond_broadcast(cond) }
    let _ = unsafe { pthread_mutex_unlock(mtx) }
    return 1i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWaitTimed32(uaddr: CPointer<UInt32>, expected: UInt32,
    tsPtr: CPointer<KernelTimespec>): Int32 {
    let ts = unsafe { tsPtr.read() }
    if (ts.tvSec < 0 || ts.tvNsec < 0 || ts.tvNsec >= 1_000_000_000) {
        return -SYS_EINVAL
    }
    if (ts.tvSec == 0 && ts.tvNsec == 0) {
        return -SYS_ETIMEDOUT
    }
    let sec = UInt64(ts.tvSec)
    let nsec = UInt64(ts.tvNsec)
    let maxSec = !0u64 / 1_000_000_000u64
    let timeoutNs = if (sec > maxSec) {
        !0u64
    } else {
        let secNs = sec * 1_000_000_000u64
        if (nsec >= !0u64 - secNs) { !0u64 } else { secNs + nsec }
    }
    return osAddrWait32(uaddr, expected, timeoutNs)
}
