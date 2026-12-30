// One issuer per scheduler Thread, independent of Processor migration.
// Remote readers can consume queued bytes or request retirement. Only
// the owning thread submits, cancels and drains kernel operations.
package rt_net

@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_sys.*
@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_mem.*
@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_sched.{
    schedWorkerIOState, schedInstallWorkerIO, schedMonotonicNanos,
    schedLiveCJThreadGetHandle, schedLiveGetCJThreadScheduler, schedLiveCJThreadPark,
    schedLiveCJThreadReadyForBroadcast, schedLiveProcessorWake,
    schedLiveWaitqueuePark, schedLiveWaitqueueWakeOne, schedLiveWaitqueueGetWaitNum,
    WAIT_QUEUE_TIMEOUT_ERR, ERRNO_WQ_CALLBACK_TRUE, WORKER_IO_POLL, WORKER_IO_EXIT
}
@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}

const IO_FALLBACK = -2147483647i32
const IO_READ = 0i32
const IO_WRITE = 1i32
const IO_ACCEPT = 2i32
const IO_POLL = 3i32

const IORING_SETUP_TASKRUN_FLAG = 0x200u32
const IORING_SQ_CQ_OVERFLOW = 2u32
const IORING_SQ_TASKRUN = 4u32

// Worker state. A zero operation count permits the ordinary epoll/futex idle path.
const IO_RING = 0u64
const IO_HEAD = 8u64
const IO_COUNT = 16u64
const IO_NEXT_DEADLINE = 24u64
const IO_CLOSE_EPOCH = 32u64
const IO_STREAMS = 40u64
const IO_TICK = 48u64
const IO_POOL_LOCK = 56u64
const IO_POOL_TRIED = 60u64
const IO_SEND_RESULT = 64u64
const IO_RESCAN = 68u64
const IO_BYTES = 4096u64
const IO_ENTRIES = 1024u64
const POOL_ENTRIES = 256u64
const POOL_STRIDE = 2048u64
// One 16-byte node per provided buffer: next, remaining length, offset.
const POOL_DATA = POOL_ENTRIES * POOL_STRIDE
const POOL_BYTES = POOL_DATA + POOL_ENTRIES * 16u64

// A stable, demand-paged slot per Schdfd. Its lock protects ownership and
// the FIFO across CJThread migration. List links belong only to the issuer.
// The extra Schdfd reference spans *all* shots and the cancel CQE, preventing
// fd reuse even when the kernel has not yet consumed a batched SQE.
const ST_SIZE = 128u64
const ST_NEXT = 0u64
const ST_OWNER = 8u64
const ST_ENTRY = 16u64
const ST_HEAD = 24u64
const ST_TAIL = 32u64
const ST_LOCK = 40u64
const ST_KIND = 44u64
const ST_FLAGS = 48u64
const ST_ERROR = 52u64
const ST_SKIP = 56u64
const ST_QUEUE = 64u64
const ST_WAITER = 112u64
const ST_DEADLINE = 120u64
// An accepted fd is unique until handed off or closed. Its own slot
// supplies the FIFO node, independently of the listener's slot.
const ST_ACCEPT_NODE = 96u64
const ST_ARMED = 1u32
const ST_CANCEL = 2u32
const ST_RETIRE = 4u32
const ST_SPLIT = 8u32
const MIGRATION_WAITS = 16u32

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
@When[os == "Linux" && env != "android" && env != "ohos"]
var g_ioCloseEpoch = 0u64

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalRingClose(): Unit {}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalRingClose(): Unit {
    let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_ioCloseEpoch) }, 1u64)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func workerRing(): UInt64 {
    let bits = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_ringCaps) })
    if ((bits & PROBED) != 0u64 && (bits & (SUPPORTED | FORCED)) != (SUPPORTED | FORCED)) { return 0u64 }
    let slot = schedWorkerIOState()
    if (slot == 0u64) { return 0u64 }
    let cached = rawReadU64(slot)
    if (cached != 0u64) { return if (cached == 1u64) { 0u64 } else { cached } }
    // Cache denial (including a worker-local resource limit) as well as
    // success. Keep auto on epoll unless rings win across concurrency levels.
    rawWriteU64(slot, 1u64)
    let caps = ioUringProbeCapabilities()
    if (!caps.supported || !caps.forced) { return 0u64 }
    // Allow task work on ordinary syscall returns (notably sendto), so
    // a ready CQ can be harvested without entering the kernel again.
    let setup = ringSetup(UInt32(IO_ENTRIES), IORING_SETUP_SINGLE_ISSUER |
        IORING_SETUP_COOP_TASKRUN | IORING_SETUP_TASKRUN_FLAG)
    if (setup.isErr()) { return 0u64 }
    let ring = setup.valU64()
    // A sandbox can permit setup but deny enter. Verify it before
    // parking any tasks or giving the kernel a payload address.
    if (ioUringSubmitAndWait(ring, 0u32, 0u64) < 0i32) {
        ioUringDestroy(ring)
        return 0u64
    }
    let state = vmemCommitAnon(IO_BYTES)
    if (state == 0u64) { ioUringDestroy(ring); return 0u64 }
    rawWriteU64(state + IO_RING, ring)
    rawWriteU64(state + IO_NEXT_DEADLINE, !0u64)
    if (caps.hasBufRing && (caps.features & IORING_FEAT_NODROP) != 0u32) { let _ = ensureStreams() }
    schedInstallWorkerIO(state, pumpWorkerRing)
    return state
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func socketCompletion(_: Int32, _: Int32, _: UInt64, _: UInt64, _: Int32, _: UInt64): Int32 {
    return IO_FALLBACK
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func socketCompletion(fd: Int32, kind: Int32, addr: UInt64, size: UInt64, flags: Int32, ns: UInt64): Int32 {
    if (ns == 0u64) { return IO_FALLBACK }
    let state = workerRing()
    if (state == 0u64 || rawReadU64(state + IO_COUNT) >= IO_ENTRIES) { return IO_FALLBACK }
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64 || (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64) {
        return -ERRNO_SCHDFD_FD_CLOSING
    }
    var slot = VArray<UInt64, $7>(repeat: 0u64)
    let op = UInt64(unsafe { CPointer<UInt64>(inout slot).toUIntNative() })
    let ring = rawReadU64(state + IO_RING)
    let queued = if (kind == IO_ACCEPT) {
        ioUringPrepAccept(ring, fd, addr, size, op)
    } else if (kind == IO_POLL) {
        let events = if (flags == SCHDFD_EV_READ) { EPOLLIN | EPOLLRDHUP } else { EPOLLOUT }
        ioUringPrepPollAdd(ring, fd, events, op)
    } else {
        let opcode = if (kind == IO_READ) { IORING_OP_RECV } else { IORING_OP_SEND }
        let msg = if (kind == IO_READ) { flags } else { flags | NET_MSG_NOSIGNAL }
        ringEnqueue(ring, opcode, fd, addr, UInt32(size), UInt32(msg), op, 0u64, 0u16, false)
    }
    if (!queued) { return IO_FALLBACK }
    var deadline = !0u64
    if (ns != !0u64) {
        let now = UInt64(schedMonotonicNanos())
        if (ns < !0u64 - now) { deadline = now + ns }
    }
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
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func checkCancellations(state: UInt64, exiting: Bool): UInt64 {
    let epoch = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_ioCloseEpoch) })
    let first = rawReadU64(state + IO_NEXT_DEADLINE)
    let now = if (first == !0u64) { 0u64 } else { UInt64(schedMonotonicNanos()) }
    let rescan = netU32Ptr(state + IO_RESCAN)
    if (!exiting && first > now && epoch == rawReadU64(state + IO_CLOSE_EPOCH) &&
        atomicLoadAcquireU32(rescan) == 0u32) { return first - now }
    // Clear before taking any stream lock. A concurrent change is either
    // covered by this scan or remains visible on the next dispatch.
    atomicStoreReleaseU32(rescan, 0u32)
    rawWriteU64(state + IO_CLOSE_EPOCH, epoch)
    let ring = rawReadU64(state + IO_RING)
    var next = retireStreams(state, exiting, now)
    var op = rawReadU64(state + IO_HEAD)
    while (op != 0u64) {
        if (rawReadU32(op + OP_REASON) == 0u32) {
            let entry = rawReadU64(op + OP_ENTRY)
            let closing = exiting || (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64
            let deadline = rawReadU64(op + OP_DEADLINE)
            if (closing || deadline <= now) {
                if (ioUringPrepCancel(ring, op, op | 1u64)) {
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

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func drainWorker(state: UInt64): Unit {
    let r = unsafe { ringPtr(rawReadU64(state + IO_RING)).read() }
    var head = rawReadU32(r.cqHead)
    let tail = ringLoad(r.cqTail)
    if (head == tail) { return }
    let sch = schedLiveGetCJThreadScheduler()
    var readyCount = 0u32
    // Consume directly from the shared CQ. Only advance the head after
    // reading all fields. No scratch arrays or second pass over the CQEs.
    while (head != tail) {
        let addr = r.cqes + UInt64(head & r.cqMask) * 16u64
        let cqe = unsafe { CPointer<IoUringCqe>(RawAddr.make(addr).toBytePtr()).read() }
        head++
        let tag = cqe.userData
        if (tag == 0u64) {
            rawWriteU32(state + IO_SEND_RESULT, UInt32(cqe.res))
        } else if ((tag & 2u64) != 0u64) {
            streamCompletion(state, tag, cqe.res, cqe.flags)
        } else {
            let op = tag & !1u64
            if (op == tag) { rawWriteU32(op + OP_RESULT, UInt32(cqe.res)) }
            let refs = rawReadU64(op + OP_REFS) - 1u64
            rawWriteU64(op + OP_REFS, refs)
            if (refs == 0u64) {
                let link = rawReadU64(op + OP_LINK)
                let next = rawReadU64(op + OP_NEXT)
                rawWriteU64(link, next)
                if (next != 0u64) { rawWriteU64(next + OP_LINK, link) }
                rawWriteU64(state + IO_COUNT, rawReadU64(state + IO_COUNT) - 1u64)
                if (schedLiveCJThreadReadyForBroadcast(rawReadU64(op + OP_TASK), sch)) { readyCount++ }
            }
        }
    }
    ringStore(r.cqHead, head)
    if (readyCount > 1u32) { let _ = schedLiveProcessorWake(sch, 0u64) }
    if (rawReadU64(state + IO_COUNT) == 0u64) { rawWriteU64(state + IO_NEXT_DEADLINE, !0u64) }
}

// Bound idle waits for cross-thread closes, shared epoll and scheduler
// timers. Short submissions stay in the SQ suffix between kernel head
// and published tail. Never resubmit a consumed operation.
@When[os == "Linux" && env != "android" && env != "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pumpWorkerRing(state: UInt64, mode: UInt64): UInt64 {
    let exiting = mode == WORKER_IO_EXIT
    let ring = rawReadU64(state + IO_RING)
    // Defer pending SQEs to the next send while the worker has runnable
    // tasks. Bound the batch by dispatches and flush immediately on idle.
    if (mode == WORKER_IO_POLL) {
        let tick = (rawReadU64(state + IO_TICK) + 1u64) & 15u64
        rawWriteU64(state + IO_TICK, tick)
        if (tick != 0u64) { return 0u64 }
    }
    while (rawReadU64(state + IO_COUNT) != 0u64) {
        let remain = checkCancellations(state, exiting)
        if (rawReadU64(state + IO_COUNT) == 0u64) { break }
        let wait = if (remain < 1_000_000u64) { remain } else { 1_000_000u64 }
        let min = if (mode != WORKER_IO_POLL && wait != 0u64) { 1u32 } else { 0u32 }
        let r = unsafe { ringPtr(ring).read() }
        let pending = rawReadU32(r.sqTail) != ringLoad(r.sqHead)
        let idle = min != 0u32 && rawReadU32(r.cqHead) == ringLoad(r.cqTail)
        if (pending && !idle) { let _ = ioUringSubmit(ring) }
        if (idle && ioUringSubmitAndWait(ring, min, wait) == -95i32) {
            // Pre-EXT_ARG kernels support polling the ring fd.
            let _ = ioUringSubmit(ring)
            let token = syncEnterSaferegion()
            let _ = sysPoll1(unsafe { ringPtr(ring).read().fd }, POLLIN, wait)
            syncLeaveSaferegion(token)
        }
        drainWorker(state)
        if (!exiting) { return 1u64 }
    }
    if (exiting) {
        let data = unsafe { ringPtr(ring).read().data }
        ioUringDestroy(ring)
        if (data != 0u64) { let _ = vmemRelease(data, POOL_BYTES) }
        let _ = vmemRelease(state, IO_BYTES)
    }
    return 0u64
}

// 2-level demand-paged stream slot directory (matching schdfd.cj):
// 2048 L1 pointers (16 KiB) -> lazy 1024 * ST_SIZE (128 KiB) L2 chunks per fd range.
const ST_L1_COUNT: UInt64 = 2048u64
const ST_L1_BYTES: UInt64 = ST_L1_COUNT * 8u64
const ST_L2_BITS: UInt64 = 10u64
const ST_L2_COUNT: UInt64 = 1u64 << ST_L2_BITS
const ST_L2_BYTES: UInt64 = ST_L2_COUNT * ST_SIZE

@When[os == "Linux" && env != "android" && env != "ohos"]
var g_streamTable = 0u64

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ensureStreams(): Bool {
    let ptr = unsafe { CPointer<UInt64>(inout g_streamTable) }
    if (atomicLoadAcquireU64(ptr) != 0u64) { return true }
    let l1 = vmemCommitAnon(ST_L1_BYTES)
    if (l1 == 0u64) { return false }
    if (!atomicCasBoolU64(ptr, 0u64, l1)) { let _ = vmemRelease(l1, ST_L1_BYTES) }
    return true
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamSlot(fd: Int32, create: Bool): UInt64 {
    if (fd < 0i32 || fd > SCHDFD_MAX_FD) { return 0u64 }
    let l1 = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_streamTable) })
    if (l1 == 0u64) { return 0u64 }
    let idx1 = UInt64(fd) >> ST_L2_BITS
    let idx2 = UInt64(fd) & (ST_L2_COUNT - 1u64)
    let l2Slot = netU64Ptr(l1 + idx1 * 8u64)
    var l2 = atomicLoadAcquireU64(l2Slot)
    if (l2 == 0u64) {
        if (!create) { return 0u64 }
        let fresh = vmemCommitAnon(ST_L2_BYTES)
        if (fresh == 0u64) { return 0u64 }
        let prev = atomicCasValU64(l2Slot, 0u64, fresh)
        if (prev == 0u64) {
            l2 = fresh
        } else {
            let _ = vmemRelease(fresh, ST_L2_BYTES)
            l2 = prev
        }
    }
    return l2 + idx2 * ST_SIZE
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamLock(addr: UInt64): Unit {
    while (!atomicCasBoolU32(netU32Ptr(addr), 0u32, 1u32)) { cpuPause() }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamUnlock(addr: UInt64): Unit {
    atomicStoreReleaseU32(netU32Ptr(addr), 0u32)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func armStream(ring: UInt64, st: UInt64, fd: Int32, kind: Int32): Bool {
    if (kind == IO_ACCEPT) { return ioUringPrepAcceptMultishot(ring, fd, st | 2u64) }
    return ioUringPrepRecvMultishot(ring, fd, st | 2u64)
}

// Both accept and split receive now arm with the Schdfd read lock and
// ST_LOCK held. The stream holds no reference to an SDK array.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func startStream(state: UInt64, st: UInt64, fd: Int32, kind: Int32): Bool {
    if (state == 0u64 || rawReadU64(state + IO_COUNT) >= IO_ENTRIES) { return false }
    let ring = rawReadU64(state + IO_RING)
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64) { return false }
    // Accept and one-shot I/O need no payload pool. Only allocate it
    // when an empty TCP read is about to park on this issuer.
    if (kind == IO_READ && unsafe { ringPtr(ring).read().buffers } == 0u64) {
        if (rawReadU32(state + IO_POOL_TRIED) != 0u32) { return false }
        rawWriteU32(state + IO_POOL_TRIED, 1u32)
        if (!ioUringProbeCapabilities().hasBufRing) { return false }
        let data = vmemCommitAnon(POOL_BYTES)
        if (data == 0u64) { return false }
        if (!ioUringRegisterBufRing(ring, 1u16, UInt32(POOL_ENTRIES), data, UInt32(POOL_STRIDE))) {
            let _ = vmemRelease(data, POOL_BYTES)
            return false
        }
    }
    let ref = netU64Ptr(entry + FD_OFF_REF)
    while (true) {
        let old = atomicLoadAcquireU64(ref)
        if (old == 0u64 || (old & SCHDFD_CLOSING_BIT) != 0u64) { return false }
        if (atomicCasBoolU64(ref, old, old + 1u64)) { break }
    }
    if (!armStream(ring, st, fd, kind)) {
        schdfdDropRef(entry)
        return false
    }
    rawWriteU64(st + ST_NEXT, rawReadU64(state + IO_STREAMS))
    rawWriteU64(state + IO_STREAMS, st)
    rawWriteU64(state + IO_COUNT, rawReadU64(state + IO_COUNT) + 1u64)
    rawWriteU64(st + ST_OWNER, state)
    rawWriteU64(st + ST_ENTRY, entry)
    rawWriteU32(st + ST_KIND, UInt32(kind))
    rawWriteU32(st + ST_FLAGS, ST_ARMED)
    rawWriteU32(st + ST_ERROR, UInt32(IO_FALLBACK))
    return true
}

// Only the provided ring's producer tail is shared with migrated readers.
// No other worker touches SQ, CQ or io_uring_enter on this ring.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func returnBuffer(state: UInt64, id: UInt16): Unit {
    streamLock(state + IO_POOL_LOCK)
    // The worker consumes each CQE once and removes a node exactly once.
    // Only public drain/recycle callers need the extra ownership bitmap.
    ringProvide(unsafe { ringPtr(rawReadU64(state + IO_RING)).read() }, id)
    streamUnlock(state + IO_POOL_LOCK)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rescanOwner(st: UInt64): Unit {
    // ST_LOCK keeps the issuer alive. Only an actual Schdfd close needs
    // to publish the global epoch and make every worker walk its lists.
    atomicStoreReleaseU32(netU32Ptr(rawReadU64(st + ST_OWNER) + IO_RESCAN), 1u32)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func popStream(st: UInt64, node: UInt64): Unit {
    let next = rawReadU64(node)
    rawWriteU64(st + ST_HEAD, next)
    if (next == 0u64) {
        rawWriteU64(st + ST_TAIL, 0u64)
        if ((rawReadU32(st + ST_FLAGS) & ST_ARMED) == 0u32) { rescanOwner(st) }
    }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func takeStream(st: UInt64, kind: Int32, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    let node = rawReadU64(st + ST_HEAD)
    if (node == 0u64) {
        let err = Int32(rawReadU32(st + ST_ERROR))
        if (err == IO_FALLBACK) { return -SYS_EAGAIN }
        if (err != 0i32 && (flags & 2i32) == 0i32) {
            rawWriteU32(st + ST_ERROR, UInt32(IO_FALLBACK))
            rescanOwner(st)
        }
        return err
    }
    if (kind == IO_ACCEPT) {
        popStream(st, node)
        return Int32(rawReadU32(node + 8u64))
    }
    let state = rawReadU64(st + ST_OWNER)
    let ring = rawReadU64(state + IO_RING)
    let base = unsafe { ringPtr(ring).read().data }
    let id = (node - base - POOL_DATA) / 16u64
    let left = rawReadU32(node + 8u64)
    let pos = rawReadU32(node + 12u64)
    let n = if (len < left) { len } else { left }
    if ((flags & 0x20i32) == 0i32) { // MSG_TRUNC
        rawMemCopy(buf, base + id * POOL_STRIDE + UInt64(pos), UInt64(n))
    }
    if ((flags & 2i32) == 0i32) { // MSG_PEEK
        if (n == left) {
            popStream(st, node)
            returnBuffer(state, UInt16(id))
        } else {
            rawWriteU32(node + 8u64, left - n)
            rawWriteU32(node + 12u64, pos + n)
        }
    }
    return Int32(n)
}

// A detached slot can still carry the last split read or migration hint.
// Schdfd has drained its references and close has not yet released the fd.
@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func resetStreamHints(_: Int32): Unit {}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func resetStreamHints(fd: Int32): Unit {
    let st = streamSlot(fd, false)
    if (st == 0u64) { return }
    streamLock(st + ST_LOCK)
    if (rawReadU64(st + ST_OWNER) == 0u64) {
        rawWriteU32(st + ST_FLAGS, 0u32)
        rawWriteU32(st + ST_SKIP, 0u32)
    }
    streamUnlock(st + ST_LOCK)
}

// Restrict prefetch to an ordinary split TCP read that actually missed.
// A standalone readiness wait must leave the bytes on the socket.
@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func noteReadMiss(_: Int32, _: Int32): Unit {}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func noteReadMiss(fd: Int32, flags: Int32): Unit {
    if (!hasStreamTable()) {
        // A client may never have called accept. Probe once, without
        // setting up any worker resources until the caller really waits.
        let bits = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_ringCaps) })
        if ((bits & PROBED) != 0u64 && (bits & FORCED) == 0u64) { return }
        let caps = ioUringProbeCapabilities()
        if (!caps.forced || !caps.supported || !caps.hasBufRing ||
            (caps.features & IORING_FEAT_NODROP) == 0u32 || !ensureStreams()) { return }
    }
    let st = streamSlot(fd, true)
    if (st == 0u64) { return }
    streamLock(st + ST_LOCK)
    if (rawReadU64(st + ST_OWNER) == 0u64) {
        rawWriteU32(st + ST_FLAGS, if ((flags & !NET_MSG_DONTWAIT) == 0i32) { ST_SPLIT } else { 0u32 })
    }
    streamUnlock(st + ST_LOCK)
}

// A tight nonblocking retry loop must make progress even without a
// scheduling point. Only enter with an empty CQ and actual work, including
// a rearm after a terminal shot. ioUringSubmit skips an empty SQ.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pollStream(st: UInt64, owner: UInt64): Unit {
    let slot = schedWorkerIOState()
    if (slot == 0u64 || rawReadU64(slot) != owner) { return }
    let ring = rawReadU64(owner + IO_RING)
    let r = unsafe { ringPtr(ring).read() }
    if (rawReadU32(r.cqHead) == ringLoad(r.cqTail)) {
        if ((ringLoad(r.sqFlags) & (IORING_SQ_TASKRUN | IORING_SQ_CQ_OVERFLOW)) != 0u32) {
            let _ = ioUringSubmitAndWait(ring, 0u32, 0u64)
        } else if (ioUringSubmit(ring) <= 0i32) {
            return
        }
    }
    streamUnlock(st + ST_LOCK)
    drainWorker(owner)
    streamLock(st + ST_LOCK)
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamRead(_: Int32, _: Int32, _: UInt64, _: UInt32, _: Int32, _: Bool): Int32 { return IO_FALLBACK }

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamRead(fd: Int32, kind: Int32, buf: UInt64, len: UInt32, flags: Int32, start: Bool): Int32 {
    // Out-of-band and error-queue reads have independent kernel queues.
    if ((flags & 0x2001i32) != 0i32) { return IO_FALLBACK }
    let state = if (kind == IO_ACCEPT && start) { workerRing() } else { 0u64 }
    let st = streamSlot(fd, kind == IO_ACCEPT && state != 0u64)
    if (st == 0u64) { return IO_FALLBACK }
    streamLock(st + ST_LOCK)
    let owner = rawReadU64(st + ST_OWNER)
    if (owner == 0u64) {
        if (kind == IO_READ) {
            streamUnlock(st + ST_LOCK)
            return IO_FALLBACK
        }
        if (rawReadU32(st + ST_SKIP) != 0u32 || !startStream(state, st, fd, kind)) {
            rawWriteU32(st + ST_SKIP, 0u32)
            streamUnlock(st + ST_LOCK)
            return IO_FALLBACK
        }
    } else if (rawReadU64(st + ST_HEAD) == 0u64 && start) {
        pollStream(st, owner)
    }
    let result = takeStream(st, kind, buf, len, flags)
    streamUnlock(st + ST_LOCK)
    return result
}

// Waitqueue recheck closes the race with a completion between the split
// read and wait. Never hold ST_LOCK while waking a scheduler waitqueue.
@When[os == "Linux" && env != "android" && env != "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamReady(st: UInt64): UInt64 {
    streamLock(st + ST_LOCK)
    let ready = rawReadU64(st + ST_OWNER) == 0u64 || rawReadU64(st + ST_HEAD) != 0u64 ||
        Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK
    streamUnlock(st + ST_LOCK)
    return if (ready) { 1u64 } else { 0u64 }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeStream(st: UInt64, waiter: UInt64, err: Int32): Unit {
    if (waiter != 0u64) {
        rawWriteU32(waiter + 8u64, UInt32(err))
        let _ = schedLiveCJThreadReadyForBroadcast(rawReadU64(waiter), 0u64)
        return
    }
    if (schedLiveWaitqueueGetWaitNum(st + ST_QUEUE) != 0u32) {
        let _ = schedLiveWaitqueueWakeOne(st + ST_QUEUE, 0u64, 0u64)
    }
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamWait(_: Int32, _: UInt64, _: Bool): Int32 { return IO_FALLBACK }

// Caller owns the Schdfd read lock. Migration must wait for the final
// shot before switching to epoll, or the old receiver can steal bytes.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamWait(fd: Int32, ns: UInt64, arm: Bool): Int32 {
    let state = if (arm && ns != 0u64) { workerRing() } else { 0u64 }
    let st = streamSlot(fd, false)
    if (st == 0u64) { return IO_FALLBACK }
    let slot = if (state == 0u64) { schedWorkerIOState() } else { 0u64 }
    streamLock(st + ST_LOCK)
    var owner = rawReadU64(st + ST_OWNER)
    if (owner == 0u64) {
        if (state == 0u64 || rawReadU32(st + ST_FLAGS) != ST_SPLIT ||
            rawReadU32(st + ST_SKIP) != 0u32 || !startStream(state, st, fd, IO_READ)) {
            let skip = rawReadU32(st + ST_SKIP)
            if (skip != 0u32) { rawWriteU32(st + ST_SKIP, skip - 1u32) }
            rawWriteU32(st + ST_FLAGS, 0u32)
            streamUnlock(st + ST_LOCK)
            return IO_FALLBACK
        }
        owner = state
    }
    if (rawReadU64(st + ST_HEAD) != 0u64 || Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK) {
        streamUnlock(st + ST_LOCK)
        return 0i32
    }
    if (state == owner || (slot != 0u64 && rawReadU64(slot) == owner)) {
        // Only this issuer can complete the wait, after Mcall has saved
        // the stack. No per-request scheduler timer or waitqueue node.
        streamUnlock(st + ST_LOCK)
        if (ns == 0u64) { return ERRNO_SCHDFD_TIMEOUT }
        var waiter: VArray<UInt64, $2> = [schedLiveCJThreadGetHandle(), 0u64]
        let ptr = unsafe { UInt64(CPointer<UInt64>(inout waiter).toUIntNative()) }
        var deadline = !0u64
        if (ns != !0u64) {
            let now = UInt64(schedMonotonicNanos())
            if (ns < !0u64 - now) { deadline = now + ns }
        }
        rawWriteU64(st + ST_WAITER, ptr)
        rawWriteU64(st + ST_DEADLINE, deadline)
        if (deadline < rawReadU64(owner + IO_NEXT_DEADLINE)) { rawWriteU64(owner + IO_NEXT_DEADLINE, deadline) }
        let _ = schedLiveCJThreadPark(0u64, 0u32, 0u64)
        return Int32(rawReadU32(ptr + 8u64))
    }
    // Only the issuer may cancel. Its completion wakes the stolen reader
    // on the local runnext. Keep queued bytes until the reader takes them.
    if (state != 0u64) {
        rawWriteU32(st + ST_FLAGS, rawReadU32(st + ST_FLAGS) | ST_RETIRE)
        rescanOwner(st)
    }
    streamUnlock(st + ST_LOCK)
    if (ns == 0u64) { return ERRNO_SCHDFD_TIMEOUT }
    if (schedLiveCJThreadGetHandle() == 0u64) {
        let token = syncEnterSaferegion()
        let start = UInt64(schedMonotonicNanos())
        while (unsafe { streamReady(st) } == 0u64) {
            if (ns != !0u64 && UInt64(schedMonotonicNanos()) - start >= ns) {
                syncLeaveSaferegion(token)
                return ERRNO_SCHDFD_TIMEOUT
            }
            sysSchedYield()
        }
        syncLeaveSaferegion(token)
        return 0i32
    }
    let check: CFunc<(UInt64) -> UInt64> = streamReady
    let limit = if (ns > 0x7fff_ffff_ffff_ffffu64) { 0x7fff_ffff_ffff_ffffi64 } else { Int64(ns) }
    let rc = schedLiveWaitqueuePark(st + ST_QUEUE, limit, UInt64(CPointer<Unit>(check).toUIntNative()), st, false)
    if (rc == WAIT_QUEUE_TIMEOUT_ERR) { return ERRNO_SCHDFD_TIMEOUT }
    if (rc != 0i32 && rc != ERRNO_WQ_CALLBACK_TRUE) { return rc }
    let entry = getSchdfdEntry(fd, false)
    if ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64) {
        return ERRNO_SCHDFD_FD_CLOSING
    }
    return 0i32
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamCompletion(state: UInt64, tag: UInt64, result: Int32, flags: UInt32): Unit {
    let st = tag & !3u64
    streamLock(st + ST_LOCK)
    var status = rawReadU32(st + ST_FLAGS)
    if ((tag & 1u64) != 0u64) {
        rawWriteU32(st + ST_FLAGS, status & !ST_CANCEL)
        rescanOwner(st)
        streamUnlock(st + ST_LOCK)
        return
    }
    let ring = rawReadU64(state + IO_RING)
    let kind = Int32(rawReadU32(st + ST_KIND))
    let got = if (kind == IO_ACCEPT) { result >= 0i32 } else { result > 0i32 }
    var node = 0u64
    if (kind == IO_ACCEPT && got) {
        if (result <= SCHDFD_MAX_FD) {
            let childSt = streamSlot(result, true)
            if (childSt != 0u64) {
                node = childSt + ST_ACCEPT_NODE
            } else {
                let _ = sysClose(result)
                rawWriteU32(st + ST_ERROR, UInt32(-ERRNO_SOCK_FD_NUM_OVER_LIMIT))
            }
        } else {
            let _ = sysClose(result)
            rawWriteU32(st + ST_ERROR, UInt32(-ERRNO_SOCK_FD_NUM_OVER_LIMIT))
        }
    } else if ((flags & IORING_CQE_F_BUFFER) != 0u32) {
        let id = flags >> IORING_CQE_BUFFER_SHIFT
        if (got) {
            node = unsafe { ringPtr(ring).read().data } + POOL_DATA + UInt64(id) * 16u64
        } else {
            returnBuffer(state, UInt16(id))
        }
    }
    if (node != 0u64) {
        rawWriteU64(node, 0u64)
        rawWriteU64(node + 8u64, UInt64(result))
        let tail = rawReadU64(st + ST_TAIL)
        if (tail != 0u64) { rawWriteU64(tail, node) } else { rawWriteU64(st + ST_HEAD, node) }
        rawWriteU64(st + ST_TAIL, node)
    }
    if ((flags & IORING_CQE_F_MORE) == 0u32) {
        status = status & !ST_ARMED
        let fd = Int32(rawReadU32(rawReadU64(st + ST_ENTRY) + FD_OFF_FDVAL))
        if (got && (status & ST_RETIRE) == 0u32 && armStream(ring, st, fd, kind)) {
            status = status | ST_ARMED
        } else if (!got && result != -125i32 && result != -105i32 && result != -SYS_EINVAL &&
            result != -95i32 && result != -SYS_EINTR && result != -SYS_EAGAIN) {
            rawWriteU32(st + ST_ERROR, UInt32(result))
        }
        rawWriteU32(st + ST_FLAGS, status)
        if ((status & ST_ARMED) == 0u32) { rescanOwner(st) }
    }
    // A terminal failure such as ENOBUFS has no readable bytes. Wake
    // on detach in that case, after the owner has relinquished the fd.
    let ready = node != 0u64 || Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK
    let waiter = rawReadU64(st + ST_WAITER)
    if (ready) { rawWriteU64(st + ST_WAITER, 0u64) }
    streamUnlock(st + ST_LOCK)
    if (ready) { wakeStream(st, waiter, 0i32) }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func retireStreams(state: UInt64, exiting: Bool, now: UInt64): UInt64 {
    var deadline = !0u64
    let ring = rawReadU64(state + IO_RING)
    var link = state + IO_STREAMS
    while (rawReadU64(link) != 0u64) {
        let st = rawReadU64(link)
        let entry = rawReadU64(st + ST_ENTRY)
        let closing = exiting || (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64
        streamLock(st + ST_LOCK)
        var status = rawReadU32(st + ST_FLAGS)
        if (closing) { status = status | ST_RETIRE }
        if ((status & (ST_ARMED | ST_RETIRE | ST_CANCEL)) == (ST_ARMED | ST_RETIRE)) {
            if (ioUringPrepCancel(ring, st | 2u64, st | 3u64)) {
                status = status | ST_CANCEL
            } else {
                rescanOwner(st)
            }
        }
        rawWriteU32(st + ST_FLAGS, status)
        if (closing) {
            var node = rawReadU64(st + ST_HEAD)
            while (node != 0u64) {
                let next = rawReadU64(node)
                if (Int32(rawReadU32(st + ST_KIND)) == IO_ACCEPT) {
                    let _ = sysClose(Int32(rawReadU32(node + 8u64)))
                } else {
                    let base = unsafe { ringPtr(ring).read().data }
                    returnBuffer(state, UInt16((node - base - POOL_DATA) / 16u64))
                }
                node = next
            }
            rawWriteU64(st + ST_HEAD, 0u64)
            rawWriteU64(st + ST_TAIL, 0u64)
        }
        if ((status & (ST_ARMED | ST_CANCEL)) == 0u32 && (closing ||
            (rawReadU64(st + ST_HEAD) == 0u64 && Int32(rawReadU32(st + ST_ERROR)) == IO_FALLBACK))) {
            rawWriteU64(link, rawReadU64(st + ST_NEXT))
            rawWriteU64(state + IO_COUNT, rawReadU64(state + IO_COUNT) - 1u64)
            // Complete the local waiter before handing the slot to a
            // different issuer. Remote waiters use the stable queue.
            let waiter = rawReadU64(st + ST_WAITER)
            rawWriteU64(st + ST_WAITER, 0u64)
            rawWriteU32(st + ST_FLAGS, 0u32)
            rawWriteU64(st + ST_OWNER, 0u64)
            // A stolen reader has just paid for cancellation. Let shared
            // readiness handle a short burst before binding to another
            // issuer. Keep the single retry on unsupported operations.
            let moved = (status & ST_RETIRE) != 0u32 && rawReadU32(st + ST_KIND) == UInt32(IO_READ)
            rawWriteU32(st + ST_SKIP, if (closing) { 0u32 } else if (moved) { MIGRATION_WAITS } else { 1u32 })
            streamUnlock(st + ST_LOCK)
            wakeStream(st, waiter, if (closing) { ERRNO_SCHDFD_FD_CLOSING } else { 0i32 })
            schdfdDropRef(entry)
        } else {
            streamUnlock(st + ST_LOCK)
            if (rawReadU64(st + ST_WAITER) != 0u64) {
                let due = rawReadU64(st + ST_DEADLINE)
                if (closing || due <= now) {
                    let waiter = rawReadU64(st + ST_WAITER)
                    rawWriteU64(st + ST_WAITER, 0u64)
                    wakeStream(st, waiter, if (closing) { ERRNO_SCHDFD_FD_CLOSING } else { ERRNO_SCHDFD_TIMEOUT })
                } else if (due < deadline) {
                    deadline = due
                }
            }
            link = st + ST_NEXT
        }
    }
    return deadline
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func hasStreamTable(): Bool { return false }

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func hasStreamTable(): Bool {
    return atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_streamTable) }) != 0u64
}

// The caller holds a Schdfd reference through submission and completion.
// The split ABI borrows the caller's buffer for this call only. Append
// a DONTWAIT send to an existing batch, returning the actual CQE before
// the caller can unpin or reuse its bytes. No park or speculative success.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func flushWithSend(fd: Int32, buf: UInt64, len: UInt32): Int32 {
    let slot = schedWorkerIOState()
    if (slot == 0u64) { return IO_FALLBACK }
    let state = rawReadU64(slot)
    if (state <= 1u64) { return IO_FALLBACK }
    let ring = rawReadU64(state + IO_RING)
    let r = unsafe { ringPtr(ring).read() }
    let tail = rawReadU32(r.sqTail)
    if (tail == ringLoad(r.sqHead) || (r.features & IORING_FEAT_NODROP) == 0u32) { return IO_FALLBACK }
    if (!ringEnqueue(ring, IORING_OP_SEND, fd, buf, len, UInt32(NET_MSG_DONTWAIT | NET_MSG_NOSIGNAL),
        0u64, 0u64, 0u16, false)) { return IO_FALLBACK }
    rawWriteU32(state + IO_SEND_RESULT, UInt32(IO_FALLBACK))
    let _ = ioUringSubmit(ring)
    // No SQPOLL. A short submission leaves our final SQE unconsumed.
    // Retract just that entry, preserving any preceding pending work.
    if (ringLoad(r.sqHead) != tail + 1u32) {
        ringStore(r.sqTail, tail)
        return IO_FALLBACK
    }
    while (true) {
        drainWorker(state)
        let rc = Int32(rawReadU32(state + IO_SEND_RESULT))
        if (rc == -SYS_EINVAL || rc == -95i32 || rc == -SYS_EINTR) { return IO_FALLBACK }
        if (rc != IO_FALLBACK) { return rc }
        let _ = ioUringSubmitAndWait(ring, 0u32, 0u64)
    }
    return IO_FALLBACK
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func flushWithSend(_: Int32, _: UInt64, _: UInt32): Int32 { return IO_FALLBACK }
