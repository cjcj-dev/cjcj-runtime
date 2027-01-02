package rt_net

import rt_mem.{atomicLoadAcquireU64, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64}
import rt_sys.{
    sysSchedYield, vmemCommitAnon, vmemGuardPages, vmemRelease,
    SYS_EAGAIN, SYS_EINTR,
    IORING_SETUP_SINGLE_ISSUER, IORING_SETUP_DEFER_TASKRUN
}

@FastNative
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, fn: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@FastNative
foreign func pthread_join(id: UInt64, result: CPointer<UInt64>): Int32
@FastNative
foreign func socketpair(domain: Int32, kind: Int32, protocol: Int32, pair: CPointer<Int32>): Int32

@C
func closeSocket(handle: UInt64): UInt64 {
    return UInt64(netSockClose(Int64(handle)))
}

// Short addresses must not expose bytes from a previous, longer payload.
@C
func rawAddressBoundsAndReuse(): Int32 {
    var buf = VArray<UInt64, $496>(repeat: 42u64)
    let src = unsafe { UInt64(CPointer<UInt64>(inout buf).toUIntNative()) }
    if (netRawAddressCreate(src, 3969u32) != 0u64 || netRawAddressCreate(src, 0u32) != 0u64) { return 1 }
    let full = netRawAddressCreate(src, 3968u32)
    if (full == 0u64 || netRawAddressLenGet(full) != 3968u32 || rawReadU64(full) != full + 32u64 ||
        rawReadU64(full + 3992u64) != 42u64) { return 2 }
    let _ = netRawAddressDestroy(full)
    let short = netRawAddressCreate(src, 8u32)
    if (short == 0u64 || rawReadU64(short + 32u64) != 42u64 || rawReadU64(short + 40u64) != 0u64) { return 3 }
    let _ = netRawAddressDestroy(short)
    return 0
}

// Hold the same reference as a pending SEND. Once the first close is
// draining, neither a second closer nor a fresh send may reach the OS.
@C
func closeRace(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    let fd = fds[0]
    let sock = netSockHandleMake(UInt32(fd), NET_TYPE_TCP, SOCK_HANDLE_CONNECTION)
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    let entry = getSchdfdEntry(fd, false)
    if (schdfdPin(entry) != 0i32) { return 3 }
    var thread = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout thread), 0u64, closeSocket, UInt64(sock)) } != 0i32) { return 4 }
    while ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) == 0u64) {
        sysSchedYield()
    }
    if (netSockClose(sock) != -1i32) { return 5 }
    var byte = 1u8
    let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
    if (netSockSendNonBlock(sock, buf, 1u32, 0i32) != -1i32) { return 6 }
    if (netSockRecvNonBlock(sock, buf, 1u32, 0i32) != -1i32) { return 13 }
    if (netTcpRecvNonBlock(sock, buf, 1u32) != -1i32) { return 14 }
    if (netSockRecvfromNonBlock(sock, buf, 1u32, 0i32, 0u64) != -1i32) { return 15 }
    if (netSockWritevNonBlock(fd, buf, 1u32, 0u64, 0u32) != -1i32) { return 16 }
    if (netPalSendto(fd, buf, 1u64, 0i32, 0u64, 0u32).isErr()) { return 7 }
    schdfdDropRef(entry)
    var result = 1u64
    if (unsafe { pthread_join(thread, CPointer<UInt64>(inout result)) } != 0i32 || result != 0u64) { return 8 }
    // Reuse the number outside Schdfd. A stale handle must leave it alone.
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 9 }
    if (fds[0] != fd || netSockClose(sock) != -1i32) { return 10 }
    if (netSockSendNonBlock(sock, buf, 1u32, 0i32) != -1i32) { return 11 }
    if (netSockRecvNonBlock(sock, buf, 1u32, 0i32) != -1i32) { return 17 }
    if (netTcpRecvNonBlock(sock, buf, 1u32) != -1i32) { return 18 }
    if (netSockRecvfromNonBlock(sock, buf, 1u32, 0i32, 0u64) != -1i32) { return 19 }
    if (netSockWritevNonBlock(fd, buf, 1u32, 0u64, 0u32) != -1i32) { return 20 }
    if (netSchdfdRegister(fd) != 0i32 || netSockSendNonBlock(sock, buf, 1u32, 0i32) != 1i32) { return 12 }
    return netSockClose(sock)
}

@FastNative
foreign func shutdown(fd: Int32, how: Int32): Int32

@C
func recvWindow(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    let fd = fds[0]
    let sock = netSockHandleMake(UInt32(fd), NET_TYPE_TCP, SOCK_HANDLE_CONNECTION)
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    var byte = 42u8
    let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
    if (netSockRecvNonBlock(sock, buf, 1u32, 0i32) != -1i32 || netSockErrnoGet() != ERRNO_SOCK_EAGAIN) { return 3 }
    let until = fdDeadline(50000000u64)
    if (netSockRecvTimeout(sock, buf, 1u32, 0i32, 50000000u64) != -1i32 ||
        netSockErrnoGet() != ERRNO_SOCK_TIMEOUT || fdRemaining(until) != 0u64) { return 4 }
    if (netPalSendto(fds[1], buf, 1u64, 0i32, 0u64, 0u32).isErr() ||
        unsafe { shutdown(fds[1], 1i32) } != 0i32) { return 5 }
    byte = 0u8
    if (netSockRecvTimeout(sock, buf, 1u32, 0i32, 0u64) != 1i32 || byte != 42u8) { return 6 }
    if (netSockRecv(sock, buf, 1u32, 0i32) != 0i32) { return 7 }
    return netSockClose(sock)
}

@C
func streamTransferDeadline(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    if (netSchdfdRegister(fds[0]) != 0i32 || netSchdfdRegister(fds[1]) != 0i32) { return 2 }
    let reader = netSockHandleMake(UInt32(fds[0]), NET_TYPE_DOMAIN, SOCK_HANDLE_CONNECTION)
    let writer = netSockHandleMake(UInt32(fds[1]), NET_TYPE_DOMAIN, SOCK_HANDLE_CONNECTION)
    var byte = 42u8
    let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
    if (netSockRecvTimeout(reader, buf, 1u32, NET_MSG_DONTWAIT, 0u64) != -1i32 ||
        netSockErrnoGet() != ERRNO_SOCK_TIMEOUT) { return 3 }
    if (netSockSendTimeout(writer, buf, 1u32, 0i32, 0u64) != 1i32) { return 4 }
    byte = 0u8
    if (netSockRecvTimeout(reader, buf, 1u32, NET_MSG_DONTWAIT, 0u64) != 1i32 || byte != 42u8) { return 5 }
    if (netSockClose(writer) != 0i32) { return 6 }
    return netSockClose(reader)
}

@C
func datagramTransferDeadline(): Int32 {
    let socket = netPalCreateSocket(NET_AF_UNIX, NET_SOCK_DGRAM, 0i32)
    if (socket.isErr()) { return 1 }
    let fd = socket.valI32()
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    let sock = netSockHandleMake(UInt32(fd), NET_TYPE_DOMAIN, SOCK_HANDLE_CONNECTION)
    // Binding only the family asks Linux for a unique abstract socket address.
    var addr = VArray<UInt64, $16>(repeat: 0u64)
    addr[0] = UInt64(NET_AF_UNIX)
    let sa = UInt64(unsafe { CPointer<UInt64>(inout addr).toUIntNative() })
    var address: VArray<UInt64, $2> = [sa, 128u64]
    let ptr = UInt64(unsafe { CPointer<UInt64>(inout address).toUIntNative() })
    if (netPalBind(fd, sa, 2u32).isErr() || netPalGetSockName(fd, sa, ptr + 8u64).isErr()) { return 3 }
    let size = address[1]
    let bound = addr[0]
    var byte = 42u8
    let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
    if (netSockRecvfromTimeout(sock, buf, 1u32, 0i32, 0u64, 1000000u64) != -1i32 ||
        netSockErrnoGet() != ERRNO_SOCK_TIMEOUT) { return 4 }
    if (netSockSendtoTimeout(sock, buf, 0u32, 0i32, ptr, 0u64) != 0i32) { return 5 }
    if (netSockRecvfromTimeout(sock, buf, 1u32, 0i32, 0u64, 0u64) != 0i32) { return 6 }
    if (netSockSendtoTimeout(sock, buf, 1u32, 0i32, ptr, 0u64) != 1i32) { return 7 }
    byte = 0u8
    addr[0] = 0u64
    address[1] = 128u64
    if (netSockRecvfromTimeout(sock, buf, 1u32, 0i32, ptr, 0u64) != 1i32 || byte != 42u8 ||
        address[1] != size || addr[0] != bound) { return 8 }
    return netSockClose(sock)
}

@C
func zeroTimeoutReady(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    let fd = fds[0]
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    if (netSchdfdWaitTimeout(fd, SCHDFD_EV_READ, 0u64) != ERRNO_SCHDFD_TIMEOUT) { return 3 }
    var byte = 42u8
    let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
    if (netPalSendto(fds[1], buf, 1u64, 0i32, 0u64, 0u32).isErr()) { return 4 }
    if (netSchdfdWaitTimeout(fd, SCHDFD_EV_READ, 0u64) != 0i32) { return 5 }
    if (schdfdWaitUntil(getSchdfdEntry(fd, false), fd, SCHDFD_EV_READ, 10u64, 1u64) != 0i32) { return 6 }
    if (fdDeadline(!0u64 - 1u64) != !0u64 - 1u64 || fdDeadline(!0u64) != !0u64) { return 7 }
    return netSockClose(netSockHandleMake(UInt32(fd), NET_TYPE_TCP, SOCK_HANDLE_CONNECTION))
}

// Double netSocketBufferClose while an active
// I/O operation holds a reference must NOT double-decrement count / unmap the slab.
@C
func sockBufDoubleClose(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    let fd = fds[0]
    let sock = netSockHandleMake(UInt32(fd), NET_TYPE_TCP, SOCK_HANDLE_CONNECTION)
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    let sb = netSocketBufferInit(sock, 4096i32, 4096i32)
    if (sb == 0u64) { return 3 }
    // Simulate an active reader/writer holding a slab reference (count: 1 -> 2).
    if (sbIncRef(sb)) { return 4 }
    // First close owns the handle transition and drops the owner ref (count: 2 -> 1).
    if (netSocketBufferClose(sb, -1) != 0i32) { return 5 }
    // Second concurrent close must see SB_INVALID_HANDLE, return -1, and keep count == 1.
    if (netSocketBufferClose(sb, -1) != -1i32) { return 6 }
    if (rawReadU32(sb + SB_OFF_COUNT) != 1u32) { return 7 }
    // Active reader/writer finishing drops the final reference and releases the slab.
    if (!sbDecRef(sb)) { return 8 }
    let _ = netPalClose(fds[1])
    return 0i32
}

// Soundness checks for io_uring 64-bit (tag, gen, slot) user_data packing,
// O(1) stale-CQE rejection, strict `cancel != complete` close-drain accounting,
// and >128-socket multishot POLL_ADD with zero PBUF_RING pinning / zero ENOBUFS.
@C
func iouringUserDataAndDrain(): Int32 {
    // 1. Pack / unpack roundtrip across all 8 tags, 26-bit gen, and 32-bit slot.
    var t = 0u64
    while (t < 8u64) {
        let g = if (t == 0u64) { 1u64 } else if (t == 7u64) { URING_UD_GEN_MASK } else { (t * 0x0012_3456u64) & URING_UD_GEN_MASK }
        let s = if (t == 7u64) { URING_UD_SLOT_MASK } else { t * 100_003u64 }
        let ud = ioUringPackUserData(t, g, s)
        if ((ud >> 61u64) != 0u64) { return 1i32 }
        if (ioUringUnpackTag(ud) != t || ioUringUnpackGen(ud) != g || ioUringUnpackSlot(ud) != s) {
            return 2i32
        }
        t += 1u64
    }
    // 26-bit generation wraps past 0 (`0 -> 1`, `URING_UD_GEN_MASK -> 1`).
    if (ioUringNextGen(0u64) != 1u64 || ioUringNextGen(1u64) != 2u64 ||
        ioUringNextGen(URING_UD_GEN_MASK) != 1u64) { return 3i32 }

    // 2. Zero-alloc O(1) stale-CQE filtering.
    let liveUd = ioUringPackUserData(URING_TAG_POLL, 42u64, 17u64)
    if (ioUringCqeIsStale(true, 42u64, 17u64, liveUd)) { return 4i32 }
    if (!ioUringCqeIsStale(false, 42u64, 17u64, liveUd)) { return 5i32 }
    if (!ioUringCqeIsStale(true, 43u64, 17u64, liveUd)) { return 6i32 }
    if (!ioUringCqeIsStale(true, 42u64, 18u64, liveUd)) { return 7i32 }

    // 3. Strict `cancel != complete` teardown: Order A (cancel CQE before terminal op CQE).
    var dA = ioUringDrainInit(99u64, 1u64)
    let pA = unsafe { CPointer<IoUringSlotDrain>(inout dA) }
    let opUdA = ioUringDrainArm(pA, URING_TAG_POLL)
    if (opUdA == 0u64 || dA.inFlight != 1u32 || !dA.opArmed) { return 8i32 }
    let (tgtA, canUdA) = ioUringDrainBeginClose(pA)
    if (tgtA != opUdA || ioUringUnpackTag(canUdA) != URING_TAG_CANCEL ||
        dA.inFlight != 2u32 || !dA.opArmed || !dA.cancelPending) { return 9i32 }
    // Cannot recycle while inFlight == 2.
    if (ioUringDrainCanRecycle(dA) || ioUringDrainRecycle(pA)) { return 10i32 }
    // Cancel CQE arrives first -> inFlight 2 -> 1, opArmed STILL true, cannot recycle!
    if (!ioUringDrainOnCancelCqe(pA, canUdA) || dA.inFlight != 1u32 || !dA.opArmed ||
        dA.cancelPending || ioUringDrainCanRecycle(dA)) { return 11i32 }
    // Non-terminal multishot (`more=true`) op CQE leaves inFlight == 1, still cannot recycle!
    if (!ioUringDrainOnOpCqe(pA, opUdA, true) || dA.inFlight != 1u32 || ioUringDrainCanRecycle(dA)) {
        return 12i32
    }
    // Terminal (`more=false`) op CQE drops inFlight 1 -> 0 -> now recyclable!
    if (!ioUringDrainOnOpCqe(pA, opUdA, false) || dA.inFlight != 0u32 || !ioUringDrainCanRecycle(dA)) {
        return 13i32
    }
    if (!ioUringDrainRecycle(pA) || dA.gen != 2u64 || dA.live) { return 14i32 }
    // Belated CQE with old generation must be rejected as stale!
    if (ioUringDrainOnOpCqe(pA, opUdA, false) || ioUringDrainOnCancelCqe(pA, canUdA)) { return 15i32 }

    // 4. Strict `cancel != complete` teardown: Order B (terminal op CQE before cancel CQE).
    var dB = ioUringDrainInit(100u64, URING_UD_GEN_MASK)
    let pB = unsafe { CPointer<IoUringSlotDrain>(inout dB) }
    let opUdB = ioUringDrainArm(pB, URING_TAG_ACCEPT)
    let (_, canUdB) = ioUringDrainBeginClose(pB)
    if (dB.inFlight != 2u32) { return 16i32 }
    // Op CQE arrives first -> inFlight 2 -> 1, still waiting on cancel CQE!
    if (!ioUringDrainOnOpCqe(pB, opUdB, false) || dB.inFlight != 1u32 || ioUringDrainCanRecycle(dB)) {
        return 17i32
    }
    // Cancel CQE arrives second -> inFlight 1 -> 0 -> recycle wraps gen to 1!
    if (!ioUringDrainOnCancelCqe(pB, canUdB) || dB.inFlight != 0u32 || !ioUringDrainCanRecycle(dB)) {
        return 18i32
    }
    if (!ioUringDrainRecycle(pB) || dB.gen != 1u64) { return 19i32 }

    // 5. Live Linux multishot POLL_ADD over 160 (>128) sockets with ZERO PBUF_RING buffers:
    // verifies zero ENOBUFS, exact (tag, gen, fd) matching, and full cancel+drain teardown.
    if (ioUringIsSupported()) {
        let ring = ioUringCreate(512u32, false)
        if (ring == 0u64) { return 20i32 }
        var rxFds = VArray<Int32, $160>(repeat: -1i32)
        var txFds = VArray<Int32, $160>(repeat: -1i32)
        var uds = VArray<UInt64, $160>(repeat: 0u64)
        var i = 0
        while (i < 160) {
            var pair = VArray<Int32, $2>(repeat: -1i32)
            if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout pair)) } != 0i32) {
                ioUringDestroy(ring)
                return 21i32
            }
            rxFds[i] = pair[0]
            txFds[i] = pair[1]
            let ud = ioUringPackUserData(URING_TAG_POLL, UInt64(i + 1), UInt64(pair[0]))
            uds[i] = ud
            if (!ioUringPrepPollAddMultishot(ring, pair[0], 0x2001u32, ud)) { // EPOLLIN | EPOLLRDHUP
                ioUringDestroy(ring)
                return 22i32
            }
            i += 1
        }
        if (ioUringSubmit(ring) != 160i32) {
            ioUringDestroy(ring)
            return 23i32
        }
        // Wake all 160 sockets: every CQE must match packed (URING_TAG_POLL, i+1, rxFd) with res > 0 (zero ENOBUFS!).
        var payload = 0x5Au8
        let pAddr = UInt64(unsafe { CPointer<UInt8>(inout payload).toUIntNative() })
        i = 0
        while (i < 160) {
            if (netPalSendto(txFds[i], pAddr, 1u64, 0i32, 0u64, 0u32).raw != 1) {
                ioUringDestroy(ring)
                return 24i32
            }
            i += 1
        }
        var outUd = VArray<UInt64, $64>(repeat: 0u64)
        var outRes = VArray<Int32, $64>(repeat: 0i32)
        var outFlags = VArray<UInt32, $64>(repeat: 0u32)
        let udPtr = UInt64(unsafe { CPointer<UInt64>(inout outUd).toUIntNative() })
        let resPtr = UInt64(unsafe { CPointer<Int32>(inout outRes).toUIntNative() })
        let flgPtr = UInt64(unsafe { CPointer<UInt32>(inout outFlags).toUIntNative() })
        var seen = 0i32
        var stillArmed = VArray<Bool, $160>(repeat: true)
        while (seen < 160i32) {
            let _ = ioUringSubmitAndWait(ring, 1u32, 1_000_000_000u64)
            let n = ioUringDrainCqes(ring, udPtr, resPtr, flgPtr, 64u32)
            if (n == 0u32) { ioUringDestroy(ring); return 25i32 }
            var k = 0
            while (k < Int64(n)) {
                let u = outUd[k]
                let r = outRes[k]
                let f = outFlags[k]
                if (r == -105i32 || r <= 0i32) { ioUringDestroy(ring); return 26i32 } // ENOBUFS or error
                if (ioUringUnpackTag(u) != URING_TAG_POLL) { ioUringDestroy(ring); return 27i32 }
                let idx = Int64(ioUringUnpackGen(u) - 1u64)
                if (idx < 0 || idx >= 160 || Int32(ioUringUnpackSlot(u)) != rxFds[idx]) {
                    ioUringDestroy(ring)
                    return 28i32
                }
                if ((f & 2u32) == 0u32) { stillArmed[idx] = false } // !IORING_CQE_F_MORE
                seen += 1i32
                k += 1
            }
        }
        // Cancel all remaining armed multishot polls and drain until in_flight == 0 before closing FDs!
        var expectedDrain = 0i32
        i = 0
        while (i < 160) {
            if (stillArmed[i]) {
                let cancelUd = ioUringPackUserData(URING_TAG_CANCEL, UInt64(i + 1), UInt64(rxFds[i]))
                if (!ioUringPrepCancel(ring, uds[i], cancelUd)) { ioUringDestroy(ring); return 29i32 }
                expectedDrain += 2i32 // cancel CQE + terminal op CQE
            }
            i += 1
        }
        if (expectedDrain > 0i32) {
            let _ = ioUringSubmit(ring)
            var drained = 0i32
            while (drained < expectedDrain) {
                let _ = ioUringSubmitAndWait(ring, 1u32, 1_000_000_000u64)
                let n = ioUringDrainCqes(ring, udPtr, resPtr, flgPtr, 64u32)
                if (n == 0u32) { ioUringDestroy(ring); return 30i32 }
                var k = 0
                while (k < Int64(n)) {
                    let tag = ioUringUnpackTag(outUd[k])
                    if (tag == URING_TAG_CANCEL) {
                        drained += 1i32
                    } else if (tag == URING_TAG_POLL && (outFlags[k] & 2u32) == 0u32) {
                        drained += 1i32
                    }
                    k += 1
                }
            }
        }
        ioUringDestroy(ring)
        i = 0
        while (i < 160) {
            let _ = netPalClose(rxFds[i])
            let _ = netPalClose(txFds[i])
            i += 1
        }
    }
    return 0i32
}

// Soundness checks for batched io_uring SQE submission & pipelined CQE drain:
// 1. `ioUringBatchBegin` stages N SQEs without publishing kernel `sqTail` until `ioUringBatchCommit`.
// 2. `ioUringSubmitBatch` skips enter when empty and submits all staged SQEs in one call.
// 3. `ioUringSubmitAndDrain` pipelines submit+drain and harvests ready CQEs without redundant enters.
// 4. Batched `ASYNC_CANCEL` preserves `cancel != complete` close safety and zero PBUF_RING pinning.
@C
func iouringBatchedSubmitAndDrain(): Int32 {
    if (!ioUringIsSupported()) { return 0i32 }
    let ring = ioUringCreate(128u32, true)
    if (ring == 0u64) { return 1i32 }

    // 1. Deferred SQ tail publication across a batch of 32 NOPs.
    ioUringBatchBegin(ring)
    var i = 0u64
    while (i < 32u64) {
        if (!ioUringPrepNop(ring, 0x1000u64 + i)) { ioUringDestroy(ring); return 2i32 }
        i += 1u64
    }
    let r = unsafe { ringPtr(ring).read() }
    // Kernel sqTail must NOT have advanced yet while inside batch!
    if (rawReadU32(r.sqTail) != 0u32 || ioUringPendingSqes(ring) != 32u32) {
        ioUringDestroy(ring)
        return 3i32
    }
    // Commit publishes all 32 SQEs with one release store.
    if (ioUringBatchCommit(ring) != 32u32 || rawReadU32(r.sqTail) != 32u32) {
        ioUringDestroy(ring)
        return 4i32
    }

    // 2. Pipelined submit + partial drain (16 of 32), then zero-enter drain of remaining 16.
    var outUd = VArray<UInt64, $32>(repeat: 0u64)
    var outRes = VArray<Int32, $32>(repeat: 0i32)
    var outFlags = VArray<UInt32, $32>(repeat: 0u32)
    let udPtr = UInt64(unsafe { CPointer<UInt64>(inout outUd).toUIntNative() })
    let resPtr = UInt64(unsafe { CPointer<Int32>(inout outRes).toUIntNative() })
    let flgPtr = UInt64(unsafe { CPointer<UInt32>(inout outFlags).toUIntNative() })
    let firstWave = ioUringSubmitAndDrain(ring, 32u32, 1_000_000_000u64, udPtr, resPtr, flgPtr, 16u32)
    if (firstWave != 16i32 || ioUringPendingSqes(ring) != 0u32 || ioUringReadyCqes(ring) != 16u32) {
        ioUringDestroy(ring)
        return 5i32
    }
    let secondWave = ioUringSubmitAndDrain(ring, 16u32, 1_000_000_000u64, udPtr, resPtr, flgPtr, 16u32)
    if (secondWave != 16i32 || ioUringReadyCqes(ring) != 0u32) {
        ioUringDestroy(ring)
        return 6i32
    }
    // Empty submitBatch must return 0 cleanly without blocking.
    if (ioUringSubmitBatch(ring, 0u32, 0u64, true) != 0i32) {
        ioUringDestroy(ring)
        return 7i32
    }

    // 3. Batched multishot POLL_ADD + batched ASYNC_CANCEL with strict `cancel != complete` drain.
    var rxFds = VArray<Int32, $16>(repeat: -1i32)
    var txFds = VArray<Int32, $16>(repeat: -1i32)
    var uds = VArray<UInt64, $16>(repeat: 0u64)
    ioUringBatchBegin(ring)
    var j = 0
    while (j < 16) {
        var pair = VArray<Int32, $2>(repeat: -1i32)
        if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout pair)) } != 0i32) {
            ioUringDestroy(ring)
            return 8i32
        }
        rxFds[j] = pair[0]
        txFds[j] = pair[1]
        let ud = ioUringPackUserData(URING_TAG_POLL, UInt64(j + 1), UInt64(pair[0]))
        uds[j] = ud
        if (!ioUringPrepPollAddMultishot(ring, pair[0], 0x2001u32, ud)) {
            ioUringDestroy(ring)
            return 9i32
        }
        j += 1
    }
    if (ioUringBatchCommit(ring) != 16u32 || ioUringSubmitBatch(ring, 0u32, 0u64, false) != 16i32) {
        ioUringDestroy(ring)
        return 10i32
    }
    // Batch-cancel all 16 armed multishot polls in ONE batch + ONE submit, then drain all 32 CQEs.
    ioUringBatchBegin(ring)
    j = 0
    while (j < 16) {
        let cancelUd = ioUringPackUserData(URING_TAG_CANCEL, UInt64(j + 1), UInt64(rxFds[j]))
        if (!ioUringPrepCancel(ring, uds[j], cancelUd)) {
            ioUringDestroy(ring)
            return 11i32
        }
        j += 1
    }
    if (ioUringBatchCommit(ring) != 16u32) {
        ioUringDestroy(ring)
        return 12i32
    }
    var drained = 0i32
    while (drained < 32i32) {
        let n = ioUringSubmitAndDrain(ring, 1u32, 1_000_000_000u64, udPtr, resPtr, flgPtr, 32u32)
        if (n <= 0i32) { ioUringDestroy(ring); return 13i32 }
        var k = 0
        while (k < Int64(n)) {
            let tag = ioUringUnpackTag(outUd[k])
            if (tag == URING_TAG_CANCEL || (tag == URING_TAG_POLL && (outFlags[k] & 2u32) == 0u32)) {
                drained += 1i32
            }
            k += 1
        }
    }
    ioUringDestroy(ring)
    j = 0
    while (j < 16) {
        let _ = netPalClose(rxFds[j])
        let _ = netPalClose(txFds[j])
        j += 1
    }
    return 0i32
}

// =============================================================================
// Per-P Sharded io_uring + Registered Fixed Buffers + SO_REUSEPORT Soundness Test
// =============================================================================

@C
struct PerPShardWorkerArg {
    var group: UInt64 = 0u64
    var shardIdx: UInt32 = 0u32
    var saPtr: UInt64 = 0u64
    var doneFlag: UInt64 = 0u64
}

@C
func perPShardEchoWorker(argAddr: UInt64): UInt64 {
    let arg = unsafe { CPointer<PerPShardWorkerArg>(CPointer<UInt8>() + Int64(argAddr)).read() }
    let rc = ioUringShardInitOnThread(arg.group, arg.shardIdx, arg.saPtr, 16u32, 128i32)
    if (rc != 0i32) { return 100u64 + UInt64(-rc) }
    let shd = ioUringShardPtr(arg.group, arg.shardIdx)
    let ring = ioUringShardRing(shd)
    let useFixed = ioUringShardHasFixedBufs(shd)
    var conns = VArray<Int32, $64>(repeat: -1i32)
    var connBufIdx = VArray<Int32, $64>(repeat: -1i32)
    var connGen = VArray<UInt64, $64>(repeat: 1u64)
    var connInFlight = VArray<UInt32, $64>(repeat: 0u32)
    var fallbackSlab = 0u64
    if (!useFixed) {
        fallbackSlab = vmemCommitAnon(64u64 * 256u64)
        if (fallbackSlab == 0u64) {
            let _ = ioUringShardTeardownOnThread(arg.group, arg.shardIdx)
            return 101u64
        }
    }
    var outUd = VArray<UInt64, $32>(repeat: 0u64)
    var outRes = VArray<Int32, $32>(repeat: 0i32)
    var outFlags = VArray<UInt32, $32>(repeat: 0u32)
    let udPtr = UInt64(unsafe { CPointer<UInt64>(inout outUd).toUIntNative() })
    let resPtr = UInt64(unsafe { CPointer<Int32>(inout outRes).toUIntNative() })
    let flgPtr = UInt64(unsafe { CPointer<UInt32>(inout outFlags).toUIntNative() })

    var totalConnInFlight = 0u32
    while (!ioUringShardShouldStop(shd) || totalConnInFlight != 0u32) {
        let _ = ioUringShardServiceAccept(shd)
        let n = ioUringSubmitAndDrain(ring, 1u32, 5_000_000u64, udPtr, resPtr, flgPtr, 32u32)
        if (n <= 0i32) { continue }
        ioUringBatchBegin(ring)
        var k = 0
        while (k < Int64(n)) {
            let ud = outUd[k]
            let res = outRes[k]
            let flg = outFlags[k]
            let tag = ioUringUnpackTag(ud)
            if (tag == URING_TAG_ACCEPT || tag == URING_TAG_CANCEL) {
                let cfd = ioUringShardOnAcceptCqe(shd, ud, res, flg)
                if (cfd >= 0i32) {
                    var slot = -1
                    var s = 0
                    while (s < 64) {
                        if (conns[s] < 0i32) { slot = s; break }
                        s += 1
                    }
                    if (slot < 0) {
                        let _ = netPalClose(cfd)
                        ioUringShardNoteConnClosed(shd)
                    } else {
                        let bidx = if (useFixed) { ioUringFixedBufAcquire(ring) } else { Int32(slot) }
                        if (bidx < 0i32) {
                            let _ = netPalClose(cfd)
                            ioUringShardNoteConnClosed(shd)
                        } else {
                            conns[slot] = cfd
                            connBufIdx[slot] = bidx
                            connGen[slot] = ioUringNextGen(connGen[slot])
                            let rud = ioUringPackUserData(URING_TAG_RECV, connGen[slot], UInt64(slot))
                            let ok = if (useFixed) {
                                ioUringPrepReadFixed(ring, cfd, UInt16(bidx), 0u32, 64u32, rud)
                            } else {
                                ioUringPrepRecv(ring, cfd, fallbackSlab + UInt64(slot) * 256u64, 64u32, rud)
                            }
                            if (ok) {
                                connInFlight[slot] = 1u32
                                totalConnInFlight += 1u32
                            } else {
                                if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                                let _ = netPalClose(cfd)
                                conns[slot] = -1i32
                                connBufIdx[slot] = -1i32
                                ioUringShardNoteConnClosed(shd)
                            }
                        }
                    }
                }
            } else if (tag == URING_TAG_RECV) {
                let slot = Int64(ioUringUnpackSlot(ud))
                if (slot >= 0 && slot < 64 && conns[slot] >= 0i32 &&
                    !ioUringCqeIsStale(true, connGen[slot], UInt64(slot), ud)) {
                    if (connInFlight[slot] > 0u32) {
                        connInFlight[slot] -= 1u32
                        totalConnInFlight -= 1u32
                    }
                    if (res > 0i32) {
                        let bidx = connBufIdx[slot]
                        let wud = ioUringPackUserData(URING_TAG_FLUSH_SEND, connGen[slot], UInt64(slot))
                        let ok = if (useFixed) {
                            ioUringPrepWriteFixed(ring, conns[slot], UInt16(bidx), 0u32, UInt32(res), wud)
                        } else {
                            ioUringPrepSend(ring, conns[slot], fallbackSlab + UInt64(slot) * 256u64, UInt32(res), wud)
                        }
                        if (ok) {
                            connInFlight[slot] += 1u32
                            totalConnInFlight += 1u32
                        } else {
                            if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                            let _ = netPalClose(conns[slot])
                            conns[slot] = -1i32
                            connBufIdx[slot] = -1i32
                            ioUringShardNoteConnClosed(shd)
                        }
                    } else {
                        if (useFixed && connBufIdx[slot] >= 0i32) {
                            let _ = ioUringFixedBufRelease(ring, UInt16(connBufIdx[slot]))
                        }
                        let _ = netPalClose(conns[slot])
                        conns[slot] = -1i32
                        connBufIdx[slot] = -1i32
                        ioUringShardNoteConnClosed(shd)
                    }
                }
            } else if (tag == URING_TAG_FLUSH_SEND) {
                let slot = Int64(ioUringUnpackSlot(ud))
                if (slot >= 0 && slot < 64 && conns[slot] >= 0i32 &&
                    !ioUringCqeIsStale(true, connGen[slot], UInt64(slot), ud)) {
                    if (connInFlight[slot] > 0u32) {
                        connInFlight[slot] -= 1u32
                        totalConnInFlight -= 1u32
                    }
                    if (res > 0i32 && !ioUringShardShouldStop(shd)) {
                        ioUringShardNoteReqs(shd, 1u64)
                        let bidx = connBufIdx[slot]
                        let rud = ioUringPackUserData(URING_TAG_RECV, connGen[slot], UInt64(slot))
                        let ok = if (useFixed) {
                            ioUringPrepReadFixed(ring, conns[slot], UInt16(bidx), 0u32, 64u32, rud)
                        } else {
                            ioUringPrepRecv(ring, conns[slot], fallbackSlab + UInt64(slot) * 256u64, 64u32, rud)
                        }
                        if (ok) {
                            connInFlight[slot] += 1u32
                            totalConnInFlight += 1u32
                        } else {
                            if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                            let _ = netPalClose(conns[slot])
                            conns[slot] = -1i32
                            connBufIdx[slot] = -1i32
                            ioUringShardNoteConnClosed(shd)
                        }
                    } else {
                        if (res > 0i32) { ioUringShardNoteReqs(shd, 1u64) }
                        if (useFixed && connBufIdx[slot] >= 0i32) {
                            let _ = ioUringFixedBufRelease(ring, UInt16(connBufIdx[slot]))
                        }
                        let _ = netPalClose(conns[slot])
                        conns[slot] = -1i32
                        connBufIdx[slot] = -1i32
                        ioUringShardNoteConnClosed(shd)
                    }
                }
            }
            k += 1
        }
        let _ = ioUringBatchCommit(ring)
    }
    var s = 0
    while (s < 64) {
        if (conns[s] >= 0i32) {
            if (useFixed && connBufIdx[s] >= 0i32) {
                let _ = ioUringFixedBufRelease(ring, UInt16(connBufIdx[s]))
            }
            let _ = netPalClose(conns[s])
            conns[s] = -1i32
        }
        s += 1
    }
    if (fallbackSlab != 0u64) { let _ = vmemRelease(fallbackSlab, 64u64 * 256u64) }
    let tdRc = ioUringShardTeardownOnThread(arg.group, arg.shardIdx)
    return if (tdRc == 0i32) { 0u64 } else { 200u64 + UInt64(-tdRc) }
}

@C
func iouringPerPShardsAndFixedBufs(): Int32 {
    let caps = ioUringProbeCapabilities()
    if (!caps.supported) { return 0i32 }
    // Verify probed setup flags match capability booleans.
    if (caps.deferTaskrun && (caps.setupFlags & (IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN)) !=
        (IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN)) {
        return 1i32
    }

    // 1. Registered fixed buffer pool bounds, acquire/release, unregister guard, and resize.
    let ring = ioUringCreate(64u32, true)
    if (ring == 0u64) { return 2i32 }
    if (caps.hasFixedBufs) {
        if (!ioUringAllocFixedBufferPool(ring, 4u32, 256u32)) { ioUringDestroy(ring); return 3i32 }
        if (!ioUringHasFixedBuffers(ring) || ioUringFixedBufCount(ring) != 4u32 ||
            ioUringFixedBufStride(ring) != 256u32 || ioUringFixedBufInUse(ring) != 0u32) {
            ioUringDestroy(ring)
            return 4i32
        }
        // Acquire all 4 slots; 5th must fail.
        var ids = VArray<Int32, $4>(repeat: -1i32)
        var i = 0
        while (i < 4) {
            ids[i] = ioUringFixedBufAcquire(ring)
            if (ids[i] < 0i32 || ids[i] >= 4i32) { ioUringDestroy(ring); return 5i32 }
            i += 1
        }
        if (ioUringFixedBufAcquire(ring) != -1i32 || ioUringFixedBufInUse(ring) != 4u32) {
            ioUringDestroy(ring)
            return 6i32
        }
        // Lifecycle safety: unregister MUST fail while buffers are in use!
        if (ioUringUnregisterFixedBuffers(ring)) { ioUringDestroy(ring); return 7i32 }

        // Strict bounds checks on READ_FIXED / WRITE_FIXED: reject OOB idx, offset, len, and ptr.
        var pair = VArray<Int32, $2>(repeat: -1i32)
        if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout pair)) } != 0i32) {
            ioUringDestroy(ring)
            return 8i32
        }
        let b0 = UInt16(ids[0])
        let b0Addr = ioUringFixedBufAddr(ring, b0)
        if (b0Addr == 0u64 || ioUringFixedBufAddr(ring, 4u16) != 0u64) { ioUringDestroy(ring); return 9i32 }
        if (ioUringPrepWriteFixed(ring, pair[0], 4u16, 0u32, 8u32, 1u64)) { ioUringDestroy(ring); return 10i32 }
        if (ioUringPrepWriteFixed(ring, pair[0], b0, 250u32, 8u32, 1u64)) { ioUringDestroy(ring); return 11i32 }
        if (ioUringPrepReadFixed(ring, pair[1], b0, 0u32, 257u32, 1u64)) { ioUringDestroy(ring); return 12i32 }
        if (ioUringPrepWriteFixedPtr(ring, pair[0], b0, b0Addr - 1u64, 4u32, 1u64)) { ioUringDestroy(ring); return 13i32 }

        // Real WRITE_FIXED -> READ_FIXED data integrity roundtrip on socketpair.
        let b1 = UInt16(ids[1])
        let b1Addr = ioUringFixedBufAddr(ring, b1)
        rawWriteU64(b0Addr, 0x0123_4567_89AB_CDEFu64)
        rawWriteU64(b1Addr, 0u64)
        if (!ioUringPrepWriteFixed(ring, pair[0], b0, 0u32, 8u32, 501u64) ||
            !ioUringPrepReadFixed(ring, pair[1], b1, 0u32, 8u32, 502u64)) {
            ioUringDestroy(ring)
            return 14i32
        }
        var outUd = VArray<UInt64, $4>(repeat: 0u64)
        var outRes = VArray<Int32, $4>(repeat: 0i32)
        var outFlg = VArray<UInt32, $4>(repeat: 0u32)
        let udPtr = UInt64(unsafe { CPointer<UInt64>(inout outUd).toUIntNative() })
        let resPtr = UInt64(unsafe { CPointer<Int32>(inout outRes).toUIntNative() })
        let flgPtr = UInt64(unsafe { CPointer<UInt32>(inout outFlg).toUIntNative() })
        let drained = ioUringSubmitAndDrain(ring, 2u32, 1_000_000_000u64, udPtr, resPtr, flgPtr, 4u32)
        if (drained != 2i32 || outRes[0] != 8i32 || outRes[1] != 8i32 ||
            rawReadU64(b1Addr) != 0x0123_4567_89AB_CDEFu64) {
            ioUringDestroy(ring)
            return 15i32
        }
        let _ = netPalClose(pair[0])
        let _ = netPalClose(pair[1])

        // Release all 4 buffers; double-release must fail; unregister + resize must succeed.
        i = 0
        while (i < 4) {
            if (!ioUringFixedBufRelease(ring, UInt16(ids[i]))) { ioUringDestroy(ring); return 16i32 }
            i += 1
        }
        if (ioUringFixedBufRelease(ring, b0)) { ioUringDestroy(ring); return 17i32 }
        if (!ioUringUnregisterFixedBuffers(ring) || ioUringHasFixedBuffers(ring)) {
            ioUringDestroy(ring)
            return 18i32
        }
        if (!ioUringAllocFixedBufferPool(ring, 8u32, 512u32) || ioUringFixedBufCount(ring) != 8u32) {
            ioUringDestroy(ring)
            return 19i32
        }
    }
    ioUringDestroy(ring)

    // 2. Multi-shard Per-P io_uring + SO_REUSEPORT concurrent TCP echo + clean teardown.
    let shards = 4u32
    let group = ioUringShardGroupCreate(shards, 256u32, 64u32, 256u32)
    if (group == 0u64 || ioUringShardGroupCount(group) != shards) { return 20i32 }
    ioUringBindShardGroupToProcessors(group)

    // Reserve an ephemeral port on 127.0.0.1 with SO_REUSEPORT so all 4 shards bind the same port.
    var sa = VArray<UInt64, $4>(repeat: 0u64)
    let saPtr = UInt64(unsafe { CPointer<UInt64>(inout sa).toUIntNative() })
    rawWriteU32(saPtr, UInt32(NET_AF_INET))
    rawWriteU32(saPtr + 4u64, 0x0100007fu32) // 127.0.0.1
    let seedFd = ioUringCreateReusePortListener(saPtr, 16u32, 128i32, false)
    if (seedFd < 0i32) {
        let _ = ioUringShardGroupDestroy(group)
        return 21i32
    }
    var saLen = 16u32
    if (netPalGetSockName(seedFd, saPtr, UInt64(unsafe { CPointer<UInt32>(inout saLen).toUIntNative() })).isErr()) {
        let _ = netPalClose(seedFd)
        let _ = ioUringShardGroupDestroy(group)
        return 22i32
    }

    var args = VArray<PerPShardWorkerArg, $4>(repeat: PerPShardWorkerArg())
    var tids = VArray<UInt64, $4>(repeat: 0u64)
    var s = 0
    while (s < 4) {
        var wa = PerPShardWorkerArg()
        wa.group = group
        wa.shardIdx = UInt32(s)
        wa.saPtr = saPtr
        args[s] = wa
        let argPtr = UInt64(unsafe { (CPointer<PerPShardWorkerArg>(inout args) + s).toUIntNative() })
        if (unsafe { pthread_create(CPointer<UInt64>(inout tids) + s, 0u64, perPShardEchoWorker, argPtr) } != 0i32) {
            ioUringShardRequestStopAll(group)
            let _ = netPalClose(seedFd)
            return 23i32
        }
        s += 1
    }
    // Wait for all 4 shards to become RUNNING, then close the seed listener so all connects hit shards.
    s = 0
    while (s < 4) {
        let shd = ioUringShardPtr(group, UInt32(s))
        while (ioUringShardState(shd) == URING_SHARD_STATE_INIT) { sysSchedYield() }
        if (ioUringShardState(shd) != URING_SHARD_STATE_RUNNING) {
            ioUringShardRequestStopAll(group)
            let _ = netPalClose(seedFd)
            return 24i32
        }
        s += 1
    }
    let _ = netPalClose(seedFd)
    // Verify per-P O(1) lookup hook resolves non-zero rings for processors 0..7,
    // and that group destroy is rejected while shards are running.
    if (ioUringRingForProcessor(0u64) == 0u64 || ioUringRingForProcessor(5u64) == 0u64 ||
        ioUringShardGroupDestroy(group)) {
        ioUringShardRequestStopAll(group)
        return 25i32
    }

    // Open 32 concurrent client connections, send 16 echo messages each (512 total across 4 shards).
    var cfds = VArray<Int32, $32>(repeat: -1i32)
    var c = 0
    while (c < 32) {
        let cfd = netPalCreateSocket(NET_AF_INET, NET_SOCK_STREAM, 0i32).valI32()
        if (cfd < 0i32) { ioUringShardRequestStopAll(group); return 26i32 }
        let _ = netPalSetTcpNoDelay(cfd, true)
        let cr = netPalConnect(cfd, saPtr, 16u32)
        if (cr.isErr() && cr.errno() != NET_EINPROGRESS) {
            let _ = netPalClose(cfd)
            ioUringShardRequestStopAll(group)
            return 27i32
        }
        cfds[c] = cfd
        c += 1
    }
    // Wait briefly for nonblocking connects to finish via poll, then run 16 echo rounds across all 32 conns.
    var txBuf = VArray<UInt64, $4>(repeat: 0u64)
    var rxBuf = VArray<UInt64, $4>(repeat: 0u64)
    let txPtr = UInt64(unsafe { CPointer<UInt64>(inout txBuf).toUIntNative() })
    let rxPtr = UInt64(unsafe { CPointer<UInt64>(inout rxBuf).toUIntNative() })
    c = 0
    while (c < 32) {
        if (netPalWaitFdReady(cfds[c], true, 1_000_000_000u64) <= 0i32) {
            ioUringShardRequestStopAll(group)
            return 28i32
        }
        c += 1
    }
    var round = 0u64
    while (round < 16u64) {
        c = 0
        while (c < 32) {
            txBuf[0] = 0xCAFE_0000_0000_0000u64 | (round << 16u64) | UInt64(c)
            txBuf[1] = 0xBEEF_1111_2222_3333u64 ^ round
            if (netPalSendto(cfds[c], txPtr, 16u64, 0i32, 0u64, 0u32).raw != 16) {
                ioUringShardRequestStopAll(group)
                return 29i32
            }
            c += 1
        }
        c = 0
        while (c < 32) {
            var got = 0u64
            while (got < 16u64) {
                let r = netPalRecvfrom(cfds[c], rxPtr + got, 16u64 - got, 0i32, 0u64, 0u64)
                if (r.isOk() && r.raw > 0) {
                    got += UInt64(r.raw)
                } else if (r.isErr() && (r.errno() == SYS_EAGAIN || r.errno() == SYS_EINTR)) {
                    let _ = netPalWaitFdReady(cfds[c], false, 1_000_000_000u64)
                } else {
                    ioUringShardRequestStopAll(group)
                    return 30i32
                }
            }
            let expect0 = 0xCAFE_0000_0000_0000u64 | (round << 16u64) | UInt64(c)
            let expect1 = 0xBEEF_1111_2222_3333u64 ^ round
            if (rxBuf[0] != expect0 || rxBuf[1] != expect1) {
                ioUringShardRequestStopAll(group)
                return 31i32
            }
            c += 1
        }
        round += 1u64
    }
    // Close all 32 client sockets, request clean shard teardown, and join all 4 shard threads.
    c = 0
    while (c < 32) {
        let _ = netPalClose(cfds[c])
        c += 1
    }
    ioUringShardRequestStopAll(group)
    var totalAccepted = 0u64
    var totalReqs = 0u64
    s = 0
    while (s < 4) {
        var joinRes = 0u64
        if (unsafe { pthread_join(tids[s], CPointer<UInt64>(inout joinRes)) } != 0i32 || joinRes != 0u64) {
            return 32i32
        }
        let shd = ioUringShardPtr(group, UInt32(s))
        if (ioUringShardState(shd) != URING_SHARD_STATE_STOPPED ||
            ioUringShardInFlight(shd) != 0u32) {
            return 33i32
        }
        totalAccepted += ioUringShardAcceptedTotal(shd)
        totalReqs += ioUringShardReqsTotal(shd)
        s += 1
    }
    if (totalAccepted != 32u64 || totalReqs != 512u64) { return 34i32 }
    if (!ioUringShardGroupDestroy(group)) { return 35i32 }
    return 0i32
}

// netSockStrToNetType must not read past the NUL
// terminator on short strings (verified via an adjacent PROT_NONE guard page) and
// must reject valid prefixes followed by non-NUL trailing bytes.
@C
func netSockStrToNetTypeNulBounds(): Int32 {
    let region = vmemCommitAnon(8192u64)
    if (region == 0u64) { return 1i32 }
    if (!vmemGuardPages(region + 4096u64, 4096u64)) {
        let _ = vmemRelease(region, 8192u64)
        return 2i32
    }
    let guardEdge = region + 4096u64

    // 1. 1-byte "" right before guard page: reading +1/+2 would SIGSEGV.
    rawWriteU8(guardEdge - 1u64, 0u8)
    if (netSockStrToNetType(guardEdge - 1u64) != NET_TYPE_BUTT) { return 3i32 }

    // 2. 2-byte "t\0" right before guard page.
    rawWriteU8(guardEdge - 2u64, 116u8)
    rawWriteU8(guardEdge - 1u64, 0u8)
    if (netSockStrToNetType(guardEdge - 2u64) != NET_TYPE_BUTT) { return 4i32 }

    // 3. 3-byte "tc\0" right before guard page.
    rawWriteU8(guardEdge - 3u64, 116u8)
    rawWriteU8(guardEdge - 2u64, 99u8)
    rawWriteU8(guardEdge - 1u64, 0u8)
    if (netSockStrToNetType(guardEdge - 3u64) != NET_TYPE_BUTT) { return 5i32 }

    // 4. 6-byte "domai\0" right before guard page.
    rawWriteU8(guardEdge - 6u64, 100u8)
    rawWriteU8(guardEdge - 5u64, 111u8)
    rawWriteU8(guardEdge - 4u64, 109u8)
    rawWriteU8(guardEdge - 3u64, 97u8)
    rawWriteU8(guardEdge - 2u64, 105u8)
    rawWriteU8(guardEdge - 1u64, 0u8)
    if (netSockStrToNetType(guardEdge - 6u64) != NET_TYPE_BUTT) { return 6i32 }

    // 5. Exact valid strings right before guard page.
    rawWriteU8(guardEdge - 4u64, 116u8); rawWriteU8(guardEdge - 3u64, 99u8)
    rawWriteU8(guardEdge - 2u64, 112u8); rawWriteU8(guardEdge - 1u64, 0u8)
    if (netSockStrToNetType(guardEdge - 4u64) != NET_TYPE_TCP) { return 7i32 }

    rawWriteU8(guardEdge - 4u64, 117u8); rawWriteU8(guardEdge - 3u64, 100u8)
    rawWriteU8(guardEdge - 2u64, 112u8); rawWriteU8(guardEdge - 1u64, 0u8)
    if (netSockStrToNetType(guardEdge - 4u64) != NET_TYPE_UDP) { return 8i32 }

    rawWriteU8(guardEdge - 4u64, 114u8); rawWriteU8(guardEdge - 3u64, 97u8)
    rawWriteU8(guardEdge - 2u64, 119u8); rawWriteU8(guardEdge - 1u64, 0u8)
    if (netSockStrToNetType(guardEdge - 4u64) != NET_TYPE_RAW) { return 9i32 }

    rawWriteU8(guardEdge - 7u64, 100u8); rawWriteU8(guardEdge - 6u64, 111u8)
    rawWriteU8(guardEdge - 5u64, 109u8); rawWriteU8(guardEdge - 4u64, 97u8)
    rawWriteU8(guardEdge - 3u64, 105u8); rawWriteU8(guardEdge - 2u64, 110u8)
    rawWriteU8(guardEdge - 1u64, 0u8)
    if (netSockStrToNetType(guardEdge - 7u64) != NET_TYPE_DOMAIN) { return 10i32 }

    // 6. Invalid trailing suffixes must be rejected with NET_TYPE_BUTT.
    let s = region
    rawWriteU8(s, 116u8); rawWriteU8(s + 1u64, 99u8); rawWriteU8(s + 2u64, 112u8)
    rawWriteU8(s + 3u64, 33u8); rawWriteU8(s + 4u64, 0u8) // "tcp!"
    if (netSockStrToNetType(s) != NET_TYPE_BUTT) { return 11i32 }

    rawWriteU8(s, 117u8); rawWriteU8(s + 1u64, 100u8); rawWriteU8(s + 2u64, 112u8)
    rawWriteU8(s + 3u64, 95u8); rawWriteU8(s + 4u64, 0u8) // "udp_"
    if (netSockStrToNetType(s) != NET_TYPE_BUTT) { return 12i32 }

    rawWriteU8(s, 114u8); rawWriteU8(s + 1u64, 97u8); rawWriteU8(s + 2u64, 119u8)
    rawWriteU8(s + 3u64, 120u8); rawWriteU8(s + 4u64, 0u8) // "rawx"
    if (netSockStrToNetType(s) != NET_TYPE_BUTT) { return 13i32 }

    rawWriteU8(s, 100u8); rawWriteU8(s + 1u64, 111u8); rawWriteU8(s + 2u64, 109u8)
    rawWriteU8(s + 3u64, 97u8); rawWriteU8(s + 4u64, 105u8); rawWriteU8(s + 5u64, 110u8)
    rawWriteU8(s + 6u64, 57u8); rawWriteU8(s + 7u64, 0u8) // "domain9"
    if (netSockStrToNetType(s) != NET_TYPE_BUTT) { return 14i32 }

    let _ = vmemRelease(region, 8192u64)
    return 0i32
}

// Linux SO_BROADCAST (6) is 0x20 on Darwin.
@C
func darwinBroadcastSocketOption(): Int32 {
    let (level, opt) = netDarwinSockOptFromLinux(1i32, 6i32)
    if (level != 0xFFFFi32 || opt != 0x20i32) { return 1i32 }
    // Option 6 at IPPROTO_TCP is TCP_KEEPCNT and must keep its own mapping.
    let (tcp, keepCnt) = netDarwinSockOptFromLinux(6i32, 6i32)
    if (tcp != 6i32 || keepCnt != DARWIN_TCP_KEEPCNT) { return 2i32 }
    let (native, passthrough) = netDarwinSockOptFromLinux(0xFFFFi32, 0x20i32)
    if (native != 0xFFFFi32 || passthrough != 0x20i32) { return 3i32 }
    return 0i32
}

// Only padding, or bytes after the terminator, may be
// dropped when a 108-byte Linux sun_path is narrowed to Darwin's 104 bytes.
@C
func darwinUnixPathTruncationCheck(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let dst = page + 256u64
    rawWriteU8(page, 1u8)
    var i = 2u64
    while (i < 106u64) { // exactly 104 path bytes, then padding
        rawWriteU8(page + i, 97u8)
        i += 1u64
    }
    if (netDarwinSockAddrFromLinux(page, 110u32, dst, 128u32) != 106u32) { return 2i32 }
    rawWriteU8(page + 106u64, 98u8) // 105 path bytes do not fit
    if (netDarwinSockAddrFromLinux(page, 110u32, dst, 128u32) != 0u32) { return 3i32 }
    rawWriteU8(page + 10u64, 0u8) // a short path with stale bytes after its NUL is unchanged
    if (netDarwinSockAddrFromLinux(page, 110u32, dst, 128u32) != 106u32) { return 4i32 }
    rawWriteU8(page + 2u64, 0u8) // an abstract name uses every byte
    if (netDarwinSockAddrFromLinux(page, 110u32, dst, 128u32) != 0u32) { return 5i32 }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}

@FastNative
foreign func getrlimit(resource: Int32, limit: CPointer<UInt64>): Int32
@FastNative
foreign func setrlimit(resource: Int32, limit: CPointer<UInt64>): Int32

// Real descriptor exhaustion ends the multishot accept with EMFILE. Once descriptors are
// available again, the shard must accept the connection that is still in the backlog.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func iouringAcceptRearm(): Int32 {
    if (!ioUringIsSupported()) { return 1i32 }
    let group = ioUringShardGroupCreate(1u32, 8u32, 0u32, 0u32)
    let shd = ioUringShardPtr(group, 0u32)
    var sa = VArray<UInt64, $4>(repeat: 0u64)
    let saPtr = UInt64(unsafe { CPointer<UInt64>(inout sa).toUIntNative() })
    rawWriteU32(saPtr, UInt32(NET_AF_INET))
    rawWriteU32(saPtr + 4u64, 0x0100007fu32)
    let sock = netPalCreateSocket(NET_AF_INET, NET_SOCK_STREAM, 0i32)
    if (sock.isErr()) { return 2i32 }
    let client = sock.valI32()

    // The kernel samples the limit when accept is armed. Leave room for the ring and
    // the listener only, which take the two lowest free descriptors.
    var probe = VArray<Int32, $3>(repeat: -1i32)
    var p = 0
    while (p < 3) {
        let r = netPalCreateSocket(NET_AF_INET, NET_SOCK_STREAM, 0i32)
        if (r.isErr()) { return 3i32 }
        probe[p] = r.valI32()
        p += 1
    }
    let _ = netPalClose(probe[0])
    let _ = netPalClose(probe[1])
    let _ = netPalClose(probe[2])
    var saved = VArray<UInt64, $2>(repeat: 0u64)
    if (unsafe { getrlimit(7i32, CPointer<UInt64>(inout saved)) } != 0i32) { return 4i32 }
    var low = VArray<UInt64, $2>(repeat: 0u64)
    low[0] = UInt64(probe[2])
    low[1] = saved[1]
    if (unsafe { setrlimit(7i32, CPointer<UInt64>(inout low)) } != 0i32) { return 5i32 }
    if (ioUringShardInitOnThread(group, 0u32, saPtr, 16u32, 16i32) != 0i32) { return 6i32 }
    let ring = ioUringShardRing(shd)
    var saLen = 16u32
    if (netPalGetSockName(Int32(rawReadU32(shd + SHD_OFF_LISTEN_FD)), saPtr,
        UInt64(unsafe { CPointer<UInt32>(inout saLen).toUIntNative() })).isErr()) { return 7i32 }
    let _ = netPalConnect(client, saPtr, 16u32)

    var ud = VArray<UInt64, $8>(repeat: 0u64)
    var res = VArray<Int32, $8>(repeat: 0i32)
    var flg = VArray<UInt32, $8>(repeat: 0u32)
    let udPtr = UInt64(unsafe { CPointer<UInt64>(inout ud).toUIntNative() })
    let resPtr = UInt64(unsafe { CPointer<Int32>(inout res).toUIntNative() })
    let flgPtr = UInt64(unsafe { CPointer<UInt32>(inout flg).toUIntNative() })
    var errors = 0u32
    var accepted = -1i32
    var round = 0u32
    while (round < 200u32 && accepted < 0i32) {
        let _ = ioUringShardServiceAccept(shd)
        let n = ioUringSubmitAndDrain(ring, 1u32, 5_000_000u64, udPtr, resPtr, flgPtr, 8u32)
        var k = 0
        while (k < Int64(n)) {
            if (res[k] == -24i32) { errors += 1u32 }
            let fd = ioUringShardOnAcceptCqe(shd, ud[k], res[k], flg[k])
            if (fd >= 0i32) { accepted = fd }
            k += 1
        }
        // Stay exhausted for a while: retries must be paced, not spin.
        if (round == 20u32) {
            if (unsafe { setrlimit(7i32, CPointer<UInt64>(inout saved)) } != 0i32) { return 18i32 }
        }
        round += 1u32
    }
    if (errors == 0u32) { return 8i32 }
    if (accepted < 0i32) { return 9i32 }
    if (errors > 21u32) { return 10i32 }
    let _ = netPalClose(accepted)
    let _ = netPalClose(client)
    if (ioUringShardTeardownOnThread(group, 0u32) != 0i32 || !ioUringShardGroupDestroy(group)) { return 11i32 }

    // A full submission queue must leave the arm pending, and a permanent error must not.
    let full = ioUringCreate(8u32, true)
    let fakeGroup = ioUringShardGroupCreate(1u32, 8u32, 0u32, 0u32)
    let fake = ioUringShardPtr(fakeGroup, 0u32)
    if (full == 0u64 || fake == 0u64) { return 12i32 }
    rawWriteU64(fake + SHD_OFF_RING, full)
    rawWriteU32(fake + SHD_OFF_LISTEN_FD, 1000u32)
    if (!ioUringShardArmAccept(fake)) { return 13i32 }
    while (ioUringPrepNop(full, 0u64)) {}
    if (ioUringShardOnAcceptCqe(fake, rawReadU64(fake + SHD_OFF_ACCEPT_UD), -103i32, 0u32) != -1i32 ||
        rawReadU32(fake + SHD_OFF_ACCEPT_ARMED) != 0u32 || ioUringSubmit(full) < 0i32) { return 14i32 }
    if (!ioUringShardServiceAccept(fake) || rawReadU32(fake + SHD_OFF_ACCEPT_ARMED) != 1u32) { return 15i32 }
    let _ = ioUringShardOnAcceptCqe(fake, rawReadU64(fake + SHD_OFF_ACCEPT_UD), -9i32, 0u32)
    if (ioUringShardServiceAccept(fake) || rawReadU32(fake + SHD_OFF_ACCEPT_ARMED) != 0u32) { return 16i32 }
    ioUringDestroy(full)
    return if (ioUringShardGroupDestroy(fakeGroup)) { 0i32 } else { 17i32 }
}

// A recycled slot is not live, so closing it again must not make it recyclable.
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func iouringDrainSingleRecycle(): Int32 {
    var d = ioUringDrainInit(3u64, 5u64)
    let p = unsafe { CPointer<IoUringSlotDrain>(inout d) }
    let _ = ioUringDrainBeginClose(p)
    if (!ioUringDrainRecycle(p) || unsafe { p.read().gen } != 6u64) { return 1i32 }
    let (target, cancel) = ioUringDrainBeginClose(p)
    if (target != 0u64 || cancel != 0u64) { return 2i32 }
    return if (ioUringDrainRecycle(p) || unsafe { p.read().gen } != 6u64) { 3i32 } else { 0i32 }
}
