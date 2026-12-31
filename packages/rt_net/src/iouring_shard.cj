// Per-P Sharded `io_uring` Poller & `SO_REUSEPORT` Listener Scaling (`iouring_shard.cj`).
//
// Each shard owns:
// - A dedicated 256-byte (2 x 128B cache-line isolated) descriptor:
//     Line 0 [0..127]:   owner-thread-private hot fields (ring, listenFd, inFlight, counters)
//     Line 1 [128..255]: cross-thread control & telemetry (stopFlag, state, published stats)
// - Its own `SINGLE_ISSUER | DEFER_TASKRUN | TASKRUN_FLAG` ring (with automatic
//   `COOP_TASKRUN` / basic fallback on older kernels) created on the owning OS thread.
// - Its own optional registered fixed buffer pool (`IORING_REGISTER_BUFFERS`) with
//   clean fallback to unregistered `RECV`/`SEND` if denied by kernel/RLIMIT_MEMLOCK.
// - Its own `SO_REUSEPORT` non-blocking listener socket for kernel-hashed accept
//   distribution across shards with zero cross-shard lock contention.
// - Strict `cancel != complete` teardown: cancels armed multishot accept and drains
//   until `inFlight == 0` before closing the ring and listener fd.
package rt_net

@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_sys.*
@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_mem.*

public const URING_SHARD_MAX: UInt32 = 256u32
public const URING_SHARD_STRIDE: UInt64 = 256u64

public const URING_SHARD_STATE_INIT: UInt32 = 0u32
public const URING_SHARD_STATE_RUNNING: UInt32 = 1u32
public const URING_SHARD_STATE_DRAINING: UInt32 = 2u32
public const URING_SHARD_STATE_STOPPED: UInt32 = 3u32
public const URING_SHARD_STATE_FAILED: UInt32 = 4u32

// Group header (128B aligned header followed by `shardCount * URING_SHARD_STRIDE` bytes)
const GRP_OFF_COUNT: UInt64 = 0u64          // UInt32
const GRP_OFF_ENTRIES: UInt64 = 4u64        // UInt32
const GRP_OFF_FBUF_COUNT: UInt64 = 8u64     // UInt32
const GRP_OFF_FBUF_STRIDE: UInt64 = 12u64   // UInt32
const GRP_OFF_TOTAL_BYTES: UInt64 = 16u64   // UInt64
const GRP_HEADER_BYTES: UInt64 = 128u64

// Per-shard descriptor offsets (256B = 2 x 128B cache lines):
// Line 0 (0..127): strictly owner-thread-private hot fields (zero locks, zero cross-core writes)
const SHD_OFF_RING: UInt64 = 0u64           // UInt64
const SHD_OFF_LISTEN_FD: UInt64 = 8u64      // Int32
const SHD_OFF_ID: UInt64 = 12u64            // UInt32
const SHD_OFF_RING_FLAGS: UInt64 = 16u64    // UInt32
const SHD_OFF_FIXED_EN: UInt64 = 20u64      // UInt32
const SHD_OFF_ACTIVE_CONNS: UInt64 = 24u64  // UInt32
const SHD_OFF_INFLIGHT: UInt64 = 28u64      // UInt32
const SHD_OFF_ACCEPT_ARMED: UInt64 = 32u64  // UInt32
const SHD_OFF_ACCEPT_CANCEL: UInt64 = 36u64 // UInt32
const SHD_OFF_ACCEPT_GEN: UInt64 = 40u64    // UInt64
const SHD_OFF_ACCEPT_UD: UInt64 = 48u64     // UInt64
const SHD_OFF_ACCEPTED: UInt64 = 56u64      // UInt64
const SHD_OFF_REQS: UInt64 = 64u64          // UInt64
const SHD_OFF_REUSEPORT: UInt64 = 72u64     // UInt32
const SHD_OFF_ACCEPT_REARM: UInt64 = 76u64  // UInt32, accept must be armed again
const SHD_OFF_ACCEPT_RETRY: UInt64 = 80u64  // UInt64, earliest monotonic time to arm, 0 = now

// An accept that is out of descriptors or memory fails again at once, so it waits.
const ACCEPT_BACKOFF_NS: UInt64 = 10_000_000u64

// Line 1 (128..255): cross-thread control & telemetry (isolated from Line 0)
const SHD_OFF_STOP: UInt64 = 128u64         // UInt32 atomic
const SHD_OFF_STATE: UInt64 = 132u64        // UInt32 atomic
const SHD_OFF_PUB_ACCEPTED: UInt64 = 136u64 // UInt64 atomic
const SHD_OFF_PUB_REQS: UInt64 = 144u64     // UInt64 atomic
const SHD_OFF_PUB_ACTIVE: UInt64 = 152u64   // UInt32 atomic
const SHD_OFF_PUB_FLAGS: UInt64 = 156u64    // UInt32 atomic

@When[os == "Linux" && env != "android" && env != "ohos"]
var g_activeShardGroup: UInt64 = 0u64

@When[os == "Linux" && env != "android" && env != "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func shardGroupProcessorLookup(procIdx: UInt64): UInt64 {
    let grp = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_activeShardGroup) })
    if (grp == 0u64) { return 0u64 }
    let shd = ioUringShardForProcessor(grp, UInt32(procIdx))
    if (shd == 0u64) { return 0u64 }
    if (ioUringShardState(shd) != URING_SHARD_STATE_RUNNING) { return 0u64 }
    return rawReadU64(shd + SHD_OFF_RING)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func shardGroupNoopComplete(_: UInt64, _: Int32, _: UInt32): Unit {}

// Binds a shard group to the processor-ring lookup hook so per-P callers resolve
// their shard ring in O(1) without locks.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringBindShardGroupToProcessors(group: UInt64): Unit {
    atomicStoreReleaseU64(unsafe { CPointer<UInt64>(inout g_activeShardGroup) }, group)
    ioUringSetHooks(shardGroupProcessorLookup, shardGroupNoopComplete)
}

// Creates a non-blocking TCP listener with `SO_REUSEADDR` and `SO_REUSEPORT`.
// If `SO_REUSEPORT` is unavailable and `allowFallback` is true, continues with
// a standard non-blocking listener. Returns fd >= 0 or negative errno.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringCreateReusePortListener(saPtr: UInt64, saLen: UInt32, backlog: Int32,
    allowFallback: Bool): Int32 {
    if (saPtr == 0u64 || saLen < 16u32) { return -SYS_EINVAL }
    let family = Int32(rawReadU32(saPtr) & 0xFFFFu32)
    let sock = netPalCreateSocket(family, NET_SOCK_STREAM, 0i32)
    if (sock.isErr()) { return -sock.errno() }
    let fd = sock.valI32()
    let _ = netPalSetReuseAddr(fd, true)
    let rp = netPalSetReusePort(fd, true)
    if (rp.isErr() && !allowFallback) {
        let _ = sysClose(fd)
        return -rp.errno()
    }
    let br = netPalBind(fd, saPtr, saLen)
    if (br.isErr()) {
        let _ = sysClose(fd)
        return -br.errno()
    }
    let lr = netPalListen(fd, if (backlog > 0i32) { backlog } else { 128i32 })
    if (lr.isErr()) {
        let _ = sysClose(fd)
        return -lr.errno()
    }
    return fd
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardGroupCreate(shardCount: UInt32, ringEntries: UInt32,
    fixedBufCount: UInt32, fixedBufStride: UInt32): UInt64 {
    if (shardCount == 0u32 || shardCount > URING_SHARD_MAX || ringEntries == 0u32) { return 0u64 }
    if (!ioUringIsSupported()) { return 0u64 }
    let totalBytes = GRP_HEADER_BYTES + UInt64(shardCount) * URING_SHARD_STRIDE
    let grp = vmemCommitAnon(totalBytes)
    if (grp == 0u64) { return 0u64 }
    rawWriteU32(grp + GRP_OFF_COUNT, shardCount)
    rawWriteU32(grp + GRP_OFF_ENTRIES, ringEntries)
    rawWriteU32(grp + GRP_OFF_FBUF_COUNT, fixedBufCount)
    rawWriteU32(grp + GRP_OFF_FBUF_STRIDE, fixedBufStride)
    rawWriteU64(grp + GRP_OFF_TOTAL_BYTES, totalBytes)
    var i = 0u32
    while (i < shardCount) {
        let shd = grp + GRP_HEADER_BYTES + UInt64(i) * URING_SHARD_STRIDE
        rawWriteU32(shd + SHD_OFF_LISTEN_FD, UInt32(-1i32))
        rawWriteU32(shd + SHD_OFF_ID, i)
        atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STATE), URING_SHARD_STATE_INIT)
        i++
    }
    return grp
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardGroupCount(group: UInt64): UInt32 {
    if (group == 0u64) { return 0u32 }
    return rawReadU32(group + GRP_OFF_COUNT)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardPtr(group: UInt64, shardIdx: UInt32): UInt64 {
    if (group == 0u64) { return 0u64 }
    let count = rawReadU32(group + GRP_OFF_COUNT)
    if (shardIdx >= count) { return 0u64 }
    return group + GRP_HEADER_BYTES + UInt64(shardIdx) * URING_SHARD_STRIDE
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardForProcessor(group: UInt64, procIdx: UInt32): UInt64 {
    if (group == 0u64) { return 0u64 }
    let count = rawReadU32(group + GRP_OFF_COUNT)
    if (count == 0u32) { return 0u64 }
    return group + GRP_HEADER_BYTES + UInt64(procIdx % count) * URING_SHARD_STRIDE
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardRing(shard: UInt64): UInt64 {
    if (shard == 0u64) { return 0u64 }
    return rawReadU64(shard + SHD_OFF_RING)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardListenFd(shard: UInt64): Int32 {
    if (shard == 0u64) { return -1i32 }
    return Int32(rawReadU32(shard + SHD_OFF_LISTEN_FD))
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardRingFlags(shard: UInt64): UInt32 {
    if (shard == 0u64) { return 0u32 }
    return atomicLoadAcquireU32(netU32Ptr(shard + SHD_OFF_PUB_FLAGS))
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardHasFixedBufs(shard: UInt64): Bool {
    if (shard == 0u64) { return false }
    return rawReadU32(shard + SHD_OFF_FIXED_EN) != 0u32
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardState(shard: UInt64): UInt32 {
    if (shard == 0u64) { return URING_SHARD_STATE_FAILED }
    return atomicLoadAcquireU32(netU32Ptr(shard + SHD_OFF_STATE))
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardAcceptedTotal(shard: UInt64): UInt64 {
    if (shard == 0u64) { return 0u64 }
    return atomicLoadAcquireU64(netU64Ptr(shard + SHD_OFF_PUB_ACCEPTED))
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardReqsTotal(shard: UInt64): UInt64 {
    if (shard == 0u64) { return 0u64 }
    return atomicLoadAcquireU64(netU64Ptr(shard + SHD_OFF_PUB_REQS))
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardActiveConns(shard: UInt64): UInt32 {
    if (shard == 0u64) { return 0u32 }
    return rawReadU32(shard + SHD_OFF_ACTIVE_CONNS)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardInFlight(shard: UInt64): UInt32 {
    if (shard == 0u64) { return 0u32 }
    return rawReadU32(shard + SHD_OFF_INFLIGHT)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardRequestStop(group: UInt64, shardIdx: UInt32): Unit {
    let shd = ioUringShardPtr(group, shardIdx)
    if (shd == 0u64) { return }
    atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STOP), 1u32)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardRequestStopAll(group: UInt64): Unit {
    if (group == 0u64) { return }
    let count = rawReadU32(group + GRP_OFF_COUNT)
    var i = 0u32
    while (i < count) {
        ioUringShardRequestStop(group, i)
        i++
    }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardShouldStop(shard: UInt64): Bool {
    if (shard == 0u64) { return true }
    return atomicLoadAcquireU32(netU32Ptr(shard + SHD_OFF_STOP)) != 0u32
}

// Arms multishot ACCEPT on the shard's SO_REUSEPORT listener with packed
// `(URING_TAG_ACCEPT, gen, listenFd)` user_data. Owner-thread-only.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardArmAccept(shard: UInt64): Bool {
    if (shard == 0u64) { return false }
    let ring = rawReadU64(shard + SHD_OFF_RING)
    let fd = Int32(rawReadU32(shard + SHD_OFF_LISTEN_FD))
    if (ring == 0u64 || fd < 0i32 || rawReadU32(shard + SHD_OFF_ACCEPT_ARMED) != 0u32) {
        return false
    }
    let gen = ioUringNextGen(rawReadU64(shard + SHD_OFF_ACCEPT_GEN))
    let ud = ioUringPackUserData(URING_TAG_ACCEPT, gen, UInt64(fd))
    if (!ioUringPrepAcceptMultishot(ring, fd, ud)) { return false }
    rawWriteU64(shard + SHD_OFF_ACCEPT_GEN, gen)
    rawWriteU64(shard + SHD_OFF_ACCEPT_UD, ud)
    rawWriteU32(shard + SHD_OFF_ACCEPT_ARMED, 1u32)
    rawWriteU32(shard + SHD_OFF_ACCEPT_CANCEL, 0u32)
    rawWriteU32(shard + SHD_OFF_ACCEPT_REARM, 0u32)
    rawWriteU32(shard + SHD_OFF_INFLIGHT, rawReadU32(shard + SHD_OFF_INFLIGHT) + 1u32)
    return true
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func shardMonotonicNanos(): UInt64 {
    var ts = KernelTimespec()
    return sysClockMonotonicNanos(unsafe { CPointer<KernelTimespec>(inout ts) })
}

// These errors describe the listener or the kernel, so arming again cannot succeed.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func acceptErrorIsPermanent(err: Int32): Bool {
    // EBADF, EINVAL, ENOTSOCK, EOPNOTSUPP, ECANCELED
    return err == 9i32 || err == 22i32 || err == 88i32 || err == 95i32 || err == 125i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func acceptErrorNeedsBackoff(err: Int32): Bool {
    // ENOMEM, ENFILE, EMFILE, ENOBUFS
    return err == 12i32 || err == 23i32 || err == 24i32 || err == 105i32
}

// Arms accept again after an error or a full submission queue ended it. The shard loop
// must call this on every iteration, before it submits, with a bounded wait.
// Returns true when a new accept was queued. Owner-thread-only.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardServiceAccept(shard: UInt64): Bool {
    if (shard == 0u64 || rawReadU32(shard + SHD_OFF_ACCEPT_REARM) == 0u32 || ioUringShardShouldStop(shard)) {
        return false
    }
    let retryAt = rawReadU64(shard + SHD_OFF_ACCEPT_RETRY)
    if (retryAt != 0u64 && shardMonotonicNanos() < retryAt) { return false }
    return ioUringShardArmAccept(shard)
}

// Must be called on the OS thread that owns this shard (satisfies SINGLE_ISSUER).
// Creates the shard ring (with DEFER_TASKRUN -> COOP_TASKRUN -> basic fallback),
// optionally allocates & registers a fixed buffer pool, creates a SO_REUSEPORT
// listener (when `saPtr != 0`), and arms multishot accept.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardInitOnThread(group: UInt64, shardIdx: UInt32,
    saPtr: UInt64, saLen: UInt32, backlog: Int32): Int32 {
    let shd = ioUringShardPtr(group, shardIdx)
    if (shd == 0u64) { return -SYS_EINVAL }
    if (atomicLoadAcquireU32(netU32Ptr(shd + SHD_OFF_STATE)) != URING_SHARD_STATE_INIT) {
        return -SYS_EINVAL
    }
    let entries = rawReadU32(group + GRP_OFF_ENTRIES)
    let ring = ioUringCreate(entries, true)
    if (ring == 0u64) {
        atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STATE), URING_SHARD_STATE_FAILED)
        return -SYS_ENOMEM
    }
    // Verify io_uring_enter is permitted by sandbox/seccomp before publishing.
    let probeEnter = ioUringSubmitAndWait(ring, 0u32, 0u64)
    if (probeEnter < 0i32) {
        ioUringDestroy(ring)
        atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STATE), URING_SHARD_STATE_FAILED)
        return probeEnter
    }
    let fCount = rawReadU32(group + GRP_OFF_FBUF_COUNT)
    let fStride = rawReadU32(group + GRP_OFF_FBUF_STRIDE)
    var fixedEn = 0u32
    if (fCount > 0u32 && fStride > 0u32) {
        if (ioUringAllocFixedBufferPool(ring, fCount, fStride)) {
            fixedEn = 1u32
        }
    }
    var lfd = -1i32
    if (saPtr != 0u64) {
        lfd = ioUringCreateReusePortListener(saPtr, saLen, backlog, true)
        if (lfd < 0i32) {
            ioUringDestroy(ring)
            atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STATE), URING_SHARD_STATE_FAILED)
            return lfd
        }
    }
    let rFlags = ioUringRingFlags(ring)
    rawWriteU64(shd + SHD_OFF_RING, ring)
    rawWriteU32(shd + SHD_OFF_LISTEN_FD, UInt32(lfd))
    rawWriteU32(shd + SHD_OFF_RING_FLAGS, rFlags)
    rawWriteU32(shd + SHD_OFF_FIXED_EN, fixedEn)
    rawWriteU32(shd + SHD_OFF_ACTIVE_CONNS, 0u32)
    rawWriteU32(shd + SHD_OFF_INFLIGHT, 0u32)
    rawWriteU32(shd + SHD_OFF_ACCEPT_ARMED, 0u32)
    rawWriteU32(shd + SHD_OFF_ACCEPT_CANCEL, 0u32)
    rawWriteU64(shd + SHD_OFF_ACCEPT_GEN, 0u64)
    rawWriteU64(shd + SHD_OFF_ACCEPT_UD, 0u64)
    rawWriteU64(shd + SHD_OFF_ACCEPTED, 0u64)
    rawWriteU64(shd + SHD_OFF_REQS, 0u64)
    rawWriteU32(shd + SHD_OFF_ACCEPT_REARM, 0u32)
    rawWriteU64(shd + SHD_OFF_ACCEPT_RETRY, 0u64)
    rawWriteU32(shd + SHD_OFF_REUSEPORT, if (lfd >= 0i32) { 1u32 } else { 0u32 })

    if (lfd >= 0i32) {
        if (!ioUringShardArmAccept(shd) || ioUringSubmit(ring) < 0i32) {
            ioUringDestroy(ring)
            let _ = sysClose(lfd)
            rawWriteU64(shd + SHD_OFF_RING, 0u64)
            rawWriteU32(shd + SHD_OFF_LISTEN_FD, UInt32(-1i32))
            atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STATE), URING_SHARD_STATE_FAILED)
            return -SYS_ENOMEM
        }
    }
    atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_PUB_FLAGS), rFlags)
    atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STATE), URING_SHARD_STATE_RUNNING)
    return 0i32
}

// Handles an `URING_TAG_ACCEPT` or accept-cancel `URING_TAG_CANCEL` CQE on the
// owning thread. Returns accepted fd (>= 0) on a live connection, or -1 otherwise.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardOnAcceptCqe(shard: UInt64, ud: UInt64, res: Int32, flags: UInt32): Int32 {
    if (shard == 0u64) {
        if (ioUringUnpackTag(ud) == URING_TAG_ACCEPT && res >= 0i32) { let _ = sysClose(res) }
        return -1i32
    }
    let tag = ioUringUnpackTag(ud)
    let lfd = Int32(rawReadU32(shard + SHD_OFF_LISTEN_FD))
    let curGen = rawReadU64(shard + SHD_OFF_ACCEPT_GEN)
    let stale = ioUringCqeIsStale(lfd >= 0i32, curGen, UInt64(lfd), ud)
    if (stale) {
        if (tag == URING_TAG_ACCEPT && res >= 0i32) { let _ = sysClose(res) }
        return -1i32
    }
    if (tag == URING_TAG_CANCEL) {
        if (rawReadU32(shard + SHD_OFF_ACCEPT_CANCEL) != 0u32) {
            rawWriteU32(shard + SHD_OFF_ACCEPT_CANCEL, 0u32)
            let inf = rawReadU32(shard + SHD_OFF_INFLIGHT)
            if (inf > 0u32) { rawWriteU32(shard + SHD_OFF_INFLIGHT, inf - 1u32) }
        }
        return -1i32
    }
    if (tag != URING_TAG_ACCEPT || rawReadU32(shard + SHD_OFF_ACCEPT_ARMED) == 0u32 ||
        rawReadU64(shard + SHD_OFF_ACCEPT_UD) != ud) {
        if (tag == URING_TAG_ACCEPT && res >= 0i32) { let _ = sysClose(res) }
        return -1i32
    }
    let more = (flags & IORING_CQE_F_MORE) != 0u32
    if (!more) {
        rawWriteU32(shard + SHD_OFF_ACCEPT_ARMED, 0u32)
        rawWriteU64(shard + SHD_OFF_ACCEPT_UD, 0u64)
        let inf = rawReadU32(shard + SHD_OFF_INFLIGHT)
        if (inf > 0u32) { rawWriteU32(shard + SHD_OFF_INFLIGHT, inf - 1u32) }
        // A failed arm keeps the request pending for ioUringShardServiceAccept.
        if (!ioUringShardShouldStop(shard) && (res >= 0i32 || !acceptErrorIsPermanent(-res))) {
            let retryAt = if (res < 0i32 && acceptErrorNeedsBackoff(-res)) {
                shardMonotonicNanos() + ACCEPT_BACKOFF_NS
            } else {
                0u64
            }
            rawWriteU64(shard + SHD_OFF_ACCEPT_RETRY, retryAt)
            rawWriteU32(shard + SHD_OFF_ACCEPT_REARM, 1u32)
            let _ = ioUringShardServiceAccept(shard)
        }
    }
    if (res >= 0i32) {
        if (ioUringShardShouldStop(shard)) {
            let _ = sysClose(res)
            return -1i32
        }
        let _ = netPalSetTcpNoDelay(res, true)
        let acc = rawReadU64(shard + SHD_OFF_ACCEPTED) + 1u64
        rawWriteU64(shard + SHD_OFF_ACCEPTED, acc)
        rawWriteU32(shard + SHD_OFF_ACTIVE_CONNS, rawReadU32(shard + SHD_OFF_ACTIVE_CONNS) + 1u32)
        return res
    }
    return -1i32
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardNoteConnClosed(shard: UInt64): Unit {
    if (shard == 0u64) { return }
    let cur = rawReadU32(shard + SHD_OFF_ACTIVE_CONNS)
    if (cur > 0u32) { rawWriteU32(shard + SHD_OFF_ACTIVE_CONNS, cur - 1u32) }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardNoteReqs(shard: UInt64, delta: UInt64): Unit {
    if (shard == 0u64 || delta == 0u64) { return }
    rawWriteU64(shard + SHD_OFF_REQS, rawReadU64(shard + SHD_OFF_REQS) + delta)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardPublishStats(shard: UInt64): Unit {
    if (shard == 0u64) { return }
    atomicStoreReleaseU64(netU64Ptr(shard + SHD_OFF_PUB_ACCEPTED), rawReadU64(shard + SHD_OFF_ACCEPTED))
    atomicStoreReleaseU64(netU64Ptr(shard + SHD_OFF_PUB_REQS), rawReadU64(shard + SHD_OFF_REQS))
    atomicStoreReleaseU32(netU32Ptr(shard + SHD_OFF_PUB_ACTIVE), rawReadU32(shard + SHD_OFF_ACTIVE_CONNS))
}

// Strict `cancel != complete` teardown on the shard's owning OS thread:
// cancels any armed multishot accept, drains all pending accept/cancel CQEs
// until `inFlight == 0`, unregisters fixed buffers (when `fixedInUse == 0`),
// destroys the ring, and only then closes the listener fd.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardTeardownOnThread(group: UInt64, shardIdx: UInt32): Int32 {
    let shd = ioUringShardPtr(group, shardIdx)
    if (shd == 0u64) { return -SYS_EINVAL }
    let st = atomicLoadAcquireU32(netU32Ptr(shd + SHD_OFF_STATE))
    if (st != URING_SHARD_STATE_RUNNING && st != URING_SHARD_STATE_DRAINING) {
        return 0i32
    }
    atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STOP), 1u32)
    atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STATE), URING_SHARD_STATE_DRAINING)

    let ring = rawReadU64(shd + SHD_OFF_RING)
    let lfd = Int32(rawReadU32(shd + SHD_OFF_LISTEN_FD))
    if (ring != 0u64 && rawReadU32(shd + SHD_OFF_ACCEPT_ARMED) != 0u32 &&
        rawReadU32(shd + SHD_OFF_ACCEPT_CANCEL) == 0u32) {
        let targetUd = rawReadU64(shd + SHD_OFF_ACCEPT_UD)
        let cancelUd = ioUringPackUserData(URING_TAG_CANCEL, rawReadU64(shd + SHD_OFF_ACCEPT_GEN), UInt64(lfd))
        if (ioUringPrepCancel(ring, targetUd, cancelUd)) {
            rawWriteU32(shd + SHD_OFF_ACCEPT_CANCEL, 1u32)
            rawWriteU32(shd + SHD_OFF_INFLIGHT, rawReadU32(shd + SHD_OFF_INFLIGHT) + 1u32)
        }
    }
    if (ring != 0u64) {
        var outUd = VArray<UInt64, $32>(repeat: 0u64)
        var outRes = VArray<Int32, $32>(repeat: 0i32)
        var outFlags = VArray<UInt32, $32>(repeat: 0u32)
        let udPtr = UInt64(unsafe { CPointer<UInt64>(inout outUd).toUIntNative() })
        let resPtr = UInt64(unsafe { CPointer<Int32>(inout outRes).toUIntNative() })
        let flgPtr = UInt64(unsafe { CPointer<UInt32>(inout outFlags).toUIntNative() })
        var rounds = 0u32
        while (rawReadU32(shd + SHD_OFF_INFLIGHT) != 0u32 && rounds < 200u32) {
            let n = ioUringSubmitAndDrain(ring, 1u32, 5_000_000u64, udPtr, resPtr, flgPtr, 32u32)
            if (n > 0i32) {
                var k = 0
                while (k < Int64(n)) {
                    let _ = ioUringShardOnAcceptCqe(shd, outUd[k], outRes[k], outFlags[k])
                    k += 1
                }
            }
            rounds += 1u32
        }
        if (ioUringHasFixedBuffers(ring) && ioUringFixedBufInUse(ring) == 0u32) {
            let _ = ioUringUnregisterFixedBuffers(ring)
        }
        ioUringDestroy(ring)
        rawWriteU64(shd + SHD_OFF_RING, 0u64)
    }
    if (lfd >= 0i32) {
        let _ = sysClose(lfd)
        rawWriteU32(shd + SHD_OFF_LISTEN_FD, UInt32(-1i32))
    }
    ioUringShardPublishStats(shd)
    atomicStoreReleaseU32(netU32Ptr(shd + SHD_OFF_STATE), URING_SHARD_STATE_STOPPED)
    return 0i32
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringShardGroupDestroy(group: UInt64): Bool {
    if (group == 0u64) { return false }
    let count = rawReadU32(group + GRP_OFF_COUNT)
    var i = 0u32
    while (i < count) {
        let st = ioUringShardState(ioUringShardPtr(group, i))
        if (st == URING_SHARD_STATE_RUNNING || st == URING_SHARD_STATE_DRAINING) {
            return false
        }
        i++
    }
    let grpSlot = unsafe { CPointer<UInt64>(inout g_activeShardGroup) }
    if (atomicLoadAcquireU64(grpSlot) == group) {
        let _ = atomicCasBoolU64(grpSlot, group, 0u64)
    }
    let totalBytes = rawReadU64(group + GRP_OFF_TOTAL_BYTES)
    return vmemRelease(group, totalBytes)
}
