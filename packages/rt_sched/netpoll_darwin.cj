// Native Darwin poller. One consumer owns the entire kevent array, including
// during nonblocking probes. A probe cannot steal a blocking consumer's wake.
package rt_sched

@When[os == "macOS" || os == "iOS"]
import rt_sys.{
    DarwinKevent, KernelTimespec, sysPollCreate, sysPollWait,
    DARWIN_EV_ADD, DARWIN_EV_CLEAR, DARWIN_EV_DELETE, DARWIN_EV_ENABLE,
    DARWIN_EV_EOF, DARWIN_EV_ERROR, DARWIN_EVFILT_READ, DARWIN_EVFILT_WRITE,
    DARWIN_EVFILT_USER, DARWIN_NOTE_TRIGGER, SYS_EINTR, SYS_ETIMEDOUT, SYS_ENOENT,
    EPOLLIN, EPOLLPRI, EPOLLOUT, EPOLLRDHUP, EPOLLHUP, EPOLLERR
}
@When[os == "macOS" || os == "iOS"]
import rt_mem.{rawReadU32, rawReadU64, rawWriteU32, atomicStoreReleaseU32}

@When[os == "macOS" || os == "iOS"]
const POLL_EVENT_SIZE = 32u64
@When[os == "macOS" || os == "iOS"]
const KQ_WAKE_IDENT = 0x434a574bu64

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func kqSubmit(kq: Int32, changes: CPointer<DarwinKevent>, count: Int32): Int32 {
    while (true) {
        let rc = sysPollWait(kq, changes, count, CPointer<DarwinKevent>(), 0i32, CPointer<KernelTimespec>())
        if (rc.isOk()) { return 0i32 }
        if (rc.errno() != SYS_EINTR) { return rc.errno() }
    }
    return SYS_EINTR
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func kqWake(kq: Int32, trigger: Bool): Bool {
    var ev = DarwinKevent()
    ev.ident = KQ_WAKE_IDENT
    ev.filter = DARWIN_EVFILT_USER
    ev.flags = DARWIN_EV_CLEAR | (if (trigger) { DARWIN_EV_ENABLE } else { DARWIN_EV_ADD })
    if (trigger) { ev.fflags = DARWIN_NOTE_TRIGGER }
    return kqSubmit(kq, unsafe { CPointer<DarwinKevent>(inout ev) }, 1i32) == 0i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollCreate(): UInt64 {
    let meta = schedCalloc(NP_META_SIZE)
    if (meta == 0u64) { return 0u64 }
    let res = sysPollCreate()
    if (res.isErr()) {
        schedFree(meta)
        return 0u64
    }
    rawWriteU32(meta, UInt32(res.valI32()))
    rawWriteU32(meta + NP_BREAK_FD, 0xffff_ffffu32)
    if (!kqWake(res.valI32(), false)) {
        let _ = schedLiveNetpollExit(meta)
        return 0u64
    }
    return meta
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func transferBreak(np: UInt64, write: Bool): Unit {
    // EV_CLEAR drains the notification. On failure allow a later retry.
    if (write && !kqWake(Int32(rawReadU32(np)), true)) {
        atomicStoreReleaseU32(u64ToU32Ptr(np + NP_BREAK_PENDING), 0u32)
    }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func pollCanBlock(np: UInt64): Bool { return np != 0u64 }

// Schdfd publishes the same generation cookie for both directions before
// submitting this change list. Neither direction needs rearming after EAGAIN.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func kqWatch(kq: Int32, fd: Int32, data: UInt64, flags: UInt16, rd: Bool, wr: Bool): Int32 {
    var first = DarwinKevent()
    first.ident = UInt64(fd)
    first.flags = flags
    first.udata = data
    first.filter = if (rd) { DARWIN_EVFILT_READ } else { DARWIN_EVFILT_WRITE }
    var second = first
    second.filter = DARWIN_EVFILT_WRITE
    var pair: VArray<DarwinKevent, $2> = [first, second]
    let changes = unsafe { CPointer<DarwinKevent>(inout pair) }
    let count = if (rd && wr) { 2i32 } else { 1i32 }
    let rc = kqSubmit(kq, changes, count)
    if (rc == SYS_ENOENT && flags == DARWIN_EV_DELETE) {
        if (count == 1i32) { return 0i32 }
        // A single-filter subscription may have no READ entry. The kernel
        // can stop at that error before applying the second delete.
        let last = kqSubmit(kq, unsafe { changes + 1 }, 1i32)
        return if (last == SYS_ENOENT) { 0i32 } else { last }
    }
    if (rc != 0i32 && count == 2i32 && flags != DARWIN_EV_DELETE) {
        // A failed WRITE add may have left READ attached.
        first.flags = DARWIN_EV_DELETE
        let _ = kqSubmit(kq, unsafe { CPointer<DarwinKevent>(inout first) }, 1i32)
    }
    return rc
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollAdd(npfd: UInt64, fd: Int32, data: UInt64, events: UInt32): Int32 {
    return kqChange(npfd, fd, data, events, DARWIN_EV_ADD | DARWIN_EV_CLEAR)
}

// Native callers specify the individual EVFILT_* to remove. The internal
// scheduler closes both directions via schedLiveNetpollDel.
@When[os == "macOS" || os == "iOS"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func darwinNetpollDel(npfd: UInt64, fd: Int32, events: UInt32): Int32 {
    return kqChange(npfd, fd, 0u64, events, DARWIN_EV_DELETE)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func kqChange(npfd: UInt64, fd: Int32, data: UInt64, events: UInt32, flags: UInt16): Int32 {
    if (npfd == 0u64) { return ERRNO_NETPOLL_UNINIT }
    // Native notify clients can also pass a single signed EVFILT_* value.
    let readOnly = Int32(events) == Int32(DARWIN_EVFILT_READ)
    let writeOnly = Int32(events) == Int32(DARWIN_EVFILT_WRITE)
    let rd = !writeOnly && (events & (EPOLLIN | EPOLLPRI | EPOLLRDHUP)) != 0u32
    let wr = !readOnly && (events & EPOLLOUT) != 0u32
    if (fd < 0i32 || (!rd && !wr)) { return ERRNO_NETPOLL_ARG_INVALID }
    return kqWatch(Int32(rawReadU32(npfd)), fd, data, flags, rd, wr)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollDel(npfd: UInt64, fd: Int32): Int32 {
    if (npfd == 0u64) { return ERRNO_NETPOLL_UNINIT }
    return kqWatch(Int32(rawReadU32(npfd)), fd, 0u64, DARWIN_EV_DELETE, true, true)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollWait(npfd: UInt64, eventsAddr: UInt64, maxEvents: Int32, timeoutMs: Int32): Int32 {
    if (npfd == 0u64 || eventsAddr == 0u64 || maxEvents <= 0i32) { return -1i32 }
    let kq = Int32(rawReadU32(npfd))
    let events = CPointer<DarwinKevent>(u64ToU8Ptr(eventsAddr))
    let cap = if (maxEvents > POLL_EVENTS) { POLL_EVENTS } else { maxEvents }
    var ts = KernelTimespec()
    var timeout = CPointer<KernelTimespec>()
    if (timeoutMs >= 0i32) {
        ts.tvSec = Int64(timeoutMs / 1000i32)
        if (ts.tvSec > 1000000) { ts.tvSec = 1000000 }
        ts.tvNsec = Int64(timeoutMs % 1000i32) * 1000000
        timeout = unsafe { CPointer<KernelTimespec>(inout ts) }
    }
    // rt_sync depends on rt_sched. rtWorkerHook supplies syncEnterSaferegion
    // and syncLeaveSaferegion without a reverse package dependency.
    let token = workerCall(MN_ENTER_SAFE, 0u64, 0u64)
    let rc = sysPollWait(kq, CPointer<DarwinKevent>(), 0i32, events, cap, timeout)
    let _ = workerCall(MN_LEAVE_SAFE, token, 0u64)
    if (rc.isOk()) { return rc.valI32() }
    // Return to the scheduler to recheck timers after an interrupted wait.
    if (rc.errno() == SYS_EINTR || rc.errno() == SYS_ETIMEDOUT) { return 0i32 }
    return -1i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func pollDecode(addr: UInt64): (UInt32, UInt64) {
    let ev = unsafe { CPointer<DarwinKevent>(u64ToU8Ptr(addr)).read() }
    if (ev.filter == DARWIN_EVFILT_USER && ev.ident == KQ_WAKE_IDENT) {
        return (0u32, PD_NETPOLL_BREAK)
    }
    if (ev.filter != DARWIN_EVFILT_READ && ev.filter != DARWIN_EVFILT_WRITE) {
        return (0u32, 0u64)
    }
    var mask = if (ev.filter == DARWIN_EVFILT_READ) { EPOLLIN } else { EPOLLOUT }
    // Both shared waiter masks include HUP and ERR. Let each task retry
    // its own operation to observe buffered input or the actual socket error.
    if ((ev.flags & DARWIN_EV_EOF) != 0u16) { mask = mask | EPOLLHUP | EPOLLRDHUP }
    if ((ev.flags & DARWIN_EV_ERROR) != 0u16) { mask = mask | EPOLLERR }
    return (mask, ev.udata)
}

// A failed second filter can race a READ edge already in the consumer's
// batch. After rollback, use the close protocol to wait for a pinned cookie
// or defer the descriptor free until dispatch has finished.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pollAddFailed(sch: UInt64, fd: Int32, pd: UInt64, _: Bool, _: UInt64): Unit {
    let _ = schedLiveSchdpollDel(sch, fd, pd, 0i32)
}
