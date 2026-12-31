// One issuer per scheduler Thread, independent of Processor migration.
// Remote readers can consume queued bytes or request retirement. Only
// the owning thread submits, cancels and drains kernel operations.
//
// Hardening invariants:
// 1. 64-bit `user_data` packing `(tag, gen, slot)` for zero-alloc O(1) stale-CQE filtering.
// 2. Idle & high-connection TCP read waits use multishot `IORING_OP_POLL_ADD` (0 PBUF_RING
//    buffers pinned while idle, preventing `ENOBUFS` storms past 128 sockets).
// 3. Strict `cancel != complete` teardown draining: `ASYNC_CANCEL` never clears `ST_ARMED`
//    or decrements `in_flight`; FDs/slots are recycled only after `in_flight == 0` with a
//    bumped generation.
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
const IO_POLL_READ = 4i32

// Worker state (`20 KiB` = 4 KiB header & free stack + 16 KiB fixed one-shot op table).
// Line 0 (0..127): strictly owner-thread-private hot fields.
// Line 1 (128..255): cross-thread remote wake/pool lock fields (128B isolated).
// A zero operation count permits the ordinary epoll/futex idle path.
const IO_RING = 0u64
const IO_HEAD = 8u64
const IO_COUNT = 16u64
const IO_NEXT_DEADLINE = 24u64
const IO_CLOSE_EPOCH = 32u64
const IO_STREAMS = 40u64
const IO_TICK = 48u64
const IO_POOL_TRIED = 56u64
const IO_SEND_RESULT = 60u64
const IO_FLUSH_GEN = 64u64
const IO_OP_FREE_TOP = 72u64
const IO_OP_INIT_NEXT = 76u64
const IO_RESCAN = 128u64         // Line 1: cross-thread rescan signal (isolated from Line 0)
const IO_POOL_LOCK = 132u64      // Line 1: cross-thread PBUF_RING return lock
const IO_OP_FREE_STACK = 1024u64 // 1024 * 2B = 2048B
const IO_OP_TABLE = 4096u64      // 1024 * 16B = 16384B: { opPtr@0, gen@8 }
const IO_BYTES = 20480u64
const IO_ENTRIES = 1024u64
const POOL_ENTRIES = 256u64
const POOL_STRIDE = 2048u64
// One 16-byte node per provided buffer: next, remaining length, offset.
const POOL_DATA = POOL_ENTRIES * POOL_STRIDE
const POOL_BYTES = POOL_DATA + POOL_ENTRIES * 16u64

// A stable, demand-paged 256-byte (2 x 128B cache lines) slot per Schdfd.
// Its lock protects ownership, readiness, generation, and FIFO across CJThread
// migration. List links belong only to the issuer. The extra Schdfd reference
// spans *all* shots and the cancel CQE (`ST_INFLIGHT == 0`), preventing fd
// reuse while any kernel SQE remains live.
const ST_SIZE = 256u64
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
const ST_INFLIGHT = 60u64
const ST_QUEUE = 64u64
// An accepted fd is unique until handed off or closed. Its own slot
// supplies the FIFO node, independently of the listener's slot.
const ST_ACCEPT_NODE = 96u64
const ST_WAITER = 112u64
const ST_DEADLINE = 120u64
const ST_GEN = 128u64
const ST_ARMED_UD = 136u64
const ST_POLL_READY = 144u64
const ST_POLL_EVENTS = 148u64

const ST_ARMED = 1u32
const ST_CANCEL = 2u32
const ST_RETIRE = 4u32
const ST_SPLIT = 8u32
const MIGRATION_WAITS = 16u32

// Intrusive one-shot completion slots live in the suspended native frames and
// are indexed through `IO_OP_TABLE` via packed `(tag, gen, slot)` `user_data`.
// Cancel has a distinct tag (`URING_TAG_ONESHOT_CANCEL`) and increments `OP_REFS`
// so both op and cancel CQEs must drain (`in_flight == 0`) before reuse.
const OP_NEXT = 0u64
const OP_LINK = 8u64
const OP_ENTRY = 16u64
const OP_TASK = 24u64
const OP_DEADLINE = 32u64
const OP_REFS = 40u64
const OP_REASON = 48u64
const OP_RESULT = 52u64
const OP_SLOT = 56u64
const OP_GEN = 64u64
const OP_UD = 72u64

@When[os == "Linux" && env != "android" && env != "ohos"]
var g_ioCloseEpoch = 0u64
@When[os == "Linux" && env != "android" && env != "ohos"]
var g_oneshotInFlight = 0u64

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalRingCloseForFd(_: Int32): Unit {}

// Targeted per-shard close notification: wakes ONLY the owning worker shard
// when the closed fd is a tracked stream, avoiding global cache-line invalidation
// across unrelated shards. Still bumps `g_ioCloseEpoch` when any one-shot op is
// active (or when the fd had no stream owner).
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalRingCloseForFd(fd: Int32): Unit {
    var notifiedOwner = false
    let st = streamSlot(fd, false)
    if (st != 0u64) {
        streamLock(st + ST_LOCK)
        if (rawReadU64(st + ST_OWNER) != 0u64) {
            rescanOwner(st)
            notifiedOwner = true
        }
        streamUnlock(st + ST_LOCK)
    }
    if (!notifiedOwner || atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_oneshotInFlight) }) != 0u64) {
        let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_ioCloseEpoch) }, 1u64)
    }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocOpSlot(state: UInt64, op: UInt64): (UInt64, UInt64) {
    var slotIdx = !0u64
    let freeTop = rawReadU32(state + IO_OP_FREE_TOP)
    if (freeTop > 0u32) {
        let nextTop = freeTop - 1u32
        rawWriteU32(state + IO_OP_FREE_TOP, nextTop)
        slotIdx = UInt64(unsafe { CPointer<UInt16>(RawAddr.make(state + IO_OP_FREE_STACK + UInt64(nextTop) * 2u64).toBytePtr()).read() })
    } else {
        let initNext = rawReadU32(state + IO_OP_INIT_NEXT)
        if (UInt64(initNext) < IO_ENTRIES) {
            slotIdx = UInt64(initNext)
            rawWriteU32(state + IO_OP_INIT_NEXT, initNext + 1u32)
        }
    }
    if (slotIdx >= IO_ENTRIES) { return (!0u64, 0u64) }
    let entryAddr = state + IO_OP_TABLE + slotIdx * 16u64
    let gen = ioUringNextGen(rawReadU64(entryAddr + 8u64))
    rawWriteU64(entryAddr, op)
    rawWriteU64(entryAddr + 8u64, gen)
    return (slotIdx, gen)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func releaseOpSlot(state: UInt64, slotIdx: UInt64): Unit {
    if (slotIdx >= IO_ENTRIES) { return }
    let entryAddr = state + IO_OP_TABLE + slotIdx * 16u64
    let nextGen = ioUringNextGen(rawReadU64(entryAddr + 8u64))
    rawWriteU64(entryAddr, 0u64)
    rawWriteU64(entryAddr + 8u64, nextGen)
    let freeTop = rawReadU32(state + IO_OP_FREE_TOP)
    if (UInt64(freeTop) < IO_ENTRIES) {
        unsafe { CPointer<UInt16>(RawAddr.make(state + IO_OP_FREE_STACK + UInt64(freeTop) * 2u64).toBytePtr()).write(UInt16(slotIdx)) }
        rawWriteU32(state + IO_OP_FREE_TOP, freeTop + 1u32)
    }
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
    // Prefer SINGLE_ISSUER | DEFER_TASKRUN | TASKRUN_FLAG (zero cross-CPU IPIs),
    // gracefully falling back to COOP_TASKRUN / basic ring on older kernels.
    let ring = ioUringCreate(UInt32(IO_ENTRIES), true)
    if (ring == 0u64) { return 0u64 }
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
    rawWriteU64(state + IO_FLUSH_GEN, 1u64)
    if ((caps.features & IORING_FEAT_NODROP) != 0u32) { let _ = ensureStreams() }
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
    var slot = VArray<UInt64, $10>(repeat: 0u64)
    let op = UInt64(unsafe { CPointer<UInt64>(inout slot).toUIntNative() })
    let (opSlot, opGen) = allocOpSlot(state, op)
    if (opSlot >= IO_ENTRIES) { return IO_FALLBACK }
    let ud = ioUringPackUserData(URING_TAG_ONESHOT, opGen, opSlot)
    let ring = rawReadU64(state + IO_RING)
    let queued = if (kind == IO_ACCEPT) {
        ioUringPrepAccept(ring, fd, addr, size, ud)
    } else if (kind == IO_POLL) {
        let events = if (flags == SCHDFD_EV_READ) { EPOLLIN | EPOLLRDHUP } else { EPOLLOUT }
        ioUringPrepPollAdd(ring, fd, events, ud)
    } else {
        let opcode = if (kind == IO_READ) { IORING_OP_RECV } else { IORING_OP_SEND }
        let msg = if (kind == IO_READ) { flags } else { flags | NET_MSG_NOSIGNAL }
        ringEnqueue(ring, opcode, fd, addr, UInt32(size), UInt32(msg), ud, 0u64, 0u16, false)
    }
    if (!queued) {
        releaseOpSlot(state, opSlot)
        return IO_FALLBACK
    }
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
    let _ = atomicFetchAddU64(unsafe { CPointer<UInt64>(inout g_oneshotInFlight) }, 1u64)
    rawWriteU64(op + OP_ENTRY, entry)
    rawWriteU64(op + OP_TASK, schedLiveCJThreadGetHandle())
    rawWriteU64(op + OP_DEADLINE, deadline)
    rawWriteU64(op + OP_REFS, 1u64)
    rawWriteU64(op + OP_SLOT, opSlot)
    rawWriteU64(op + OP_GEN, opGen)
    rawWriteU64(op + OP_UD, ud)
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
    ioUringBatchBegin(ring)
    var next = retireStreams(state, exiting, now)
    var op = rawReadU64(state + IO_HEAD)
    while (op != 0u64) {
        if (rawReadU32(op + OP_REASON) == 0u32) {
            let entry = rawReadU64(op + OP_ENTRY)
            let closing = exiting || (atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) != 0u64
            let deadline = rawReadU64(op + OP_DEADLINE)
            if (closing || deadline <= now) {
                let targetUd = rawReadU64(op + OP_UD)
                let cancelUd = ioUringPackUserData(URING_TAG_ONESHOT_CANCEL, rawReadU64(op + OP_GEN), rawReadU64(op + OP_SLOT))
                if (ioUringPrepCancel(ring, targetUd, cancelUd)) {
                    rawWriteU32(op + OP_REASON, UInt32(if (closing) { ERRNO_SCHDFD_FD_CLOSING } else { ERRNO_SCHDFD_TIMEOUT }))
                    // Strict `cancel != complete`: wait for BOTH op and cancel CQEs (`in_flight == 2 -> 0`).
                    rawWriteU64(op + OP_REFS, rawReadU64(op + OP_REFS) + 1u64)
                } else {
                    next = now // retry on the next pass
                }
            } else if (deadline < next) {
                next = deadline
            }
        }
        op = rawReadU64(op + OP_NEXT)
    }
    let _ = ioUringBatchCommit(ring)
    rawWriteU64(state + IO_NEXT_DEADLINE, next)
    return next - now
}

const DRAIN_MAX_WAVES = 4u32

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func drainWorker(state: UInt64): Unit {
    let ring = rawReadU64(state + IO_RING)
    let r = unsafe { ringPtr(ring).read() }
    var head = rawReadU32(r.cqHead)
    var tail = ringLoad(r.cqTail)
    if (head == tail) { return }
    let sch = schedLiveGetCJThreadScheduler()
    var readyCount = 0u32
    var waves = 0u32
    // Batch any multishot rearm SQEs queued during completion dispatch so they
    // publish with a single SQ tail release store, and pipeline consecutive CQ
    // waves without an extra kernel round-trip.
    ioUringBatchBegin(ring)
    while (head != tail && waves < DRAIN_MAX_WAVES) {
        while (head != tail) {
            let addr = r.cqes + UInt64(head & r.cqMask) * 16u64
            let cqe = unsafe { CPointer<IoUringCqe>(RawAddr.make(addr).toBytePtr()).read() }
            head++
            let ud = cqe.userData
            let tag = ioUringUnpackTag(ud)
            let gen = ioUringUnpackGen(ud)
            let slot = ioUringUnpackSlot(ud)
            if (tag == URING_TAG_FLUSH_SEND) {
                if (gen == rawReadU64(state + IO_FLUSH_GEN) && slot == 0u64) {
                    rawWriteU32(state + IO_SEND_RESULT, UInt32(cqe.res))
                }
            } else if (tag == URING_TAG_ONESHOT || tag == URING_TAG_ONESHOT_CANCEL) {
                if (slot < IO_ENTRIES) {
                    let entryAddr = state + IO_OP_TABLE + slot * 16u64
                    let op = rawReadU64(entryAddr)
                    let curGen = rawReadU64(entryAddr + 8u64)
                    if (!ioUringCqeIsStale(op != 0u64, curGen, slot, ud)) {
                        if (tag == URING_TAG_ONESHOT) { rawWriteU32(op + OP_RESULT, UInt32(cqe.res)) }
                        let refs = rawReadU64(op + OP_REFS) - 1u64
                        rawWriteU64(op + OP_REFS, refs)
                        if (refs == 0u64) {
                            let link = rawReadU64(op + OP_LINK)
                            let next = rawReadU64(op + OP_NEXT)
                            rawWriteU64(link, next)
                            if (next != 0u64) { rawWriteU64(next + OP_LINK, link) }
                            releaseOpSlot(state, slot)
                            rawWriteU64(state + IO_COUNT, rawReadU64(state + IO_COUNT) - 1u64)
                            let _ = atomicFetchSubU64(unsafe { CPointer<UInt64>(inout g_oneshotInFlight) }, 1u64)
                            if (schedLiveCJThreadReadyForBroadcast(rawReadU64(op + OP_TASK), sch)) { readyCount++ }
                        }
                    }
                }
            } else if (tag == URING_TAG_ACCEPT || tag == URING_TAG_POLL ||
                tag == URING_TAG_RECV || tag == URING_TAG_CANCEL) {
                streamCompletion(state, tag, gen, slot, ud, cqe.res, cqe.flags)
            } else if ((cqe.flags & IORING_CQE_F_BUFFER) != 0u32) {
                // Never leak a PBUF_RING buffer ID even on an unexpected CQE.
                returnBuffer(state, UInt16(cqe.flags >> IORING_CQE_BUFFER_SHIFT))
            }
        }
        ringStore(r.cqHead, head)
        waves++
        tail = ringLoad(r.cqTail)
    }
    let _ = ioUringBatchCommit(ring)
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
        let pending = ioUringFlushSq(ring) != 0u32
        let cqEmpty = ioUringReadyCqes(ring) == 0u32
        let idle = min != 0u32 && cqEmpty
        if (!idle) {
            // Submit all queued SQEs and harvest any pending task_work in ONE enter
            // (and skip enter entirely when SQ is empty and no task_work is pending).
            if (pending || cqEmpty) {
                let _ = ioUringSubmitBatch(ring, 0u32, 0u64, true)
            }
        } else if (ioUringSubmitAndWait(ring, min, wait) == -95i32) {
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
// 2048 L1 pointers (16 KiB) -> lazy 1024 * ST_SIZE (256 KiB) L2 chunks per fd range.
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

// Arms multishot ACCEPT or multishot POLL_ADD (0 PBUF_RING buffers pinned on idle
// or high-connection sockets, preventing ENOBUFS storms past 128 connections).
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func armStreamWithUd(ring: UInt64, fd: Int32, kind: Int32, ud: UInt64): Bool {
    if (kind == IO_ACCEPT) { return ioUringPrepAcceptMultishot(ring, fd, ud) }
    if (kind == IO_POLL_READ) {
        return ioUringPrepPollAddMultishot(ring, fd, EPOLLIN | EPOLLRDHUP, ud)
    }
    return ioUringPrepRecvMultishot(ring, fd, ud)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func streamTagForKind(kind: Int32): UInt64 {
    if (kind == IO_ACCEPT) { return URING_TAG_ACCEPT }
    if (kind == IO_POLL_READ) { return URING_TAG_POLL }
    return URING_TAG_RECV
}

// Both accept and split receive arm with the Schdfd read lock and ST_LOCK held.
// TCP read waits use multishot POLL_ADD (`IO_POLL_READ`) so zero PBUF_RING slots
// are ever pinned by idle sockets; callers read directly into their own buffers.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func startStream(state: UInt64, st: UInt64, fd: Int32, kind: Int32): Bool {
    if (state == 0u64 || rawReadU64(state + IO_COUNT) >= IO_ENTRIES) { return false }
    let ring = rawReadU64(state + IO_RING)
    let entry = getSchdfdEntry(fd, false)
    if (entry == 0u64) { return false }
    let streamKind = if (kind == IO_READ) { IO_POLL_READ } else { kind }
    let ref = netU64Ptr(entry + FD_OFF_REF)
    while (true) {
        let old = atomicLoadAcquireU64(ref)
        if (old == 0u64 || (old & SCHDFD_CLOSING_BIT) != 0u64) { return false }
        if (atomicCasBoolU64(ref, old, old + 1u64)) { break }
    }
    let gen = ioUringNextGen(rawReadU64(st + ST_GEN))
    let ud = ioUringPackUserData(streamTagForKind(streamKind), gen, UInt64(fd))
    if (!armStreamWithUd(ring, fd, streamKind, ud)) {
        schdfdDropRef(entry)
        return false
    }
    rawWriteU64(st + ST_NEXT, rawReadU64(state + IO_STREAMS))
    rawWriteU64(state + IO_STREAMS, st)
    rawWriteU64(state + IO_COUNT, rawReadU64(state + IO_COUNT) + 1u64)
    rawWriteU64(st + ST_OWNER, state)
    rawWriteU64(st + ST_ENTRY, entry)
    rawWriteU32(st + ST_KIND, UInt32(streamKind))
    rawWriteU32(st + ST_FLAGS, ST_ARMED)
    rawWriteU32(st + ST_ERROR, UInt32(IO_FALLBACK))
    rawWriteU32(st + ST_INFLIGHT, 1u32)
    rawWriteU64(st + ST_GEN, gen)
    rawWriteU64(st + ST_ARMED_UD, ud)
    rawWriteU32(st + ST_POLL_READY, 0u32)
    rawWriteU32(st + ST_POLL_EVENTS, 0u32)
    return true
}

// Only the provided ring's producer tail is shared with migrated readers.
// No other worker touches SQ, CQ or io_uring_enter on this ring.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func returnBuffer(state: UInt64, id: UInt16): Unit {
    let ring = rawReadU64(state + IO_RING)
    if (ring == 0u64) { return }
    let r = unsafe { ringPtr(ring).read() }
    if (r.buffers == 0u64 || UInt32(id) >= r.count) { return }
    streamLock(state + IO_POOL_LOCK)
    ringProvide(r, id)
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
    if (Int32(rawReadU32(st + ST_KIND)) == IO_POLL_READ) {
        // Multishot POLL_ADD never prefetches bytes into a PBUF_RING; clear
        // sticky readiness and let the caller read directly into its buffer.
        rawWriteU32(st + ST_POLL_READY, 0u32)
        return IO_FALLBACK
    }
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
// Preserve ST_GEN so recycled slots never collide with stale CQEs.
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
        rawWriteU32(st + ST_POLL_READY, 0u32)
        rawWriteU32(st + ST_POLL_EVENTS, 0u32)
    }
    streamUnlock(st + ST_LOCK)
}

// Record a split TCP read miss so the subsequent wait can arm multishot POLL_ADD.
// Does not require PBUF_RING because idle waits never pin provided buffers.
@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func noteReadMiss(_: Int32, _: Int32): Unit {}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func noteReadMiss(fd: Int32, flags: Int32): Unit {
    if (!hasStreamTable()) {
        let bits = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_ringCaps) })
        if ((bits & PROBED) != 0u64 && (bits & FORCED) == 0u64) { return }
        let caps = ioUringProbeCapabilities()
        if (!caps.forced || !caps.supported ||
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
        if (ioUringSubmitBatch(ring, 0u32, 0u64, true) <= 0i32 &&
            rawReadU32(r.cqHead) == ringLoad(r.cqTail)) {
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
    } else if (rawReadU64(st + ST_HEAD) == 0u64 && Int32(rawReadU32(st + ST_KIND)) != IO_POLL_READ && start) {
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
        rawReadU32(st + ST_POLL_READY) != 0u32 ||
        Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK
    if (rawReadU32(st + ST_POLL_READY) != 0u32) { rawWriteU32(st + ST_POLL_READY, 0u32) }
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
// shot before switching to epoll, or the old receiver can race readiness.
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
    if (rawReadU32(st + ST_POLL_READY) != 0u32) {
        rawWriteU32(st + ST_POLL_READY, 0u32)
        streamUnlock(st + ST_LOCK)
        return 0i32
    }
    if (rawReadU64(st + ST_HEAD) != 0u64 || Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK) {
        if (Int32(rawReadU32(st + ST_KIND)) == IO_POLL_READ && Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK) {
            rawWriteU32(st + ST_ERROR, UInt32(IO_FALLBACK))
            rescanOwner(st)
        }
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
func streamCompletion(
    state: UInt64,
    tag: UInt64,
    gen: UInt64,
    slot: UInt64,
    ud: UInt64,
    result: Int32,
    flags: UInt32
): Unit {
    let st = streamSlot(Int32(slot), false)
    if (st == 0u64) {
        if ((flags & IORING_CQE_F_BUFFER) != 0u32) {
            returnBuffer(state, UInt16(flags >> IORING_CQE_BUFFER_SHIFT))
        }
        if (tag == URING_TAG_ACCEPT && result >= 0i32) { let _ = sysClose(result) }
        return
    }
    streamLock(st + ST_LOCK)
    let owner = rawReadU64(st + ST_OWNER)
    let curGen = rawReadU64(st + ST_GEN)
    if (owner != state || ioUringCqeIsStale(true, curGen, slot, ud)) {
        streamUnlock(st + ST_LOCK)
        if ((flags & IORING_CQE_F_BUFFER) != 0u32) {
            returnBuffer(state, UInt16(flags >> IORING_CQE_BUFFER_SHIFT))
        }
        if (tag == URING_TAG_ACCEPT && result >= 0i32) { let _ = sysClose(result) }
        return
    }
    var status = rawReadU32(st + ST_FLAGS)
    if (tag == URING_TAG_CANCEL) {
        // Strict `cancel != complete`: clear ST_CANCEL and decrement in_flight,
        // leaving ST_ARMED intact until the terminal (!MORE) op CQE arrives.
        if ((status & ST_CANCEL) != 0u32) {
            rawWriteU32(st + ST_FLAGS, status & !ST_CANCEL)
            let inf = rawReadU32(st + ST_INFLIGHT)
            if (inf > 0u32) { rawWriteU32(st + ST_INFLIGHT, inf - 1u32) }
            rescanOwner(st)
        }
        streamUnlock(st + ST_LOCK)
        return
    }
    if ((status & ST_ARMED) == 0u32 || rawReadU64(st + ST_ARMED_UD) != ud) {
        streamUnlock(st + ST_LOCK)
        if ((flags & IORING_CQE_F_BUFFER) != 0u32) {
            returnBuffer(state, UInt16(flags >> IORING_CQE_BUFFER_SHIFT))
        }
        if (tag == URING_TAG_ACCEPT && result >= 0i32) { let _ = sysClose(result) }
        return
    }
    let ring = rawReadU64(state + IO_RING)
    let kind = Int32(rawReadU32(st + ST_KIND))
    var ready = false
    var node = 0u64
    var got = false
    if (kind == IO_POLL_READ) {
        if ((flags & IORING_CQE_F_BUFFER) != 0u32) {
            returnBuffer(state, UInt16(flags >> IORING_CQE_BUFFER_SHIFT))
        }
        got = result > 0i32
        if (got) {
            rawWriteU32(st + ST_POLL_EVENTS, UInt32(result))
            ready = true
            if (rawReadU64(st + ST_WAITER) == 0u64) {
                rawWriteU32(st + ST_POLL_READY, 1u32)
            }
        }
    } else {
        got = if (kind == IO_ACCEPT) { result >= 0i32 } else { result > 0i32 }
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
    }
    if ((flags & IORING_CQE_F_MORE) == 0u32) {
        status = status & !ST_ARMED
        rawWriteU64(st + ST_ARMED_UD, 0u64)
        let inf = rawReadU32(st + ST_INFLIGHT)
        if (inf > 0u32) { rawWriteU32(st + ST_INFLIGHT, inf - 1u32) }
        let fd = Int32(rawReadU32(rawReadU64(st + ST_ENTRY) + FD_OFF_FDVAL))
        if (got && (status & ST_RETIRE) == 0u32) {
            let nextGen = ioUringNextGen(gen)
            let nextUd = ioUringPackUserData(streamTagForKind(kind), nextGen, UInt64(fd))
            if (armStreamWithUd(ring, fd, kind, nextUd)) {
                status = status | ST_ARMED
                rawWriteU64(st + ST_GEN, nextGen)
                rawWriteU64(st + ST_ARMED_UD, nextUd)
                rawWriteU32(st + ST_INFLIGHT, rawReadU32(st + ST_INFLIGHT) + 1u32)
            }
        } else if (!got && result != -125i32 && result != -105i32 && result != -SYS_EINVAL &&
            result != -95i32 && result != -SYS_EINTR && result != -SYS_EAGAIN) {
            rawWriteU32(st + ST_ERROR, UInt32(result))
        }
        rawWriteU32(st + ST_FLAGS, status)
        if ((status & ST_ARMED) == 0u32) { rescanOwner(st) }
    }
    // A terminal failure such as ENOBUFS has no readable bytes. Wake
    // on detach in that case, after the owner has relinquished the fd.
    if (node != 0u64 || Int32(rawReadU32(st + ST_ERROR)) != IO_FALLBACK) { ready = true }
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
            let targetUd = rawReadU64(st + ST_ARMED_UD)
            let fd = Int32(rawReadU32(entry + FD_OFF_FDVAL))
            let cancelUd = ioUringPackUserData(URING_TAG_CANCEL, rawReadU64(st + ST_GEN), UInt64(fd))
            if (targetUd != 0u64 && ioUringPrepCancel(ring, targetUd, cancelUd)) {
                // Strict `cancel != complete`: keep ST_ARMED set and count the cancel SQE.
                status = status | ST_CANCEL
                rawWriteU32(st + ST_INFLIGHT, rawReadU32(st + ST_INFLIGHT) + 1u32)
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
                } else if (Int32(rawReadU32(st + ST_KIND)) != IO_POLL_READ) {
                    let base = unsafe { ringPtr(ring).read().data }
                    returnBuffer(state, UInt16((node - base - POOL_DATA) / 16u64))
                }
                node = next
            }
            rawWriteU64(st + ST_HEAD, 0u64)
            rawWriteU64(st + ST_TAIL, 0u64)
        }
        // Strict teardown gate: NEVER recycle FD/slot until `in_flight == 0`
        // (both terminal op CQE and cancel CQE have completed).
        if (rawReadU32(st + ST_INFLIGHT) == 0u32 && (status & (ST_ARMED | ST_CANCEL)) == 0u32 && (closing ||
            (rawReadU64(st + ST_HEAD) == 0u64 && Int32(rawReadU32(st + ST_ERROR)) == IO_FALLBACK))) {
            rawWriteU64(link, rawReadU64(st + ST_NEXT))
            rawWriteU64(state + IO_COUNT, rawReadU64(state + IO_COUNT) - 1u64)
            // Bump generation before detaching so any belated CQE is rejected in O(1).
            rawWriteU64(st + ST_GEN, ioUringNextGen(rawReadU64(st + ST_GEN)))
            rawWriteU64(st + ST_ARMED_UD, 0u64)
            rawWriteU32(st + ST_POLL_READY, 0u32)
            rawWriteU32(st + ST_POLL_EVENTS, 0u32)
            // Complete the local waiter before handing the slot to a
            // different issuer. Remote waiters use the stable queue.
            let waiter = rawReadU64(st + ST_WAITER)
            rawWriteU64(st + ST_WAITER, 0u64)
            rawWriteU32(st + ST_FLAGS, 0u32)
            rawWriteU64(st + ST_OWNER, 0u64)
            // A stolen reader has just paid for cancellation. Let shared
            // readiness handle a short burst before binding to another
            // issuer. Keep the single retry on unsupported operations.
            let sk = Int32(rawReadU32(st + ST_KIND))
            let moved = (status & ST_RETIRE) != 0u32 && (sk == IO_READ || sk == IO_POLL_READ)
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
    let pending = ioUringFlushSq(ring)
    let r = unsafe { ringPtr(ring).read() }
    let tail = r.sqLocalTail
    if (pending == 0u32 || (r.features & IORING_FEAT_NODROP) == 0u32) { return IO_FALLBACK }
    let fgen = ioUringNextGen(rawReadU64(state + IO_FLUSH_GEN))
    rawWriteU64(state + IO_FLUSH_GEN, fgen)
    let ud = ioUringPackUserData(URING_TAG_FLUSH_SEND, fgen, 0u64)
    if (!ringEnqueue(ring, IORING_OP_SEND, fd, buf, len, UInt32(NET_MSG_DONTWAIT | NET_MSG_NOSIGNAL),
        ud, 0u64, 0u16, false)) { return IO_FALLBACK }
    rawWriteU32(state + IO_SEND_RESULT, UInt32(IO_FALLBACK))
    let _ = ioUringSubmitBatch(ring, 0u32, 0u64, true)
    // No SQPOLL. A short submission leaves our final SQE unconsumed.
    // Retract just that entry, preserving any preceding pending work.
    if (ringLoad(r.sqHead) != tail + 1u32) {
        ringRetractTail(ring, tail)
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
