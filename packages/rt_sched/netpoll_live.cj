// Live Pure-Cangjie Linux epoll Netpoll, Schdpoll & SchdfdManager (`rt_sched/netpoll_live.cj`).
//
// Replaces C++ `CJThread/src/runtime/netpoll/src/linux/netpoll.cpp`,
// `netpoll_common.cpp`, `CJThread/src/runtime/schedule/src/schdpoll.cpp`, and
// `CJThread/src/base/external/src/external.cpp` with direct Linux kernel
// `epoll_create1` / `epoll_ctl` / `epoll_pwait` / `close` syscalls via `rt_sys`.
//
// Preserves 100% binary compatibility with `libcangjie-std-net.so` (`schdfd.cpp`):
// - `CJ_GScheduleManager.schdfdManager` @ +416 points to `SchdfdManager` (2088B, `initLock` @ +0)
// - `SchdpollAdd` / `SchdpollDel` / `SchdpollWait` / `SchdpollReady` / `SchdpollAcquire`
// - `NetPollNotifyAdd` / `NetPollNotifyDel` (`SchdpollNotifyAdd` / `SchdpollNotifyDel`)

package rt_sched

@When[os == "Windows"]
import rt_sys.{WinPollFd, sysWsaPoll}

import rt_asm.{asmCallFn3, asmCpuPause}
@When[os == "Linux"]
import rt_sys.{sysEventfd2, EFD_CLOEXEC, EFD_NONBLOCK}
@When[os != "macOS" && os != "iOS"]
import rt_sys.{sysRead, sysWrite}
import rt_mem.{atomicStoreReleaseU32, atomicStoreReleaseU64, atomicFetchOrU32, atomicFenceSeqCst}
@When[os != "macOS" && os != "iOS"]
import rt_sys.{
    EPOLL_CLOEXEC,
    EPOLL_CTL_ADD,
    EPOLL_CTL_DEL,
    EPOLLET,
    SYS_EINTR,
    sysEpollCreate1,
    sysEpollCtlRaw,
    sysEpollPwaitRaw
}
import rt_sys.{EPOLLIN, EPOLLOUT, EPOLLERR, EPOLLHUP, EPOLLRDHUP, sysClose}
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    atomicFetchAddU32, atomicFetchSubU32,
    atomicLoadU32 as memLdU32,
    atomicLoadU64 as memLdU64,
    atomicCasValU32 as memCasU32,
    atomicCasValU64 as memCasU64
}

// =============================================================================
// 1. Constants & ABI Layouts (exact match with netpoll.h, schdpoll.h, external.h)
// =============================================================================

const ERRNO_NETPOLL_UNINIT: Int32 = 0x10090004i32
const ERRNO_NETPOLL_ARG_INVALID: Int32 = 0x10090001i32
const ERRNO_NETPOLL_REGISTED: Int32 = 0x10090003i32

const NETPOLL_READ_EVENT: UInt32 = EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR
const NETPOLL_WRITE_EVENT: UInt32 = EPOLLOUT | EPOLLRDHUP | EPOLLHUP | EPOLLERR

const PD_NOWAIT: UInt64 = 0u64
const PD_READY: UInt64 = 1u64
const PD_WAIT: UInt64 = 2u64
// Closure is sticky and independent of the four states of each waiter.
// The next link is unused until a standalone descriptor is retired.
const PD_FLAGS = 0u64
const PD_INLINE_FD = 4u64
const PD_INLINE = 4u32
const PD_COOKIE = 24u64
const PD_SOCKET_TAG = 2u64
public const SCHDFD_POLL_OFF = 160u64
public const SCHDFD_READ_TIMER = SCHDFD_POLL_OFF + 32u64
public const SCHDFD_WRITE_TIMER = SCHDFD_READ_TIMER + TN_SIZE
@When[os != "Windows"]
public const SCHDFD_ENTRY_BYTES = SCHDFD_WRITE_TIMER + TN_SIZE
public const SCHDFD_L2_BITS = 10u64

const SCHDPOLL_READ: Int32 = 0i32
const SCHDPOLL_WRITE: Int32 = 1i32

const SCHDPOLL_TYPE_CJTHREAD: UInt32 = 0u32
const SCHDPOLL_TYPE_CALLBACK: UInt32 = 1u32
const SCHDPOLL_TYPE_CALLBACK_EVENT: UInt32 = 2u32
const SCHDPOLL_TYPE_CALLBACK_FD_OUTSIDE: UInt32 = 3u32

const NETPOLL_ADDED: Int32 = 1i32

// NetpollMetaData: epfd, break fd, consumer, break pending, Schdfd directory.
// One consumer owns the event array, callback dispatch and deferred frees.
// Other workers skip a busy poller without queuing behind epoll_pwait.
// Each record can wake both a reader and a writer.
const POLL_EVENTS = 256i32
const POLL_READY_MAX = 512u32
const NP_DIRECTORY = 16u64
const NP_POLL_UNTIL = 24u64
const NP_EVENTS = 32u64
const NP_BREAK_FD = 4u64
const NP_CONSUMER = 8u64
const NP_BLOCKING = 1u32
const NP_PROBING = 2u32
const NP_BREAK_PENDING = 12u64
const PD_NETPOLL_BREAK = 1u64

// SchdpollDesc (56B, matching schdpoll.h):
// next@0, readWaiter@8 (atomic u64), writeWaiter@16 (atomic u64),
// cbFunc@24, cbArg@32, cbFd@40 (i32), type@44 (u32), pad@48
const PD_OFF_NEXT: UInt64 = 0u64
const PD_OFF_READ_W: UInt64 = 8u64
const PD_OFF_WRITE_W: UInt64 = 16u64
const PD_OFF_CB_FUNC: UInt64 = 24u64
const PD_OFF_CB_ARG: UInt64 = 32u64
const PD_OFF_CB_FD: UInt64 = 40u64
const PD_OFF_TYPE: UInt64 = 44u64
const PD_SIZE: UInt64 = 56u64

// SchdpollNotifyUsrInfo (24B): fd@0 (i32), events@4 (i32), func@8, arg@16
const NUI_OFF_FD: UInt64 = 0u64
const NUI_OFF_EVENTS: UInt64 = 4u64
const NUI_OFF_FUNC: UInt64 = 8u64
const NUI_OFF_ARG: UInt64 = 16u64
const NUI_SIZE: UInt64 = 24u64

// Epoll event ABI: 12B packed on x86_64 (`events@0`, `dataLo@4`, `dataHi@8`), 16B on aarch64 (`events@0`, `data@8`)
@When[os != "macOS" && os != "iOS" && arch == "x86_64"]
const POLL_EVENT_SIZE: UInt64 = 12u64

@When[os != "macOS" && os != "iOS" && arch == "aarch64"]
const POLL_EVENT_SIZE: UInt64 = 16u64

const NP_META_SIZE: UInt64 = NP_EVENTS + 256u64 * POLL_EVENT_SIZE

@When[os != "macOS" && os != "iOS" && arch == "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func epollEventWrite(buf: UInt64, events: UInt32, data: UInt64): Unit {
    rawWriteU32(buf, events)
    rawWriteU32(buf + 4u64, UInt32(data & 0xFFFF_FFFFu64))
    rawWriteU32(buf + 8u64, UInt32(data >> 32u64))
}

@When[os != "macOS" && os != "iOS" && arch == "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func epollEventWrite(buf: UInt64, events: UInt32, data: UInt64): Unit {
    rawWriteU32(buf, events)
    rawWriteU32(buf + 4u64, 0u32)
    rawWriteU64(buf + 8u64, data)
}

@When[os != "macOS" && os != "iOS" && arch == "x86_64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func epollEventReadData(buf: UInt64): UInt64 {
    let lo = UInt64(rawReadU32(buf + 4u64))
    let hi = UInt64(rawReadU32(buf + 8u64))
    return lo | (hi << 32u64)
}

@When[os != "macOS" && os != "iOS" && arch == "aarch64"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func epollEventReadData(buf: UInt64): UInt64 {
    return rawReadU64(buf + 8u64)
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func pollDecode(addr: UInt64): (UInt32, UInt64) {
    return (rawReadU32(addr), epollEventReadData(addr))
}

// =============================================================================
// 2. Direct Linux Kernel `epoll` Netpoll (`NetpollCreate/Add/Del/Wait/Exit`)
// =============================================================================

@When[os != "macOS" && os != "iOS" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollCreate(): UInt64 {
    let meta = schedCalloc(NP_META_SIZE)
    if (meta == 0u64) { return 0u64 }
    let res = sysEpollCreate1(EPOLL_CLOEXEC)
    if (res.isErr()) {
        schedFree(meta)
        return 0u64
    }
    rawWriteU32(meta, UInt32(res.valI32()))
    rawWriteU32(meta + NP_BREAK_FD, 0xffff_ffffu32)
    if (!installBreakFd(meta)) {
        let _ = schedLiveNetpollExit(meta)
        return 0u64
    }
    return meta
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollExit(npfd: UInt64): UInt64 {
    if (npfd == 0u64) { return 0u64 }
    let epfd = Int32(rawReadU32(npfd))
    if (epfd >= 0i32) {
        let _ = sysClose(epfd)
    }
    let wake = Int32(rawReadU32(npfd + NP_BREAK_FD))
    if (wake >= 0i32) { let _ = sysClose(wake) }
    schedFree(npfd)
    return 0u64
}

@When[os != "macOS" && os != "iOS" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollAdd(npfd: UInt64, fd: Int32, data: UInt64, events: UInt32): Int32 {
    if (npfd == 0u64) { return ERRNO_NETPOLL_UNINIT }
    let epfd = Int32(rawReadU32(npfd))
    var evBuf: VArray<UInt64, $2> = VArray<UInt64, $2>(repeat: 0u64)
    let evAddr = UInt64(unsafe { CPointer<UInt8>(inout evBuf).toUIntNative() })
    epollEventWrite(evAddr, events | EPOLLET, data)
    let res = sysEpollCtlRaw(epfd, EPOLL_CTL_ADD, fd, evAddr)
    if (res.isErr()) { return Int32(-res.raw) }
    return 0i32
}

@When[os != "macOS" && os != "iOS" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollDel(npfd: UInt64, fd: Int32): Int32 {
    if (npfd == 0u64) { return ERRNO_NETPOLL_UNINIT }
    let epfd = Int32(rawReadU32(npfd))
    var evBuf: VArray<UInt64, $2> = VArray<UInt64, $2>(repeat: 0u64)
    let evAddr = UInt64(unsafe { CPointer<UInt8>(inout evBuf).toUIntNative() })
    let res = sysEpollCtlRaw(epfd, EPOLL_CTL_DEL, fd, evAddr)
    if (res.isErr()) { return Int32(-res.raw) }
    return 0i32
}

@When[os != "macOS" && os != "iOS" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollWait(npfd: UInt64, eventsAddr: UInt64, maxEvents: Int32, timeoutMs: Int32): Int32 {
    if (npfd == 0u64) { return -1i32 }
    let epfd = Int32(rawReadU32(npfd))
    while (true) {
        let token = if (timeoutMs != 0i32) { workerCall(MN_ENTER_SAFE, 0u64, 0u64) } else { 0u64 }
        let res = sysEpollPwaitRaw(epfd, eventsAddr, maxEvents, timeoutMs)
        if (timeoutMs != 0i32) { let _ = workerCall(MN_LEAVE_SAFE, token, 0u64) }
        if (res.isErr()) {
            if (Int32(-res.raw) == SYS_EINTR) { return 0i32 }
            return -1i32
        }
        return res.valI32()
    }
    return -1i32
}

// =============================================================================
// 3. Schdpoll (`SchdpollInit/Add/Del/Wait/Ready/Acquire/NotifyAdd/NotifyDel`)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ensureSchNetpoll(sch: UInt64): UInt64 {
    var npfd = memLdU64(u64ToU64Ptr(sch + SCH_OFF_NP_FD), MEMORY_ORDER_ACQUIRE)
    if (npfd != 0u64) { return npfd }
    spinLockAddr(sch + SCH_OFF_NP_LOCK)
    npfd = rawReadU64(sch + SCH_OFF_NP_FD)
    if (npfd == 0u64) {
        npfd = schedLiveNetpollCreate()
        atomicStoreReleaseU64(u64ToU64Ptr(sch + SCH_OFF_NP_FD), npfd)
    }
    spinUnlockAddr(sch + SCH_OFF_NP_LOCK)
    return npfd
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleNetpollInit(): Int32 {
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdpollInit(): UInt64 {
    let sch = tlsGetSchedule()
    if (sch != 0u64) { let _ = ensureSchNetpoll(sch) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdpollAdd(fd: Int32): UInt64 {
    var sch = tlsGetSchedule()
    if (sch == 0u64) { sch = g_schedManagerAbi.words[1] }
    if (sch == 0u64) {
        // A standalone pthread has no scheduler event loop. Preserve the
        // PollDesc waiter protocol while waiting directly on the file.
        let pd = schedCalloc(PD_SIZE)
        if (pd != 0u64) { rawWriteU32(pd + PD_OFF_CB_FD, UInt32(fd)) }
        return pd
    }
    let npfd = ensureSchNetpoll(sch)
    if (npfd == 0u64) { return 0u64 }
    let pd = schedCalloc(PD_SIZE)
    if (pd == 0u64) { return 0u64 }
    rawWriteU64(pd + PD_OFF_READ_W, PD_NOWAIT)
    rawWriteU64(pd + PD_OFF_WRITE_W, PD_NOWAIT)
    rawWriteU32(pd + PD_OFF_TYPE, SCHDPOLL_TYPE_CJTHREAD)
    let events = EPOLLIN | EPOLLOUT | EPOLLRDHUP
    if (schedLiveNetpollAdd(npfd, fd, pd, events) != 0i32) {
        pollAddFailed(sch, fd, pd, false, 0u64)
        return 0u64
    }
    return pd
}

// Managed sockets use the stable Schdfd leaf itself. The kernel returns a
// tagged (generation, fd), never a recyclable pointer. Bit 0 is reserved
// for pinning one delivery across both directions. Publish before ADD,
// since the initial edge can arrive before the registering thread returns.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedSocketPollAdd(fd: Int32, pd: UInt64, gen: UInt32, directory: UInt64): UInt64 {
    let sch = tlsGetSchedule()
    if (sch == 0u64) { return schedLiveSchdpollAdd(fd) }
    let np = ensureSchNetpoll(sch)
    if (np == 0u64) { return 0u64 }
    let dir = u64ToU64Ptr(np + NP_DIRECTORY)
    if (memLdU64(dir, MEMORY_ORDER_ACQUIRE) == 0u64) { atomicStoreReleaseU64(dir, directory) }
    let cookie = (UInt64(gen) << 32u64) | (UInt64(fd) << 2u64) | PD_SOCKET_TAG
    rawWriteU32(pd + PD_FLAGS, PD_INLINE)
    rawWriteU32(pd + PD_INLINE_FD, UInt32(fd))
    rawWriteU64(pd + PD_OFF_READ_W, PD_NOWAIT)
    rawWriteU64(pd + PD_OFF_WRITE_W, PD_NOWAIT)
    atomicStoreReleaseU64(u64ToU64Ptr(pd + PD_COOKIE), cookie)
    if (schedLiveNetpollAdd(np, fd, cookie, EPOLLIN | EPOLLOUT | EPOLLRDHUP) != 0i32) {
        pollAddFailed(sch, fd, pd, true, 0u64)
        return 0u64
    }
    @When[os == "Windows"]
    let _ = winSetCompletionModes(fd, pd)
    return pd
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pinSocketEvent(np: UInt64, cookie: UInt64): UInt64 {
    let fd = UInt64(UInt32(cookie) >> 2u32)
    let dir = memLdU64(u64ToU64Ptr(np + NP_DIRECTORY), MEMORY_ORDER_ACQUIRE)
    let leaf = memLdU64(u64ToU64Ptr(dir + (fd >> SCHDFD_L2_BITS) * 8u64), MEMORY_ORDER_ACQUIRE)
    let pd = leaf + (fd & ((1u64 << SCHDFD_L2_BITS) - 1u64)) * SCHDFD_ENTRY_BYTES + SCHDFD_POLL_OFF
    if (memCasU64(u64ToU64Ptr(pd + PD_COOKIE), cookie, cookie | 1u64) != cookie) { return 0u64 }
    return pd
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdpollDel(schArg: UInt64, fd: Int32, pd: UInt64, netpollState: Int32): Int32 {
    let sch = if (schArg != 0u64) { schArg } else { tlsGetSchedule() }
    if (pd != 0u64 && (memLdU32(u64ToU32Ptr(pd + PD_FLAGS), MEMORY_ORDER_ACQUIRE) & PD_INLINE) != 0u32) {
        // DEL cannot retract an event already copied out by epoll_pwait.
        // Wait only for dispatch on this entry, never for epoll_pwait.
        let slot = u64ToU64Ptr(pd + PD_COOKIE)
        while (true) {
            let old = memLdU64(slot, MEMORY_ORDER_ACQUIRE)
            if ((old & 1u64) == 0u64 && memCasU64(slot, old, 0u64) == old) { break }
            asmCpuPause()
        }
        if (netpollState != NETPOLL_ADDED) { return 0i32 }
        if (sch == 0u64) { return ERRNO_NETPOLL_UNINIT }
        return schedLiveNetpollDel(rawReadU64(sch + SCH_OFF_NP_FD), fd)
    }
    if (sch == 0u64 || sch == schedGetTls() + CARRIER_SCHEDULE) {
        // Schdfd drops its last reference before unregistering.
        schedFree(pd)
        return 0i32
    }
    if (netpollState == NETPOLL_ADDED) {
        let npfd = rawReadU64(sch + SCH_OFF_NP_FD)
        let ret = schedLiveNetpollDel(npfd, fd)
        if (ret != 0i32) { return ret }
    }
    if (pd != 0u64) {
        spinLockAddr(sch + SCH_OFF_NP_CLOSING_LOCK)
        rawWriteU64(pd + PD_OFF_NEXT, rawReadU64(sch + SCH_OFF_NP_CLOSING_PD))
        rawWriteU64(sch + SCH_OFF_NP_CLOSING_PD, pd)
        spinUnlockAddr(sch + SCH_OFF_NP_CLOSING_LOCK)
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampPollWaitPark(waiterAddr: UInt64, cjt: UInt64): UInt64 {
    let p = u64ToU64Ptr(waiterAddr)
    // Charge before publishing the pointer. A concurrent ready/close can
    // own the task (and even resume it) as soon as the CAS succeeds.
    let waiters = u64ToU32Ptr(rawReadU64(cjt + CJT_OFF_SCHEDULE) + SCH_WAITERS)
    let _ = atomicFetchAddU32(waiters, 1u32)
    if (memCasU64(p, PD_WAIT, cjt) == PD_WAIT) {
        return 0u64
    }
    let _ = atomicFetchSubU32(waiters, 1u32)
    return 0xFFFF_FFFF_FFFF_FFFFu64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdpollWait(pd: UInt64, evType: Int32): Bool {
    return schedSocketPollWait(pd, evType, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pollWaiter(pd: UInt64, ev: Int32): UInt64 {
    return if (ev == SCHDPOLL_READ) { pd + PD_OFF_READ_W } else { pd + PD_OFF_WRITE_W }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedSocketPollConsume(pd: UInt64, ev: Int32): Bool {
    if (pd == 0u64) { return false }
    let p = u64ToU64Ptr(pollWaiter(pd, ev))
    return memLdU64(p, MEMORY_ORDER_ACQUIRE) == PD_READY && memCasU64(p, PD_READY, PD_NOWAIT) == PD_READY
}

// Schdfd serializes waiters per direction. Reserve before the final
// cancellation check. An edge either satisfies the first CAS, prevents
// the park callback committing, or owns the published PENDING thread.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedSocketPollWait(pd: UInt64, ev: Int32, timeoutMask: UInt64): Bool {
    if (pd == 0u64) { return false }
    let addr = pollWaiter(pd, ev)
    let p = u64ToU64Ptr(addr)
    let bit = if (ev == SCHDPOLL_READ) { 1u32 } else { 2u32 }
    let flags = u64ToU32Ptr(pd + PD_FLAGS)
    let old = memCasU64(p, PD_NOWAIT, PD_WAIT)
    if (old != PD_NOWAIT) {
        return old == PD_READY && memCasU64(p, PD_READY, PD_NOWAIT) == PD_READY &&
            (memLdU32(flags, MEMORY_ORDER_ACQUIRE) & bit) == 0u32
    }
    if ((memLdU32(flags, MEMORY_ORDER_ACQUIRE) & bit) != 0u32 ||
        (timeoutMask != 0u64 && (memLdU32(u64ToU32Ptr(timeoutMask), MEMORY_ORDER_ACQUIRE) & bit) != 0u32)) {
        let _ = memCasU64(p, PD_WAIT, PD_NOWAIT)
        return false
    }
    if (tlsGetSchedule() == 0u64) {
        let inlineFd = (memLdU32(flags, MEMORY_ORDER_ACQUIRE) & PD_INLINE) != 0u32
        let fd = UInt64(rawReadU32(pd + (if (inlineFd) { PD_INLINE_FD } else { PD_OFF_CB_FD })))
        let events = if (ev == SCHDPOLL_READ) { 1u64 } else { 4u64 }
        while (memLdU64(p, MEMORY_ORDER_ACQUIRE) == PD_WAIT) {
            let rc = carrierPoll(fd, events)
            if (rc != 0i32 && memCasU64(p, PD_WAIT, PD_NOWAIT) == PD_WAIT) { return rc > 0i32 }
        }
    } else {
        let parkFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampPollWaitPark
        let _ = schedLiveCJThreadPark(UInt64(CPointer<Unit>(parkFn).toUIntNative()), 0u32, addr)
    }
    return memCasU64(p, PD_READY, PD_NOWAIT) == PD_READY && (memLdU32(flags, MEMORY_ORDER_ACQUIRE) & bit) == 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdpollReady(pd: UInt64, evType: Int32, ioReady: Bool): UInt64 {
    if (pd == 0u64) { return 0u64 }
    if (!ioReady) { return schedSocketPollCancel(pd, evType, true) }
    return pollUnblock(pd, evType, true)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedSocketPollCancel(pd: UInt64, ev: Int32, closing: Bool): UInt64 {
    if (closing) {
        let bit = if (ev == SCHDPOLL_READ) { 1u32 } else { 2u32 }
        let _ = atomicFetchOrU32(u64ToU32Ptr(pd + PD_FLAGS), bit)
    }
    return pollUnblock(pd, ev, false)
}

// Timeout and close cancel an existing wait without manufacturing an edge.
// Only the CAS winner can take a thread pointer and enqueue it once.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pollUnblock(pd: UInt64, ev: Int32, ioReady: Bool): UInt64 {
    let p = u64ToU64Ptr(pollWaiter(pd, ev))
    let next = if (ioReady) { PD_READY } else { PD_NOWAIT }
    while (true) {
        let old = memLdU64(p, MEMORY_ORDER_ACQUIRE)
        if (old == PD_READY || old == next) { return 0u64 }
        if (memCasU64(p, old, next) == old) {
            if (old <= PD_WAIT) { return 0u64 }
            let _ = atomicFetchSubU32(u64ToU32Ptr(rawReadU64(old + CJT_OFF_SCHEDULE) + SCH_WAITERS), 1u32)
            let state = u64ToU32Ptr(old + CJT_OFF_STATE)
            if (memCasU32(state, CJTHREAD_STATE_PENDING, CJTHREAD_STATE_READY) == CJTHREAD_STATE_PENDING) {
                return old
            }
            return 0u64
        }
    }
    return 0u64
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func freePollDesc(pd: UInt64): Unit { schedFree(pd) }

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func pollAddFailed(_: UInt64, _: Int32, pd: UInt64, isInline: Bool, info: UInt64): Unit {
    if (isInline) {
        atomicStoreReleaseU64(u64ToU64Ptr(pd + PD_COOKIE), 0u64)
    } else {
        schedFree(pd)
        if (info != 0u64) { schedFree(info) }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schdpollFreeClosingPds(sch: UInt64): Unit {
    spinLockAddr(sch + SCH_OFF_NP_CLOSING_LOCK)
    var cur = rawReadU64(sch + SCH_OFF_NP_CLOSING_PD)
    rawWriteU64(sch + SCH_OFF_NP_CLOSING_PD, 0u64)
    spinUnlockAddr(sch + SCH_OFF_NP_CLOSING_LOCK)
    while (cur != 0u64) {
        let next = rawReadU64(cur + PD_OFF_NEXT)
        freePollDesc(cur)
        cur = next
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdpollAcquire(sch: UInt64, outBuf: UInt64, bufLen: UInt32, timeoutMs: Int32): Int32 {
    if (sch == 0u64) { return 0i32 }
    let np = memLdU64(u64ToU64Ptr(sch + SCH_OFF_NP_FD), MEMORY_ORDER_ACQUIRE)
    if (np == 0u64) { return 0i32 }
    let owner = u64ToU32Ptr(np + NP_CONSUMER)
    let mode = if (timeoutMs == 0i32) { NP_PROBING } else { NP_BLOCKING }
    if (memLdU32(owner, MEMORY_ORDER_RELAXED) != 0u32 || memCasU32(owner, 0u32, mode) != 0u32) {
        return 0i32
    }
    let count = pollOwned(sch, np, outBuf, bufLen, timeoutMs)
    atomicStoreReleaseU32(owner, 0u32)
    return count
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pollOwned(sch: UInt64, npfd: UInt64, outBuf: UInt64, bufLen: UInt32, timeoutMs: Int32): Int32 {
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) == SCHD_STATE_SUSPENDING) {
        return 0i32
    }
    var maxEv = Int32(bufLen >> 1u32)
    if (maxEv > POLL_EVENTS) { maxEv = POLL_EVENTS }
    if (maxEv <= 0i32 || outBuf == 0u64) {
        return 0i32
    }
    // Each event can produce two tasks. Never take a waiter without
    // reserving space to return it to the scheduler.
    let evBase = npfd + NP_EVENTS
    let nEvents = schedLiveNetpollWait(npfd, evBase, maxEv, timeoutMs)
    if (nEvents <= 0i32) {
        if (rawReadU64(sch + SCH_OFF_NP_CLOSING_PD) != 0u64) { schdpollFreeClosingPds(sch) }
        return nEvents
    }
    var bufIdx: Int32 = 0i32
    var i: Int32 = 0i32
    while (i < nEvents) {
        let evAddr = evBase + UInt64(i) * POLL_EVENT_SIZE
        let (events, data) = pollDecode(evAddr)
        let socket = (data & PD_SOCKET_TAG) != 0u64
        let pd = if (socket) { pinSocketEvent(npfd, data) } else { data }
        if (pd == PD_NETPOLL_BREAK) {
            transferBreak(npfd, false)
            atomicStoreReleaseU32(u64ToU32Ptr(npfd + NP_BREAK_PENDING), 0u32)
        } else if (pd != 0u64) {
            let cbFn = if (socket) { 0u64 } else { rawReadU64(pd + PD_OFF_CB_FUNC) }
            if (cbFn != 0u64) {
                let pdType = rawReadU32(pd + PD_OFF_TYPE)
                let cbArg = rawReadU64(pd + PD_OFF_CB_ARG)
                if (pdType == SCHDPOLL_TYPE_CALLBACK_EVENT) {
                    let _ = asmCallFn3(cbFn, evAddr, cbArg, 0u64)
                } else {
                    let cbFd = UInt64(Int64(Int32(rawReadU32(pd + PD_OFF_CB_FD))))
                    let _ = asmCallFn3(cbFn, cbFd, UInt64(events), cbArg)
                    if (pdType == SCHDPOLL_TYPE_CALLBACK_FD_OUTSIDE) {
                        schedFree(pd)
                    }
                }
            } else {
                if ((events & NETPOLL_READ_EVENT) != 0u32) {
                    let w = pollUnblock(pd, SCHDPOLL_READ, true)
                    if (w != 0u64) {
                        rawWriteU64(outBuf + UInt64(bufIdx) * 8u64, w)
                        bufIdx = bufIdx + 1i32
                    }
                }
                if ((events & NETPOLL_WRITE_EVENT) != 0u32) {
                    let w = pollUnblock(pd, SCHDPOLL_WRITE, true)
                    if (w != 0u64) {
                        rawWriteU64(outBuf + UInt64(bufIdx) * 8u64, w)
                        bufIdx = bufIdx + 1i32
                    }
                }
                if (socket) { atomicStoreReleaseU64(u64ToU64Ptr(pd + PD_COOKIE), data) }
            }
        }
        i = i + 1i32
    }
    if (rawReadU64(sch + SCH_OFF_NP_CLOSING_PD) != 0u64) {
        schdpollFreeClosingPds(sch)
    }
    return bufIdx
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampNotifyTask(argPtr: UInt64, argSz: UInt64): UInt64 {
    let _ = argSz
    let fd = UInt64(Int64(Int32(rawReadU32(argPtr + NUI_OFF_FD))))
    let ev = UInt64(rawReadU32(argPtr + NUI_OFF_EVENTS))
    let fnPtr = rawReadU64(argPtr + NUI_OFF_FUNC)
    let uarg = rawReadU64(argPtr + NUI_OFF_ARG)
    if (fnPtr != 0u64) {
        let _ = asmCallFn3(fnPtr, fd, ev, uarg)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampNotifyCb(fd: UInt64, events: UInt64, infoPtr: UInt64): UInt64 {
    let _ = fd
    rawWriteU32(infoPtr + NUI_OFF_EVENTS, UInt32(events))
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveCJThreadAttrInit(attrAddr)
    let _ = schedLiveCJThreadAttrCjFromCSet(attrAddr, true)
    let taskFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampNotifyTask
    let defSch = g_schedManagerAbi.words[1]
    let _ = schedLiveCJThreadNewCore(
        defSch, attrAddr,
        UInt64(CPointer<Unit>(taskFn).toUIntNative()),
        infoPtr, UInt32(NUI_SIZE), 0u64, 0u64, 0u64, 0u64, 0u64
    )
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdpollNotifyAdd(fd: Int32, events: Int32, fnPtr: UInt64, arg: UInt64): UInt64 {
    let sch = g_schedManagerAbi.words[1]
    if (fnPtr == 0u64 || sch == 0u64) { return 0u64 }
    let npfd = ensureSchNetpoll(sch)
    if (npfd == 0u64) { return 0u64 }
    let info = schedCalloc(NUI_SIZE)
    if (info == 0u64) { return 0u64 }
    rawWriteU32(info + NUI_OFF_FD, UInt32(fd))
    rawWriteU64(info + NUI_OFF_FUNC, fnPtr)
    rawWriteU64(info + NUI_OFF_ARG, arg)
    let pd = schedCalloc(PD_SIZE)
    if (pd == 0u64) {
        schedFree(info)
        return 0u64
    }
    let cbFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = schedTrampNotifyCb
    rawWriteU64(pd + PD_OFF_CB_FUNC, UInt64(CPointer<Unit>(cbFn).toUIntNative()))
    rawWriteU64(pd + PD_OFF_CB_ARG, info)
    rawWriteU32(pd + PD_OFF_CB_FD, UInt32(fd))
    rawWriteU32(pd + PD_OFF_TYPE, SCHDPOLL_TYPE_CALLBACK)
    if (schedLiveNetpollAdd(npfd, fd, pd, UInt32(events)) != 0i32) {
        pollAddFailed(sch, fd, pd, false, info)
        return 0u64
    }
    let _ = atomicFetchAddU32(u64ToU32Ptr(sch + SCH_WAITERS), 1u32)
    let _ = schedLiveProcessorWake(sch, 0u64)
    return pd
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdpollNotifyDel(fd: Int32, pd: UInt64): Int32 {
    let sch = g_schedManagerAbi.words[1]
    if (pd == 0u64 || sch == 0u64) { return ERRNO_SCHD_INVALID }
    let result = schedLiveSchdpollDel(sch, fd, pd, NETPOLL_ADDED)
    if (result == 0i32) { let _ = atomicFetchSubU32(u64ToU32Ptr(sch + SCH_WAITERS), 1u32) }
    return result
}

// =============================================================================
// 4. `SchdfdManager` ABI Bridge for `libcangjie-std-net.so` (`external.cpp`)
// =============================================================================
// `sizeof(SchdfdManager) == 2088` (`pthread_mutex_t initLock` @ +0 [40B], `slots[256]` @ +40 [2048B]).

const SCHDFD_MGR_SIZE: UInt64 = 2088u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdfdManagerInit(): UInt64 {
    let mgr = schedCalloc(SCHDFD_MGR_SIZE)
    if (mgr == 0u64) { return 0u64 }
    let err = rtHook(SCHED_HOOK_PTHREAD_MUTEX_INIT, mgr, 0u64, 0u64, 0u64)
    if (err != 0u64) {
        schedFree(mgr)
        return 0u64
    }
    return mgr
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveFreeSchdfdFd(schdFd: UInt64): UInt64 {
    if (schdFd == 0u64) { return 0u64 }
    schedFree(schdFd)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveFreeSchdfdManager(mgr: UInt64): UInt64 {
    if (mgr == 0u64) { return 0u64 }
    let _ = rtHook(SCHED_HOOK_PTHREAD_MUTEX_DESTROY, mgr, 0u64, 0u64, 0u64)
    schedFree(mgr)
    return 0u64
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func carrierPoll(fd: UInt64, events: UInt64): Int32 {
    var pfd = WinPollFd()
    pfd.fd = IntNative(fd)
    pfd.events = if (events == 1u64) { 0x0100i16 } else { 0x0010i16 }
    let r = sysWsaPoll(unsafe { CPointer<WinPollFd>(inout pfd) }, 1u32, 10i32)
    return if (r.isOk()) { Int32(r.valU64()) } else { -1i32 }
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func carrierPoll(fd: UInt64, events: UInt64): Int32 {
    var pfd = fd | (events << 32u64)
    return unsafe { poll(CPointer<UInt64>(inout pfd), 1u64, 10i32) }
}

@When[os != "Windows"]
@FastNative
foreign func poll(fds: CPointer<UInt64>, count: UInt64, timeoutMs: Int32): Int32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedInstallCarrierIO(): Bool {
    if (g_schedManagerAbi.words[52] == 0u64) {
        g_schedManagerAbi.words[52] = schedLiveSchdfdManagerInit()
    }
    return g_schedManagerAbi.words[52] != 0u64
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func installBreakFd(meta: UInt64): Bool {
    let fd = sysEventfd2(0u32, EFD_CLOEXEC | EFD_NONBLOCK)
    if (fd.isErr()) { return false }
    rawWriteU32(meta + NP_BREAK_FD, UInt32(fd.valI32()))
    return schedLiveNetpollAdd(meta, fd.valI32(), PD_NETPOLL_BREAK, EPOLLIN) == 0i32
}

@When[os != "Linux" && os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func installBreakFd(_: UInt64): Bool { return true }

@When[os != "macOS" && os != "iOS" && os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func transferBreak(np: UInt64, write: Bool): Unit {
    var one = 1u64
    let buf = unsafe { CPointer<UInt8>(inout one) }
    let fd = Int32(rawReadU32(np + NP_BREAK_FD))
    while (true) {
        let rc = if (write) { sysWrite(fd, buf, 8u64) } else { sysRead(fd, buf, 8u64) }
        if (!rc.isErr() || rc.errno() != SYS_EINTR) { return }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollBreak(sch: UInt64): Unit {
    if (sch == 0u64) { return }
    let np = memLdU64(u64ToU64Ptr(sch + SCH_OFF_NP_FD), MEMORY_ORDER_ACQUIRE)
    if (np == 0u64 || memLdU32(u64ToU32Ptr(np + NP_CONSUMER), MEMORY_ORDER_SEQ_CST) != NP_BLOCKING) { return }
    if (memCasU32(u64ToU32Ptr(np + NP_BREAK_PENDING), 0u32, 1u32) == 0u32) {
        transferBreak(np, true)
    }
}

// Only a deadline earlier than the published sleep can require a break.
// Zero also covers the interval between claiming the poller and scanning
// timers. The publisher and poller both fence before checking the other.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeTimerPoller(sch: UInt64, when: UInt64): Unit {
    atomicFenceSeqCst()
    let np = memLdU64(u64ToU64Ptr(sch + SCH_OFF_NP_FD), MEMORY_ORDER_ACQUIRE)
    if (np != 0u64 && memLdU32(u64ToU32Ptr(np + NP_CONSUMER), MEMORY_ORDER_SEQ_CST) == NP_BLOCKING) {
        let until = memLdU64(u64ToU64Ptr(np + NP_POLL_UNTIL), MEMORY_ORDER_ACQUIRE)
        if (until == 0u64 || when < until) { schedLiveNetpollBreak(sch) }
    } else {
        wakeSchmon(sch)
        if (curProcessor() == 0u64) { let _ = schedLiveProcessorWake(sch, 0u64) }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netpollAnyWaiters(sch: UInt64): Bool {
    return memLdU32(u64ToU32Ptr(sch + SCH_WAITERS), MEMORY_ORDER_ACQUIRE) != 0u32
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func pollCanBlock(np: UInt64): Bool {
    return np != 0u64 && Int32(rawReadU32(np + NP_BREAK_FD)) >= 0i32
}

// Called after pidleput and the last work check, with no P and no
// search reservation. -1 means another M owns the poll or none is needed.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pollIdle(sch: UInt64, out: UInt64): Int32 {
    if (!netpollAnyWaiters(sch) && !timerAnyExistenceInSchedule(sch)) { return -1i32 }
    let np = ensureSchNetpoll(sch)
    if (!pollCanBlock(np)) { return -1i32 }
    let owner = u64ToU32Ptr(np + NP_CONSUMER)
    if (memLdU32(owner, MEMORY_ORDER_RELAXED) != 0u32 || memCasU32(owner, 0u32, NP_BLOCKING) != 0u32) {
        return -1i32
    }
    atomicFenceSeqCst()
    let until = timerEarliest(sch)
    atomicStoreReleaseU64(u64ToU64Ptr(np + NP_POLL_UNTIL), until)
    var n = 0i32
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) == SCHD_STATE_RUNNING &&
        (until != 0u64 || netpollAnyWaiters(sch))) {
        let timeout = timerDelayMs(until)
        if (timeout != 0i32) { n = pollOwned(sch, np, out, POLL_READY_MAX, timeout) }
    }
    atomicStoreReleaseU64(u64ToU64Ptr(np + NP_POLL_UNTIL), 0u64)
    atomicStoreReleaseU32(owner, 0u32)
    return if (n < 0i32) { 0i32 } else { n }
}
