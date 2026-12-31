package rt_net

import rt_mem.{atomicLoadAcquireU64, rawReadU32}
import rt_sys.sysSchedYield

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

// Regression test for Wave-2B1 Bug #6: double netSocketBufferClose while an active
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
