// One issuer per scheduler Thread, independent of Processor migration.
// The only cross-thread cancellation signal is Schdfd's closing bit.
package rt_net

@When[os == "Linux"]
import rt_sys.*
@When[os == "Linux"]
import rt_mem.*
@When[os == "Linux"]
import rt_sched.{
    schedWorkerIOState, schedInstallWorkerIO, schedMonotonicNanos,
    schedLiveCJThreadGetHandle, schedLiveGetCJThreadScheduler, schedLiveCJThreadPark,
    schedLiveCJThreadReadyForBroadcast, schedLiveProcessorWake,
    WORKER_IO_POLL, WORKER_IO_IDLE, WORKER_IO_EXIT
}
@When[os == "Linux"]
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}

const IO_FALLBACK = -2147483647i32
const IO_READ = 0i32
const IO_WRITE = 1i32
const IO_ACCEPT = 2i32
const IO_POLL = 3i32

// Worker state. A zero head permits the ordinary epoll/futex idle path.
const IO_RING = 0u64
const IO_HEAD = 8u64
const IO_COUNT = 16u64
const IO_NEXT_DEADLINE = 24u64
const IO_CLOSE_EPOCH = 32u64
const IO_BATCH = 64u64
const IO_BYTES = 4096u64
const IO_ENTRIES = 1024u32

// Intrusive completion slots live in the suspended native frames. The
// owner unlinks each slot before publishing its CJThread to another worker.
// A cancel has a distinct tag and holds a second reference until its CQE.
const OP_NEXT = 0u64
const OP_LINK = 8u64
const OP_ENTRY = 16u64
const OP_TASK = 24u64
const OP_DEADLINE = 32u64
const OP_REFS = 40u64
const OP_REASON = 48u64
const OP_RESULT = 52u64
@When[os == "Linux"]
var g_ioCloseEpoch = 0u64

@When[os != "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalRingClose(): Unit {}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalRingClose(): Unit {
    let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_ioCloseEpoch) }, 1u64)
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func workerRing(): UInt64 {
    let bits = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_ringCaps) })
    if ((bits & PROBED) != 0u64 && (bits & (SUPPORTED | FORCED)) != (SUPPORTED | FORCED)) { return 0u64 }
    let slot = schedWorkerIOState()
    if (slot == 0u64) { return 0u64 }
    let cached = rawReadU64(slot)
    if (cached != 0u64) { return if (cached == 1u64) { 0u64 } else { cached } }
    // Cache denial (including a worker-local resource limit) as well as
    // success. Auto stays on epoll unless the full ablation favors rings.
    rawWriteU64(slot, 1u64)
    let caps = ioUringProbeCapabilities()
    if (!caps.supported || !caps.forced) { return 0u64 }
    let ring = ioUringCreate(IO_ENTRIES, caps.deferTaskrun)
    if (ring == 0u64) { return 0u64 }
    let state = vmemCommitAnon(IO_BYTES)
    if (state == 0u64) { ioUringDestroy(ring); return 0u64 }
    rawWriteU64(state + IO_RING, ring)
    rawWriteU64(state + IO_NEXT_DEADLINE, !0u64)
    schedInstallWorkerIO(state, pumpWorkerRing)
    return state
}

// No SQPOLL, no other issuer and exactly one newly published SQE. If
// enter fails without consuming it, retract the tail before falling back.
// Never replay a consumed send or accept.
@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func submitOne(ring: UInt64): Bool {
    let r = unsafe { ringPtr(ring).read() }
    let tail = rawReadU32(r.sqTail)
    while (true) {
        let rc = ioUringSubmit(ring)
        if (rc == 1i32 || ringLoad(r.sqHead) == tail) { return true }
        if (rc != -SYS_EINTR) {
            ringStore(r.sqTail, tail - 1u32)
            return false
        }
    }
    return false
}

@When[os != "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func socketCompletion(_: Int32, _: Int32, _: UInt64, _: UInt64, _: Int32, _: UInt64): Int32 {
    return IO_FALLBACK
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func socketCompletion(fd: Int32, kind: Int32, addr: UInt64, size: UInt64, flags: Int32, ns: UInt64): Int32 {
    if (ns == 0u64) { return IO_FALLBACK }
    let state = workerRing()
    if (state == 0u64 || rawReadU64(state + IO_COUNT) >= UInt64(IO_ENTRIES)) { return IO_FALLBACK }
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64 || (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64) {
        return -ERRNO_SCHDFD_FD_CLOSING
    }
    var slot = VArray<UInt64, $7>(repeat: 0u64)
    let op = UInt64(unsafe { CPointer<UInt64>(inout slot).toUIntNative() })
    let ring = rawReadU64(state + IO_RING)
    var sqe = IoUringSqe()
    sqe.fd = fd
    sqe.userData = op
    if (kind == IO_ACCEPT) {
        sqe.opcode = IORING_OP_ACCEPT
        sqe.addr = addr
        sqe.off = size
        sqe.opFlags = UInt32(NET_SOCK_NONBLOCK | NET_SOCK_CLOEXEC)
    } else if (kind == IO_POLL) {
        // Split nonblocking API: the caller has released its array.
        sqe.opcode = IORING_OP_POLL_ADD
        sqe.opFlags = if (flags == SCHDFD_EV_READ) { EPOLLIN | EPOLLRDHUP } else { EPOLLOUT }
    } else {
        sqe.opcode = if (kind == IO_READ) { IORING_OP_RECV } else { IORING_OP_SEND }
        sqe.addr = addr
        sqe.len = UInt32(size)
        sqe.opFlags = UInt32(if (kind == IO_READ) { flags } else { flags | NET_MSG_NOSIGNAL })
    }
    var deadline = !0u64
    if (ns != !0u64) {
        let now = UInt64(schedMonotonicNanos())
        if (ns < !0u64 - now) { deadline = now + ns }
    }
    if (!ringEnqueue(ring, sqe) || !submitOne(ring)) { return IO_FALLBACK }
    let head = rawReadU64(state + IO_HEAD)
    rawWriteU64(op + OP_NEXT, head)
    rawWriteU64(op + OP_LINK, state + IO_HEAD)
    if (head != 0u64) { rawWriteU64(head + OP_LINK, op + OP_NEXT) }
    rawWriteU64(state + IO_HEAD, op)
    rawWriteU64(state + IO_COUNT, rawReadU64(state + IO_COUNT) + 1u64)
    rawWriteU64(op + OP_ENTRY, entry)
    rawWriteU64(op + OP_TASK, schedLiveCJThreadGetHandle())
    rawWriteU64(op + OP_DEADLINE, deadline)
    rawWriteU64(op + OP_REFS, 1u64)
    if (deadline < rawReadU64(state + IO_NEXT_DEADLINE)) { rawWriteU64(state + IO_NEXT_DEADLINE, deadline) }
    // The owner cannot harvest until Mcall has saved this CJThread.
    let _ = schedLiveCJThreadPark(0u64, 0u32, 0u64)
    let result = Int32(rawReadU32(op + OP_RESULT))
    if (result == -125i32 && rawReadU32(op + OP_REASON) != 0u32) { // ECANCELED
        return -Int32(rawReadU32(op + OP_REASON))
    }
    if (result == -SYS_EAGAIN || result == -SYS_EINVAL || result == -95i32 || result == -SYS_EINTR) {
        return IO_FALLBACK
    }
    return result
}

// Most passes need neither a list walk nor a clock read. Close publishes
// the bit before incrementing the epoch. Only the issuer touches the SQ.
@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func checkCancellations(state: UInt64, exiting: Bool): UInt64 {
    let epoch = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_ioCloseEpoch) })
    let first = rawReadU64(state + IO_NEXT_DEADLINE)
    let now = if (first == !0u64) { 0u64 } else { UInt64(schedMonotonicNanos()) }
    if (!exiting && first > now && epoch == rawReadU64(state + IO_CLOSE_EPOCH)) { return first - now }
    rawWriteU64(state + IO_CLOSE_EPOCH, epoch)
    let ring = rawReadU64(state + IO_RING)
    var next = !0u64
    var op = rawReadU64(state + IO_HEAD)
    while (op != 0u64) {
        if (rawReadU32(op + OP_REASON) == 0u32) {
            let entry = rawReadU64(op + OP_ENTRY)
            let closing = exiting || (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64
            let deadline = rawReadU64(op + OP_DEADLINE)
            if (closing || deadline <= now) {
                if (ioUringPrepCancel(ring, op, op | 1u64) && submitOne(ring)) {
                    rawWriteU32(op + OP_REASON, UInt32(if (closing) { ERRNO_SCHDFD_FD_CLOSING } else { ERRNO_SCHDFD_TIMEOUT }))
                    rawWriteU64(op + OP_REFS, 2u64)
                } else {
                    next = now // retry on the next pass
                }
            } else if (deadline < next) {
                next = deadline
            }
        }
        op = rawReadU64(op + OP_NEXT)
    }
    rawWriteU64(state + IO_NEXT_DEADLINE, next)
    return next - now
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func drainWorker(state: UInt64): Unit {
    let batch = state + IO_BATCH
    let ring = rawReadU64(state + IO_RING)
    let sch = schedLiveGetCJThreadScheduler()
    var ready = 0u32
    while (true) {
        let n = ioUringDrainCqes(ring, batch, batch + 512u64, batch + 768u64, 64u32)
        var i = 0u64
        while (i < UInt64(n)) {
            let tag = rawReadU64(batch + i * 8u64)
            let op = tag & !1u64
            if (op == tag) { rawWriteU32(op + OP_RESULT, rawReadU32(batch + 512u64 + i * 4u64)) }
            let refs = rawReadU64(op + OP_REFS) - 1u64
            rawWriteU64(op + OP_REFS, refs)
            if (refs == 0u64) {
                let link = rawReadU64(op + OP_LINK)
                let next = rawReadU64(op + OP_NEXT)
                rawWriteU64(link, next)
                if (next != 0u64) { rawWriteU64(next + OP_LINK, link) }
                rawWriteU64(state + IO_COUNT, rawReadU64(state + IO_COUNT) - 1u64)
                let _ = schedLiveCJThreadReadyForBroadcast(rawReadU64(op + OP_TASK), sch)
                ready++
            }
            i++
        }
        if (n < 64u32) { break }
    }
    if (ready > 1u32) { let _ = schedLiveProcessorWake(sch, 0u64) }
    if (rawReadU64(state + IO_HEAD) == 0u64) { rawWriteU64(state + IO_NEXT_DEADLINE, !0u64) }
}

// Bound idle waits for cross-thread closes, shared epoll and scheduler
// timers. GETEVENTS also pumps DEFER_TASKRUN when the worker is busy.
@When[os == "Linux"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pumpWorkerRing(state: UInt64, mode: UInt64): UInt64 {
    let exiting = mode == WORKER_IO_EXIT
    let ring = rawReadU64(state + IO_RING)
    while (rawReadU64(state + IO_HEAD) != 0u64) {
        let remain = checkCancellations(state, exiting)
        let wait = if (remain < 1_000_000u64) { remain } else { 1_000_000u64 }
        let min = if (mode != WORKER_IO_POLL && wait != 0u64) { 1u32 } else { 0u32 }
        if (ioUringSubmitAndWait(ring, min, wait) == -95i32 && min != 0u32) {
            // Pre-EXT_ARG kernels support polling the ring fd.
            let token = syncEnterSaferegion()
            let _ = sysPoll1(unsafe { ringPtr(ring).read().fd }, POLLIN, wait)
            syncLeaveSaferegion(token)
        }
        drainWorker(state)
        if (!exiting) { return 1u64 }
    }
    if (exiting) {
        ioUringDestroy(ring)
        let _ = vmemRelease(state, IO_BYTES)
    }
    return 0u64
}
