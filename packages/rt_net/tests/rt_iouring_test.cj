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
const PERP_SHARDS = 4u32
const PERP_CONNS_PER_CLIENT = 32u64

@FastNative
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, fn: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@FastNative
foreign func pthread_join(id: UInt64, result: CPointer<UInt64>): Int32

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
    testFixedBuffers(out)
    testMultiShardHttpEcho(out, 16u64, false)
}

// Tests registered fixed buffer pool lifecycle, strict bounds checks,
// zero-copy TCP echo via READ_FIXED/WRITE_FIXED, and safe unregister+resize.
@OverflowWrapping
func testFixedBuffers(out: UInt64): Unit {
    let ring = ioUringCreate(32u32, true)
    check(ring != 0u64, 100)
    let flags = ioUringRingFlags(ring)
    check((flags & (IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN)) ==
        (IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN), 101)
    check(ioUringAllocFixedBufferPool(ring, 8u32, 256u32), 102)
    check(ioUringHasFixedBuffers(ring) && ioUringFixedBufCount(ring) == 8u32 &&
        ioUringFixedBufStride(ring) == 256u32 && ioUringFixedBufInUse(ring) == 0u32, 103)
    let b0 = ioUringFixedBufAcquire(ring)
    let b1 = ioUringFixedBufAcquire(ring)
    check(b0 >= 0i32 && b1 >= 0i32 && b0 != b1 && ioUringFixedBufInUse(ring) == 2u32, 104)
    // Unregister must be rejected while buffers are acquired.
    check(!ioUringUnregisterFixedBuffers(ring), 105)

    let sa = out + 4096u64
    let listener = listenLoopback(sa)
    let client = connectLoopback(sa)
    let server = netPalAccept4(listener, 0u64, 0u64).valI32()
    check(server >= 0i32, 106)
    let _ = netPalSetTcpNoDelay(client, true)
    let _ = netPalSetTcpNoDelay(server, true)

    // Strict bounds checks must reject out-of-bounds index/offset/length.
    check(!ioUringPrepReadFixed(ring, server, 8u16, 0u32, 16u32, 1u64), 107)
    check(!ioUringPrepReadFixed(ring, server, UInt16(b0), 248u32, 16u32, 1u64), 108)
    check(!ioUringPrepWriteFixed(ring, server, UInt16(b0), 0u32, 257u32, 1u64), 109)

    let req = out + 2048u64
    let resp = req + 128u64
    let reply = resp + 128u64
    initHttp(req, resp)
    let b0Addr = ioUringFixedBufAddr(ring, UInt16(b0))
    let b1Addr = ioUringFixedBufAddr(ring, UInt16(b1))
    rawMemCopy(b1Addr, resp, RESPONSE)

    var i = 0u64
    while (i < 256u64) {
        sequence(req + REQUEST - 4u64, i)
        sendBytes(client, req, REQUEST)
        check(ioUringPrepReadFixed(ring, server, UInt16(b0), 0u32, UInt32(REQUEST), 200u64 + i), 110)
        waitFor(ring, out, 1u32, 1i32)
        check(result(out, 0u64) == Int32(REQUEST), 111)
        echoBody(b0Addr, req, b1Addr)
        check(ioUringPrepWriteFixed(ring, server, UInt16(b1), 0u32, UInt32(RESPONSE), 600u64 + i), 112)
        waitFor(ring, out, 1u32, 1i32)
        check(result(out, 0u64) == Int32(RESPONSE), 113)
        recvBytes(client, reply, RESPONSE)
        check(rawMemCompare(reply, b1Addr, RESPONSE) == 0i32, 114)
        i++
    }
    check(ioUringFixedBufRelease(ring, UInt16(b0)) && !ioUringFixedBufRelease(ring, UInt16(b0)), 115)
    check(ioUringFixedBufRelease(ring, UInt16(b1)) && ioUringFixedBufInUse(ring) == 0u32, 116)
    check(ioUringUnregisterFixedBuffers(ring) && !ioUringHasFixedBuffers(ring), 117)
    check(ioUringAllocFixedBufferPool(ring, 16u32, 512u32) && ioUringFixedBufCount(ring) == 16u32, 118)
    let _ = sysClose(server)
    let _ = sysClose(client)
    let _ = sysClose(listener)
    ioUringDestroy(ring)
}

@C
struct ShardBenchArg {
    var group: UInt64 = 0u64
    var shardIdx: UInt32 = 0u32
    var saPtr: UInt64 = 0u64
}

@C
struct ClientBenchArg {
    var saPtr: UInt64 = 0u64
    var clientId: UInt32 = 0u32
    var rounds: UInt64 = 0u64
    var startFlag: UInt64 = 0u64
    var readyCount: UInt64 = 0u64
    var doneCount: UInt64 = 0u64
}

const SHARD_MAX_CONNS = 128

@C
@OverflowWrapping
func shardHttpEchoThread(argAddr: UInt64): UInt64 {
    let arg = unsafe { CPointer<ShardBenchArg>(CPointer<UInt8>() + Int64(argAddr)).read() }
    let initRc = ioUringShardInitOnThread(arg.group, arg.shardIdx, arg.saPtr, 16u32, 256i32)
    if (initRc != 0i32) { return 1000u64 + UInt64(-initRc) }
    let shd = ioUringShardPtr(arg.group, arg.shardIdx)
    let ring = ioUringShardRing(shd)
    let useFixed = ioUringShardHasFixedBufs(shd)
    var conns = VArray<Int32, $128>(repeat: -1i32)
    var bufIds = VArray<Int32, $128>(repeat: -1i32)
    var gens = VArray<UInt64, $128>(repeat: 1u64)
    var rxGot = VArray<UInt32, $128>(repeat: 0u32)
    var txSent = VArray<UInt32, $128>(repeat: 0u32)
    var inflight = VArray<UInt32, $128>(repeat: 0u32)

    let scratch = vmemCommitAnon(16384u64)
    if (scratch == 0u64) {
        let _ = ioUringShardTeardownOnThread(arg.group, arg.shardIdx)
        return 1001u64
    }
    let tmplReq = scratch
    let tmplResp = scratch + 128u64
    initHttp(tmplReq, tmplResp)
    let fallbackSlab = if (!useFixed) { vmemCommitAnon(UInt64(SHARD_MAX_CONNS) * 256u64) } else { 0u64 }

    var outUd = VArray<UInt64, $64>(repeat: 0u64)
    var outRes = VArray<Int32, $64>(repeat: 0i32)
    var outFlags = VArray<UInt32, $64>(repeat: 0u32)
    let udPtr = UInt64(unsafe { CPointer<UInt64>(inout outUd).toUIntNative() })
    let resPtr = UInt64(unsafe { CPointer<Int32>(inout outRes).toUIntNative() })
    let flgPtr = UInt64(unsafe { CPointer<UInt32>(inout outFlags).toUIntNative() })

    var totalInflight = 0u32
    while (!ioUringShardShouldStop(shd) || totalInflight != 0u32) {
        let _ = ioUringShardServiceAccept(shd)
        let minWait = if (ioUringPendingSqes(ring) > 0u32 || ioUringReadyCqes(ring) > 0u32) { 0u32 } else { 1u32 }
        let n = ioUringSubmitAndDrain(ring, minWait, 2_000_000u64, udPtr, resPtr, flgPtr, 64u32)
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
                    while (s < SHARD_MAX_CONNS) {
                        if (conns[s] < 0i32) { slot = s; break }
                        s += 1
                    }
                    if (slot < 0) {
                        let _ = sysClose(cfd)
                        ioUringShardNoteConnClosed(shd)
                    } else {
                        let bidx = if (useFixed) { ioUringFixedBufAcquire(ring) } else { Int32(slot) }
                        if (bidx < 0i32) {
                            let _ = sysClose(cfd)
                            ioUringShardNoteConnClosed(shd)
                        } else {
                            conns[slot] = cfd
                            bufIds[slot] = bidx
                            gens[slot] = ioUringNextGen(gens[slot])
                            rxGot[slot] = 0u32
                            txSent[slot] = 0u32
                            let rud = ioUringPackUserData(URING_TAG_RECV, gens[slot], UInt64(slot))
                            let ok = if (useFixed) {
                                ioUringPrepReadFixed(ring, cfd, UInt16(bidx), 0u32, UInt32(REQUEST), rud)
                            } else {
                                ioUringPrepRecv(ring, cfd, fallbackSlab + UInt64(slot) * 256u64, UInt32(REQUEST), rud)
                            }
                            if (ok) {
                                inflight[slot] = 1u32
                                totalInflight += 1u32
                            } else {
                                if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                                let _ = sysClose(cfd)
                                conns[slot] = -1i32
                                bufIds[slot] = -1i32
                                ioUringShardNoteConnClosed(shd)
                            }
                        }
                    }
                }
            } else if (tag == URING_TAG_RECV) {
                let slot = Int64(ioUringUnpackSlot(ud))
                if (slot >= 0 && slot < SHARD_MAX_CONNS && conns[slot] >= 0i32 &&
                    !ioUringCqeIsStale(true, gens[slot], UInt64(slot), ud)) {
                    if (inflight[slot] > 0u32) {
                        inflight[slot] -= 1u32
                        totalInflight -= 1u32
                    }
                    if (res > 0i32) {
                        rxGot[slot] += UInt32(res)
                        let bidx = bufIds[slot]
                        let bAddr = if (useFixed) {
                            ioUringFixedBufAddr(ring, UInt16(bidx))
                        } else {
                            fallbackSlab + UInt64(slot) * 256u64
                        }
                        if (rxGot[slot] < UInt32(REQUEST)) {
                            let rem = UInt32(REQUEST) - rxGot[slot]
                            let rud = ioUringPackUserData(URING_TAG_RECV, gens[slot], UInt64(slot))
                            let ok = if (useFixed) {
                                ioUringPrepReadFixed(ring, conns[slot], UInt16(bidx), rxGot[slot], rem, rud)
                            } else {
                                ioUringPrepRecv(ring, conns[slot], bAddr + UInt64(rxGot[slot]), rem, rud)
                            }
                            if (ok) {
                                inflight[slot] += 1u32
                                totalInflight += 1u32
                            } else {
                                if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                                let _ = sysClose(conns[slot])
                                conns[slot] = -1i32
                                ioUringShardNoteConnClosed(shd)
                            }
                        } else {
                            // Format HTTP 200 OK response into second half of the same fixed buffer (offset 128).
                            rawMemCopy(bAddr + 128u64, tmplResp, RESPONSE)
                            rawMemCopy(bAddr + 128u64 + RESPONSE - 4u64, bAddr + REQUEST - 4u64, 4u64)
                            txSent[slot] = 0u32
                            let wud = ioUringPackUserData(URING_TAG_FLUSH_SEND, gens[slot], UInt64(slot))
                            let ok = if (useFixed) {
                                ioUringPrepWriteFixed(ring, conns[slot], UInt16(bidx), 128u32, UInt32(RESPONSE), wud)
                            } else {
                                ioUringPrepSend(ring, conns[slot], bAddr + 128u64, UInt32(RESPONSE), wud)
                            }
                            if (ok) {
                                inflight[slot] += 1u32
                                totalInflight += 1u32
                            } else {
                                if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                                let _ = sysClose(conns[slot])
                                conns[slot] = -1i32
                                ioUringShardNoteConnClosed(shd)
                            }
                        }
                    } else {
                        if (useFixed && bufIds[slot] >= 0i32) {
                            let _ = ioUringFixedBufRelease(ring, UInt16(bufIds[slot]))
                        }
                        let _ = sysClose(conns[slot])
                        conns[slot] = -1i32
                        bufIds[slot] = -1i32
                        ioUringShardNoteConnClosed(shd)
                    }
                }
            } else if (tag == URING_TAG_FLUSH_SEND) {
                let slot = Int64(ioUringUnpackSlot(ud))
                if (slot >= 0 && slot < SHARD_MAX_CONNS && conns[slot] >= 0i32 &&
                    !ioUringCqeIsStale(true, gens[slot], UInt64(slot), ud)) {
                    if (inflight[slot] > 0u32) {
                        inflight[slot] -= 1u32
                        totalInflight -= 1u32
                    }
                    if (res > 0i32) {
                        txSent[slot] += UInt32(res)
                        let bidx = bufIds[slot]
                        let bAddr = if (useFixed) {
                            ioUringFixedBufAddr(ring, UInt16(bidx))
                        } else {
                            fallbackSlab + UInt64(slot) * 256u64
                        }
                        if (txSent[slot] < UInt32(RESPONSE)) {
                            let rem = UInt32(RESPONSE) - txSent[slot]
                            let wud = ioUringPackUserData(URING_TAG_FLUSH_SEND, gens[slot], UInt64(slot))
                            let ok = if (useFixed) {
                                ioUringPrepWriteFixed(ring, conns[slot], UInt16(bidx), 128u32 + txSent[slot], rem, wud)
                            } else {
                                ioUringPrepSend(ring, conns[slot], bAddr + 128u64 + UInt64(txSent[slot]), rem, wud)
                            }
                            if (ok) {
                                inflight[slot] += 1u32
                                totalInflight += 1u32
                            } else {
                                if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                                let _ = sysClose(conns[slot])
                                conns[slot] = -1i32
                                ioUringShardNoteConnClosed(shd)
                            }
                        } else {
                            ioUringShardNoteReqs(shd, 1u64)
                            rxGot[slot] = 0u32
                            if (!ioUringShardShouldStop(shd)) {
                                let rud = ioUringPackUserData(URING_TAG_RECV, gens[slot], UInt64(slot))
                                let ok = if (useFixed) {
                                    ioUringPrepReadFixed(ring, conns[slot], UInt16(bidx), 0u32, UInt32(REQUEST), rud)
                                } else {
                                    ioUringPrepRecv(ring, conns[slot], bAddr, UInt32(REQUEST), rud)
                                }
                                if (ok) {
                                    inflight[slot] += 1u32
                                    totalInflight += 1u32
                                } else {
                                    if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                                    let _ = sysClose(conns[slot])
                                    conns[slot] = -1i32
                                    ioUringShardNoteConnClosed(shd)
                                }
                            } else {
                                if (useFixed) { let _ = ioUringFixedBufRelease(ring, UInt16(bidx)) }
                                let _ = sysClose(conns[slot])
                                conns[slot] = -1i32
                                ioUringShardNoteConnClosed(shd)
                            }
                        }
                    } else {
                        if (useFixed && bufIds[slot] >= 0i32) {
                            let _ = ioUringFixedBufRelease(ring, UInt16(bufIds[slot]))
                        }
                        let _ = sysClose(conns[slot])
                        conns[slot] = -1i32
                        ioUringShardNoteConnClosed(shd)
                    }
                }
            }
            k += 1
        }
        let _ = ioUringBatchCommit(ring)
    }
    var s = 0
    while (s < SHARD_MAX_CONNS) {
        if (conns[s] >= 0i32) {
            if (useFixed && bufIds[s] >= 0i32) {
                let _ = ioUringFixedBufRelease(ring, UInt16(bufIds[s]))
            }
            let _ = sysClose(conns[s])
            conns[s] = -1i32
        }
        s += 1
    }
    if (fallbackSlab != 0u64) { let _ = vmemRelease(fallbackSlab, UInt64(SHARD_MAX_CONNS) * 256u64) }
    let _ = vmemRelease(scratch, 16384u64)
    let td = ioUringShardTeardownOnThread(arg.group, arg.shardIdx)
    return if (td == 0i32) { 0u64 } else { 2000u64 + UInt64(-td) }
}

@OverflowWrapping
func recvExactBlocking(fd: Int32, dst: UInt64, total: UInt64): Bool {
    var got = 0u64
    while (got < total) {
        let r = netPalRecvfrom(fd, dst + got, total - got, 0i32, 0u64, 0u64)
        if (r.isOk() && r.raw > 0) {
            got += UInt64(r.raw)
        } else if (r.isErr() && (r.errno() == SYS_EAGAIN || r.errno() == SYS_EINTR)) {
            if (netPalWaitFdReady(fd, false, 5_000_000_000u64) <= 0i32) { return false }
        } else {
            return false
        }
    }
    return true
}

@OverflowWrapping
func sendExactBlocking(fd: Int32, src: UInt64, total: UInt64): Bool {
    var sent = 0u64
    while (sent < total) {
        let r = netPalSendto(fd, src + sent, total - sent, 0i32, 0u64, 0u32)
        if (r.isOk() && r.raw > 0) {
            sent += UInt64(r.raw)
        } else if (r.isErr() && (r.errno() == SYS_EAGAIN || r.errno() == SYS_EINTR)) {
            if (netPalWaitFdReady(fd, true, 5_000_000_000u64) <= 0i32) { return false }
        } else {
            return false
        }
    }
    return true
}

@C
@OverflowWrapping
func clientBenchThread(argAddr: UInt64): UInt64 {
    let arg = unsafe { CPointer<ClientBenchArg>(CPointer<UInt8>() + Int64(argAddr)).read() }
    let mem = vmemCommitAnon(PERP_CONNS_PER_CLIENT * 256u64)
    if (mem == 0u64) { return 1u64 }
    var fds = VArray<Int32, $32>(repeat: -1i32)
    var i = 0u64
    while (i < PERP_CONNS_PER_CLIENT) {
        let fd = netPalCreateSocket(NET_AF_INET, NET_SOCK_STREAM, 0i32).valI32()
        if (fd < 0i32) { return 2u64 }
        let _ = netPalSetTcpNoDelay(fd, true)
        let cr = netPalConnect(fd, arg.saPtr, 16u32)
        if (cr.isErr() && cr.errno() != NET_EINPROGRESS) { return 3u64 }
        fds[Int64(i)] = fd
        let p = mem + i * 256u64
        initHttp(p, p + 64u64)
        i++
    }
    i = 0u64
    while (i < PERP_CONNS_PER_CLIENT) {
        if (netPalWaitFdReady(fds[Int64(i)], true, 5_000_000_000u64) <= 0i32) { return 4u64 }
        i++
    }
    // Warmup round (round 0) before synchronizing at the barrier.
    i = 0u64
    while (i < PERP_CONNS_PER_CLIENT) {
        let p = mem + i * 256u64
        sequence(p + REQUEST - 4u64, UInt64(arg.clientId) * 100u64 + i)
        if (!sendExactBlocking(fds[Int64(i)], p, REQUEST)) { return 5u64 }
        i++
    }
    i = 0u64
    while (i < PERP_CONNS_PER_CLIENT) {
        let p = mem + i * 256u64
        if (!recvExactBlocking(fds[Int64(i)], p + 128u64, RESPONSE)) { return 6u64 }
        rawMemCopy(p + 64u64 + RESPONSE - 4u64, p + REQUEST - 4u64, 4u64)
        if (rawMemCompare(p + 128u64, p + 64u64, RESPONSE) != 0i32) { return 7u64 }
        i++
    }
    let _ = atomicFetchAddU32(RawAddr.make(arg.readyCount).toU32Ptr(), 1u32)
    while (atomicLoadAcquireU32(RawAddr.make(arg.startFlag).toU32Ptr()) == 0u32) { cpuPause() }

    var round = 1u64
    while (round <= arg.rounds) {
        i = 0u64
        while (i < PERP_CONNS_PER_CLIENT) {
            let p = mem + i * 256u64
            let seq = round * 1000u64 + UInt64(arg.clientId) * 100u64 + i
            sequence(p + REQUEST - 4u64, seq)
            if (!sendExactBlocking(fds[Int64(i)], p, REQUEST)) { return 8u64 }
            i++
        }
        i = 0u64
        while (i < PERP_CONNS_PER_CLIENT) {
            let p = mem + i * 256u64
            if (!recvExactBlocking(fds[Int64(i)], p + 128u64, RESPONSE)) { return 9u64 }
            rawMemCopy(p + 64u64 + RESPONSE - 4u64, p + REQUEST - 4u64, 4u64)
            if (rawMemCompare(p + 128u64, p + 64u64, RESPONSE) != 0i32) { return 10u64 }
            i++
        }
        round++
    }
    let _ = atomicFetchAddU32(RawAddr.make(arg.doneCount).toU32Ptr(), 1u32)
    i = 0u64
    while (i < PERP_CONNS_PER_CLIENT) {
        let _ = sysClose(fds[Int64(i)])
        i++
    }
    let _ = vmemRelease(mem, PERP_CONNS_PER_CLIENT * 256u64)
    return 0u64
}

@OverflowWrapping
func testMultiShardHttpEcho(out: UInt64, rounds: UInt64, emitStats: Bool): Unit {
    let group = ioUringShardGroupCreate(PERP_SHARDS, 256u32, 128u32, 256u32)
    check(group != 0u64 && ioUringShardGroupCount(group) == PERP_SHARDS, 120)
    ioUringBindShardGroupToProcessors(group)

    let sa = out + 4096u64
    rawWriteU32(sa, UInt32(NET_AF_INET))
    rawWriteU32(sa + 4u64, 0x0100007fu32)
    rawWriteU32(sa + 16u64, 16u32)
    let seedFd = ioUringCreateReusePortListener(sa, 16u32, 256i32, false)
    check(seedFd >= 0i32 && netPalGetSockName(seedFd, sa, sa + 16u64).isOk(), 121)

    var sArgs = VArray<ShardBenchArg, $4>(repeat: ShardBenchArg())
    var sTids = VArray<UInt64, $4>(repeat: 0u64)
    var s = 0
    while (s < Int64(PERP_SHARDS)) {
        var sa_arg = ShardBenchArg()
        sa_arg.group = group
        sa_arg.shardIdx = UInt32(s)
        sa_arg.saPtr = sa
        sArgs[s] = sa_arg
        let ap = UInt64(unsafe { (CPointer<ShardBenchArg>(inout sArgs) + s).toUIntNative() })
        check(unsafe { pthread_create(CPointer<UInt64>(inout sTids) + s, 0u64, shardHttpEchoThread, ap) } == 0i32, 122)
        s += 1
    }
    s = 0
    while (s < Int64(PERP_SHARDS)) {
        let shd = ioUringShardPtr(group, UInt32(s))
        while (ioUringShardState(shd) == URING_SHARD_STATE_INIT) { sysSchedYield() }
        check(ioUringShardState(shd) == URING_SHARD_STATE_RUNNING, 123)
        s += 1
    }
    let _ = sysClose(seedFd)
    check(ioUringRingForProcessor(0u64) != 0u64 && ioUringRingForProcessor(7u64) != 0u64, 124)

    let syncArea = out + 8192u64
    rawWriteU32(syncArea, 0u32)      // startFlag
    rawWriteU32(syncArea + 64u64, 0u32) // readyCount
    rawWriteU32(syncArea + 128u64, 0u32) // doneCount

    var cArgs = VArray<ClientBenchArg, $4>(repeat: ClientBenchArg())
    var cTids = VArray<UInt64, $4>(repeat: 0u64)
    var c = 0
    while (c < 4) {
        var ca_arg = ClientBenchArg()
        ca_arg.saPtr = sa
        ca_arg.clientId = UInt32(c)
        ca_arg.rounds = rounds
        ca_arg.startFlag = syncArea
        ca_arg.readyCount = syncArea + 64u64
        ca_arg.doneCount = syncArea + 128u64
        cArgs[c] = ca_arg
        let cp = UInt64(unsafe { (CPointer<ClientBenchArg>(inout cArgs) + c).toUIntNative() })
        check(unsafe { pthread_create(CPointer<UInt64>(inout cTids) + c, 0u64, clientBenchThread, cp) } == 0i32, 125)
        c += 1
    }
    while (atomicLoadAcquireU32(RawAddr.make(syncArea + 64u64).toU32Ptr()) < 4u32) { sysSchedYield() }
    let start = syncMonotonicNanos()
    atomicStoreReleaseU32(RawAddr.make(syncArea).toU32Ptr(), 1u32)
    while (atomicLoadAcquireU32(RawAddr.make(syncArea + 128u64).toU32Ptr()) < 4u32) { sysSchedYield() }
    let elapsed = syncMonotonicNanos() - start

    c = 0
    while (c < 4) {
        var cres = 0u64
        check(unsafe { pthread_join(cTids[c], CPointer<UInt64>(inout cres)) } == 0i32 && cres == 0u64, 126)
        c += 1
    }
    ioUringShardRequestStopAll(group)
    var totalAccepted = 0u64
    var totalReqs = 0u64
    s = 0
    while (s < Int64(PERP_SHARDS)) {
        var sres = 0u64
        check(unsafe { pthread_join(sTids[s], CPointer<UInt64>(inout sres)) } == 0i32 && sres == 0u64, 127)
        let shd = ioUringShardPtr(group, UInt32(s))
        check(ioUringShardState(shd) == URING_SHARD_STATE_STOPPED && ioUringShardInFlight(shd) == 0u32, 128)
        totalAccepted += ioUringShardAcceptedTotal(shd)
        totalReqs += ioUringShardReqsTotal(shd)
        s += 1
    }
    let totalConns = 4u64 * PERP_CONNS_PER_CLIENT
    let expectReqs = totalConns * (rounds + 1u64) // warmup + timed rounds
    check(totalAccepted == totalConns && totalReqs == expectReqs, 129)
    check(ioUringShardGroupDestroy(group), 130)
    if (emitStats) {
        emit(totalConns * rounds)
        emit(elapsed)
    }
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
        check(!caps.supported && !caps.hasBufRing && !caps.hasFixedBufs &&
            !caps.deferTaskrun && !caps.coopTaskrun && !caps.singleIssuer &&
            ioUringCreate(8u32, false) == 0u64, 11)
        return 0i32
    }
    check(caps.supported, 12)
    if (mode == 98u8) { // basic, first setup (DEFER_TASKRUN) rejected with EINVAL -> COOP_SINGLE fallback
        check(!caps.deferTaskrun && caps.coopTaskrun && caps.singleIssuer, 13)
        let r = ioUringCreate(8u32, true)
        check(r != 0u64 && (ioUringRingFlags(r) & IORING_SETUP_COOP_TASKRUN) != 0u32 &&
            (ioUringRingFlags(r) & IORING_SETUP_DEFER_TASKRUN) == 0u32, 131)
        ioUringDestroy(r)
        return 0i32
    }
    if (mode == 99u8) { // coop, Tier 1+2 rejected with EINVAL -> COOP fallback
        check(!caps.deferTaskrun && caps.coopTaskrun && !caps.singleIssuer, 132)
        let r = ioUringCreate(8u32, true)
        check(r != 0u64 && (ioUringRingFlags(r) & IORING_SETUP_COOP_TASKRUN) != 0u32 &&
            (ioUringRingFlags(r) & IORING_SETUP_SINGLE_ISSUER) == 0u32, 133)
        ioUringDestroy(r)
        return 0i32
    }
    if (mode == 122u8) { // zero, Tier 1+2+3 rejected with EINVAL -> basic 0 fallback
        check(!caps.deferTaskrun && !caps.coopTaskrun && !caps.singleIssuer && caps.setupFlags == 0u32, 134)
        let r = ioUringCreate(8u32, true)
        check(r != 0u64 && ioUringRingFlags(r) == 0u32, 135)
        ioUringDestroy(r)
        return 0i32
    }
    if (mode == 110u8) { // no buffer registration support
        check(caps.deferTaskrun && !caps.hasBufRing && !caps.hasFixedBufs, 77)
        let r = ioUringCreate(8u32, true)
        check(r != 0u64 && !ioUringAllocFixedBufferPool(r, 4u32, 256u32), 136)
        ioUringDestroy(r)
        return 0i32
    }
    check(caps.deferTaskrun && caps.coopTaskrun && caps.singleIssuer && caps.hasBufRing && caps.hasFixedBufs, 14)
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
    } else if (mode == 109u8) { // multi-shard Per-P io_uring + fixed buffers + SO_REUSEPORT benchmark
        testMultiShardHttpEcho(page, ROUNDS, true)
    } else {
        live(page)
    }
    check(vmemRelease(page, 131072u64), 19)
    return 0i32
}
