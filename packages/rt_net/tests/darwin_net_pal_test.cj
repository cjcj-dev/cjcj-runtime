// Linked only by run_darwin_net_pal.sh. Exercises the actual Darwin rt_net PAL
// (`net_pal_darwin.cj`, `net_pal.cj`, `sock_core.cj`) compiled for all 5 Apple
// targets against a recording libSystem boundary on Linux.
package rt_net

import rt_sys.{SYS_EAGAIN, SYS_EBADF, SYS_EINTR, SYS_EINVAL}
import rt_mem.{rawReadU8, rawWriteU8, rawReadU32, rawWriteU32, rawReadU64, rawWriteU64, rawMemZero}

var g_fail = 0i32
var g_mockErrno = 0i32
var g_nextFd = 40i32

var g_sockDomain = 0i32
var g_sockType = 0i32
var g_sockProto = 0i32
var g_fcntlCount = 0i32
var g_fcntlFdFlags = 0i32
var g_fcntlFlFlags = 0i32
var g_fcntlFailCmd = 0i32
var g_closeCount = 0i32
var g_lastClosedFd = -1i32

var g_noSigpipeSet = 0i32
var g_optCount = 0i32
var g_lastOptLevel = 0i32
var g_lastOptName = 0i32
var g_lastOptVal = 0u32
var g_optLog = VArray<Int32, $16>(repeat: 0i32)

var g_bindFd = -1i32
var g_bindLen = 0u32
var g_listenFd = -1i32
var g_listenBacklog = 0i32

var g_acceptCalls = 0i32
var g_acceptScript = 0i32
var g_connectFd = -1i32
var g_connectLen = 0u32
var g_connectSaLen = 0u8
var g_connectSaFam = 0u8
var g_connectErrno = 0i32

var g_sendCalls = 0i32
var g_sendtoCalls = 0i32
var g_lastSendFlags = 0i32
var g_recvCalls = 0i32
var g_recvfromCalls = 0i32
var g_lastRecvFlags = 0i32
var g_sendErrno = 0i32
var g_recvErrno = 0i32

var g_sendmsgCalls = 0i32
var g_sendmsgFlags = 0i32
var g_sendmsgIovlen = 0i32
var g_sendmsgLen0 = 0u64
var g_sendmsgLen1 = 0u64
var g_sendmsgErrno = 0i32

var g_shutdownFd = -1i32
var g_shutdownHow = -1i32
var g_getsocknameFd = -1i32
var g_getpeernameFd = -1i32

var g_pollCalls = 0i32
var g_pollLastTimeout = -99i32
var g_pollLastEvents = 0i16
var g_pollRevents = 0i16
var g_pollRet = 1i32
var g_pollEintrOnce = false
var g_pollExpireOnce = false

@C
func testErrno(): CPointer<Int32> { return unsafe { CPointer<Int32>(inout g_mockErrno) } }

@C
func testThreadId(_: UInt64, out: CPointer<UInt64>): Int32 {
    if (!out.isNull()) { unsafe { out.write(1u64) } }
    return 0i32
}

@C
func testFcntl(fd: Int32, cmd: Int32, arg: Int32): Int32 {
    let _ = fd
    g_fcntlCount += 1i32
    if (g_fcntlFailCmd != 0i32 && cmd == g_fcntlFailCmd) {
        g_mockErrno = SYS_EINVAL
        return -1i32
    }
    if (cmd == DARWIN_F_GETFD) { return g_fcntlFdFlags }
    if (cmd == DARWIN_F_SETFD) { g_fcntlFdFlags = arg; return 0i32 }
    if (cmd == DARWIN_F_GETFL) { return g_fcntlFlFlags }
    if (cmd == DARWIN_F_SETFL) { g_fcntlFlFlags = arg; return 0i32 }
    return 0i32
}

@C
func testClose(fd: Int32): Int32 {
    g_closeCount += 1i32
    g_lastClosedFd = fd
    return 0i32
}

@C
func testSocket(domain: Int32, sockType: Int32, protocol: Int32): Int32 {
    g_sockDomain = domain
    g_sockType = sockType
    g_sockProto = protocol
    let fd = g_nextFd
    g_nextFd += 1i32
    return fd
}

@C
func testBind(fd: Int32, addr: CPointer<UInt8>, addrLen: UInt32): Int32 {
    let _ = addr
    g_bindFd = fd
    g_bindLen = addrLen
    return 0i32
}

@C
func testListen(fd: Int32, backlog: Int32): Int32 {
    g_listenFd = fd
    g_listenBacklog = backlog
    return 0i32
}

@C
func testAccept(fd: Int32, addr: CPointer<UInt8>, addrLen: CPointer<UInt32>): Int32 {
    let _ = fd
    let _ = addr
    g_acceptCalls += 1i32
    if (g_acceptScript == 1i32 && g_acceptCalls == 1i32) {
        g_mockErrno = DARWIN_EINTR
        return -1i32
    }
    if (g_acceptScript == 1i32 && g_acceptCalls == 2i32) {
        g_mockErrno = DARWIN_ECONNABORTED
        return -1i32
    }
    if (g_acceptScript == 2i32) {
        g_mockErrno = DARWIN_EAGAIN
        return -1i32
    }
    if (!addrLen.isNull()) { unsafe { addrLen.write(16u32) } }
    let out = g_nextFd
    g_nextFd += 1i32
    return out
}

@C
func testConnect(fd: Int32, addr: CPointer<UInt8>, addrLen: UInt32): Int32 {
    g_connectFd = fd
    g_connectLen = addrLen
    if (!addr.isNull() && addrLen >= 2u32) {
        g_connectSaLen = unsafe { addr.read() }
        g_connectSaFam = unsafe { (addr + 1).read() }
    }
    if (g_connectErrno != 0i32) {
        g_mockErrno = g_connectErrno
        return -1i32
    }
    return 0i32
}

@C
func testSend(fd: Int32, buf: CPointer<UInt8>, len: UIntNative, flags: Int32): IntNative {
    let _ = fd; let _ = buf
    g_sendCalls += 1i32
    g_lastSendFlags = flags
    if (g_sendErrno != 0i32) {
        g_mockErrno = g_sendErrno
        return IntNative(-1)
    }
    return IntNative(len)
}

@C
func testSendto(fd: Int32, buf: CPointer<UInt8>, len: UIntNative, flags: Int32,
    destAddr: CPointer<UInt8>, addrLen: UInt32): IntNative {
    let _ = fd; let _ = buf; let _ = destAddr; let _ = addrLen
    g_sendtoCalls += 1i32
    g_lastSendFlags = flags
    if (g_sendErrno != 0i32) {
        g_mockErrno = g_sendErrno
        return IntNative(-1)
    }
    return IntNative(len)
}

@C
func testRecv(fd: Int32, buf: CPointer<UInt8>, len: UIntNative, flags: Int32): IntNative {
    let _ = fd; let _ = buf
    g_recvCalls += 1i32
    g_lastRecvFlags = flags
    if (g_recvErrno != 0i32) {
        g_mockErrno = g_recvErrno
        return IntNative(-1)
    }
    return IntNative(len)
}

@C
func testRecvfrom(fd: Int32, buf: CPointer<UInt8>, len: UIntNative, flags: Int32,
    srcAddr: CPointer<UInt8>, addrLen: CPointer<UInt32>): IntNative {
    let _ = fd; let _ = buf; let _ = srcAddr; let _ = addrLen
    g_recvfromCalls += 1i32
    g_lastRecvFlags = flags
    if (g_recvErrno != 0i32) {
        g_mockErrno = g_recvErrno
        return IntNative(-1)
    }
    return IntNative(len)
}

@C
@OverflowWrapping
func testSendmsg(fd: Int32, msg: CPointer<DarwinMsghdr>, flags: Int32): IntNative {
    let _ = fd
    g_sendmsgCalls += 1i32
    g_sendmsgFlags = flags
    if (g_sendmsgErrno != 0i32) {
        g_mockErrno = g_sendmsgErrno
        return IntNative(-1)
    }
    let m = unsafe { msg.read() }
    g_sendmsgIovlen = m.msgIovlen
    let iovPtr = CPointer<DarwinIovec>(unsafe { CPointer<UInt8>() + Int64(m.msgIov) })
    var total = 0u64
    if (m.msgIovlen >= 1i32) {
        g_sendmsgLen0 = unsafe { iovPtr.read().iovLen }
        total += g_sendmsgLen0
    }
    if (m.msgIovlen >= 2i32) {
        g_sendmsgLen1 = unsafe { (iovPtr + 1).read().iovLen }
        total += g_sendmsgLen1
    }
    return IntNative(total)
}

@C
func testShutdown(fd: Int32, how: Int32): Int32 {
    g_shutdownFd = fd
    g_shutdownHow = how
    return 0i32
}

@C
func testSetsockopt(fd: Int32, level: Int32, optname: Int32, optval: CPointer<UInt8>, optlen: UInt32): Int32 {
    let _ = fd; let _ = optlen
    if (level == DARWIN_SOL_SOCKET && optname == DARWIN_SO_NOSIGPIPE) {
        g_noSigpipeSet += 1i32
    }
    if (g_optCount < 8i32) {
        g_optLog[Int64(g_optCount) * 2] = level
        g_optLog[Int64(g_optCount) * 2 + 1] = optname
    }
    g_optCount += 1i32
    g_lastOptLevel = level
    g_lastOptName = optname
    if (!optval.isNull()) { g_lastOptVal = unsafe { CPointer<UInt32>(optval).read() } }
    return 0i32
}

@C
func testGetsockopt(fd: Int32, level: Int32, optname: Int32, optval: CPointer<UInt8>, optlen: CPointer<UInt32>): Int32 {
    let _ = fd
    g_lastOptLevel = level
    g_lastOptName = optname
    if (level == DARWIN_SOL_SOCKET && optname == DARWIN_SO_ERROR && !optval.isNull()) {
        unsafe { CPointer<Int32>(optval).write(DARWIN_ECONNREFUSED) }
        if (!optlen.isNull()) { unsafe { optlen.write(4u32) } }
    }
    return 0i32
}

@C
func testGetsockname(fd: Int32, addr: CPointer<UInt8>, addrLen: CPointer<UInt32>): Int32 {
    let _ = addr
    g_getsocknameFd = fd
    if (!addrLen.isNull()) { unsafe { addrLen.write(16u32) } }
    return 0i32
}

@C
func testGetpeername(fd: Int32, addr: CPointer<UInt8>, addrLen: CPointer<UInt32>): Int32 {
    let _ = addr
    g_getpeernameFd = fd
    if (!addrLen.isNull()) { unsafe { addrLen.write(16u32) } }
    return 0i32
}

@C
func testPoll(fds: CPointer<DarwinPollFd>, nfds: UInt32, timeoutMs: Int32): Int32 {
    if (nfds != 1u32) { g_fail = 90i32 }
    g_pollCalls += 1i32
    g_pollLastTimeout = timeoutMs
    var p = unsafe { fds.read() }
    g_pollLastEvents = p.events
    if (g_pollEintrOnce) {
        g_pollEintrOnce = false
        g_mockErrno = DARWIN_EINTR
        return -1i32
    }
    if (g_pollExpireOnce) {
        g_pollExpireOnce = false
        return 0i32
    }
    p.revents = g_pollRevents
    unsafe { fds.write(p) }
    return g_pollRet
}

@C
@OverflowWrapping
public func cjDarwinNetPalTest(): Int32 {
    // 1. Verify Darwin constants & struct ABI layouts
    if (NET_AF_INET6 != 30i32 || NET_SOL_SOCKET != 0xFFFFi32 ||
        NET_SO_REUSEADDR != 0x0004i32 || NET_SO_REUSEPORT != 0x0200i32 ||
        NET_SO_ERROR != 0x1007i32 || NET_SO_TYPE != 0x1008i32 ||
        NET_SO_KEEPALIVE != 0x0008i32 || NET_SO_RCVBUF != 0x1002i32 ||
        NET_SO_SNDBUF != 0x1001i32 || NET_SO_LINGER != 0x0080i32 ||
        NET_TCP_NODELAY != 0x01i32 || NET_TCP_KEEPIDLE != 0x10i32 ||
        NET_TCP_KEEPINTVL != 0x101i32 || NET_TCP_KEEPCNT != 0x102i32 ||
        NET_MSG_DONTWAIT != 0x80i32 || NET_MSG_NOSIGNAL != 0i32 ||
        NET_EINPROGRESS != 36i32 || NET_EALREADY != 37i32 ||
        NET_EISCONN != 56i32 || NET_ECONNRESET != 54i32 ||
        NET_ECONNABORTED != 53i32 || NET_ECONNREFUSED != 61i32 ||
        NET_EAFNOSUPPORT != 47i32 || NET_ENOTSOCK != 38i32) {
        return 10i32
    }

    var msgh = DarwinMsghdr()
    let mptr = unsafe { CPointer<DarwinMsghdr>(inout msgh) }
    let ma = UInt64(mptr.toUIntNative())
    if (UInt64(unsafe { (mptr + 1).toUIntNative() }) != ma + 48u64) { return 11i32 }
    var iov = DarwinIovec()
    let iptr = unsafe { CPointer<DarwinIovec>(inout iov) }
    if (UInt64(unsafe { (iptr + 1).toUIntNative() }) != UInt64(iptr.toUIntNative()) + 16u64) { return 12i32 }
    var pfd = DarwinPollFd()
    let pptr = unsafe { CPointer<DarwinPollFd>(inout pfd) }
    if (UInt64(unsafe { (pptr + 1).toUIntNative() }) != UInt64(pptr.toUIntNative()) + 8u64) { return 13i32 }

    // 2. netPalCreateSocket: O_NONBLOCK + FD_CLOEXEC + SO_NOSIGPIPE
    g_fcntlFdFlags = 0i32
    g_fcntlFlFlags = 0i32
    g_noSigpipeSet = 0i32
    let cr = netPalCreateSocket(NET_AF_INET, NET_SOCK_STREAM, 0i32)
    if (cr.isErr() || cr.valI32() != 40i32 || g_sockDomain != 2i32 || g_sockType != 1i32 ||
        (g_fcntlFdFlags & DARWIN_FD_CLOEXEC) == 0i32 ||
        (g_fcntlFlFlags & DARWIN_O_NONBLOCK) == 0i32 ||
        g_noSigpipeSet != 1i32) { return 14i32 }

    // fcntl failure closes newly created fd (no leak!)
    g_fcntlFailCmd = DARWIN_F_SETFL
    let crFail = netPalCreateSocket(NET_AF_INET, NET_SOCK_STREAM, 0i32)
    g_fcntlFailCmd = 0i32
    if (!crFail.isErr() || crFail.errno() != SYS_EINVAL || g_closeCount != 1i32 || g_lastClosedFd != 41i32) {
        return 15i32
    }

    // 3. bind, listen, accept4 (EINTR + ECONNABORTED retry -> success + configure; EAGAIN -> SYS_EAGAIN)
    var saBuf = VArray<UInt8, $32>(repeat: 0u8)
    let saPtr = UInt64(unsafe { CPointer<UInt8>(inout saBuf).toUIntNative() })
    if (netPalBind(40i32, saPtr, 16u32).isErr() || g_bindFd != 40i32 || g_bindLen != 16u32) { return 16i32 }
    if (netPalListen(40i32, 128i32).isErr() || g_listenFd != 40i32 || g_listenBacklog != 128i32) { return 17i32 }

    var lenOut = 32u32
    let lenPtr = UInt64(unsafe { CPointer<UInt32>(inout lenOut).toUIntNative() })
    g_acceptCalls = 0i32
    g_acceptScript = 1i32
    g_fcntlFdFlags = 0i32
    g_fcntlFlFlags = 0i32
    g_noSigpipeSet = 0i32
    let ar = netPalAccept4(40i32, saPtr, lenPtr)
    if (ar.isErr() || g_acceptCalls != 3i32 || lenOut != 16u32 ||
        (g_fcntlFdFlags & DARWIN_FD_CLOEXEC) == 0i32 ||
        (g_fcntlFlFlags & DARWIN_O_NONBLOCK) == 0i32 ||
        g_noSigpipeSet != 1i32) { return 18i32 }

    g_acceptScript = 2i32
    let arAgain = netPalAccept(40i32, saPtr, lenPtr)
    if (!arAgain.isErr() || arAgain.errno() != SYS_EAGAIN) { return 19i32 }
    g_acceptScript = 0i32

    // 4. connect: EINPROGRESS(36) preserved, disconnect writes Darwin sa_len & ignores EAFNOSUPPORT(47)
    g_connectErrno = DARWIN_EINPROGRESS
    let conR = netPalConnect(40i32, saPtr, 16u32)
    if (!conR.isErr() || conR.errno() != NET_EINPROGRESS) { return 20i32 }
    g_connectErrno = DARWIN_EAFNOSUPPORT
    let hUdp = netSockHandleMake(40u32, NET_TYPE_UDP, SOCK_HANDLE_CONNECTION)
    if (netSockDisconnect(hUdp, true) != 0i32 || g_connectLen != 28u32 ||
        g_connectSaLen != 28u8 || g_connectSaFam != 0u8) { return 21i32 }
    g_connectErrno = 0i32

    // 5. send / sendto / recv / recvfrom & EAGAIN normalization + no MSG_NOSIGNAL contamination
    var data = VArray<UInt8, $16>(repeat: 0x5Au8)
    let dataPtr = UInt64(unsafe { CPointer<UInt8>(inout data).toUIntNative() })
    let sr1 = netPalSend(40i32, dataPtr, 16u64, NET_MSG_DONTWAIT)
    if (sr1.isErr() || sr1.valI32() != 16i32 || g_sendCalls != 1i32 || g_lastSendFlags != DARWIN_MSG_DONTWAIT) {
        return 22i32
    }
    let sr2 = netPalSendto(40i32, dataPtr, 12u64, 0i32, saPtr, 16u32)
    if (sr2.isErr() || sr2.valI32() != 12i32 || g_sendtoCalls != 1i32 || g_lastSendFlags != 0i32) { return 23i32 }
    g_sendErrno = DARWIN_EAGAIN
    let srAgain = netPalSend(40i32, dataPtr, 8u64, NET_MSG_DONTWAIT)
    g_sendErrno = 0i32
    if (!srAgain.isErr() || srAgain.errno() != SYS_EAGAIN) { return 24i32 }

    let rr1 = netPalRecv(40i32, dataPtr, 10u64, NET_MSG_DONTWAIT)
    if (rr1.isErr() || rr1.valI32() != 10i32 || g_recvCalls != 1i32 || g_lastRecvFlags != DARWIN_MSG_DONTWAIT) {
        return 25i32
    }
    let rr2 = netPalRecvfrom(40i32, dataPtr, 9u64, 0i32, saPtr, lenPtr)
    if (rr2.isErr() || rr2.valI32() != 9i32 || g_recvfromCalls != 1i32) { return 26i32 }
    g_recvErrno = DARWIN_ECONNRESET
    let rrRst = netPalRecv(40i32, dataPtr, 8u64, 0i32)
    g_recvErrno = 0i32
    if (!rrRst.isErr() || rrRst.errno() != DARWIN_ECONNRESET) { return 27i32 }

    // 6. netPalWritev -> Darwin 48-byte sendmsg with MSG_DONTWAIT (0x80)
    let wv = netPalWritev(40i32, dataPtr, 5u32, dataPtr + 5u64, 7u32)
    if (wv.isErr() || wv.valI32() != 12i32 || g_sendmsgCalls != 1i32 ||
        g_sendmsgFlags != DARWIN_MSG_DONTWAIT || g_sendmsgIovlen != 2i32 ||
        g_sendmsgLen0 != 5u64 || g_sendmsgLen1 != 7u64) { return 28i32 }
    g_sendmsgErrno = DARWIN_EAGAIN
    let wvAgain = netPalWritev(40i32, dataPtr, 5u32, dataPtr + 5u64, 7u32)
    g_sendmsgErrno = 0i32
    if (!wvAgain.isErr() || wvAgain.errno() != SYS_EAGAIN) { return 29i32 }

    // 7. KeepAliveSet: exact Darwin SOL_SOCKET(0xFFFF)+SO_KEEPALIVE(0x8), IPPROTO_TCP(6)+TCP_KEEPALIVE(0x10)/KEEPINTVL(0x101)/KEEPCNT(0x102)
    var kaCfg = NetKeepAliveCfg()
    kaCfg.keepAlive = 1u32
    kaCfg.idle = 30u32
    kaCfg.interval = 5u32
    kaCfg.count = 3u32
    g_optCount = 0i32
    if (netPalKeepAliveSet(40i32, UInt64(unsafe { CPointer<NetKeepAliveCfg>(inout kaCfg).toUIntNative() })) != 0i32 ||
        g_optCount != 4i32 ||
        g_optLog[0] != DARWIN_SOL_SOCKET || g_optLog[1] != DARWIN_SO_KEEPALIVE ||
        g_optLog[2] != DARWIN_IPPROTO_TCP || g_optLog[3] != DARWIN_TCP_KEEPALIVE ||
        g_optLog[4] != DARWIN_IPPROTO_TCP || g_optLog[5] != DARWIN_TCP_KEEPINTVL ||
        g_optLog[6] != DARWIN_IPPROTO_TCP || g_optLog[7] != DARWIN_TCP_KEEPCNT) {
        return 30i32
    }

    // std.net passes seconds under the Darwin SOCK_LINGER option number.
    let (level, linger) = netDarwinSockOptFromLinux(1i32, 13i32)
    if (level != DARWIN_SOL_SOCKET || linger != 0x1080i32) { return 51i32 }
    if (netPalSetSockOpt(40i32, NET_SOL_SOCKET, NET_SO_LINGER, saPtr, 8u32).isErr() ||
        g_lastOptName != 0x1080i32) { return 52i32 }
    g_lastOptName = 0i32
    if (netPalGetSockOpt(40i32, NET_SOL_SOCKET, NET_SO_LINGER, saPtr, lenPtr).isErr() ||
        g_lastOptName != 0x1080i32) { return 53i32 }

    // 8. getsockopt(SO_ERROR), getsockname, getpeername, shutdown, close
    var soErr = 0i32
    var soLen = 4u32
    if (netPalGetSockOpt(40i32, NET_SOL_SOCKET, NET_SO_ERROR,
        UInt64(unsafe { CPointer<Int32>(inout soErr).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt32>(inout soLen).toUIntNative() })).isErr() ||
        soErr != DARWIN_ECONNREFUSED) { return 31i32 }
    if (netPalGetSockName(40i32, saPtr, lenPtr).isErr() || g_getsocknameFd != 40i32) { return 32i32 }
    if (netPalGetPeerName(40i32, saPtr, lenPtr).isErr() || g_getpeernameFd != 40i32) { return 33i32 }
    if (netPalShutdown(40i32, NET_SHUT_RDWR).isErr() || g_shutdownFd != 40i32 || g_shutdownHow != 2i32) {
        return 34i32
    }
    if (netPalClose(40i32).isErr() || g_lastClosedFd != 40i32) { return 35i32 }

    // 9. netPalPoll: EINTR retry, POLLNVAL -> -SYS_EBADF, negative fd -> -SYS_EBADF, timeout conversion
    if (netPalPoll(-1i32, false, 0u64) != -SYS_EBADF) { return 36i32 }
    g_pollCalls = 0i32
    g_pollEintrOnce = true
    g_pollRevents = DARWIN_POLLIN
    g_pollRet = 1i32
    if (netPalPoll(40i32, false, 60_000_000_000u64) != 1i32 || g_pollCalls != 2i32 ||
        g_pollLastTimeout <= 0i32 || g_pollLastTimeout > 60_000i32 || g_pollLastEvents != (DARWIN_POLLIN | DARWIN_POLLERR | DARWIN_POLLHUP)) {
        return 37i32
    }
    // Wave 33 F2: a 30-day timeout exceeds poll's 2^31-1 ms limit, so the first expiry must poll again.
    g_pollCalls = 0i32
    g_pollExpireOnce = true
    if (netPalPoll(40i32, false, 2_592_000_000_000_000u64) != 1i32 || g_pollCalls != 2i32 ||
        g_pollLastTimeout != 0x7FFF_FFFFi32) { return 43i32 }
    // A timeout that fits in one wait still expires after one call.
    g_pollCalls = 0i32
    g_pollExpireOnce = true
    if (netPalPoll(40i32, false, 50_000u64) != 0i32 || g_pollCalls != 1i32 || g_pollLastTimeout != 1i32) { return 44i32 }
    g_pollRevents = DARWIN_POLLNVAL
    g_pollRet = 1i32
    if (netPalPoll(40i32, true, !0u64) != -SYS_EBADF || g_pollLastTimeout != -1i32 ||
        g_pollLastEvents != (DARWIN_POLLOUT | DARWIN_POLLERR | DARWIN_POLLHUP)) { return 38i32 }

    // 10. Errno / SockOpt / SockAddr conversion helpers
    if (netDarwinNormalizeSockErrno(DARWIN_EAGAIN) != SYS_EAGAIN ||
        netDarwinNormalizeSockErrno(DARWIN_EINPROGRESS) != 36i32 ||
        netDarwinNormalizeSockErrno(DARWIN_EALREADY) != 37i32 ||
        netDarwinNormalizeSockErrno(DARWIN_EISCONN) != 56i32 ||
        netDarwinNormalizeSockErrno(DARWIN_ECONNRESET) != 54i32 ||
        netDarwinNormalizeSockErrno(DARWIN_EPIPE) != 32i32) { return 39i32 }

    var linuxSa = VArray<UInt8, $32>(repeat: 0u8)
    var darwinSa = VArray<UInt8, $32>(repeat: 0u8)
    var backSa = VArray<UInt8, $32>(repeat: 0u8)
    let lPtr = UInt64(unsafe { CPointer<UInt8>(inout linuxSa).toUIntNative() })
    let dPtr = UInt64(unsafe { CPointer<UInt8>(inout darwinSa).toUIntNative() })
    let bPtr = UInt64(unsafe { CPointer<UInt8>(inout backSa).toUIntNative() })
    // IPv6 Linux (AF_INET6=10, port 0x1F90=8080, ::1) -> Darwin (sa_len=28, AF_INET6=30) -> Linux
    rawWriteU8(lPtr, 10u8); rawWriteU8(lPtr + 1u64, 0u8)
    rawWriteU8(lPtr + 2u64, 0x1Fu8); rawWriteU8(lPtr + 3u64, 0x90u8)
    rawWriteU8(lPtr + 23u64, 1u8)
    if (netDarwinSockAddrFromLinux(lPtr, 28u32, dPtr, 32u32) != 28u32 ||
        netDarwinSockAddrReadLen(dPtr) != 28u8 || netDarwinSockAddrReadFamily(dPtr) != 30u8 ||
        rawReadU8(dPtr + 2u64) != 0x1Fu8 || rawReadU8(dPtr + 3u64) != 0x90u8 ||
        rawReadU8(dPtr + 23u64) != 1u8) { return 40i32 }
    if (netDarwinSockAddrToLinux(dPtr, 28u32, bPtr, 32u32) != 28u32 ||
        rawReadU8(bPtr) != 10u8 || rawReadU8(bPtr + 1u64) != 0u8 ||
        rawReadU8(bPtr + 23u64) != 1u8) { return 41i32 }

    return g_fail
}
