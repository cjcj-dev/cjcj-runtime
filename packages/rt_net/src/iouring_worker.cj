// One issuer per scheduler Thread, independent of Processor migration.
// Remote readers can consume queued bytes or request retirement. Only
// the owning thread submits, cancels and drains kernel operations.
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
    schedLiveWaitqueuePark, schedLiveWaitqueueWakeOne, schedLiveWaitqueueGetWaitNum,
    WAIT_QUEUE_TIMEOUT_ERR, ERRNO_WQ_CALLBACK_TRUE, WORKER_IO_POLL, WORKER_IO_EXIT
}
@When[os == "Linux"]
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}

const IO_FALLBACK = -2147483647i32
const IO_READ = 0i32
const IO_WRITE = 1i32
const IO_ACCEPT = 2i32
const IO_POLL = 3i32

// Worker state. A zero operation count permits the ordinary epoll/futex idle path.
const IO_RING = 0u64
const IO_HEAD = 8u64
const IO_COUNT = 16u64
const IO_NEXT_DEADLINE = 24u64
const IO_CLOSE_EPOCH = 32u64
const IO_STREAMS = 40u64
const IO_TICK = 48u64
const IO_POOL_LOCK = 56u64
const IO_BATCH = 64u64
const IO_BYTES = 4096u64
const IO_ENTRIES = 1024u64
const POOL_STRIDE = 4096u64
// One 16-byte node per provided buffer: next, remaining length, offset.
const POOL_DATA = IO_ENTRIES * POOL_STRIDE
const POOL_BYTES = POOL_DATA + IO_ENTRIES * 16u64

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
    // success. Keep auto on epoll unless rings win across concurrency levels.
    rawWriteU64(slot, 1u64)
    let caps = ioUringProbeCapabilities()
    if (!caps.supported || !caps.forced) { return 0u64 }
    // Allow task work on ordinary syscall returns (notably sendto), so
    // a ready CQ can be harvested without entering the kernel again.
    let setup = ringSetup(UInt32(IO_ENTRIES), IORING_SETUP_SINGLE_ISSUER)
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
    if (caps.hasBufRing && (caps.features & IORING_FEAT_NODROP) != 0u32 && ensureStreams()) {
        let data = vmemCommitAnon(POOL_BYTES)
        if (data != 0u64 && !ioUringRegisterBufRing(ring, 1u16, UInt32(IO_ENTRIES), data, UInt32(POOL_STRIDE))) {
            let _ = vmemRelease(data, POOL_BYTES)
        }
    }
    schedInstallWorkerIO(state, pumpWorkerRing)
    return state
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
@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func checkCancellations(state: UInt64, exiting: Bool): UInt64 {
    let epoch = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_ioCloseEpoch) })
    let first = rawReadU64(state + IO_NEXT_DEADLINE)
    let now = if (first == !0u64) { 0u64 } else { UInt64(schedMonotonicNanos()) }
    if (!exiting && first > now && epoch == rawReadU64(state + IO_CLOSE_EPOCH)) { return first - now }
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
            if ((tag & 2u64) != 0u64) {
                streamCompletion(state, tag, Int32(rawReadU32(batch + 512u64 + i * 4u64)),
                    rawReadU32(batch + 768u64 + i * 4u64))
                i++
                continue
            }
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
    if (rawReadU64(state + IO_COUNT) == 0u64) { rawWriteU64(state + IO_NEXT_DEADLINE, !0u64) }
}

// Bound idle waits for cross-thread closes, shared epoll and scheduler
// timers. Short submissions stay in the SQ suffix between kernel head
// and published tail. Never resubmit a consumed operation.
@When[os == "Linux"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pumpWorkerRing(state: UInt64, mode: UInt64): UInt64 {
    let exiting = mode == WORKER_IO_EXIT
    let ring = rawReadU64(state + IO_RING)
    // nextRunnable calls POLL on every dispatch. Amortize GETEVENTS
    // across busy tasks, but never defer an idle or shutdown flush.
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
        if ((idle || pending) && ioUringSubmitAndWait(ring, min, wait) == -95i32 && min != 0u32) {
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

@When[os == "Linux"]
var g_streamTable = 0u64

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ensureStreams(): Bool {
    let ptr = unsafe { CPointer<UInt64>(inout g_streamTable) }
    if (atomicLoadAcquireU64(ptr) != 0u64) { return true }
    let bytes = (UInt64(SCHDFD_MAX_FD) + 1u64) * ST_SIZE
    let table = vmemCommitAnon(bytes)
    if (table == 0u64) { return false }
    if (!atomicCasBoolU64(ptr, 0u64, table)) { let _ = vmemRelease(table, bytes) }
    return true
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamSlot(fd: Int32): UInt64 {
    if (fd < 0i32 || fd > SCHDFD_MAX_FD) { return 0u64 }
    let base = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_streamTable) })
    return if (base == 0u64) { 0u64 } else { base + UInt64(fd) * ST_SIZE }
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamLock(addr: UInt64): Unit {
    while (!atomicCasBoolU32(netU32Ptr(addr), 0u32, 1u32)) { cpuPause() }
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamUnlock(addr: UInt64): Unit {
    atomicStoreReleaseU32(netU32Ptr(addr), 0u32)
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func armStream(ring: UInt64, st: UInt64, fd: Int32, kind: Int32): Bool {
    if (kind == IO_ACCEPT) { return ioUringPrepAcceptMultishot(ring, fd, st | 2u64) }
    return ioUringPrepRecvMultishot(ring, fd, st | 2u64)
}

// Called with ST_LOCK. The stream holds no reference to an SDK array.
@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func startStream(state: UInt64, st: UInt64, fd: Int32, kind: Int32): Bool {
    if (state == 0u64 || rawReadU64(state + IO_COUNT) >= IO_ENTRIES) { return false }
    let ring = rawReadU64(state + IO_RING)
    if (unsafe { ringPtr(ring).read().buffers } == 0u64) { return false }
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64) { return false }
    // A buffered reader or epoll waiter already holding the read lock
    // must remain the only consumer of the socket.
    if (kind == IO_READ && atomicLoadAcquireU32(netU32Ptr(entry + FD_OFF_RLOCK)) != 0u32) { return false }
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
@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func returnBuffer(state: UInt64, id: UInt16): Unit {
    streamLock(state + IO_POOL_LOCK)
    let _ = ioUringRecycleBuf(rawReadU64(state + IO_RING), id)
    streamUnlock(state + IO_POOL_LOCK)
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func popStream(st: UInt64, node: UInt64): Unit {
    let next = rawReadU64(node)
    rawWriteU64(st + ST_HEAD, next)
    if (next == 0u64) {
        rawWriteU64(st + ST_TAIL, 0u64)
        if ((rawReadU32(st + ST_FLAGS) & ST_ARMED) == 0u32) { signalRingClose() }
    }
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func takeStream(st: UInt64, kind: Int32, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    let node = rawReadU64(st + ST_HEAD)
    if (node == 0u64) {
        let err = Int32(rawReadU32(st + ST_ERROR))
        if (err == IO_FALLBACK) { return -SYS_EAGAIN }
        if (err != 0i32 && (flags & 2i32) == 0i32) {
            rawWriteU32(st + ST_ERROR, UInt32(IO_FALLBACK))
            signalRingClose()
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

@When[os != "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamRead(_: Int32, _: Int32, _: UInt64, _: UInt32, _: Int32, _: Bool): Int32 { return IO_FALLBACK }

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamRead(fd: Int32, kind: Int32, buf: UInt64, len: UInt32, flags: Int32, start: Bool): Int32 {
    // Out-of-band and error-queue reads have independent kernel queues.
    if ((flags & 0x2001i32) != 0i32) { return IO_FALLBACK }
    let state = if (start) { workerRing() } else { 0u64 }
    let st = streamSlot(fd)
    if (st == 0u64) { return IO_FALLBACK }
    if (state != 0u64) {
        let r = unsafe { ringPtr(rawReadU64(state + IO_RING)).read() }
        if (rawReadU32(r.cqHead) != ringLoad(r.cqTail)) { drainWorker(state) }
    }
    streamLock(st + ST_LOCK)
    let owner = rawReadU64(st + ST_OWNER)
    if (owner == 0u64) {
        let skip = rawReadU32(st + ST_SKIP)
        rawWriteU32(st + ST_SKIP, 0u32)
        if (skip != 0u32 || (flags & !NET_MSG_DONTWAIT) != 0i32 || !startStream(state, st, fd, kind)) {
            streamUnlock(st + ST_LOCK)
            return IO_FALLBACK
        }
    }
    let result = takeStream(st, kind, buf, len, flags)
    streamUnlock(st + ST_LOCK)
    // A caller that retries nonblocking reads without ever parking must
    // still make progress. The initial arm stays batched until dispatch.
    if (result == -SYS_EAGAIN && owner != 0u64 && owner == state) {
        let _ = ioUringSubmit(rawReadU64(state + IO_RING))
    }
    return result
}

// Waitqueue recheck closes the race with a completion between the split
// read and wait. Never hold ST_LOCK while waking a scheduler waitqueue.
@When[os == "Linux"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamReady(st: UInt64): UInt64 {
    streamLock(st + ST_LOCK)
    let ready = rawReadU64(st + ST_OWNER) == 0u64 || rawReadU64(st + ST_HEAD) != 0u64 ||
        Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK
    streamUnlock(st + ST_LOCK)
    return if (ready) { 1u64 } else { 0u64 }
}

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeStream(st: UInt64, waiter: UInt64, err: Int32): Unit {
    if (waiter != 0u64) {
        rawWriteU32(waiter + 8u64, UInt32(err))
        let _ = schedLiveCJThreadReadyForBroadcast(rawReadU64(waiter), schedLiveGetCJThreadScheduler())
        return
    }
    if (schedLiveWaitqueueGetWaitNum(st + ST_QUEUE) != 0u32) {
        let _ = schedLiveWaitqueueWakeOne(st + ST_QUEUE, 0u64, 0u64)
    }
}

@When[os != "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamWait(_: Int32, _: UInt64): Int32 { return IO_FALLBACK }

// Caller owns the Schdfd read lock. Migration must wait for the final
// shot before switching to epoll, or the old receiver can steal bytes.
@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamWait(fd: Int32, ns: UInt64): Int32 {
    let st = streamSlot(fd)
    if (st == 0u64) { return IO_FALLBACK }
    let slot = schedWorkerIOState()
    streamLock(st + ST_LOCK)
    let owner = rawReadU64(st + ST_OWNER)
    if (owner == 0u64) {
        streamUnlock(st + ST_LOCK)
        return IO_FALLBACK
    }
    if (rawReadU64(st + ST_HEAD) != 0u64 || Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK) {
        streamUnlock(st + ST_LOCK)
        return 0i32
    }
    if (slot != 0u64 && rawReadU64(slot) == owner) {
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
    } else {
        rawWriteU32(st + ST_FLAGS, rawReadU32(st + ST_FLAGS) | ST_RETIRE)
        signalRingClose()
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

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func streamCompletion(state: UInt64, tag: UInt64, result: Int32, flags: UInt32): Unit {
    let st = tag & !3u64
    streamLock(st + ST_LOCK)
    var status = rawReadU32(st + ST_FLAGS)
    if ((tag & 1u64) != 0u64) {
        rawWriteU32(st + ST_FLAGS, status & !ST_CANCEL)
        streamUnlock(st + ST_LOCK)
        signalRingClose()
        return
    }
    let ring = rawReadU64(state + IO_RING)
    let kind = Int32(rawReadU32(st + ST_KIND))
    let got = if (kind == IO_ACCEPT) { result >= 0i32 } else { result > 0i32 }
    var node = 0u64
    if (kind == IO_ACCEPT && got) {
        if (result <= SCHDFD_MAX_FD) {
            node = streamSlot(result) + ST_ACCEPT_NODE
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
        if ((status & ST_ARMED) == 0u32) { signalRingClose() }
    }
    // A terminal failure such as ENOBUFS has no readable bytes. Wake
    // on detach in that case, after the owner has relinquished the fd.
    let ready = node != 0u64 || Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK
    let waiter = rawReadU64(st + ST_WAITER)
    if (ready) { rawWriteU64(st + ST_WAITER, 0u64) }
    streamUnlock(st + ST_LOCK)
    if (ready) { wakeStream(st, waiter, 0i32) }
}

@When[os == "Linux"]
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
                signalRingClose()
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
            rawWriteU64(st + ST_OWNER, 0u64)
            rawWriteU32(st + ST_SKIP, if (closing) { 0u32 } else { 1u32 })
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

@When[os != "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func hasStreamTable(): Bool { return false }

@When[os == "Linux"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func hasStreamTable(): Bool {
    return atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_streamTable) }) != 0u64
}
