// Linux x86_64 freestanding driver. Run with run_iouring_test.sh.
// A failed assertion exits with the numeric code at the call site.
package rt_iouring_test

import rt_net.*
import rt_sys.*
import rt_mem.*
import rt_sync.*

const SECOND = 1_000_000_000u64
const WIDTH = 128u64
const ROUNDS = 256u64

@OverflowWrapping
func emit(n: UInt64): Unit {
    var digits = VArray<UInt8, $21>(repeat: 10u8)
    var i = 20
    var value = n
    while (true) {
        i--
        digits[i] = UInt8(value % 10u64) + 48u8
        value /= 10u64
        if (value == 0u64) { break }
    }
    let _ = unsafe { sysWrite(1i32, CPointer<UInt8>(inout digits) + i, UInt64(21 - i)) }
}

@OverflowWrapping
func check(ok: Bool, code: Int64): Unit {
    if (!ok) {
        emit(UInt64(code))
        let _ = sysSyscall1(231, code) // exit_group
    }
}

// One 2 KiB area holds 128 completions in three parallel arrays.
@OverflowWrapping
func drain(ring: UInt64, out: UInt64, count: UInt32): UInt32 {
    return ioUringDrainCqes(ring, out, out + 1024u64, out + 1536u64, count)
}

@OverflowWrapping
func result(out: UInt64, i: UInt64): Int32 {
    return Int32(rawReadU32(out + 1024u64 + i * 4u64))
}

@OverflowWrapping
func flags(out: UInt64): UInt32 { return rawReadU32(out + 1536u64) }

@OverflowWrapping
func waitFor(ring: UInt64, out: UInt64, count: UInt32, submit: Int32): Unit {
    check(ioUringSubmitAndWait(ring, count, SECOND) == submit, 20)
    check(drain(ring, out, count) == count, 21)
}

@C
@OverflowWrapping
func lookup(p: UInt64): UInt64 { return rawReadU64(p) }

@C
@OverflowWrapping
func complete(op: UInt64, res: Int32, f: UInt32): Unit {
    rawWriteU32(op, UInt32(res))
    rawWriteU32(op + 4u64, f)
}

@OverflowWrapping
func testQueues(out: UInt64): Unit {
    check(sizeOf<IoUringParams>() == 120 && sizeOf<IoSqringOffsets>() == 40 &&
        sizeOf<IoCqringOffsets>() == 40 && sizeOf<IoUringSqe>() == 64 &&
        sizeOf<IoUringCqe>() == 16 && sizeOf<IoUringBufReg>() == 40 &&
        sizeOf<IoUringGeteventsArg>() == 24, 22)
    let ring = ioUringCreate(8u32, true)
    check(ring != 0u64 && ioUringRingForProcessor(out) == 0u64, 23)
    ioUringSetHooks(lookup, complete)
    rawWriteU64(out, ring)
    check(ioUringRingForProcessor(out) == ring, 24)
    ioUringCompleteOp(out, 42i32, 7u32)
    check(rawReadU32(out) == 42u32 && rawReadU32(out + 4u64) == 7u32, 25)
    let tid = syncCurrentTid()
    let enters = syncThreadSaferegionEnters(tid)
    let leaves = syncThreadSaferegionLeaves(tid)
    check(ioUringSubmitAndWait(ring, 1u32, 1000000u64) == -62i32, 26) // ETIME
    check(syncThreadSaferegionEnters(tid) == enters + 1u32 &&
        syncThreadSaferegionLeaves(tid) == leaves + 1u32, 27)

    check(ioUringPrepNop(ring, 123u64) && ioUringSubmitAndWait(ring, 0u32, 0u64) == 1i32, 80)
    check(syncThreadSaferegionEnters(tid) == enters + 1u32 &&
        syncThreadSaferegionLeaves(tid) == leaves + 1u32, 81)
    check(drain(ring, out, 1u32) == 1u32 && rawReadU64(out) == 123u64, 82)

    let first = 0xFEDCBA9800000000u64
    var seq = first
    while (seq < first + 1000u64) {
        var i = 0u64
        while (i < 8u64) {
            check(ioUringPrepNop(ring, seq + i), 28)
            i++
        }
        check(!ioUringPrepNop(ring, 0u64), 29)
        check(ioUringSubmit(ring) == 8i32 && ioUringSubmit(ring) == 0i32, 30)
        check(ioUringSubmitAndWait(ring, 8u32, SECOND) == 0i32, 31)
        var left = 8u32
        while (left != 0u32) {
            let n = drain(ring, out, 3u32)
            check(n > 0u32 && n <= left && n <= 3u32, 32)
            i = 0u64
            while (i < UInt64(n)) {
                check(rawReadU64(out + i * 8u64) == seq && result(out, i) == 0i32 &&
                    rawReadU32(out + 1536u64 + i * 4u64) == 0u32, 33)
                seq++
                i++
            }
            left -= n
        }
        check(drain(ring, out, 1u32) == 0u32, 34)
    }
    ioUringDestroy(ring)
    let basic = ioUringCreate(2u32, false)
    var ts = KernelTimespec.fromNanos(1000000u64)
    let p = unsafe { UInt64(CPointer<KernelTimespec>(inout ts).toUIntNative()) }
    check(ioUringPrepTimeout(basic, p, 0u32, 55u64), 35)
    waitFor(basic, out, 1u32, 1i32)
    check(rawReadU64(out) == 55u64 && result(out, 0u64) == -62i32, 36)
    // Without SUBMIT_ALL an invalid timespec pointer can stop the batch after one SQE.
    // A retry must submit only the remaining NOP, even across SQ wrap.
    check(ioUringPrepTimeout(basic, 0u64, 0u32, 56u64) &&
        ioUringPrepNop(basic, 57u64), 37)
    let submitted = ioUringSubmit(basic)
    check(submitted == 1i32 || submitted == 2i32, 38)
    waitFor(basic, out, 2u32, 2i32 - submitted)
    check(rawReadU64(out) == 56u64 && result(out, 0u64) == -SYS_EFAULT &&
        rawReadU64(out + 8u64) == 57u64 && result(out, 1u64) == 0i32, 39)
    ioUringDestroy(basic)
}

@OverflowWrapping
func listenLoopback(sa: UInt64): Int32 {
    let fd = netPalCreateSocket(NET_AF_INET, NET_SOCK_STREAM, 0i32).valI32()
    rawWriteU32(sa, UInt32(NET_AF_INET))
    rawWriteU32(sa + 4u64, 0x0100007fu32)
    rawWriteU32(sa + 16u64, 16u32)
    check(fd >= 0i32 && netPalBind(fd, sa, 16u32).isOk() && netPalListen(fd, 128i32).isOk(), 40)
    check(netPalGetSockName(fd, sa, sa + 16u64).isOk(), 41)
    return fd
}

@OverflowWrapping
func connectLoopback(sa: UInt64): Int32 {
    let fd = netPalCreateSocket(NET_AF_INET, NET_SOCK_STREAM, 0i32).valI32()
    let rc = netPalConnect(fd, sa, 16u32)
    check(rc.isOk() || rc.errno() == NET_EINPROGRESS, 42)
    return fd
}

@OverflowWrapping
func sendBytes(fd: Int32, data: UInt64, len: UInt64): Unit {
    check(netPalSendto(fd, data, len, 0i32, 0u64, 0u32).raw == Int64(len), 43)
}

@OverflowWrapping
func recvBytes(fd: Int32, data: UInt64, len: UInt64): Unit {
    check(netPalRecvfrom(fd, data, len, 0i32, 0u64, 0u64).raw == Int64(len), 44)
}

const REQUEST = 63u64
const RESPONSE = 42u64

// POST /echo HTTP/1.1, Host: localhost, Content-Length: 4.
// HTTP/1.1 200 OK, Content-Length: 4. Both have a four-digit body.
@OverflowWrapping
func initHttp(req: UInt64, resp: UInt64): Unit {
    var post: VArray<UInt8, $63> = [
        80, 79, 83, 84, 32, 47, 101, 99, 104, 111, 32, 72, 84, 84, 80,
        47, 49, 46, 49, 13, 10, 72, 111, 115, 116, 58, 32, 108, 111, 99,
        97, 108, 104, 111, 115, 116, 13, 10, 67, 111, 110, 116, 101, 110, 116,
        45, 76, 101, 110, 103, 116, 104, 58, 32, 52, 13, 10, 13, 10, 48,
        48, 48, 48]
    var ok: VArray<UInt8, $42> = [
        72, 84, 84, 80, 47, 49, 46, 49, 32, 50, 48, 48, 32, 79, 75,
        13, 10, 67, 111, 110, 116, 101, 110, 116, 45, 76, 101, 110, 103, 116,
        104, 58, 32, 52, 13, 10, 13, 10, 48, 48, 48, 48]
    rawMemCopy(req, unsafe { UInt64(CPointer<UInt8>(inout post).toUIntNative()) }, REQUEST)
    rawMemCopy(resp, unsafe { UInt64(CPointer<UInt8>(inout ok).toUIntNative()) }, RESPONSE)
}

@OverflowWrapping
func sequence(body: UInt64, n: UInt64): Unit {
    var value = n
    var i = 4u64
    while (i > 0u64) {
        i--
        rawWriteU8(body + i, 48u8 + UInt8(value % 10u64))
        value /= 10u64
    }
}

@OverflowWrapping
func echoBody(input: UInt64, req: UInt64, resp: UInt64): Unit {
    check(rawMemCompare(input, req, REQUEST) == 0i32, 45)
    rawMemCopy(resp + RESPONSE - 4u64, input + REQUEST - 4u64, 4u64)
}

@OverflowWrapping
func testTcp(ring: UInt64, client: Int32, server: Int32, out: UInt64): Unit {
    let req = out + 2048u64
    let resp = req + 128u64
    let input = resp + 128u64
    let reply = input + 128u64
    initHttp(req, resp)
    check(ioUringPrepPollAdd(ring, server, UInt32(POLLIN), 99u64), 46)
    check(ioUringSubmit(ring) == 1i32, 47)
    sendBytes(client, req, REQUEST)
    waitFor(ring, out, 1u32, 0i32)
    check(rawReadU64(out) == 99u64 && (result(out, 0u64) & 1i32) != 0i32, 48)

    check(ioUringPrepRecv(ring, server, input, UInt32(REQUEST), 0u64), 49)
    waitFor(ring, out, 1u32, 1i32)
    var i = 0u64
    while (i < 10000u64) {
        check(rawReadU64(out) == i && result(out, 0u64) == Int32(REQUEST), 50)
        echoBody(input, req, resp)
        check(ioUringPrepSend(ring, server, resp, UInt32(RESPONSE), 10000u64 + i), 51)
        let again = i < 9999u64
        if (again) { check(ioUringPrepRecv(ring, server, input, UInt32(REQUEST), i + 1u64), 52) }
        // The next request is withheld until this SEND completes. Only
        // the SEND can satisfy this wait, even though both SQEs are issued.
        waitFor(ring, out, 1u32, if (again) { 2i32 } else { 1i32 })
        check(rawReadU64(out) == 10000u64 + i && result(out, 0u64) == Int32(RESPONSE), 53)
        recvBytes(client, reply, RESPONSE)
        check(rawMemCompare(reply, resp, RESPONSE) == 0i32, 54)
        i++
        if (again) {
            sequence(req + REQUEST - 4u64, i)
            sendBytes(client, req, REQUEST)
            waitFor(ring, out, 1u32, 0i32)
        }
    }

    let data = out + 3072u64
    check(!ioUringPrepRecvMultishot(ring, server, 1u64), 55)
    check(!ioUringRegisterBufRing(ring, 9u16, 3u32, data, 128u32), 56)
    check(ioUringRegisterBufRing(ring, 9u16, 4u32, data, 128u32), 57)
    check(ioUringPrepRecvMultishot(ring, server, 77u64) && ioUringSubmit(ring) == 1i32, 58)
    i = 0u64
    while (i < 64u64) {
        sequence(req + REQUEST - 4u64, i)
        sendBytes(client, req, REQUEST)
        waitFor(ring, out, 1u32, 0i32)
        check(rawReadU64(out) == 77u64 && result(out, 0u64) == Int32(REQUEST), 59)
        let f = flags(out)
        let id = UInt16(f >> IORING_CQE_BUFFER_SHIFT)
        let want = IORING_CQE_F_BUFFER | IORING_CQE_F_MORE
        check((f & want) == want && id < 4u16, 60)
        let selected = data + UInt64(id) * 128u64
        check(rawMemCompare(selected, req, REQUEST) == 0i32, 61)
        // Echo the selected bytes directly. Submit both directions in one
        // enter and retain the buffer until SEND has actually completed.
        check(ioUringPrepRecv(ring, client, reply, UInt32(REQUEST), 101u64) &&
            ioUringPrepSend(ring, server, selected, UInt32(REQUEST), 102u64), 95)
        waitFor(ring, out, 2u32, 2i32)
        let first = rawReadU64(out)
        let second = rawReadU64(out + 8u64)
        check((first == 101u64 && second == 102u64) || (first == 102u64 && second == 101u64), 96)
        check(result(out, 0u64) == Int32(REQUEST) && result(out, 1u64) == Int32(REQUEST) &&
            rawMemCompare(reply, req, REQUEST) == 0i32, 97)
        check(ioUringRecycleBuf(ring, id) && !ioUringRecycleBuf(ring, id), 62)
        i++
    }
    // Withhold all four buffers. The fifth request must remain readable
    // after the terminal ENOBUFS and a new multishot submission.
    i = 0u64
    while (i < 4u64) {
        sendBytes(client, req, REQUEST)
        waitFor(ring, out, 1u32, 0i32)
        check(result(out, 0u64) == Int32(REQUEST) && (flags(out) & IORING_CQE_F_BUFFER) != 0u32, 89)
        i++
    }
    sendBytes(client, req, REQUEST)
    waitFor(ring, out, 1u32, 0i32)
    check(result(out, 0u64) == -105i32 && (flags(out) & IORING_CQE_F_MORE) == 0u32, 90)
    i = 0u64
    while (i < 4u64) {
        check(ioUringRecycleBuf(ring, UInt16(i)), 91)
        i++
    }
    check(ioUringPrepRecvMultishot(ring, server, 77u64), 92)
    waitFor(ring, out, 1u32, 1i32)
    let selected = UInt16(flags(out) >> IORING_CQE_BUFFER_SHIFT)
    check(result(out, 0u64) == Int32(REQUEST) && selected < 4u16 &&
        rawMemCompare(data + UInt64(selected) * 128u64, req, REQUEST) == 0i32 &&
        ioUringRecycleBuf(ring, selected), 93)
    check(ioUringPrepCancel(ring, 77u64, 78u64), 63)
    waitFor(ring, out, 2u32, 1i32)
    let cancel = if (rawReadU64(out) == 78u64) { 0u64 } else { 1u64 }
    let last = 1u64 - cancel
    check(rawReadU64(out + cancel * 8u64) == 78u64 && result(out, cancel) == 0i32, 64)
    check(rawReadU64(out + last * 8u64) == 77u64 && result(out, last) == -125i32 &&
        (rawReadU32(out + 1536u64 + last * 4u64) & IORING_CQE_F_MORE) == 0u32, 65)
}

@OverflowWrapping
func live(out: UInt64): Unit {
    testQueues(out)
    let ring = ioUringCreate(32u32, true)
    let sa = out + 4096u64
    let listener = listenLoopback(sa)
    check(ioUringPrepAccept(ring, listener, 0u64, 0u64, 88u64) && ioUringSubmit(ring) == 1i32, 66)
    let client = connectLoopback(sa)
    waitFor(ring, out, 1u32, 0i32)
    let server = result(out, 0u64)
    check(rawReadU64(out) == 88u64 && server >= 0i32, 67)
    // No sockaddr pointer survives the call. Both clients must arrive
    // on the same SQE, followed by a terminal shot and a cancel completion.
    check(ioUringPrepAcceptMultishot(ring, listener, 89u64) && ioUringSubmit(ring) == 1i32, 83)
    var i = 0u64
    while (i < 2u64) {
        let peer = connectLoopback(sa)
        waitFor(ring, out, 1u32, 0i32)
        let accepted = result(out, 0u64)
        check(rawReadU64(out) == 89u64 && accepted >= 0i32 && (flags(out) & IORING_CQE_F_MORE) != 0u32, 84)
        let _ = sysClose(accepted)
        let _ = sysClose(peer)
        i++
    }
    check(ioUringPrepCancel(ring, 89u64, 90u64), 85)
    waitFor(ring, out, 2u32, 1i32)
    let last = if (rawReadU64(out) == 89u64) { 0u64 } else { 1u64 }
    check(result(out, last) == -125i32 && result(out, 1u64 - last) == 0i32, 86)
    let header = out + 8192u64
    let body = header + 128u64
    let input = body + 8192u64
    rawWriteU64(header, 0x4845414445520d0au64)
    rawWriteU64(body, 0x0123456789abcdefu64)
    rawWriteU64(body + 8184u64, 0xfedcba9876543210u64)
    check(netSchdfdRegister(server) == 0i32, 95)
    check(netSockWritevNonBlock(server, 0u64, 8u32, body, 8192u32) == -1i32 &&
        netSockErrnoGet() == ERRNO_SOCK_ARG_INVALID, 94)
    check(netSockWritevNonBlock(server, header, 8u32, body, 8192u32) == 8200i32, 87)
    let _ = netSchdfdDeregister(server)
    recvBytes(client, input, 8200u64)
    check(rawMemCompare(input, header, 8u64) == 0i32 && rawMemCompare(input + 8u64, body, 8192u64) == 0i32, 88)
    testTcp(ring, client, server, out)
    ioUringDestroy(ring)
    let _ = sysClose(server)
    let _ = sysClose(client)
    let _ = sysClose(listener)
}

// Both runs use the same closed loop. All 128 clients send before the
// server phase, then all read and verify replies. Keep setup and one warmup
// round outside the two monotonic clock reads used by the trace counter.
const BLOCK = 512u64
const CLIENT = 256u64
const SERVER = 260u64
const INPUT = 128u64
const REPLY = 384u64

@OverflowWrapping
func batch(ring: UInt64, out: UInt64, base: UInt64, sending: Bool): Unit {
    var i = 0u64
    while (i < WIDTH) {
        let p = base + i * BLOCK
        let fd = Int32(rawReadU32(p + SERVER))
        if (sending) {
            check(ioUringPrepSend(ring, fd, p + 64u64, UInt32(RESPONSE), i), 70)
        } else {
            check(ioUringPrepRecv(ring, fd, p + INPUT, UInt32(REQUEST), i), 71)
        }
        i++
    }
    waitFor(ring, out, UInt32(WIDTH), Int32(WIDTH))
    let bytes = if (sending) { RESPONSE } else { REQUEST }
    i = 0u64
    while (i < WIDTH) {
        let id = rawReadU64(out + i * 8u64)
        check(id < WIDTH && result(out, i) == Int32(bytes), 72)
        if (!sending) {
            let p = base + id * BLOCK
            echoBody(p + INPUT, p, p + 64u64)
        }
        i++
    }
}

@OverflowWrapping
func pollBatch(poll: UInt64, base: UInt64): Unit {
    var ts = KernelTimespec.fromNanos(SECOND)
    let addr = unsafe { Int64(CPointer<KernelTimespec>(inout ts).toUIntNative()) }
    let token = syncEnterSaferegion()
    let ready = sysSyscall5(SYS_NR_PPOLL, Int64(poll), Int64(WIDTH), addr, 0, 8)
    syncLeaveSaferegion(token)
    check(ready.raw == Int64(WIDTH), 73)
    var i = 0u64
    while (i < WIDTH) {
        let p = base + i * BLOCK
        let fd = Int32(rawReadU32(p + SERVER))
        recvBytes(fd, p + INPUT, REQUEST)
        echoBody(p + INPUT, p, p + 64u64)
        sendBytes(fd, p + 64u64, RESPONSE)
        i++
    }
}

@OverflowWrapping
func benchmark(out: UInt64, useRing: Bool): Unit {
    let ring = if (useRing) { ioUringCreate(256u32, true) } else { 0u64 }
    check(!useRing || ring != 0u64, 74)
    let sa = out + 2048u64
    let poll = out + 3072u64
    let base = out + 4096u64
    let listener = listenLoopback(sa)
    var i = 0u64
    while (i < WIDTH) {
        let p = base + i * BLOCK
        let client = connectLoopback(sa)
        let server = netPalAccept4(listener, 0u64, 0u64).valI32()
        check(server >= 0i32, 75)
        rawWriteU32(p + CLIENT, UInt32(client))
        rawWriteU32(p + SERVER, UInt32(server))
        rawWriteU32(poll + i * 8u64, UInt32(server))
        rawWriteU32(poll + i * 8u64 + 4u64, UInt32(POLLIN))
        initHttp(p, p + 64u64)
        i++
    }
    var start = 0u64
    var round = 0u64
    while (round <= ROUNDS) {
        if (round == 1u64) { start = syncMonotonicNanos() }
        i = 0u64
        while (i < WIDTH) {
            let p = base + i * BLOCK
            sequence(p + REQUEST - 4u64, round * WIDTH + i)
            sendBytes(Int32(rawReadU32(p + CLIENT)), p, REQUEST)
            i++
        }
        if (useRing) {
            batch(ring, out, base, false)
            batch(ring, out, base, true)
        } else {
            pollBatch(poll, base)
        }
        i = 0u64
        while (i < WIDTH) {
            let p = base + i * BLOCK
            recvBytes(Int32(rawReadU32(p + CLIENT)), p + REPLY, RESPONSE)
            check(rawMemCompare(p + REPLY, p + 64u64, RESPONSE) == 0i32, 76)
            i++
        }
        round++
    }
    let elapsed = syncMonotonicNanos() - start
    emit(WIDTH * ROUNDS)
    emit(elapsed)
    i = 0u64
    while (i < WIDTH) {
        let p = base + i * BLOCK
        let _ = sysClose(Int32(rawReadU32(p + CLIENT)))
        let _ = sysClose(Int32(rawReadU32(p + SERVER)))
        i++
    }
    let _ = sysClose(listener)
    ioUringDestroy(ring)
}

@C
@OverflowWrapping
public func uringTestMain(argc: Int32, argv: UInt64): Int32 {
    let mode = if (argc > 1i32) { rawReadU8(rawReadU64(argv + 8u64)) } else { 0u8 }
    let caps = ioUringProbeCapabilities()
    check(ioUringIsSupported() == caps.supported, 10)
    if (mode == 48u8) { // 0, disabled or denied
        check(!caps.supported && !caps.hasBufRing && !caps.deferTaskrun && ioUringCreate(8u32, false) == 0u64, 11)
        return 0i32
    }
    check(caps.supported, 12)
    if (mode == 98u8) { // basic, first setup rejected with EINVAL
        check(!caps.deferTaskrun, 13)
        return 0i32
    }
    if (mode == 110u8) { // no buffer registration support
        check(caps.deferTaskrun && !caps.hasBufRing, 77)
        return 0i32
    }
    check(caps.deferTaskrun && caps.hasBufRing, 14)
    if (mode == 49u8) { // 1, forced
        check(caps.forced, 15)
        return 0i32
    }
    let page = vmemCommitAnon(131072u64)
    check(page != 0u64, 16)
    if (mode == 114u8) { // retry, first enter interrupted
        let ring = ioUringCreate(4u32, true)
        check(ioUringPrepNop(ring, 101u64) && ioUringSubmit(ring) == -SYS_EINTR, 17)
        waitFor(ring, page, 1u32, 1i32)
        check(rawReadU64(page) == 101u64 && result(page, 0u64) == 0i32 && ioUringSubmit(ring) == 0i32, 18)
        ioUringDestroy(ring)
    } else if (mode == 117u8 || mode == 112u8) { // uring or ppoll
        benchmark(page, mode == 117u8)
    } else {
        live(page)
    }
    check(vmemRelease(page, 131072u64), 19)
    return 0i32
}
