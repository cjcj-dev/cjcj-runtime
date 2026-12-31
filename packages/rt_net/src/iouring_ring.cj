// A ring has one owner. With SINGLE_ISSUER it must stay on the creating
// OS thread. All addresses, including buffers and timespecs, must remain
// valid outside the moving heap until the final CQE for the operation.
package rt_net

@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_sys.*
@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_mem.*
@When[os == "Linux" && env != "android" && env != "ohos"]
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}

public struct IoUringCaps {
    public var supported: Bool = false
    public var deferTaskrun: Bool = false
    public var coopTaskrun: Bool = false
    public var singleIssuer: Bool = false
    public var hasBufRing: Bool = false
    public var hasFixedBufs: Bool = false
    public var forced: Bool = false
    public var features: UInt32 = 0
    public var setupFlags: UInt32 = 0
}

// =============================================================================
// Portable 64-bit `user_data` Packing `(tag, gen, slot)` & Close-Drain State
// =============================================================================
//
// Layout (bits 61..63 stay 0):
//   bits 58..60 ( 3 bits): operation tag (0..7)
//   bits 32..57 (26 bits): non-zero generation (1..=0x03FF_FFFF, wraps past 0)
//   bits  0..31 (32 bits): slot index / raw fd
public const URING_UD_TAG_SHIFT: UInt64 = 58u64
public const URING_UD_TAG_MASK: UInt64 = 0x7u64
public const URING_UD_GEN_SHIFT: UInt64 = 32u64
public const URING_UD_GEN_MASK: UInt64 = 0x03FF_FFFFu64
public const URING_UD_SLOT_MASK: UInt64 = 0xFFFF_FFFFu64

public const URING_TAG_FLUSH_SEND: UInt64 = 0u64
public const URING_TAG_ONESHOT: UInt64 = 1u64
public const URING_TAG_ONESHOT_CANCEL: UInt64 = 2u64
public const URING_TAG_ACCEPT: UInt64 = 3u64
public const URING_TAG_POLL: UInt64 = 4u64
public const URING_TAG_RECV: UInt64 = 5u64
public const URING_TAG_CANCEL: UInt64 = 6u64
public const URING_TAG_TIMEOUT: UInt64 = 7u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func ioUringPackUserData(tag: UInt64, gen: UInt64, slot: UInt64): UInt64 {
    return ((tag & URING_UD_TAG_MASK) << URING_UD_TAG_SHIFT) |
        ((gen & URING_UD_GEN_MASK) << URING_UD_GEN_SHIFT) |
        (slot & URING_UD_SLOT_MASK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func ioUringUnpackTag(ud: UInt64): UInt64 {
    return (ud >> URING_UD_TAG_SHIFT) & URING_UD_TAG_MASK
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func ioUringUnpackGen(ud: UInt64): UInt64 {
    return (ud >> URING_UD_GEN_SHIFT) & URING_UD_GEN_MASK
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func ioUringUnpackSlot(ud: UInt64): UInt64 {
    return ud & URING_UD_SLOT_MASK
}

// Advances a non-zero 26-bit generation (`1..=URING_UD_GEN_MASK`), wrapping past 0.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func ioUringNextGen(cur: UInt64): UInt64 {
    let g = cur & URING_UD_GEN_MASK
    return if (g == 0u64 || g >= URING_UD_GEN_MASK) { 1u64 } else { g + 1u64 }
}

// Zero-alloc O(1) stale-CQE predicate: rejects any CQE whose slot is inactive,
// out of range, mismatched, or carries a retired generation.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func ioUringCqeIsStale(slotLive: Bool, slotGen: UInt64, expectedSlot: UInt64, cqeUd: UInt64): Bool {
    if (!slotLive) { return true }
    if (ioUringUnpackSlot(cqeUd) != (expectedSlot & URING_UD_SLOT_MASK)) { return true }
    return ioUringUnpackGen(cqeUd) != (slotGen & URING_UD_GEN_MASK)
}

// Pure close-drain state machine enforcing `cancel != complete`:
// `opArmed` clears only on a terminal (`!more`) op CQE, never on `ASYNC_CANCEL`
// submission; `cancelPending` clears only on the matching cancel CQE; a slot/FD
// can be recycled only when `closing && inFlight == 0 && !opArmed && !cancelPending`,
// at which point `gen` advances so any belated CQE is rejected in O(1).
@C
public struct IoUringSlotDrain {
    public var slot: UInt64 = 0u64
    public var gen: UInt64 = 1u64
    public var armedUd: UInt64 = 0u64
    public var inFlight: UInt32 = 0u32
    public var live: Bool = false
    public var closing: Bool = false
    public var opArmed: Bool = false
    public var cancelPending: Bool = false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringDrainInit(slot: UInt64, gen: UInt64): IoUringSlotDrain {
    var d = IoUringSlotDrain()
    d.slot = slot & URING_UD_SLOT_MASK
    let g = gen & URING_UD_GEN_MASK
    d.gen = if (g == 0u64) { 1u64 } else { g }
    d.live = true
    return d
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringDrainArm(d: CPointer<IoUringSlotDrain>, tag: UInt64): UInt64 {
    unsafe {
        var s = d.read()
        if (!s.live || s.closing || s.opArmed) { return 0u64 }
        let ud = ioUringPackUserData(tag, s.gen, s.slot)
        s.armedUd = ud
        s.opArmed = true
        s.cancelPending = false
        s.inFlight += 1u32
        d.write(s)
        return ud
    }
}

// Marks the slot closing and returns `(targetUd, cancelUd)` if an `ASYNC_CANCEL`
// SQE must be submitted. Does NOT decrement `inFlight` or clear `opArmed`!
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringDrainBeginClose(d: CPointer<IoUringSlotDrain>): (UInt64, UInt64) {
    unsafe {
        var s = d.read()
        // Closing a recycled slot again would let it be recycled twice.
        if (!s.live) { return (0u64, 0u64) }
        s.closing = true
        if (s.opArmed && !s.cancelPending && s.armedUd != 0u64) {
            s.cancelPending = true
            s.inFlight += 1u32
            let target = s.armedUd
            let cancelUd = ioUringPackUserData(URING_TAG_CANCEL, s.gen, s.slot)
            d.write(s)
            return (target, cancelUd)
        }
        d.write(s)
        return (0u64, 0u64)
    }
}

// Processes an op CQE (`!more` is terminal). Returns `true` if accepted (live),
// `false` if stale.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringDrainOnOpCqe(d: CPointer<IoUringSlotDrain>, cqeUd: UInt64, more: Bool): Bool {
    unsafe {
        var s = d.read()
        if (ioUringCqeIsStale(s.live, s.gen, s.slot, cqeUd) || !s.opArmed || cqeUd != s.armedUd) {
            return false
        }
        if (!more) {
            s.opArmed = false
            s.armedUd = 0u64
            if (s.inFlight > 0u32) { s.inFlight -= 1u32 }
            d.write(s)
        }
        return true
    }
}

// Processes a `URING_TAG_CANCEL` CQE. Returns `true` if accepted (live), `false` if stale.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringDrainOnCancelCqe(d: CPointer<IoUringSlotDrain>, cqeUd: UInt64): Bool {
    unsafe {
        var s = d.read()
        if (ioUringUnpackTag(cqeUd) != URING_TAG_CANCEL ||
            ioUringCqeIsStale(s.live, s.gen, s.slot, cqeUd) || !s.cancelPending) {
            return false
        }
        s.cancelPending = false
        if (s.inFlight > 0u32) { s.inFlight -= 1u32 }
        d.write(s)
        return true
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func ioUringDrainCanRecycle(s: IoUringSlotDrain): Bool {
    return s.closing && s.inFlight == 0u32 && !s.opArmed && !s.cancelPending
}

// Recycles a drained slot (`inFlight == 0`), bumping `gen` so any belated CQE is stale.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringDrainRecycle(d: CPointer<IoUringSlotDrain>): Bool {
    unsafe {
        var s = d.read()
        if (!ioUringDrainCanRecycle(s)) { return false }
        s.gen = ioUringNextGen(s.gen)
        s.live = false
        s.closing = false
        s.armedUd = 0u64
        d.write(s)
        return true
    }
}

@When[os != "Linux" || env == "android" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringProbeCapabilities(): IoUringCaps { return IoUringCaps() }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringIsSupported(): Bool { return ioUringProbeCapabilities().supported }

@When[os == "Linux" && env != "android" && env != "ohos"]
const DEFER_FLAGS = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN | IORING_SETUP_TASKRUN_FLAG
@When[os == "Linux" && env != "android" && env != "ohos"]
const COOP_SINGLE_FLAGS = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_COOP_TASKRUN | IORING_SETUP_TASKRUN_FLAG
@When[os == "Linux" && env != "android" && env != "ohos"]
const COOP_FLAGS = IORING_SETUP_COOP_TASKRUN | IORING_SETUP_TASKRUN_FLAG
@When[os == "Linux" && env != "android" && env != "ohos"]
const FIXED_BUF_MAX_COUNT: UInt32 = 1024u32
@When[os == "Linux" && env != "android" && env != "ohos"]
const FIXED_BUF_MAX_BYTES: UInt64 = 0x4000_0000u64

// Off-heap descriptor. Only registration changes the cached addresses.
// With no SQPOLL the shared tail can be published immediately after each
// complete SQE. tail - kernel head includes any short or failed submission.
@When[os == "Linux" && env != "android" && env != "ohos"]
@C
struct IoUringRing {
    var fd: Int32 = -1
    var features: UInt32 = 0
    var setupFlags: UInt32 = 0
    var sq: UInt64 = 0
    var sqBytes: UInt64 = 0
    var cq: UInt64 = 0
    var cqBytes: UInt64 = 0
    var sqes: UInt64 = 0
    var sqHead: UInt64 = 0
    var sqTail: UInt64 = 0
    var sqMask: UInt32 = 0
    var cqMask: UInt32 = 0
    var cqHead: UInt64 = 0
    var cqTail: UInt64 = 0
    var cqes: UInt64 = 0
    var buffers: UInt64 = 0
    var data: UInt64 = 0
    var stride: UInt32 = 0
    var count: UInt32 = 0
    var group: UInt16 = 0
    var sqFlags: UInt64 = 0
    var sqLocalTail: UInt32 = 0
    var sqCachedHead: UInt32 = 0
    var sqBatchDepth: UInt32 = 0
    var fixedData: UInt64 = 0
    var fixedBytes: UInt64 = 0
    var fixedMeta: UInt64 = 0
    var fixedMetaBytes: UInt64 = 0
    var fixedStride: UInt32 = 0
    var fixedCount: UInt32 = 0
    var fixedInUse: UInt32 = 0
    var fixedFreeTop: UInt32 = 0
    var fixedOwned: UInt8 = 0
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringPtr(ring: UInt64): CPointer<IoUringRing> {
    return CPointer<IoUringRing>(RawAddr.make(ring).toBytePtr())
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringLoad(addr: UInt64): UInt32 {
    return atomicLoadAcquireU32(RawAddr.make(addr).toU32Ptr())
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringStore(addr: UInt64, value: UInt32): Unit {
    atomicStoreReleaseU32(RawAddr.make(addr).toU32Ptr(), value)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringMap(fd: Int32, size: UInt64, offset: UInt64): UInt64 {
    let result = sysMmapFd(fd, size, offset)
    return if (result.isErr()) { 0u64 } else { result.valU64() }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringRelease(r: IoUringRing): Unit {
    if (r.buffers != 0u64) {
        let _ = ringRegister(r.fd, IORING_UNREGISTER_PBUF_RING, 0u64, 0u32, r.group)
    }
    if (r.fixedData != 0u64) {
        let _ = sysIoUringRegister(r.fd, IORING_UNREGISTER_BUFFERS, 0u64, 0u32)
    }
    let _ = vmemRelease(r.sqes, (UInt64(r.sqMask) + 1u64) * 64u64)
    if (r.cq != r.sq) { let _ = vmemRelease(r.cq, r.cqBytes) }
    let _ = vmemRelease(r.sq, r.sqBytes)
    let _ = sysClose(r.fd)
    if (r.buffers != 0u64) {
        let _ = vmemRelease(r.buffers, UInt64(r.count) * 17u64)
    }
    if (r.fixedMeta != 0u64) {
        let _ = vmemRelease(r.fixedMeta, r.fixedMetaBytes)
    }
    if (r.fixedOwned != 0u8 && r.fixedData != 0u64) {
        let _ = vmemRelease(r.fixedData, r.fixedBytes)
    }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringSetup(entries: UInt32, flags: UInt32): SysResult {
    // Zero all reserved fields in aligned stack storage, including nested tables.
    var storage = VArray<UInt64, $15>(repeat: 0u64)
    let ptr = unsafe { CPointer<IoUringParams>(inout storage) }
    rawWriteU32(UInt64(ptr.toUIntNative()) + IORING_PARAMS_FLAGS, flags)
    let setup = sysIoUringSetup(entries, ptr)
    if (setup.isErr()) { return setup }
    let params = unsafe { ptr.read() }

    var r = IoUringRing()
    r.fd = setup.valI32()
    r.features = params.features
    r.setupFlags = flags
    r.sqBytes = UInt64(params.sqOff.array) + UInt64(params.sqEntries) * 4u64
    r.cqBytes = UInt64(params.cqOff.cqes) + UInt64(params.cqEntries) * 16u64
    let shared = (params.features & IORING_FEAT_SINGLE_MMAP) != 0u32
    if (shared && r.cqBytes > r.sqBytes) { r.sqBytes = r.cqBytes }
    r.sq = ringMap(r.fd, r.sqBytes, IORING_OFF_SQ_RING)
    r.cq = if (shared) { r.sq } else { ringMap(r.fd, r.cqBytes, IORING_OFF_CQ_RING) }
    if (r.sq == 0u64 || r.cq == 0u64) {
        ringRelease(r)
        return SysResult.make(-Int64(SYS_ENOMEM))
    }

    r.sqFlags = r.sq + UInt64(params.sqOff.flags)
    r.sqHead = r.sq + UInt64(params.sqOff.head)
    r.sqTail = r.sq + UInt64(params.sqOff.tail)
    r.sqMask = rawReadU32(r.sq + UInt64(params.sqOff.ringMask))
    r.sqLocalTail = rawReadU32(r.sqTail)
    r.sqCachedHead = ringLoad(r.sqHead)
    r.sqBatchDepth = 0u32
    r.cqHead = r.cq + UInt64(params.cqOff.head)
    r.cqTail = r.cq + UInt64(params.cqOff.tail)
    r.cqMask = rawReadU32(r.cq + UInt64(params.cqOff.ringMask))
    r.cqes = r.cq + UInt64(params.cqOff.cqes)
    r.sqes = ringMap(r.fd, UInt64(params.sqEntries) * 64u64, IORING_OFF_SQES)
    let addr = vmemCommitAnon(UInt64(sizeOf<IoUringRing>()))
    if (r.sqes == 0u64 || addr == 0u64) {
        ringRelease(r)
        let _ = vmemRelease(addr, UInt64(sizeOf<IoUringRing>()))
        return SysResult.make(-Int64(SYS_ENOMEM))
    }
    let indices = r.sq + UInt64(params.sqOff.array)
    var i = 0u32
    while (i < params.sqEntries) {
        rawWriteU32(indices + UInt64(i) * 4u64, i)
        i++
    }
    unsafe { ringPtr(addr).write(r) }
    return SysResult.make(Int64(addr))
}

// Graceful multi-tier setup fallback:
//   DEFER_FLAGS (SINGLE_ISSUER | DEFER_TASKRUN | TASKRUN_FLAG)
//   -> COOP_SINGLE_FLAGS (SINGLE_ISSUER | COOP_TASKRUN | TASKRUN_FLAG)
//   -> COOP_FLAGS (COOP_TASKRUN | TASKRUN_FLAG)
//   -> 0 (basic ring)
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringSetupWithFallback(entries: UInt32, preferredFlags: UInt32): UInt64 {
    var flags = preferredFlags
    var res = ringSetup(entries, flags)
    if (res.isOk()) { return res.valU64() }
    if (res.errno() != SYS_EINVAL) { return 0u64 }
    if (flags != COOP_SINGLE_FLAGS && (flags & IORING_SETUP_DEFER_TASKRUN) != 0u32) {
        flags = COOP_SINGLE_FLAGS
        res = ringSetup(entries, flags)
        if (res.isOk()) { return res.valU64() }
        if (res.errno() != SYS_EINVAL) { return 0u64 }
    }
    if (flags != COOP_FLAGS && (flags & IORING_SETUP_SINGLE_ISSUER) != 0u32) {
        flags = COOP_FLAGS
        res = ringSetup(entries, flags)
        if (res.isOk()) { return res.valU64() }
        if (res.errno() != SYS_EINVAL) { return 0u64 }
    }
    if (flags != 0u32) {
        res = ringSetup(entries, 0u32)
        if (res.isOk()) { return res.valU64() }
    }
    return 0u64
}

// Call once per Processor after the startup probe. A failed per-P allocation
// returns zero so the caller can keep its existing poller.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringCreate(entries: UInt32, useDeferTaskrun: Bool): UInt64 {
    let caps = ioUringProbeCapabilities()
    if (!caps.supported) { return 0u64 }
    if (!useDeferTaskrun) {
        let result = ringSetup(entries, 0u32)
        return if (result.isErr()) { 0u64 } else { result.valU64() }
    }
    return ringSetupWithFallback(entries, caps.setupFlags)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringCreateWithFlags(entries: UInt32, preferredFlags: UInt32): UInt64 {
    if (!ioUringIsSupported()) { return 0u64 }
    return ringSetupWithFallback(entries, preferredFlags)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringRingFlags(ring: UInt64): UInt32 {
    if (ring == 0u64) { return 0u32 }
    return unsafe { ringPtr(ring).read().setupFlags }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringRingFd(ring: UInt64): Int32 {
    if (ring == 0u64) { return -1i32 }
    return unsafe { ringPtr(ring).read().fd }
}

// Quiesce the owner and cancel/drain outstanding I/O before freeing payloads.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringDestroy(ring: UInt64): Unit {
    if (ring == 0u64) { return }
    ringRelease(unsafe { ringPtr(ring).read() })
    let _ = vmemRelease(ring, UInt64(sizeOf<IoUringRing>()))
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringRegister(fd: Int32, op: UInt32, addr: UInt64, entries: UInt32, group: UInt16): SysResult {
    var reg = IoUringBufReg()
    reg.ringAddr = addr
    reg.ringEntries = entries
    reg.bgid = group
    let arg = unsafe { UInt64(CPointer<IoUringBufReg>(inout reg).toUIntNative()) }
    return sysIoUringRegister(fd, op, arg, 1u32)
}

// Read the initial environment once, without introducing a libc dependency.
// Preserve matches across short reads and only accept complete NUL-delimited
// entries. A missing procfs leaves the mode on automatic detection.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringEnvMode(): UInt8 {
    // /proc/self/environ and CJCJ_IO_URING=
    var path: VArray<UInt8, $19> = [47, 112, 114, 111, 99, 47, 115, 101, 108, 102, 47, 101, 110, 118, 105, 114, 111, 110, 0]
    var key: VArray<UInt8, $14> = [67, 74, 67, 74, 95, 73, 79, 95, 85, 82, 73, 78, 71, 61]
    let name = unsafe { Int64(CPointer<UInt8>(inout path).toUIntNative()) }
    let file = sysSyscall4(SYS_NR_OPENAT, -100, name, 0x80000, 0) // AT_FDCWD, O_CLOEXEC
    if (file.isErr()) { return 0u8 }
    var chunk = VArray<UInt8, $512>(repeat: 0u8)
    let buf = unsafe { CPointer<UInt8>(inout chunk) }
    var pos = 0
    var mode = 0u8
    while (true) {
        let n = sysRead(file.valI32(), buf, 512u64)
        if (n.errno() == SYS_EINTR) { continue }
        if (n.raw <= 0) { break }
        var i = 0
        while (i < n.raw) {
            let b = chunk[i]
            if (b == 0u8) {
                if (pos == 15) {
                    let _ = sysClose(file.valI32())
                    return mode
                }
                pos = 0
            } else if (pos < 14 && key[pos] != b) {
                pos = 16
            } else {
                if (pos == 14) { mode = b }
                pos++
            }
            i++
        }
    }
    let _ = sysClose(file.valI32())
    return 0u8
}

// Probe on the first startup call. Phase 3B can use caps.forced to
// override its automatic selection policy when CJCJ_IO_URING=1.
// Publish the feature word and policy bits in one atomic operation.
@When[os == "Linux" && env != "android" && env != "ohos"]
const PROBING = 1u64
@When[os == "Linux" && env != "android" && env != "ohos"]
const PROBED = 2u64
@When[os == "Linux" && env != "android" && env != "ohos"]
const SUPPORTED = 4u64
@When[os == "Linux" && env != "android" && env != "ohos"]
const DEFERRED = 8u64
@When[os == "Linux" && env != "android" && env != "ohos"]
const BUF_RING = 16u64
@When[os == "Linux" && env != "android" && env != "ohos"]
const FORCED = 32u64
@When[os == "Linux" && env != "android" && env != "ohos"]
const COOP_TASKRUN = 64u64
@When[os == "Linux" && env != "android" && env != "ohos"]
const SINGLE_ISSUER = 128u64
@When[os == "Linux" && env != "android" && env != "ohos"]
const FIXED_BUFS = 256u64
@When[os == "Linux" && env != "android" && env != "ohos"]
var g_ringCaps = 0u64

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringProbe(): UInt64 {
    let mode = ringEnvMode()
    if (mode == 48u8) { return PROBED }
    var bits = if (mode == 49u8) { PROBED | FORCED } else { PROBED }
    var setup = ringSetup(2u32, DEFER_FLAGS)
    if (setup.isOk()) {
        bits = bits | DEFERRED | COOP_TASKRUN | SINGLE_ISSUER
    } else if (setup.errno() == SYS_EINVAL) {
        setup = ringSetup(2u32, COOP_SINGLE_FLAGS)
        if (setup.isOk()) {
            bits = bits | COOP_TASKRUN | SINGLE_ISSUER
        } else if (setup.errno() == SYS_EINVAL) {
            setup = ringSetup(2u32, COOP_FLAGS)
            if (setup.isOk()) {
                bits = bits | COOP_TASKRUN
            } else if (setup.errno() == SYS_EINVAL) {
                setup = ringSetup(2u32, 0u32)
            }
        }
    }
    // Even a forced request cannot override ENOSYS or a seccomp denial.
    if (setup.isErr()) { return bits }
    let ring = setup.valU64()
    let r = unsafe { ringPtr(ring).read() }
    bits = bits | SUPPORTED | (UInt64(r.features) << 32u64)
    let page = vmemCommitAnon(SYS_DEFAULT_PAGE_SIZE)
    if (page != 0u64) {
        if (ringRegister(r.fd, IORING_REGISTER_PBUF_RING, page, 2u32, 0u16).isOk()) {
            bits = bits | BUF_RING
            let _ = ringRegister(r.fd, IORING_UNREGISTER_PBUF_RING, 0u64, 0u32, 0u16)
        }
        var iov = IoUringIovec()
        iov.base = page
        iov.len = SYS_DEFAULT_PAGE_SIZE
        let iovAddr = unsafe { UInt64(CPointer<IoUringIovec>(inout iov).toUIntNative()) }
        if (sysIoUringRegister(r.fd, IORING_REGISTER_BUFFERS, iovAddr, 1u32).isOk()) {
            bits = bits | FIXED_BUFS
            let _ = sysIoUringRegister(r.fd, IORING_UNREGISTER_BUFFERS, 0u64, 0u32)
        }
        let _ = vmemRelease(page, SYS_DEFAULT_PAGE_SIZE)
    }
    ioUringDestroy(ring)
    return bits
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringProbeCapabilities(): IoUringCaps {
    let cache = unsafe { CPointer<UInt64>(inout g_ringCaps) }
    var bits = atomicLoadAcquireU64(cache)
    if (bits == 0u64 && atomicCasBoolU64(cache, 0u64, PROBING)) {
        bits = ringProbe()
        atomicStoreReleaseU64(cache, bits)
    }
    while ((bits & PROBED) == 0u64) {
        cpuPause()
        bits = atomicLoadAcquireU64(cache)
    }
    var caps = IoUringCaps()
    caps.supported = (bits & SUPPORTED) != 0u64
    caps.deferTaskrun = (bits & DEFERRED) != 0u64
    caps.coopTaskrun = (bits & COOP_TASKRUN) != 0u64
    caps.singleIssuer = (bits & SINGLE_ISSUER) != 0u64
    caps.hasBufRing = (bits & BUF_RING) != 0u64
    caps.hasFixedBufs = (bits & FIXED_BUFS) != 0u64
    caps.forced = (bits & FORCED) != 0u64
    caps.features = UInt32(bits >> 32u64)
    caps.setupFlags = if (caps.deferTaskrun) {
        DEFER_FLAGS
    } else if (caps.singleIssuer && caps.coopTaskrun) {
        COOP_SINGLE_FLAGS
    } else if (caps.coopTaskrun) {
        COOP_FLAGS
    } else {
        0u32
    }
    return caps
}

// LP64 Linux SQE offsets. Clear every union on reuse, including the
// reserved words. Inside a batch (`sqBatchDepth > 0`), advance `sqLocalTail`
// locally and defer the atomic release publish to `sqTail` until commit/submit.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringEnqueueEx(ring: UInt64, opcode: UInt8, fd: Int32, addr: UInt64, len: UInt32,
    opFlags: UInt32, userData: UInt64, off: UInt64, priority: UInt16, selectBuffer: Bool,
    bufIndex: UInt16): Bool {
    if (ring == 0u64) { return false }
    let rp = ringPtr(ring)
    var r = unsafe { rp.read() }
    if (selectBuffer && r.buffers == 0u64) { return false }
    let tail = r.sqLocalTail
    if (tail - r.sqCachedHead > r.sqMask) {
        let kHead = ringLoad(r.sqHead)
        r.sqCachedHead = kHead
        if (tail - kHead > r.sqMask) {
            unsafe { rp.write(r) }
            return false
        }
    }
    let slot = r.sqes + UInt64(tail & r.sqMask) * 64u64
    let flags = if (selectBuffer) { IOSQE_BUFFER_SELECT } else { 0u8 }
    rawWriteU32(slot, UInt32(opcode) | (UInt32(flags) << 8u32) | (UInt32(priority) << 16u32))
    rawWriteU32(slot + 4u64, UInt32(fd))
    rawWriteU64(slot + 8u64, off)
    rawWriteU64(slot + 16u64, addr)
    rawWriteU32(slot + 24u64, len)
    rawWriteU32(slot + 28u64, opFlags)
    rawWriteU64(slot + 32u64, userData)
    rawWriteU64(slot + 40u64, if (selectBuffer) { UInt64(r.group) } else { UInt64(bufIndex) })
    rawWriteU64(slot + 48u64, 0u64)
    rawWriteU64(slot + 56u64, 0u64)
    r.sqLocalTail = tail + 1u32
    unsafe { rp.write(r) }
    if (r.sqBatchDepth == 0u32) {
        ringStore(r.sqTail, tail + 1u32)
    }
    return true
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringEnqueue(ring: UInt64, opcode: UInt8, fd: Int32, addr: UInt64, len: UInt32,
    opFlags: UInt32, userData: UInt64, off: UInt64, priority: UInt16, selectBuffer: Bool): Bool {
    return ringEnqueueEx(ring, opcode, fd, addr, len, opFlags, userData, off, priority, selectBuffer, 0u16)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringRetractTail(ring: UInt64, tail: UInt32): Unit {
    if (ring == 0u64) { return }
    let rp = ringPtr(ring)
    var r = unsafe { rp.read() }
    r.sqLocalTail = tail
    unsafe { rp.write(r) }
    ringStore(r.sqTail, tail)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringBatchBegin(ring: UInt64): Unit {
    if (ring == 0u64) { return }
    let rp = ringPtr(ring)
    var r = unsafe { rp.read() }
    r.sqBatchDepth += 1u32
    unsafe { rp.write(r) }
}

// Publishes any staged SQEs to the shared kernel SQ tail with one release store
// and returns the total unsubmitted SQE count.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringFlushSq(ring: UInt64): UInt32 {
    if (ring == 0u64) { return 0u32 }
    let rp = ringPtr(ring)
    var r = unsafe { rp.read() }
    let localTail = r.sqLocalTail
    if (localTail != rawReadU32(r.sqTail)) {
        ringStore(r.sqTail, localTail)
    }
    let kHead = ringLoad(r.sqHead)
    r.sqCachedHead = kHead
    unsafe { rp.write(r) }
    return localTail - kHead
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringBatchCommit(ring: UInt64): UInt32 {
    if (ring == 0u64) { return 0u32 }
    let rp = ringPtr(ring)
    var r = unsafe { rp.read() }
    if (r.sqBatchDepth > 0u32) {
        r.sqBatchDepth -= 1u32
        unsafe { rp.write(r) }
    }
    if (r.sqBatchDepth == 0u32) {
        return ioUringFlushSq(ring)
    }
    return r.sqLocalTail - ringLoad(r.sqHead)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPendingSqes(ring: UInt64): UInt32 {
    if (ring == 0u64) { return 0u32 }
    let r = unsafe { ringPtr(ring).read() }
    return r.sqLocalTail - ringLoad(r.sqHead)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringReadyCqes(ring: UInt64): UInt32 {
    if (ring == 0u64) { return 0u32 }
    let r = unsafe { ringPtr(ring).read() }
    return ringLoad(r.cqTail) - rawReadU32(r.cqHead)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepNop(ring: UInt64, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_NOP, -1i32, 0u64, 0u32, 0u32,
        userData, 0u64, 0u16, false)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepPollAdd(ring: UInt64, fd: Int32, events: UInt32, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_POLL_ADD, fd, 0u64, 0u32, events,
        userData, 0u64, 0u16, false)
}

// Multishot POLL_ADD (`IORING_POLL_ADD_MULTI` in `sqe->len`): monitors readiness
// without pinning any PBUF_RING buffers on idle or high-connection sockets.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepPollAddMultishot(ring: UInt64, fd: Int32, events: UInt32, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_POLL_ADD, fd, 0u64, IORING_POLL_ADD_MULTI, events,
        userData, 0u64, 0u16, false)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepAccept(ring: UInt64, fd: Int32, addr: UInt64, addrLen: UInt64, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_ACCEPT, fd, addr, 0u32, UInt32(NET_SOCK_NONBLOCK | NET_SOCK_CLOEXEC),
        userData, addrLen, 0u16, false)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepAcceptMultishot(ring: UInt64, fd: Int32, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_ACCEPT, fd, 0u64, 0u32, UInt32(NET_SOCK_NONBLOCK | NET_SOCK_CLOEXEC),
        userData, 0u64, IORING_ACCEPT_MULTISHOT, false)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepRecv(ring: UInt64, fd: Int32, buf: UInt64, len: UInt32, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_RECV, fd, buf, len, 0u32,
        userData, 0u64, 0u16, false)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepRecvMultishot(ring: UInt64, fd: Int32, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_RECV, fd, 0u64, 0u32, 0u32,
        userData, 0u64, IORING_RECV_MULTISHOT, true)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepSend(ring: UInt64, fd: Int32, buf: UInt64, len: UInt32, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_SEND, fd, buf, len, UInt32(NET_MSG_NOSIGNAL),
        userData, 0u64, 0u16, false)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepCancel(ring: UInt64, target: UInt64, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_ASYNC_CANCEL, -1i32, target, 0u32, 0u32,
        userData, 0u64, 0u16, false)
}

// ts points to a relative __kernel_timespec. count=0 is a pure timer.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepTimeout(ring: UInt64, ts: UInt64, count: UInt32, userData: UInt64): Bool {
    return ringEnqueue(ring, IORING_OP_TIMEOUT, -1i32, ts, 1u32, 0u32,
        userData, UInt64(count), 0u16, false)
}

// One group per ring. The caller owns count * stride contiguous payload
// bytes. The descriptor mapping includes one ownership byte per buffer.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringRegisterBufRing(ring: UInt64, group: UInt16, count: UInt32,
    data: UInt64, stride: UInt32): Bool {
    if (ring == 0u64 || data == 0u64 || stride == 0u32 || count == 0u32 || count > 32768u32 ||
        (count & (count - 1u32)) != 0u32 || !ioUringProbeCapabilities().hasBufRing) { return false }
    var r = unsafe { ringPtr(ring).read() }
    if (r.buffers != 0u64) { return false }
    let bytes = UInt64(count) * 17u64
    let base = vmemCommitAnon(bytes)
    if (base == 0u64) { return false }
    if (ringRegister(r.fd, IORING_REGISTER_PBUF_RING, base, count, group).isErr()) {
        let _ = vmemRelease(base, bytes)
        return false
    }
    r.buffers = base
    r.data = data
    r.stride = stride
    r.count = count
    r.group = group
    unsafe { ringPtr(ring).write(r) }
    var i = 0u32
    while (i < count) {
        ringProvide(r, UInt16(i))
        i++
    }
    return true
}

// buf_ring.tail overlaps descriptor zero's reserved halfword. Never
// overwrite it while filling a buffer, and publish it last with release.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ringProvide(r: IoUringRing, id: UInt16): Unit {
    let tailPtr = CPointer<UInt16>(RawAddr.make(r.buffers + 14u64).toBytePtr())
    let tail = unsafe { tailPtr.read() }
    let slot = r.buffers + UInt64(UInt32(tail) & (r.count - 1u32)) * 16u64
    rawWriteU64(slot, r.data + UInt64(id) * UInt64(r.stride))
    rawWriteU32(slot + 8u64, r.stride)
    unsafe { CPointer<UInt16>(RawAddr.make(slot + 12u64).toBytePtr()).write(id) }
    atomicFenceRelease()
    unsafe { tailPtr.write(tail + 1u16) }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringRecycleBuf(ring: UInt64, id: UInt16): Bool {
    if (ring == 0u64) { return false }
    let r = unsafe { ringPtr(ring).read() }
    if (UInt32(id) >= r.count) { return false }
    let owned = r.buffers + UInt64(r.count) * 16u64 + UInt64(id)
    if (rawReadU8(owned) == 0u8) { return false }
    rawWriteU8(owned, 0u8)
    ringProvide(r, id)
    return true
}

// =============================================================================
// Registered Fixed Buffer Pool (`IORING_REGISTER_BUFFERS` / `READ_FIXED` / `WRITE_FIXED`)
// =============================================================================
// Strict bounds checking on every SQE and lifecycle safety on unregister/destroy:
// - `ioUringUnregisterFixedBuffers` refuses while `fixedInUse != 0`.
// - Backing memory (`fixedData`) is released only AFTER kernel unregistration
//   (or `close(ring_fd)` during `ioUringDestroy`).

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func fixedStackOff(count: UInt32): UInt64 {
    return (UInt64(count) + 1u64) & !1u64
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func ringCheckFixedBounds(r: IoUringRing, bufIdx: UInt16, addr: UInt64, len: UInt32): Bool {
    if (r.fixedData == 0u64 || UInt32(bufIdx) >= r.fixedCount) { return false }
    let slotBase = r.fixedData + UInt64(bufIdx) * UInt64(r.fixedStride)
    let stride64 = UInt64(r.fixedStride)
    let len64 = UInt64(len)
    if (addr < slotBase || len64 > stride64) { return false }
    return (addr - slotBase) <= (stride64 - len64)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringRegisterFixedBuffers(ring: UInt64, count: UInt32, data: UInt64, stride: UInt32): Bool {
    if (ring == 0u64 || data == 0u64 || stride == 0u32 || count == 0u32 || count > FIXED_BUF_MAX_COUNT) {
        return false
    }
    let totalBytes = UInt64(count) * UInt64(stride)
    if (totalBytes == 0u64 || totalBytes > FIXED_BUF_MAX_BYTES || !ioUringProbeCapabilities().hasFixedBufs) {
        return false
    }
    var r = unsafe { ringPtr(ring).read() }
    if (r.fixedData != 0u64) { return false }
    let iovBytes = UInt64(count) * 16u64
    let iovBase = vmemCommitAnon(iovBytes)
    if (iovBase == 0u64) { return false }
    var i = 0u32
    while (i < count) {
        let off = iovBase + UInt64(i) * 16u64
        rawWriteU64(off, data + UInt64(i) * UInt64(stride))
        rawWriteU64(off + 8u64, UInt64(stride))
        i++
    }
    let reg = sysIoUringRegister(r.fd, IORING_REGISTER_BUFFERS, iovBase, count)
    let _ = vmemRelease(iovBase, iovBytes)
    if (reg.isErr()) { return false }

    let stackBase = fixedStackOff(count)
    let metaBytes = stackBase + UInt64(count) * 2u64
    let meta = vmemCommitAnon(metaBytes)
    if (meta == 0u64) {
        let _ = sysIoUringRegister(r.fd, IORING_UNREGISTER_BUFFERS, 0u64, 0u32)
        return false
    }
    // Initialize LIFO free stack so first acquire returns index 0, 1, 2, ...
    i = 0u32
    while (i < count) {
        let idx = UInt16(count - 1u32 - i)
        unsafe { CPointer<UInt16>(RawAddr.make(meta + stackBase + UInt64(i) * 2u64).toBytePtr()).write(idx) }
        i++
    }
    r.fixedData = data
    r.fixedBytes = totalBytes
    r.fixedMeta = meta
    r.fixedMetaBytes = metaBytes
    r.fixedStride = stride
    r.fixedCount = count
    r.fixedInUse = 0u32
    r.fixedFreeTop = count
    r.fixedOwned = 0u8
    unsafe { ringPtr(ring).write(r) }
    return true
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringAllocFixedBufferPool(ring: UInt64, count: UInt32, stride: UInt32): Bool {
    if (ring == 0u64 || stride == 0u32 || count == 0u32 || count > FIXED_BUF_MAX_COUNT) { return false }
    let totalBytes = UInt64(count) * UInt64(stride)
    if (totalBytes == 0u64 || totalBytes > FIXED_BUF_MAX_BYTES || !ioUringProbeCapabilities().hasFixedBufs) {
        return false
    }
    let existing = unsafe { ringPtr(ring).read().fixedData }
    if (existing != 0u64) { return false }
    let slab = vmemCommitAnon(totalBytes)
    if (slab == 0u64) { return false }
    if (!ioUringRegisterFixedBuffers(ring, count, slab, stride)) {
        let _ = vmemRelease(slab, totalBytes)
        return false
    }
    var r = unsafe { ringPtr(ring).read() }
    r.fixedOwned = 1u8
    unsafe { ringPtr(ring).write(r) }
    return true
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringUnregisterFixedBuffers(ring: UInt64): Bool {
    if (ring == 0u64) { return false }
    var r = unsafe { ringPtr(ring).read() }
    if (r.fixedData == 0u64 || r.fixedInUse != 0u32) { return false }
    if (sysIoUringRegister(r.fd, IORING_UNREGISTER_BUFFERS, 0u64, 0u32).isErr()) { return false }
    let data = r.fixedData
    let bytes = r.fixedBytes
    let meta = r.fixedMeta
    let metaBytes = r.fixedMetaBytes
    let owned = r.fixedOwned
    r.fixedData = 0u64
    r.fixedBytes = 0u64
    r.fixedMeta = 0u64
    r.fixedMetaBytes = 0u64
    r.fixedStride = 0u32
    r.fixedCount = 0u32
    r.fixedInUse = 0u32
    r.fixedFreeTop = 0u32
    r.fixedOwned = 0u8
    unsafe { ringPtr(ring).write(r) }
    if (meta != 0u64) { let _ = vmemRelease(meta, metaBytes) }
    if (owned != 0u8 && data != 0u64) { let _ = vmemRelease(data, bytes) }
    return true
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringHasFixedBuffers(ring: UInt64): Bool {
    if (ring == 0u64) { return false }
    return unsafe { ringPtr(ring).read().fixedData != 0u64 }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringFixedBufAddr(ring: UInt64, bufIdx: UInt16): UInt64 {
    if (ring == 0u64) { return 0u64 }
    let r = unsafe { ringPtr(ring).read() }
    if (r.fixedData == 0u64 || UInt32(bufIdx) >= r.fixedCount) { return 0u64 }
    return r.fixedData + UInt64(bufIdx) * UInt64(r.fixedStride)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringFixedBufStride(ring: UInt64): UInt32 {
    if (ring == 0u64) { return 0u32 }
    return unsafe { ringPtr(ring).read().fixedStride }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringFixedBufCount(ring: UInt64): UInt32 {
    if (ring == 0u64) { return 0u32 }
    return unsafe { ringPtr(ring).read().fixedCount }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringFixedBufInUse(ring: UInt64): UInt32 {
    if (ring == 0u64) { return 0u32 }
    return unsafe { ringPtr(ring).read().fixedInUse }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringFixedBufAcquire(ring: UInt64): Int32 {
    if (ring == 0u64) { return -1i32 }
    let rp = ringPtr(ring)
    var r = unsafe { rp.read() }
    if (r.fixedData == 0u64 || r.fixedFreeTop == 0u32) { return -1i32 }
    let nextTop = r.fixedFreeTop - 1u32
    let stackBase = fixedStackOff(r.fixedCount)
    let idx = unsafe {
        CPointer<UInt16>(RawAddr.make(r.fixedMeta + stackBase + UInt64(nextTop) * 2u64).toBytePtr()).read()
    }
    rawWriteU8(r.fixedMeta + UInt64(idx), 1u8)
    r.fixedFreeTop = nextTop
    r.fixedInUse += 1u32
    unsafe { rp.write(r) }
    return Int32(idx)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringFixedBufRelease(ring: UInt64, bufIdx: UInt16): Bool {
    if (ring == 0u64) { return false }
    let rp = ringPtr(ring)
    var r = unsafe { rp.read() }
    if (r.fixedData == 0u64 || UInt32(bufIdx) >= r.fixedCount) { return false }
    let ownAddr = r.fixedMeta + UInt64(bufIdx)
    if (rawReadU8(ownAddr) == 0u8 || r.fixedInUse == 0u32 || r.fixedFreeTop >= r.fixedCount) {
        return false
    }
    rawWriteU8(ownAddr, 0u8)
    let stackBase = fixedStackOff(r.fixedCount)
    unsafe {
        CPointer<UInt16>(RawAddr.make(r.fixedMeta + stackBase + UInt64(r.fixedFreeTop) * 2u64).toBytePtr()).write(bufIdx)
    }
    r.fixedFreeTop += 1u32
    r.fixedInUse -= 1u32
    unsafe { rp.write(r) }
    return true
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepReadFixedPtr(ring: UInt64, fd: Int32, bufIdx: UInt16, addr: UInt64,
    len: UInt32, userData: UInt64): Bool {
    if (ring == 0u64) { return false }
    let r = unsafe { ringPtr(ring).read() }
    if (!ringCheckFixedBounds(r, bufIdx, addr, len)) { return false }
    return ringEnqueueEx(ring, IORING_OP_READ_FIXED, fd, addr, len, 0u32,
        userData, 0u64, 0u16, false, bufIdx)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepWriteFixedPtr(ring: UInt64, fd: Int32, bufIdx: UInt16, addr: UInt64,
    len: UInt32, userData: UInt64): Bool {
    if (ring == 0u64) { return false }
    let r = unsafe { ringPtr(ring).read() }
    if (!ringCheckFixedBounds(r, bufIdx, addr, len)) { return false }
    return ringEnqueueEx(ring, IORING_OP_WRITE_FIXED, fd, addr, len, 0u32,
        userData, 0u64, 0u16, false, bufIdx)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepReadFixed(ring: UInt64, fd: Int32, bufIdx: UInt16, offsetInBuf: UInt32,
    len: UInt32, userData: UInt64): Bool {
    let base = ioUringFixedBufAddr(ring, bufIdx)
    if (base == 0u64) { return false }
    return ioUringPrepReadFixedPtr(ring, fd, bufIdx, base + UInt64(offsetInBuf), len, userData)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringPrepWriteFixed(ring: UInt64, fd: Int32, bufIdx: UInt16, offsetInBuf: UInt32,
    len: UInt32, userData: UInt64): Bool {
    let base = ioUringFixedBufAddr(ring, bufIdx)
    if (base == 0u64) { return false }
    return ioUringPrepWriteFixedPtr(ring, fd, bufIdx, base + UInt64(offsetInBuf), len, userData)
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringSubmit(ring: UInt64): Int32 {
    if (ring == 0u64) { return -SYS_EBADF }
    let pending = ioUringFlushSq(ring)
    if (pending == 0u32) { return 0i32 }
    let r = unsafe { ringPtr(ring).read() }
    return sysIoUringEnter(r.fd, pending, 0u32, 0u32, 0u64, 0u64).valI32()
}

// Submits all staged/pending SQEs and optionally harvests deferred task work
// in a single `io_uring_enter` syscall. Skips the syscall entirely when SQ is
// empty, non-blocking, and neither `IORING_SQ_TASKRUN` nor `CQ_OVERFLOW` is set.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringSubmitBatch(ring: UInt64, minComplete: UInt32, timeoutNs: UInt64, getEvents: Bool): Int32 {
    if (ring == 0u64) { return -SYS_EBADF }
    let pending = ioUringFlushSq(ring)
    let r = unsafe { ringPtr(ring).read() }
    if (minComplete == 0u32) {
        if (pending == 0u32) {
            if (!getEvents || (ringLoad(r.sqFlags) & (IORING_SQ_CQ_OVERFLOW | IORING_SQ_TASKRUN)) == 0u32) {
                return 0i32
            }
            return sysIoUringEnter(r.fd, 0u32, 0u32, IORING_ENTER_GETEVENTS, 0u64, 0u64).valI32()
        }
        let flags = if (getEvents) { IORING_ENTER_GETEVENTS } else { 0u32 }
        return sysIoUringEnter(r.fd, pending, 0u32, flags, 0u64, 0u64).valI32()
    }
    return ioUringSubmitAndWait(ring, minComplete, timeoutNs)
}

// Returns submitted count or negative errno. GETEVENTS with minComplete=0
// pumps deferred task work without blocking. !0u64 means wait indefinitely.
// On pre-EXT_ARG kernels use a timeout SQE for a bounded wait. Never silently
// turn a finite timeout into an infinite wait.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringSubmitAndWait(ring: UInt64, minComplete: UInt32, timeoutNs: UInt64): Int32 {
    if (ring == 0u64) { return -SYS_EBADF }
    let pending = ioUringFlushSq(ring)
    let r = unsafe { ringPtr(ring).read() }
    if (minComplete > r.cqMask + 1u32) { return -SYS_EINVAL }
    if (minComplete == 0u32) {
        return sysIoUringEnter(r.fd, pending, 0u32, IORING_ENTER_GETEVENTS, 0u64, 0u64).valI32()
    }
    var flags = IORING_ENTER_GETEVENTS
    var arg = 0u64
    var bytes = 0u64
    var ts = KernelTimespec()
    var ext = IoUringGeteventsArg()
    if (timeoutNs != !0u64) {
        if ((r.features & IORING_FEAT_EXT_ARG) == 0u32) { return -95i32 } // EOPNOTSUPP
        flags = flags | IORING_ENTER_EXT_ARG
        ts = KernelTimespec.fromNanos(timeoutNs)
        ext.ts = unsafe { UInt64(CPointer<KernelTimespec>(inout ts).toUIntNative()) }
        arg = unsafe { UInt64(CPointer<IoUringGeteventsArg>(inout ext).toUIntNative()) }
        bytes = UInt64(sizeOf<IoUringGeteventsArg>())
    }
    let token = syncEnterSaferegion()
    let result = sysIoUringEnter(r.fd, pending, minComplete, flags, arg, bytes)
    syncLeaveSaferegion(token)
    return result.valI32()
}

// Pipelined submit-and-drain: publishes any batched SQEs, submits and/or waits
// in at most one `io_uring_enter` syscall (zero syscalls when SQ is empty and
// CQ already satisfies `minComplete` with no pending taskrun/overflow), then
// drains up to `maxOut` CQEs in one pass. Returns drained count or negative errno.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringSubmitAndDrain(ring: UInt64, minComplete: UInt32, timeoutNs: UInt64,
    outUserData: UInt64, outRes: UInt64, outFlags: UInt64, maxOut: UInt32): Int32 {
    if (ring == 0u64) { return -SYS_EBADF }
    if (maxOut == 0u32 || outUserData == 0u64 || outRes == 0u64 || outFlags == 0u64) { return 0i32 }
    let pending = ioUringFlushSq(ring)
    let r = unsafe { ringPtr(ring).read() }
    let ready = ringLoad(r.cqTail) - rawReadU32(r.cqHead)
    let needTaskrun = (ringLoad(r.sqFlags) & (IORING_SQ_CQ_OVERFLOW | IORING_SQ_TASKRUN)) != 0u32
    let needWait = minComplete > ready
    if (pending > 0u32 || needWait || (ready == 0u32 && needTaskrun)) {
        let rc = ioUringSubmitBatch(ring, if (needWait) { minComplete } else { 0u32 }, timeoutNs, true)
        if (rc < 0i32 && ready == 0u32) { return rc }
    }
    return Int32(ioUringDrainCqes(ring, outUserData, outRes, outFlags, maxOut))
}

// Single consumer. Output arrays hold maxOut UInt64, Int32 and UInt32
// elements respectively. Release head only after copying all three fields.
@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringDrainCqes(ring: UInt64, outUserData: UInt64, outRes: UInt64,
    outFlags: UInt64, maxOut: UInt32): UInt32 {
    if (ring == 0u64 || maxOut == 0u32 || outUserData == 0u64 || outRes == 0u64 || outFlags == 0u64) {
        return 0u32
    }
    let r = unsafe { ringPtr(ring).read() }
    let head = rawReadU32(r.cqHead)
    let ready = ringLoad(r.cqTail) - head
    let n = if (ready < maxOut) { ready } else { maxOut }
    var i = 0u32
    while (i < n) {
        let slot = r.cqes + UInt64((head + i) & r.cqMask) * 16u64
        let cqe = unsafe { CPointer<IoUringCqe>(RawAddr.make(slot).toBytePtr()).read() }
        rawWriteU64(outUserData + UInt64(i) * 8u64, cqe.userData)
        rawWriteU32(outRes + UInt64(i) * 4u64, UInt32(cqe.res))
        rawWriteU32(outFlags + UInt64(i) * 4u64, cqe.flags)
        if ((cqe.flags & IORING_CQE_F_BUFFER) != 0u32) {
            let id = cqe.flags >> IORING_CQE_BUFFER_SHIFT
            if (id < r.count) { rawWriteU8(r.buffers + UInt64(r.count) * 16u64 + UInt64(id), 1u8) }
        }
        i++
    }
    if (n != 0u32) { ringStore(r.cqHead, head + n) }
    return n
}

// Phase 3B installs these once before starting workers. No dependency on
// Processor layout. The consumer dispatches after drain, outside saferegion.
public type IoUringLookup = CFunc<(UInt64) -> UInt64>
public type IoUringCompletion = CFunc<(UInt64, Int32, UInt32) -> Unit>
@When[os == "Linux" && env != "android" && env != "ohos"]
var g_ringLookup = IoUringLookup(CPointer<Unit>())
@When[os == "Linux" && env != "android" && env != "ohos"]
var g_ringComplete = IoUringCompletion(CPointer<Unit>())
@When[os == "Linux" && env != "android" && env != "ohos"]
var g_ringBound = false

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringSetHooks(lookup: IoUringLookup, complete: IoUringCompletion): Unit {
    g_ringLookup = lookup
    g_ringComplete = complete
    g_ringBound = true
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringRingForProcessor(processor: UInt64): UInt64 {
    if (!g_ringBound) { return 0u64 }
    return unsafe { g_ringLookup(processor) }
}

@When[os == "Linux" && env != "android" && env != "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func ioUringCompleteOp(userData: UInt64, res: Int32, flags: UInt32): Unit {
    if (g_ringBound) { unsafe { g_ringComplete(userData, res, flags) } }
}
