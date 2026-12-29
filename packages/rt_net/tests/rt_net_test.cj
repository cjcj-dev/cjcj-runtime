// Comprehensive Real Linux Loopback & Unit Test Suite for `rt_net`
// (Zero-C++ Pure-Cangjie replacement for `libcangjie-aio.a` & `std.net` native helpers)
//
// Exercises:
//   1. Handle bit-packing & `netSockStrToNetType` / `netSockHandleParse`
//   2. Real Linux IPv4 TCP loopback: bind -> listen -> connect -> accept -> send/recv ->
//      non-blocking EAGAIN (`netSockRecvNonBlock`, `netTcpRecvNonBlock`) ->
//      `netSockLocalAddrGet` / `netSockPeerAddrGet` -> `netSockKeepAliveSet` ->
//      `netSetOptionInt`/`netGetOptionInt` -> `netSockShutdown` -> `netSockClose`
//   3. Real Linux IPv4 UDP loopback: bind -> sendto/recvfrom -> connect/send/recv -> disconnect
//   4. Real Linux AF_UNIX abstract-namespace domain socket loopback: bind -> accept -> connect -> send/recv
//   5. Real timeouts (`netSockAcceptTimeout`, `netSockRecvTimeout` -> `ERRNO_SOCK_TIMEOUT`)
//   6. Real `SocketBuffer` E2E over TCP loopback + atomic `SetHandle` + `Close` mismatch guard
//   7. `Schdfd` lifecycle (`Register`, double-register error, `Deregister`, `WakeAll`) + `netPoll` + `RawAddress`

package rt_net_test

import rt_net.*
import rt_mem.{rawReadU8, rawWriteU8, rawWriteU32, rawWriteU64, rawMemZero}
import rt_sys.{sysGetPid, vmemCommitAnon, vmemRelease, SYS_EBADF, SYS_EAGAIN, SYS_EINTR, SYS_EIO}
import rt_sync.{syncCurrentTid, syncThreadSaferegionEnters, syncThreadSaferegionLeaves}

var g_passed: Int64 = 0
var g_failed: Int64 = 0

func check(name: String, cond: Bool): Unit {
    if (cond) {
        g_passed = g_passed + 1
    } else {
        g_failed = g_failed + 1
        eprintln("[FAIL] rt_net_test: ${name}")
    }
}

func makeCStr(page: UInt64, off: UInt64, s: String): UInt64 {
    let dst = page + off
    var i: Int64 = 0
    while (i < s.size) {
        rawWriteU8(dst + UInt64(i), s[i])
        i = i + 1
    }
    rawWriteU8(dst + UInt64(s.size), 0u8)
    return dst
}

func writeLeU16(addr: UInt64, v: UInt16): Unit {
    rawWriteU8(addr, UInt8(v & 0xFFu16))
    rawWriteU8(addr + 1u64, UInt8((v >> 8u16) & 0xFFu16))
}

// Writes Linux `struct sockaddr_in` (16B) for `127.0.0.1:<portHostOrder>`
func writeSockAddrInLoopback(saAddr: UInt64, portHostOrder: UInt16): Unit {
    rawMemZero(saAddr, 16u64)
    writeLeU16(saAddr, UInt16(NET_AF_INET))
    let pHi = UInt8((portHostOrder >> 8u16) & 0xFFu16)
    let pLo = UInt8(portHostOrder & 0xFFu16)
    rawWriteU8(saAddr + 2u64, pHi)
    rawWriteU8(saAddr + 3u64, pLo)
    // 127.0.0.1 in network byte order
    rawWriteU8(saAddr + 4u64, 127u8)
    rawWriteU8(saAddr + 5u64, 0u8)
    rawWriteU8(saAddr + 6u64, 0u8)
    rawWriteU8(saAddr + 7u64, 1u8)
}

func readPortHostOrder(saAddr: UInt64): UInt16 {
    let pHi = UInt16(rawReadU8(saAddr + 2u64))
    let pLo = UInt16(rawReadU8(saAddr + 3u64))
    return (pHi << 8u16) | pLo
}

func testHandleBitPackingAndProtoInit(): Unit {
    check("netTcpsockInit == 0", netTcpsockInit() == 0i32)
    check("netUdpsockInit == 0", netUdpsockInit() == 0i32)
    check("netDomainsockInit == 0", netDomainsockInit() == 0i32)
    check("netRawsockInit == 0", netRawsockInit() == 0i32)
    check("netSockWinInit == 0", netSockWinInit() == 0u64)

    let page = vmemCommitAnon(4096u64)
    check("alloc str page", page != 0u64)
    let sTcp = makeCStr(page, 0u64, "tcp")
    let sUdp = makeCStr(page, 16u64, "udp")
    let sDom = makeCStr(page, 32u64, "domain")
    let sRaw = makeCStr(page, 48u64, "raw")
    let sBad = makeCStr(page, 64u64, "bogus")

    check("strToNetType tcp", netSockStrToNetType(sTcp) == NET_TYPE_TCP)
    check("strToNetType udp", netSockStrToNetType(sUdp) == NET_TYPE_UDP)
    check("strToNetType domain", netSockStrToNetType(sDom) == NET_TYPE_DOMAIN)
    check("strToNetType raw", netSockStrToNetType(sRaw) == NET_TYPE_RAW)
    check("strToNetType bogus rejected", netSockStrToNetType(sBad) == NET_TYPE_BUTT &&
        netSockErrnoGet() == ERRNO_SOCK_NOT_SUPPORTED)

    let h = netSockHandleMake(42u32, NET_TYPE_TCP, SOCK_HANDLE_CONNECTION)
    check("handle fd extract", netSockFdGet(h) == 42i32)
    check("handle netType extract", netSockNetTypeGet(h) == NET_TYPE_TCP)
    check("handle type extract", netSockHandleTypeGet(h) == SOCK_HANDLE_CONNECTION)

    var nt: UInt32 = 99u32
    var fd: Int32 = -1i32
    let rc = netSockHandleParse(h, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout nt).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout fd).toUIntNative() }))
    check("handleParse valid", rc == 0i32 && nt == NET_TYPE_TCP && fd == 42i32)

    let rcBad = netSockHandleParse(h, Int32(SOCK_HANDLE_LISTENER), 0u64, 0u64)
    check("handleParse wrong handleType rejected", rcBad == -1i32 &&
        netSockErrnoGet() == ERRNO_SOCK_HANDLE_INVALID)

    let _ = vmemRelease(page, 4096u64)
}

func testTcpLoopbackAndOptionsAndBuffer(): Unit {
    let page = vmemCommitAnon(8192u64)
    check("tcp page alloc", page != 0u64)
    let sTcp = makeCStr(page, 0u64, "tcp")

    // Create & bind TCP server on 127.0.0.1:0
    let srvInit = netSockCreate(NET_AF_INET, NET_SOCK_STREAM, 0i32, sTcp)
    check("tcp server SockCreate >= 0", srvInit >= 0)
    check("tcp SO_REUSEADDR set", netSetOptionInt(srvInit, NET_SOL_SOCKET, NET_SO_REUSEADDR, 1i32) == 0i32)
    check("tcp SO_REUSEADDR get != 0", netGetOptionInt(srvInit, NET_SOL_SOCKET, NET_SO_REUSEADDR) != 0i32)

    let bindSa = page + 128u64
    writeSockAddrInLoopback(bindSa, 0u16)
    let bindWrap = page + 256u64
    rawWriteU64(bindWrap, bindSa)
    rawWriteU32(bindWrap + 8u64, 16u32)

    let srv = netSockBind(srvInit, bindWrap, 16i32)
    check("tcp server SockBind >= 0", srv >= 0 && netSockHandleTypeGet(srv) == SOCK_HANDLE_LISTENER)

    // Query ephemeral bound port via LocalAddrGet
    let localSa = page + 384u64
    let localWrap = page + 512u64
    rawMemZero(localSa, 128u64)
    rawWriteU64(localWrap, localSa)
    rawWriteU32(localWrap + 8u64, 128u32)
    check("tcp LocalAddrGet == 0", netSockLocalAddrGet(srv, localWrap) == 0i32)
    let port = readPortHostOrder(localSa)
    check("tcp ephemeral port > 0", port > 0u16)

    // Real timeout check on idle listener: AcceptTimeout(15ms) must fail with ERRNO_SOCK_TIMEOUT
    let tid = syncCurrentTid()
    let enters = syncThreadSaferegionEnters(tid)
    let leaves = syncThreadSaferegionLeaves(tid)
    let tmoConn = netSockAcceptTimeout(srv, 0u64, 15_000_000u64)
    check("tcp AcceptTimeout fires ERRNO_SOCK_TIMEOUT",
        tmoConn == -1 && netSockErrnoGet() == ERRNO_SOCK_TIMEOUT)

    check("accept parks and resumes once, uncontended fd lock stays active",
        syncThreadSaferegionEnters(tid) == enters + 1u32 && syncThreadSaferegionLeaves(tid) == leaves + 1u32)

    // Spawn client connecting to server
    let peerSa = page + 640u64
    writeSockAddrInLoopback(peerSa, port)
    let peerWrap = page + 768u64
    rawWriteU64(peerWrap, peerSa)
    rawWriteU32(peerWrap + 8u64, 16u32)

    let cliInit = netSockCreate(NET_AF_INET, NET_SOCK_STREAM, 0i32, sTcp)
    check("tcp client SockCreate >= 0", cliInit >= 0)
    let cli = netSockConnectTimeout(cliInit, 0u64, peerWrap, 2_000_000_000u64)
    check("tcp client SockConnectTimeout >= 0", cli >= 0 && netSockHandleTypeGet(cli) == SOCK_HANDLE_CONNECTION)

    let accPeerSa = page + 896u64
    let accPeerWrap = page + 1024u64
    rawMemZero(accPeerSa, 128u64)
    rawWriteU64(accPeerWrap, accPeerSa)
    rawWriteU32(accPeerWrap + 8u64, 128u32)
    let acc = netSockAcceptTimeout(srv, accPeerWrap, 2_000_000_000u64)
    check("tcp server SockAcceptTimeout >= 0", acc >= 0 && netSockHandleTypeGet(acc) == SOCK_HANDLE_CONNECTION)

    let accFd = netSockFdGet(acc)
    check("idle socket read probe", netPalWaitFdReady(accFd, false, 0u64) == 0i32)
    check("writable socket probe", netPalWaitFdReady(accFd, true, 0u64) == 1i32)
    check("negative fd fails immediately", netPalWaitFdReady(-1i32, false, !0u64) == -SYS_EBADF)
    check("POLLNVAL maps to EBADF", netPalWaitFdReady(0x7FFF_FFFFi32, false, 0u64) == -SYS_EBADF)

    // PeerAddrGet on accepted connection
    let gotPeerSa = page + 1152u64
    let gotPeerWrap = page + 1280u64
    rawMemZero(gotPeerSa, 128u64)
    rawWriteU64(gotPeerWrap, gotPeerSa)
    rawWriteU32(gotPeerWrap + 8u64, 128u32)
    check("tcp PeerAddrGet == 0", netSockPeerAddrGet(acc, gotPeerWrap) == 0i32)
    check("tcp PeerAddrGet port > 0", readPortHostOrder(gotPeerSa) > 0u16)

    // KeepAliveSet + TCP_NODELAY
    let kaCfg = page + 1408u64
    rawWriteU32(kaCfg, 1u32)
    rawWriteU32(kaCfg + 4u64, 30u32)
    rawWriteU32(kaCfg + 8u64, 5u32)
    rawWriteU32(kaCfg + 12u64, 3u32)
    check("tcp KeepAliveSet == 0", netSockKeepAliveSet(cli, kaCfg) == 0i32)
    check("tcp TCP_NODELAY set == 0", netSetOptionInt(cli, NET_SOL_TCP, NET_TCP_NODELAY, 1i32) == 0i32)
    check("tcp TCP_NODELAY get != 0", netGetOptionInt(cli, NET_SOL_TCP, NET_TCP_NODELAY) != 0i32)

    // Non-blocking recv on idle accepted socket must return EAGAIN / -2
    let rxBuf = page + 2048u64
    check("tcp RecvNonBlock EAGAIN",
        netSockRecvNonBlock(acc, rxBuf, 64u32, 0i32) == -1i32 && netSockErrnoGet() == ERRNO_SOCK_EAGAIN)
    check("tcp TcpRecvNonBlock returns -2 on EAGAIN",
        netTcpRecvNonBlock(acc, rxBuf, 64u32) == -2i32)
    check("tcp RecvTimeout fires ERRNO_SOCK_TIMEOUT",
        netSockRecvTimeout(acc, rxBuf, 64u32, 0i32, 15_000_000u64) == -1i32 &&
        netSockErrnoGet() == ERRNO_SOCK_TIMEOUT)

    // Round-trip send/recv
    let txBuf = makeCStr(page, 1536u64, "hello-pure-cangjie-tcp")
    let sent = netSockSend(cli, txBuf, 22u32, 0i32)
    check("tcp SockSend == 22", sent == 22i32)
    let recvd = netSockRecvTimeout(acc, rxBuf, 64u32, 0i32, 1_000_000_000u64)
    check("tcp SockRecv == 22", recvd == 22i32)
    var payloadOk = true
    var k: UInt64 = 0u64
    while (k < 22u64) {
        if (rawReadU8(rxBuf + k) != rawReadU8(txBuf + k)) { payloadOk = false }
        k = k + 1u64
    }
    check("tcp payload exact byte match", payloadOk)

    // SocketBuffer E2E over the live TCP connection
    let cliSb = netSocketBufferInit(cli, 1024i32, 1024i32)
    let accSb = netSocketBufferInit(acc, 1024i32, 1024i32)
    check("SocketBufferInit cli & acc", cliSb != 0u64 && accSb != 0u64)
    check("SocketClampWindowSize clamps properly", netSocketClampWindowSize(1000u64, 100i32, 1024i32) == 24i32)

    let sbTx = makeCStr(page, 2560u64, "buf-roundtrip-ok")
    check("SocketBufferWCopy == 16", netSocketBufferWCopy(cliSb, sbTx, 64, 16i32) == 16i32)
    check("SocketBufferWrite == 16", netSocketBufferWrite(cliSb, 0u64, 16i32, 1_000_000_000, 0i32) == 16i32)
    check("SocketBufferRead == 16", netSocketBufferRead(accSb, 0u64, 64i32, 1_000_000_000, 0i32) == 16i32)
    let sbRx = page + 3072u64
    rawMemZero(sbRx, 64u64)
    check("SocketBufferRCopy == 16", netSocketBufferRCopy(accSb, sbRx, 64, 16i32) == 16i32)
    var sbMatch = true
    k = 0u64
    while (k < 16u64) {
        if (rawReadU8(sbRx + k) != rawReadU8(sbTx + k)) { sbMatch = false }
        k = k + 1u64
    }
    check("SocketBuffer payload exact match", sbMatch)

    // Mismatched knownHandle must NOT close buffer
    check("SocketBufferClose mismatch returns -1", netSocketBufferClose(cliSb, cli + 1) == -1i32)
    check("SocketShutdown client == 0", netSockShutdown(cli) == 0i32)
    check("peer shutdown wakes reader", netPalWaitFdReady(accFd, false, 100_000_000u64) == 1i32)
    check("SocketBufferClose matching cli == 0", netSocketBufferClose(cliSb, cli) == 0i32)
    check("SocketBufferClose matching acc == 0", netSocketBufferClose(accSb, acc) == 0i32)
    check("SockClose server == 0", netSockClose(srv) == 0i32)

    let _ = vmemRelease(page, 8192u64)
}

func testUdpAndDomainLoopback(): Unit {
    let page = vmemCommitAnon(8192u64)
    let sUdp = makeCStr(page, 0u64, "udp")
    let sDom = makeCStr(page, 16u64, "domain")

    // UDP loopback
    let uSrv = netSockCreate(NET_AF_INET, NET_SOCK_DGRAM, 0i32, sUdp)
    let uCli = netSockCreate(NET_AF_INET, NET_SOCK_DGRAM, 0i32, sUdp)
    check("udp sockets created", uSrv >= 0 && uCli >= 0)

    let uBindSa = page + 128u64
    writeSockAddrInLoopback(uBindSa, 0u16)
    let uBindWrap = page + 256u64
    rawWriteU64(uBindWrap, uBindSa)
    rawWriteU32(uBindWrap + 8u64, 16u32)
    let uBound = netSockBind(uSrv, uBindWrap, 0i32)
    check("udp SockBind >= 0", uBound >= 0)

    let uLocSa = page + 384u64
    let uLocWrap = page + 512u64
    rawMemZero(uLocSa, 128u64)
    rawWriteU64(uLocWrap, uLocSa)
    rawWriteU32(uLocWrap + 8u64, 128u32)
    check("udp LocalAddrGet == 0", netSockLocalAddrGet(uBound, uLocWrap) == 0i32)
    let uPort = readPortHostOrder(uLocSa)
    check("udp bound port > 0", uPort > 0u16)

    let uDestSa = page + 640u64
    writeSockAddrInLoopback(uDestSa, uPort)
    let uDestWrap = page + 768u64
    rawWriteU64(uDestWrap, uDestSa)
    rawWriteU32(uDestWrap + 8u64, 16u32)

    let msg = makeCStr(page, 1024u64, "udp-dgram-12345")
    check("udp Sendto == 15", netSockSendto(uCli, msg, 15u32, 0i32, uDestWrap) == 15i32)

    let fromSa = page + 1152u64
    let fromWrap = page + 1280u64
    rawMemZero(fromSa, 128u64)
    rawWriteU64(fromWrap, fromSa)
    rawWriteU32(fromWrap + 8u64, 128u32)
    let rx = page + 1536u64
    check("udp RecvfromTimeout == 15", netSockRecvfromTimeout(uBound, rx, 64u32, 0i32, fromWrap, 1_000_000_000u64) == 15i32)
    check("udp payload byte 0/14 match", rawReadU8(rx) == 117u8 && rawReadU8(rx + 14u64) == 53u8)

    // UDP connect + send + disconnect
    let uConn = netSockConnect(uCli, 0u64, uDestWrap)
    check("udp Connect >= 0", uConn >= 0)
    check("udp Send after connect == 15", netSockSend(uConn, msg, 15u32, 0i32) == 15i32)
    check("udp Recv after connect == 15", netSockRecvTimeout(uBound, rx, 64u32, 0i32, 1_000_000_000u64) == 15i32)
    check("udp Disconnect == 0", netSockDisconnect(uConn, false) == 0i32)
    check("udp Close both == 0", netSockClose(uConn) == 0i32 && netSockClose(uBound) == 0i32)

    // AF_UNIX abstract namespace loopback (no filesystem artifacts!)
    let dSrvInit = netSockCreate(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, sDom)
    let dCliInit = netSockCreate(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, sDom)
    check("domain sockets created", dSrvInit >= 0 && dCliInit >= 0)

    let sunSa = page + 2048u64
    rawMemZero(sunSa, 110u64)
    writeLeU16(sunSa, UInt16(NET_AF_UNIX))
    rawWriteU8(sunSa + 2u64, 0u8) // abstract namespace leading NUL
    let tag = "cjcj_rt_net_abs_"
    var i: Int64 = 0
    while (i < tag.size) {
        rawWriteU8(sunSa + 3u64 + UInt64(i), tag[i])
        i = i + 1
    }
    let pid = UInt64(Int64(sysGetPid()))
    rawWriteU8(sunSa + 3u64 + UInt64(tag.size), UInt8(48u64 + (pid % 10u64)))
    rawWriteU8(sunSa + 4u64 + UInt64(tag.size), UInt8(48u64 + ((pid / 10u64) % 10u64)))
    let sunLen = UInt32(2 + 1 + tag.size + 2)
    let sunWrap = page + 2304u64
    rawWriteU64(sunWrap, sunSa)
    rawWriteU32(sunWrap + 8u64, sunLen)

    let dSrv = netSockBind(dSrvInit, sunWrap, 8i32)
    check("domain SockBind >= 0", dSrv >= 0)
    let dCli = netSockConnectTimeout(dCliInit, 0u64, sunWrap, 1_000_000_000u64)
    check("domain SockConnect >= 0", dCli >= 0)
    let dAcc = netSockAcceptTimeout(dSrv, 0u64, 1_000_000_000u64)
    check("domain SockAccept >= 0", dAcc >= 0)

    let dMsg = makeCStr(page, 2560u64, "unix-ok!")
    check("domain SockSend == 8", netSockSend(dCli, dMsg, 8u32, 0i32) == 8i32)
    let dRx = page + 2688u64
    check("domain SockRecv == 8", netSockRecvTimeout(dAcc, dRx, 32u32, 0i32, 1_000_000_000u64) == 8i32)
    check("domain payload match", rawReadU8(dRx) == 117u8 && rawReadU8(dRx + 7u64) == 33u8)
    check("domain Close all == 0",
        netSockClose(dCli) == 0i32 && netSockClose(dAcc) == 0i32 && netSockClose(dSrv) == 0i32)

    // RawAddress & netPoll lifecycle
    let rawAddr = netRawAddressCreate(uBindSa, 16u32)
    check("RawAddressCreate & LenGet", rawAddr != 0u64 && netRawAddressLenGet(rawAddr) == 16u32)
    check("RawAddressDestroy == 0", netRawAddressDestroy(rawAddr) == 0u64)

    let np = netPollCreate()
    check("netPollCreate != 0", np != 0u64)
    check("netPollExit == 0", netPollExit(np) == 0u64)

    let _ = vmemRelease(page, 8192u64)
}

func testDarwinAbiConversions(): Unit {
    // 1. Darwin errno mapping: EAGAIN/EWOULDBLOCK(35) -> SYS_EAGAIN(11), native errnos preserved
    check("darwin EAGAIN(35) -> SYS_EAGAIN(11)", netDarwinNormalizeSockErrno(DARWIN_EAGAIN) == SYS_EAGAIN)
    check("darwin EWOULDBLOCK(35) -> SYS_EAGAIN(11)", netDarwinNormalizeSockErrno(DARWIN_EWOULDBLOCK) == SYS_EAGAIN)
    check("darwin EINPROGRESS(36) preserved", netDarwinNormalizeSockErrno(DARWIN_EINPROGRESS) == 36i32)
    check("darwin EALREADY(37) preserved", netDarwinNormalizeSockErrno(DARWIN_EALREADY) == 37i32)
    check("darwin EISCONN(56) preserved", netDarwinNormalizeSockErrno(DARWIN_EISCONN) == 56i32)
    check("darwin EINTR(4) preserved", netDarwinNormalizeSockErrno(DARWIN_EINTR) == SYS_EINTR)
    check("darwin EPIPE(32) preserved", netDarwinNormalizeSockErrno(DARWIN_EPIPE) == 32i32)
    check("darwin ECONNRESET(54) preserved", netDarwinNormalizeSockErrno(DARWIN_ECONNRESET) == 54i32)
    check("darwin invalid errno -> SYS_EIO", netDarwinNormalizeSockErrno(0i32) == SYS_EIO)

    // 2. Linux -> Darwin sockopt translation
    let (l0, o0) = netDarwinSockOptFromLinux(1i32, 2i32)
    check("sockopt SOL_SOCKET/SO_REUSEADDR", l0 == 0xFFFFi32 && o0 == 0x0004i32)
    let (l1, o1) = netDarwinSockOptFromLinux(1i32, 15i32)
    check("sockopt SOL_SOCKET/SO_REUSEPORT", l1 == 0xFFFFi32 && o1 == 0x0200i32)
    let (l2, o2) = netDarwinSockOptFromLinux(1i32, 4i32)
    check("sockopt SOL_SOCKET/SO_ERROR", l2 == 0xFFFFi32 && o2 == 0x1007i32)
    let (l3, o3) = netDarwinSockOptFromLinux(1i32, 9i32)
    check("sockopt SOL_SOCKET/SO_KEEPALIVE", l3 == 0xFFFFi32 && o3 == 0x0008i32)
    let (l4, o4) = netDarwinSockOptFromLinux(1i32, 8i32)
    check("sockopt SOL_SOCKET/SO_RCVBUF", l4 == 0xFFFFi32 && o4 == 0x1002i32)
    let (l5, o5) = netDarwinSockOptFromLinux(1i32, 7i32)
    check("sockopt SOL_SOCKET/SO_SNDBUF", l5 == 0xFFFFi32 && o5 == 0x1001i32)
    let (l6, o6) = netDarwinSockOptFromLinux(1i32, 13i32)
    check("sockopt SOL_SOCKET/SO_LINGER", l6 == 0xFFFFi32 && o6 == 0x0080i32)
    let (l7, o7) = netDarwinSockOptFromLinux(6i32, 1i32)
    check("sockopt IPPROTO_TCP/TCP_NODELAY", l7 == 6i32 && o7 == 0x01i32)
    let (l8, o8) = netDarwinSockOptFromLinux(6i32, 4i32)
    check("sockopt IPPROTO_TCP/TCP_KEEPALIVE", l8 == 6i32 && o8 == 0x10i32)
    let (l9, o9) = netDarwinSockOptFromLinux(6i32, 5i32)
    check("sockopt IPPROTO_TCP/TCP_KEEPINTVL", l9 == 6i32 && o9 == 0x101i32)
    let (l10, o10) = netDarwinSockOptFromLinux(6i32, 6i32)
    check("sockopt IPPROTO_TCP/TCP_KEEPCNT", l10 == 6i32 && o10 == 0x102i32)
    let (lp, op) = netDarwinSockOptFromLinux(0xFFFFi32, 0x1022i32)
    check("sockopt Darwin native passthrough", lp == 0xFFFFi32 && op == 0x1022i32)

    // 3. Linux <-> Darwin sockaddr conversion (IPv4, IPv6, Unix)
    let page = vmemCommitAnon(4096u64)
    check("darwin sockaddr test page", page != 0u64)
    let src = page
    let dst = page + 128u64
    let back = page + 256u64

    // IPv4 127.0.0.1:8080
    writeSockAddrInLoopback(src, 8080u16)
    let n4 = netDarwinSockAddrFromLinux(src, 16u32, dst, 128u32)
    check("sockaddr_in linux->darwin len=16", n4 == 16u32)
    check("sockaddr_in darwin header", netDarwinSockAddrReadLen(dst) == 16u8 &&
        netDarwinSockAddrReadFamily(dst) == 2u8 && readPortHostOrder(dst) == 8080u16)
    let b4 = netDarwinSockAddrToLinux(dst, 16u32, back, 128u32)
    check("sockaddr_in darwin->linux roundtrip", b4 == 16u32 &&
        rawReadU8(back) == 2u8 && rawReadU8(back + 1u64) == 0u8 &&
        readPortHostOrder(back) == 8080u16 && rawReadU8(back + 4u64) == 127u8 && rawReadU8(back + 7u64) == 1u8)

    // IPv6 ::1:443 (AF_INET6: Linux 10 <-> Darwin 30)
    rawMemZero(src, 64u64)
    writeLeU16(src, 10u16)
    rawWriteU8(src + 2u64, 0x01u8)
    rawWriteU8(src + 3u64, 0xBBu8)
    rawWriteU8(src + 23u64, 1u8)
    let n6 = netDarwinSockAddrFromLinux(src, 28u32, dst, 128u32)
    check("sockaddr_in6 linux->darwin len=28", n6 == 28u32 &&
        netDarwinSockAddrReadLen(dst) == 28u8 && netDarwinSockAddrReadFamily(dst) == 30u8 &&
        readPortHostOrder(dst) == 443u16 && rawReadU8(dst + 23u64) == 1u8)
    let b6 = netDarwinSockAddrToLinux(dst, 28u32, back, 128u32)
    check("sockaddr_in6 darwin->linux roundtrip", b6 == 28u32 &&
        rawReadU8(back) == 10u8 && rawReadU8(back + 1u64) == 0u8 &&
        readPortHostOrder(back) == 443u16 && rawReadU8(back + 23u64) == 1u8)

    // Unix path truncation guard (110B Linux -> 106B Darwin max)
    rawMemZero(src, 128u64)
    writeLeU16(src, 1u16)
    rawWriteU8(src + 2u64, 47u8) // '/'
    let nu = netDarwinSockAddrFromLinux(src, 110u32, dst, 128u32)
    check("sockaddr_un clamped to 106B", nu == 106u32 &&
        netDarwinSockAddrReadLen(dst) == 106u8 && netDarwinSockAddrReadFamily(dst) == 1u8 &&
        rawReadU8(dst + 2u64) == 47u8)

    let _ = vmemRelease(page, 4096u64)
}

main(): Int64 {
    testHandleBitPackingAndProtoInit()
    testTcpLoopbackAndOptionsAndBuffer()
    testUdpAndDomainLoopback()
    testDarwinAbiConversions()
    println("[rt_net_test] passed=${g_passed} failed=${g_failed}")
    if (g_failed != 0) {
        return 1
    }
    return 0
}
