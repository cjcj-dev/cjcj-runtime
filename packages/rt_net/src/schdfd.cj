// Layer 3e (`rt_net`) — Pure-Cangjie `SchdfdManager` & Per-FD Readiness State Machine
//
// Replaces C++ `CJThread/src/aio/schdfd/src/schdfd.cpp` (1024 LOC) with a
// zero-allocation, off-heap paged fd table wired directly onto `rt_sched`
// (`schedLiveSchdpoll*` + `schedLiveTimer*`) and `net_pal` (`netPalWaitFdReady`).
//
// Every function is `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`.

package rt_net

@When[os == "Windows"]
import rt_sys.{SysResult, SYS_ETIMEDOUT}
@When[os == "Windows"]
import rt_mem.rawMemZero
@When[os == "Windows"]
import rt_sched.{schedWinAwait, schedWinOverlapped, schedLiveTimerSleep}
import rt_sys.{vmemCommitAnon, vmemRelease, sysSchedYield}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    futexMutexTryLock,
    futexMutexLock,
    futexMutexUnlock,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasValU64,
    atomicFetchSubU64, atomicFetchOrU32, atomicFetchAndU32,
    atomicExchangeU64
}
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}
import rt_sched.{
    schedLiveIsActive, schedCanBrieflyPoll, schedMonotonicNanos,
    schedLiveCJThreadGetHandle,
    schedLiveGetCJThreadScheduler,
    SCHDFD_L2_BITS, SCHDFD_ENTRY_BYTES, SCHDFD_POLL_OFF,
    schedSocketPollAdd, schedSocketPollConsume, schedSocketPollCancel,
    schedLiveSchdpollDel,
    schedSocketPollWait,
    schedLiveCJThreadAddBatch,
    schedArmDeadline, schedArmDeadlineAt, SCHDFD_READ_TIMER, SCHDFD_WRITE_TIMER,
    schedDrainDeadline, schedOnWorker, schedLiveWaitqueuePark, schedLiveWaitqueueWakeOne,
    schedLiveWaitqueueGetWaitNum
}

// =============================================================================
// 1. Exact Error Codes & Constants (`schdfd_impl.h`)
// =============================================================================

public const ERRNO_SCHDFD_INIT_RESOURCE_FAILED: Int32 = 0x10100000i32
public const ERRNO_SCHDFD_FD_OVERLIMIT: Int32 = 0x10100001i32
public const ERRNO_SCHDFD_FD_REGISTED: Int32 = 0x10100002i32
public const ERRNO_SCHDFD_SCHDPOLL_ADD_FAILED: Int32 = 0x10100003i32
public const ERRNO_SCHDFD_FD_CLOSING: Int32 = 0x10100004i32
public const ERRNO_SCHDFD_MISUSED: Int32 = 0x10100005i32
public const ERRNO_SCHDFD_TIMEOUT: Int32 = 0x10100006i32
public const ERRNO_SCHDFD_NOT_ADD_NETPOLL: Int32 = 0x10100007i32

public const SCHDFD_EV_READ: Int32 = 0i32
public const SCHDFD_EV_WRITE: Int32 = 1i32

public const SCHDFD_CLOSING_BIT: UInt64 = 1u64 << 63u64
const SCHDFD_NETPOLL_UNADDED: UInt32 = 0u32
const SCHDFD_NETPOLL_ADDED: UInt32 = 1u32
const SCHDFD_NETPOLL_ADDING = 2u32

// Anonymous mappings are demand-zero. Publish once, never move or reclaim
// a published leaf, and leave untouched directory/leaf pages nonresident.
const SCHDFD_L1_COUNT = 2048u64
const SCHDFD_L1_BYTES = SCHDFD_L1_COUNT * 8u64
const SCHDFD_L2_COUNT = 1u64 << SCHDFD_L2_BITS
public const SCHDFD_MAX_FD: Int32 = 2_097_151i32

// Per-fd `SchdfdEntry` (320 bytes, 8B-aligned):
//   refAndClosing@0 (UInt64 atomic: bit63=closing, bits0..62=refcnt)
//   pd@8            (UInt64 atomic: SchdpollDesc*)
//   reserved@16..31 (former timer handles)
//   readLock@32     (FutexMutex = 4B)
//   writeLock@36    (FutexMutex = 4B)
//   npState@40      (UInt32 atomic: 0=unadded, 1=added)
//   timedOutMask@44 (UInt32 atomic: bit0=readTimeout, bit1=writeTimeout)
//   fdVal@48        (Int32)
//   active@52       (UInt32 atomic: generation + 0=free, 1=live, 2=initializing/draining)
//   sch@56          (UInt64: owning ScheduleHandle when registered in M:N)
const FD_OFF_REF: UInt64 = 0u64
const FD_OFF_PD: UInt64 = 8u64
const FD_OFF_RLOCK: UInt64 = 32u64
const FD_OFF_WLOCK: UInt64 = 36u64
const FD_OFF_NPSTATE: UInt64 = 40u64
const FD_OFF_TMOMASK: UInt64 = 44u64
const FD_OFF_FDVAL: UInt64 = 48u64
const FD_LIVE = 1u32
const FD_BUSY = 2u32
const FD_STATE_MASK = 3u32
const FD_OFF_ACTIVE: UInt64 = 52u64
const FD_OFF_SCH: UInt64 = 56u64
// One scheduler wait queue per direction. The futex remains the lock
// shared by managed and foreign callers.
// Close waits here until all holders (including parked kernel I/O) have
// released the entry. Only then may close(2) make the number reusable.
const FD_CLOSE_QUEUE = 128u64
// Embedded read and write TimerNodes occupy bytes 192..319.
// Inline SchdpollDesc@160: flags, read waiter, write waiter, generation cookie.
const FD_L2_PAGE_BYTES: UInt64 = SCHDFD_L2_COUNT * SCHDFD_ENTRY_BYTES

// Global zero-initialized `.bss` L1 directory pointer
public var g_schdfdL1Dir: UInt64 = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func netU32Ptr(addr: UInt64): CPointer<UInt32> {
    return unsafe { CPointer<UInt32>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func netU64Ptr(addr: UInt64): CPointer<UInt64> {
    return unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func netMutexPtr(addr: UInt64): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ensureSchdfdL1(): UInt64 {
    let slot = unsafe { CPointer<UInt64>(inout g_schdfdL1Dir) }
    let cur = atomicLoadAcquireU64(slot)
    if (cur != 0u64) { return cur }
    let fresh = vmemCommitAnon(SCHDFD_L1_BYTES)
    if (fresh == 0u64) { return 0u64 }
    let prev = atomicCasValU64(slot, 0u64, fresh)
    if (prev == 0u64) { return fresh }
    let _ = vmemRelease(fresh, SCHDFD_L1_BYTES)
    return prev
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func getSchdfdEntry(fd: Int32, create: Bool): UInt64 {
    if (fd < 0i32 || fd > SCHDFD_MAX_FD) { return 0u64 }
    let l1 = if (create) { ensureSchdfdL1() } else { atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_schdfdL1Dir) }) }
    if (l1 == 0u64) { return 0u64 }
    let idx1 = UInt64(fd) >> SCHDFD_L2_BITS
    let idx2 = UInt64(fd) & (SCHDFD_L2_COUNT - 1u64)
    let l2Slot = netU64Ptr(l1 + idx1 * 8u64)
    var l2 = atomicLoadAcquireU64(l2Slot)
    if (l2 == 0u64) {
        if (!create) { return 0u64 }
        let fresh = vmemCommitAnon(FD_L2_PAGE_BYTES)
        if (fresh == 0u64) { return 0u64 }
        let prev = atomicCasValU64(l2Slot, 0u64, fresh)
        if (prev == 0u64) {
            l2 = fresh
        } else {
            let _ = vmemRelease(fresh, FD_L2_PAGE_BYTES)
            l2 = prev
        }
    }
    return l2 + idx2 * SCHDFD_ENTRY_BYTES
}

// =============================================================================
// 2. Timer Timeout Callback Trampolines (for live M:N scheduler mode)
// =============================================================================

// Only the caller that claimed PENDING -> READY may enqueue the waiter.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdWake(pd: UInt64, ev: Int32, closing: Bool): Unit {
    var task = schedSocketPollCancel(pd, ev, closing)
    if (task != 0u64) {
        let ptr = UInt64(unsafe { CPointer<UInt64>(inout task).toUIntNative() })
        let _ = schedLiveCJThreadAddBatch(ptr, 1u32)
    }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netTrampReadTimeout(entry: UInt64): UInt64 {
    if (entry == 0u64) { return 0u64 }
    let maskPtr = netU32Ptr(entry + FD_OFF_TMOMASK)
    let _ = atomicFetchOrU32(maskPtr, 1u32)
    let pd = atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_PD))
    if (pd != 0u64) {
        schdfdWake(pd, SCHDFD_EV_READ, false)
    }
    return 0u64
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netTrampWriteTimeout(entry: UInt64): UInt64 {
    if (entry == 0u64) { return 0u64 }
    let maskPtr = netU32Ptr(entry + FD_OFF_TMOMASK)
    let _ = atomicFetchOrU32(maskPtr, 2u32)
    let pd = atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_PD))
    if (pd != 0u64) {
        schdfdWake(pd, SCHDFD_EV_WRITE, false)
    }
    return 0u64
}

// =============================================================================
// 3. Public `CJ_Schdfd*` API
// =============================================================================

// CJ_SchdfdInit takes the old layer and line indices. Our table allocates
// leaves lazily at registration, independently of that partitioning.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netInitSchdfdTable(_: Int32, _: Int32): Int32 { return netSchdfdInit() }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdInit(): Int32 {
    return if (ensureSchdfdL1() != 0u64) { 0i32 } else { ERRNO_SCHDFD_INIT_RESOURCE_FAILED }
}

// `CJ_SchdfdRegister`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdRegister(fd: Int32): Int32 {
    return registerEntry(fd, false)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func registerEntry(fd: Int32, attach: Bool): Int32 {
    if (fd < 0i32 || fd > SCHDFD_MAX_FD) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    let entry = getSchdfdEntry(fd, true)
    if (entry == 0u64) { return ERRNO_SCHDFD_INIT_RESOURCE_FAILED }
    let actPtr = netU32Ptr(entry + FD_OFF_ACTIVE)
    let gen = atomicLoadAcquireU32(actPtr)
    if ((gen & FD_STATE_MASK) != 0u32 || atomicCasValU32(actPtr, gen, gen | FD_BUSY) != gen) {
        return ERRNO_SCHDFD_FD_REGISTED
    }
    rawWriteU32(entry + FD_OFF_FDVAL, UInt32(fd))
    atomicStoreReleaseU64(netU64Ptr(entry + FD_OFF_PD), 0u64)
    atomicStoreReleaseU32(netU32Ptr(entry + FD_OFF_NPSTATE), SCHDFD_NETPOLL_UNADDED)
    atomicStoreReleaseU32(netU32Ptr(entry + FD_OFF_TMOMASK), 0u32)
    rawWriteU64(entry + FD_OFF_SCH, schedLiveGetCJThreadScheduler())
    futexMutexInit(netMutexPtr(entry + FD_OFF_RLOCK))
    futexMutexInit(netMutexPtr(entry + FD_OFF_WLOCK))
    if (attach) {
        let rc = attachEntry(entry, fd)
        if (rc != 0i32) {
            // Retire the generation on rollback so any kevent harvested before
            // a partial EV_ADD failure (e.g. Darwin kqWatch) cannot match a
            // subsequent registration on the same fd slot.
            atomicStoreReleaseU32(actPtr, gen + 4u32)
            return rc
        }
    }
    atomicStoreReleaseU64(netU64Ptr(entry + FD_OFF_REF), 1u64)
    atomicStoreReleaseU32(actPtr, gen | FD_LIVE)
    return 0i32
}

// `CJ_SchdfdNetpollAdd`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdNetpollAdd(fd: Int32): Int32 {
    let entry = getSchdfdEntry(fd, false)
    let rc = schdfdPin(entry)
    if (rc != 0i32) { return rc }
    let result = attachEntry(entry, fd)
    schdfdDropRef(entry)
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func attachEntry(entry: UInt64, fd: Int32): Int32 {
    let npPtr = netU32Ptr(entry + FD_OFF_NPSTATE)
    while (true) {
        let prev = atomicCasValU32(npPtr, SCHDFD_NETPOLL_UNADDED, SCHDFD_NETPOLL_ADDING)
        if (prev == SCHDFD_NETPOLL_ADDED) { return 0i32 }
        if (prev == SCHDFD_NETPOLL_UNADDED) { break }
        sysSchedYield()
    }
    // Attach to live M:N epoll when a CJThread scheduler is running;
    // in standalone mode (no M:N scheduler created), mark added and wait via `netPalWaitFdReady`.
    if (schedLiveIsActive() && schedLiveGetCJThreadScheduler() != 0u64) {
        let gen = atomicLoadAcquireU32(netU32Ptr(entry + FD_OFF_ACTIVE)) & !FD_STATE_MASK
        let dir = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_schdfdL1Dir) })
        let pd = schedSocketPollAdd(fd, entry + SCHDFD_POLL_OFF, gen, dir)
        if (pd == 0u64) {
            atomicStoreReleaseU32(npPtr, SCHDFD_NETPOLL_UNADDED)
            return ERRNO_SCHDFD_SCHDPOLL_ADD_FAILED
        }
        atomicStoreReleaseU64(netU64Ptr(entry + FD_OFF_PD), pd)
        rawWriteU64(entry + FD_OFF_SCH, schedLiveGetCJThreadScheduler())
    }
    atomicStoreReleaseU32(npPtr, SCHDFD_NETPOLL_ADDED)
    return 0i32
}

// `CJ_SchdfdRegisterAndNetpollAdd`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdRegisterAndNetpollAdd(fd: Int32): Int32 {
    return registerEntry(fd, true)
}

// `CJ_SchdfdPdPut`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdPdPut(fd: Int32, pd: UInt64): Int32 {
    let entry = getSchdfdEntry(fd, false)
    let rc = schdfdPin(entry)
    if (rc != 0i32) { return rc }
    atomicStoreReleaseU64(netU64Ptr(entry + FD_OFF_PD), pd)
    schdfdDropRef(entry)
    return 0i32
}

// `CJ_SchdfdPdRemove`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdPdRemove(fd: Int32): UInt64 {
    let entry = getSchdfdEntry(fd, false)
    if (schdfdPin(entry) != 0i32) { return 0u64 }
    let pd = atomicExchangeU64(netU64Ptr(entry + FD_OFF_PD), 0u64)
    schdfdDropRef(entry)
    return pd
}

// The native SchdfdWakeall entry takes the descriptor record already
// owned by its caller. WakeallFd below is the separate fd-based API.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netWakeSchdfdEntry(record: CPointer<Unit>): Unit {
    if (!record.isNull()) { closeEntry(UInt64(record.toUIntNative())) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdWakeAll(fd: Int32): UInt64 {
    let entry = getSchdfdEntry(fd, false)
    if (schdfdPin(entry) == 0i32) {
        closeEntry(entry)
        schdfdDropRef(entry)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func closeEntry(entry: UInt64): Unit {
    // Mark closing so any waiter wakes with `ERRNO_SCHDFD_FD_CLOSING`
    let refPtr = netU64Ptr(entry + FD_OFF_REF)
    while (true) {
        let old = atomicLoadAcquireU64(refPtr)
        if ((old & SCHDFD_CLOSING_BIT) != 0u64) { return }
        if (atomicCasValU64(refPtr, old, old | SCHDFD_CLOSING_BIT) == old) { break }
    }
    if ((atomicLoadAcquireU64(refPtr) & !SCHDFD_CLOSING_BIT) > 1u64) {
        signalRingCloseForFd(Int32(rawReadU32(entry + FD_OFF_FDVAL)))
    }
    // The waiter owns its embedded deadline through unlock. Wake it and
    // let it drain any in-flight callback before dropping its reference.
    let pd = atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_PD))
    if (pd != 0u64) {
        schdfdWake(pd, SCHDFD_EV_READ, true)
        schdfdWake(pd, SCHDFD_EV_WRITE, true)
    }
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdDrained(entry: UInt64): UInt64 {
    let refs = atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & !SCHDFD_CLOSING_BIT
    return if (refs <= 1u64) { 1u64 } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdDropRef(entry: UInt64): Unit {
    let prev = atomicFetchSubU64(netU64Ptr(entry + FD_OFF_REF), 1u64)
    if (prev == (SCHDFD_CLOSING_BIT | 2u64)) {
        let _ = schedLiveWaitqueueWakeOne(entry + FD_CLOSE_QUEUE, 0u64, 0u64)
    }
}

// `CJ_SchdfdDeregister`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdDeregister(fd: Int32): Int32 {
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64) { return ERRNO_SCHDFD_MISUSED }
    let active = netU32Ptr(entry + FD_OFF_ACTIVE)
    let live = atomicLoadAcquireU32(active)
    let gen = live & !FD_STATE_MASK
    if ((live & FD_STATE_MASK) != FD_LIVE || atomicCasValU32(active, live, gen | FD_BUSY) != live) {
        return ERRNO_SCHDFD_MISUSED
    }
    closeEntry(entry)
    let check: CFunc<(UInt64) -> UInt64> = schdfdDrained
    while (unsafe { schdfdDrained(entry) } == 0u64) {
        if (schedOnWorker()) {
            let _ = schedLiveWaitqueuePark(entry + FD_CLOSE_QUEUE, 0x7fff_ffff_ffff_ffffi64,
                UInt64(CPointer<Unit>(check).toUIntNative()), entry, false)
        } else {
            let token = syncEnterSaferegion()
            sysSchedYield()
            syncLeaveSaferegion(token)
        }
    }
    let pd = atomicExchangeU64(netU64Ptr(entry + FD_OFF_PD), 0u64)
    let npState = atomicLoadAcquireU32(netU32Ptr(entry + FD_OFF_NPSTATE))
    if (pd != 0u64) {
        let sch = rawReadU64(entry + FD_OFF_SCH)
        let _ = schedLiveSchdpollDel(sch, fd, pd, Int32(npState))
    }
    atomicStoreReleaseU32(netU32Ptr(entry + FD_OFF_NPSTATE), SCHDFD_NETPOLL_UNADDED)
    atomicStoreReleaseU64(netU64Ptr(entry + FD_OFF_REF), 0u64)
    atomicStoreReleaseU32(active, gen + 4u32)
    return 0i32
}

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdUnlocked(addr: UInt64): UInt64 {
    return if (atomicLoadAcquireU32(netU32Ptr(addr)) == 0u32) { 1u64 } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func fdWaitQueue(entry: UInt64, off: UInt64): UInt64 {
    return entry + (if (off == FD_OFF_RLOCK) { 64u64 } else { 96u64 })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func releaseFdLock(entry: UInt64, off: UInt64): Unit {
    futexMutexUnlock(netMutexPtr(entry + off))
    let queue = fdWaitQueue(entry, off)
    if (schedLiveWaitqueueGetWaitNum(queue) != 0u32) {
        let _ = schedLiveWaitqueueWakeOne(queue, 0u64, 0u64)
    }
}

// `CJ_SchdfdLock`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdLock(fd: Int32, evType: Int32): Int32 {
    return schdfdLockEntry(getSchdfdEntry(fd, false), evType)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdPin(entry: UInt64): Int32 {
    if (entry == 0u64) { return ERRNO_SCHDFD_MISUSED }
    let active = netU32Ptr(entry + FD_OFF_ACTIVE)
    let gen = atomicLoadAcquireU32(active)
    if ((gen & FD_STATE_MASK) != FD_LIVE) { return ERRNO_SCHDFD_MISUSED }
    let refPtr = netU64Ptr(entry + FD_OFF_REF)
    while (true) {
        let old = atomicLoadAcquireU64(refPtr)
        if (old == 0u64 || (old & SCHDFD_CLOSING_BIT) != 0u64) {
            return ERRNO_SCHDFD_FD_CLOSING
        }
        if (atomicCasValU64(refPtr, old, old + 1u64) == old) { break }
    }
    // A delayed CAS may have incremented a new registration's identical
    // reference count. Drop that reference before touching any mutable fields.
    if (atomicLoadAcquireU32(active) != gen) {
        schdfdDropRef(entry)
        return ERRNO_SCHDFD_FD_CLOSING
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdLockEntry(entry: UInt64, evType: Int32): Int32 {
    let rc = schdfdPin(entry)
    if (rc != 0i32) { return rc }
    let refPtr = netU64Ptr(entry + FD_OFF_REF)
    let lockOff = if (evType == SCHDFD_EV_READ) { FD_OFF_RLOCK } else { FD_OFF_WLOCK }
    let lock = netMutexPtr(entry + lockOff)
    if (!futexMutexTryLock(lock)) {
        if (schedOnWorker()) {
            let check: CFunc<(UInt64) -> UInt64> = schdfdUnlocked
            let fn = UInt64(CPointer<Unit>(check).toUIntNative())
            while (!futexMutexTryLock(lock)) {
                let _ = schedLiveWaitqueuePark(fdWaitQueue(entry, lockOff),
                    0x7fff_ffff_ffff_ffffi64, fn, entry + lockOff, false)
            }
        } else {
            let tok = syncEnterSaferegion()
            futexMutexLock(lock)
            syncLeaveSaferegion(tok)
        }
    }
    if ((atomicLoadAcquireU64(refPtr) & SCHDFD_CLOSING_BIT) != 0u64) {
        releaseFdLock(entry, lockOff)
        schdfdDropRef(entry)
        return ERRNO_SCHDFD_FD_CLOSING
    }
    return 0i32
}

// `CJ_SchdfdUnlock`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdUnlock(fd: Int32, evType: Int32): Int32 {
    return schdfdUnlockEntry(getSchdfdEntry(fd, false), evType)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdUnlockEntry(entry: UInt64, evType: Int32): Int32 {
    if (entry == 0u64) { return ERRNO_SCHDFD_MISUSED }
    let lockOff = if (evType == SCHDFD_EV_READ) { FD_OFF_RLOCK } else { FD_OFF_WLOCK }
    releaseFdLock(entry, lockOff)
    let refPtr = netU64Ptr(entry + FD_OFF_REF)
    let cur = atomicLoadAcquireU64(refPtr)
    if ((cur & (!SCHDFD_CLOSING_BIT)) > 0u64) {
        schdfdDropRef(entry)
    }
    return 0i32
}

// Internal wait helper supporting both live M:N `SchdpollWait` + embedded deadline and
// standalone `netPalWaitFdReady` (`ppoll` on Linux).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdWaitCore(entry: UInt64, fd: Int32, evType: Int32, timeoutNs: UInt64): Int32 {
    return schdfdWaitUntil(entry, fd, evType, timeoutNs, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func fdDeadline(ns: UInt64): UInt64 {
    if (ns == !0u64) { return !0u64 }
    let now = UInt64(schedMonotonicNanos())
    return if (ns >= !0u64 - now) { !0u64 - 1u64 } else { now + ns }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func fdRemaining(ddl: UInt64): UInt64 {
    if (ddl == !0u64) { return !0u64 }
    let now = UInt64(schedMonotonicNanos())
    return if (ddl > now) { ddl - now } else { 0u64 }
}

// Zero ddl keeps relative callers lazy until after queued readiness.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdfdWaitUntil(entry: UInt64, fd: Int32, evType: Int32, timeoutNs: UInt64, ddl: UInt64): Int32 {
    // Snapshot the descriptor before checking close. If a concurrent
    // attach publishes later, use bounded PAL waits for this operation.
    let pd = atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_PD))
    if ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64) {
        return ERRNO_SCHDFD_FD_CLOSING
    }
    if (pd != 0u64 && schedLiveIsActive() && schedLiveCJThreadGetHandle() != 0u64) {
        if (timeoutNs == 0u64) { return ERRNO_SCHDFD_TIMEOUT }
        if (timeoutNs == !0u64) {
            let ok = schedSocketPollWait(pd, evType, 0u64)
            return if (ok && (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) == 0u64) {
                0i32
            } else { ERRNO_SCHDFD_FD_CLOSING }
        }
        if (schedSocketPollConsume(pd, evType)) {
            return if ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) == 0u64) {
                0i32
            } else { ERRNO_SCHDFD_FD_CLOSING }
        }
        let timerOff = if (evType == SCHDFD_EV_READ) { SCHDFD_READ_TIMER } else { SCHDFD_WRITE_TIMER }
        let maskBit: UInt32 = if (evType == SCHDFD_EV_READ) { 1u32 } else { 2u32 }
        let maskPtr = netU32Ptr(entry + FD_OFF_TMOMASK)
        let _ = atomicFetchAndU32(maskPtr, !maskBit)
        let cbAddr = if (evType == SCHDFD_EV_READ) {
            let f: CFunc<(UInt64) -> UInt64> = netTrampReadTimeout
            UInt64(CPointer<Unit>(f).toUIntNative())
        } else {
            let f: CFunc<(UInt64) -> UInt64> = netTrampWriteTimeout
            UInt64(CPointer<Unit>(f).toUIntNative())
        }
        let th = entry + timerOff
        let end = if (ddl == 0u64) { fdDeadline(timeoutNs) } else { ddl }
        if (!schedArmDeadlineAt(th, end, cbAddr, entry)) { return ERRNO_SCHDFD_INIT_RESOURCE_FAILED }
        let ok = schedSocketPollWait(pd, evType, entry + FD_OFF_TMOMASK)
        schedDrainDeadline(th)
        if ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64) {
            return ERRNO_SCHDFD_FD_CLOSING
        }
        if (ok) {
            return 0i32
        }
        if ((atomicLoadAcquireU32(maskPtr) & maskBit) != 0u32) {
            return ERRNO_SCHDFD_TIMEOUT
        }
        return ERRNO_SCHDFD_FD_CLOSING
    }

    // PAL callers have no PollDesc wakeup. Bound each poll so close can
    // drain references even when no further I/O arrives.
    let end = if (ddl == 0u64) { fdDeadline(timeoutNs) } else { ddl }
    var remaining = fdRemaining(end)
    // A zero or expired budget still permits one nonblocking poll.
    do {
        let slice = if (remaining < 10_000_000u64) { remaining } else { 10_000_000u64 }
        let rc = netPalWaitFdReady(fd, evType == SCHDFD_EV_WRITE, slice)
        if ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64) {
            return ERRNO_SCHDFD_FD_CLOSING
        }
        if (rc > 0i32) { return 0i32 }
        if (rc < 0i32) { return -rc }
        remaining = fdRemaining(end)
    } while (remaining != 0u64)
    return ERRNO_SCHDFD_TIMEOUT
}

// `CJ_SchdfdWaitInlock`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdWaitInlock(fd: Int32, evType: Int32): Int32 {
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64 || (atomicLoadAcquireU32(netU32Ptr(entry + FD_OFF_ACTIVE)) & FD_STATE_MASK) != FD_LIVE) {
        return ERRNO_SCHDFD_MISUSED
    }
    @When[os == "Windows"]
    let result = winWaitReady(fd, evType, 0xFFFF_FFFF_FFFF_FFFFu64)
    @When[os != "Windows"]
    let result = IO_FALLBACK
    return if (result == IO_FALLBACK) { schdfdWaitCore(entry, fd, evType, 0xFFFF_FFFF_FFFF_FFFFu64) } else { -result }
}

// `CJ_SchdfdWaitInlockTimeout`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdWaitInlockTimeout(fd: Int32, evType: Int32, timeoutNs: UInt64): Int32 {
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64 || (atomicLoadAcquireU32(netU32Ptr(entry + FD_OFF_ACTIVE)) & FD_STATE_MASK) != FD_LIVE) {
        return ERRNO_SCHDFD_MISUSED
    }
    @When[os == "Windows"]
    let result = winWaitReady(fd, evType, timeoutNs)
    @When[os != "Windows"]
    let result = IO_FALLBACK
    return if (result == IO_FALLBACK) { schdfdWaitCore(entry, fd, evType, timeoutNs) } else { -result }
}

// `CJ_SchdfdWait`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdWait(fd: Int32, evType: Int32): Int32 {
    return netSchdfdWaitTimeout(fd, evType, !0u64)
}

// `CJ_SchdfdWaitTimeout`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSchdfdWaitTimeout(fd: Int32, evType: Int32, timeoutNs: UInt64): Int32 {
    // The paged table never moves. Reuse the entry across lock, poll and release.
    let entry = getSchdfdEntry(fd, false)
    let rc = schdfdLockEntry(entry, evType)
    if (rc != 0i32) { return rc }
    let result = waitLocked(entry, fd, evType, timeoutNs, 0u64)
    let _ = schdfdUnlockEntry(entry, evType)
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func waitLocked(entry: UInt64, fd: Int32, evType: Int32, timeoutNs: UInt64, absolute: UInt64): Int32 {
    // Avoid a scheduler round trip on a quiet request/response socket.
    // Bound the saferegion and charge the time to any finite deadline.
    var remaining = timeoutNs
    var ddl = absolute
    @When[os == "Windows"]
    let probe = false
    @When[os != "Windows"]
    let probe = evType == SCHDFD_EV_READ && timeoutNs >= 1_000_000u64 && schedCanBrieflyPoll()
    if (probe) {
        if (ddl == 0u64) { ddl = fdDeadline(timeoutNs) }
        let pd = atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_PD))
        if (schedSocketPollConsume(pd, evType) || netPalWaitFdReady(fd, false, 50_000u64) > 0i32) {
            let closing = (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64
            return if (closing) { ERRNO_SCHDFD_FD_CLOSING } else { 0i32 }
        }
        remaining = fdRemaining(ddl)
    }
    @When[os == "Windows"]
    let result = winWaitReady(fd, evType, remaining)
    @When[os != "Windows"]
    let result = socketCompletion(fd, IO_POLL, 0u64, 0u64, evType, remaining)
    return if (result == IO_FALLBACK) {
        schdfdWaitUntil(entry, fd, evType, remaining, ddl)
    } else if (result < 0i32) { -result } else { 0i32 }
}

// Only hold kernel references to task-stack temporaries and SocketBuffer
// storage while the caller owns the corresponding Schdfd direction lock.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winBegin(fd: Int32, ev: Int32, ns: UInt64): UInt64 {
    if (ns == 0u64 || !schedOnWorker()) { return 0u64 }
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64) { return 0u64 }
    let pd = atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_PD))
    if (pd != entry + SCHDFD_POLL_OFF) { return 0u64 }
    let ov = schedWinOverlapped(pd, ev)
    rawMemZero(ov, 32u64)
    return ov
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winComplete(fd: Int32, ev: Int32, ov: UInt64, rc: Int32, bytes: UInt32, ns: UInt64): SysResult {
    if (rc != 0i32) {
        let err = unsafe { WSAGetLastError() }
        if (ov == 0u64 || err != 997i32) { return winError(err) } // WSA_IO_PENDING
    }
    if (ov == 0u64) { return SysResult.make(Int64(bytes)) }
    let entry = getSchdfdEntry(fd, false)
    let mask = entry + FD_OFF_TMOMASK
    let read = ev == SCHDFD_EV_READ
    let bit = if (read) { 1u32 } else { 2u32 }
    let timer = entry + (if (read) { SCHDFD_READ_TIMER } else { SCHDFD_WRITE_TIMER })
    let _ = atomicFetchAndU32(netU32Ptr(mask), !bit)
    var armed = false
    if (ns != !0u64 && rc != 0i32) {
        let cb: CFunc<(UInt64) -> UInt64> = if (read) { netTrampReadTimeout } else { netTrampWriteTimeout }
        armed = schedArmDeadline(timer, ns, UInt64(CPointer<Unit>(cb).toUIntNative()), entry)
        if (!armed) { let _ = atomicFetchOrU32(netU32Ptr(mask), bit) }
    }
    // Close may have observed no PD while ConnectEx was attaching it.
    if ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64) {
        schdfdWake(entry + SCHDFD_POLL_OFF, ev, true)
    }
    schedWinAwait(entry + SCHDFD_POLL_OFF, fd, ev, mask, rc == 0i32)
    if (armed) { schedDrainDeadline(timer) }
    if (rc == 0i32) { return SysResult.make(Int64(bytes)) }
    var count = 0u32
    var flags = 0u32
    let ok = unsafe { WSAGetOverlappedResult(UInt64(fd), ov, CPointer<UInt32>(inout count),
        0i32, CPointer<UInt32>(inout flags)) }
    // Successful I/O wins a race with cancellation. Never retry bytes
    // already delivered to the peer.
    if (ok != 0i32) { return SysResult.make(Int64(count)) }
    let err = unsafe { WSAGetLastError() }
    if ((atomicLoadAcquireU32(netU32Ptr(mask)) & bit) != 0u32) { return SysResult.make(-Int64(SYS_ETIMEDOUT)) }
    return winError(err)
}

// Split nonblocking calls never retain managed buffers. A zero-byte TCP
// receive leaves the payload available for the subsequent nonblocking call.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winWaitReady(fd: Int32, ev: Int32, ns: UInt64): Int32 {
    if (ns == 0u64 || !schedOnWorker()) { return IO_FALLBACK }
    let entry = getSchdfdEntry(fd, false)
    if (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_PD)) != entry + SCHDFD_POLL_OFF) { return IO_FALLBACK }
    let start = UInt64(schedMonotonicNanos())
    var kind = 0i32
    var size = 4u32
    let opt = netPalGetSockOpt(fd, NET_SOL_SOCKET, NET_SO_TYPE,
        UInt64(unsafe { CPointer<Int32>(inout kind).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt32>(inout size).toUIntNative() }))
    if (opt.isErr()) { return -opt.errno() }
    let stream = kind == NET_SOCK_STREAM
    var left = ns
    while (true) {
        if ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64) {
            return -ERRNO_SCHDFD_FD_CLOSING
        }
        if (stream) {
            var byte = 0u8
            let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
            let r = winTransfer(fd, ev, buf, 0u64, 0i32, 0u64, 0u64, left)
            if (r.isErr()) {
                return if (r.errno() == SYS_ETIMEDOUT) { -ERRNO_SCHDFD_TIMEOUT } else { -r.errno() }
            }
            if (ev == SCHDFD_EV_READ) { return 0i32 }
        }
        // WSAPoll leaves even empty datagrams queued. Also verify empty
        // stream sends, which can succeed despite a full send queue.
        let res = netPalPoll(fd, ev == SCHDFD_EV_WRITE, 0u64)
        if (res < 0i32) { return res }
        if (res > 0i32) { return 0i32 }
        if (ns != !0u64) {
            let elapsed = UInt64(schedMonotonicNanos()) - start
            if (elapsed >= ns) { return -ERRNO_SCHDFD_TIMEOUT }
            left = ns - elapsed
        }
        let _ = schedLiveTimerSleep(if (left < 1000000u64) { Int64(left) } else { 1000000i64 })
        if (ns != !0u64) {
            let elapsed = UInt64(schedMonotonicNanos()) - start
            if (elapsed >= ns) { return -ERRNO_SCHDFD_TIMEOUT }
            left = ns - elapsed
        }
    }
    return -ERRNO_SCHDFD_TIMEOUT
}
