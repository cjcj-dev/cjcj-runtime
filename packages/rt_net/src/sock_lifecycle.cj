// Socket creation, bind, listen, accept, connect, shutdown and close.

package rt_net

import rt_sys.{SYS_EAGAIN, SYS_ENOENT}
import rt_mem.{rawReadU32, rawReadU64}

// =============================================================================
// Socket Creation, Bind, Listen, Accept, Connect, Disconnect, Close, Shutdown
// =============================================================================

// `CJ_MRT_SockCreate` (`sock.cpp:130-170`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockCreate(domain: Int32, sockType: Int32, protocol: Int32, netStr: UInt64): Int64 {
    let netType = netSockStrToNetType(netStr)
    if (netType >= NET_TYPE_BUTT) { return -1 }

    // Validate protocol-specific socket types (matches tcpsock/udpsock/domainsock_common.cpp)
    if (netType == NET_TYPE_TCP && sockType != NET_SOCK_STREAM) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1
    }
    if (netType == NET_TYPE_UDP && sockType != NET_SOCK_DGRAM) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1
    }
    if (netType == NET_TYPE_DOMAIN && (domain != NET_AF_UNIX || (sockType != NET_SOCK_STREAM && sockType != NET_SOCK_DGRAM))) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1
    }

    let r = netPalCreateSocket(domain, sockType, protocol)
    if (r.isErr()) {
        let _ = netSockErrnoSet(r.errno())
        return -1
    }
    let rawFd = r.valI32()
    let regErr = if (netType == NET_TYPE_UDP) {
        netSchdfdRegisterAndNetpollAdd(rawFd)
    } else {
        netSchdfdRegister(rawFd)
    }
    if (regErr != 0i32) {
        let _ = netPalClose(rawFd)
        let _ = netSockErrnoSet(regErr)
        return -1
    }

    let handleType = if (sockType == NET_SOCK_STREAM) { SOCK_HANDLE_INIT } else { SOCK_HANDLE_CONNECTION }
    return netSockHandleMake(UInt32(rawFd), netType, handleType)
}

// `CJ_MRT_SockBind` (`sock.cpp:172-211`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockBind(sock: Int64, addrPtr: UInt64, backlog: Int32): Int64 {
    if (addrPtr == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1
    }
    let saPtr = rawReadU64(addrPtr)
    let saLen = rawReadU32(addrPtr + 8u64)
    if (saPtr == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1
    }

    let handleType = if (netSockHandleTypeGet(sock) == SOCK_HANDLE_CONNECTION) {
        SOCK_HANDLE_CONNECTION
    } else {
        SOCK_HANDLE_LISTENER
    }

    if (netType == NET_TYPE_TCP) {
        let lk = netSchdfdLock(rawFd, SCHDFD_EV_READ)
        if (lk != 0i32) { let _ = netSockErrnoSet(lk); return -1 }
        let br = netPalBind(rawFd, saPtr, saLen)
        if (br.isErr()) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(br.errno())
            return -1
        }
        let lr = netPalListen(rawFd, backlog)
        if (lr.isErr()) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(lr.errno())
            return -1
        }
        let np = netSchdfdNetpollAdd(rawFd)
        let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
        if (np != 0i32) { let _ = netSockErrnoSet(np); return -1 }
    } else if (netType == NET_TYPE_DOMAIN) {
        let lk = netSchdfdLock(rawFd, SCHDFD_EV_READ)
        if (lk != 0i32) { let _ = netSockErrnoSet(lk); return -1 }
        let br = netPalBind(rawFd, saPtr, saLen)
        if (br.isErr()) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(br.errno())
            return -1
        }
        var soType: Int32 = 0i32
        var optLen: UInt32 = 4u32
        let gr = netPalGetSockOpt(rawFd, NET_SOL_SOCKET, NET_SO_TYPE,
            UInt64(unsafe { CPointer<UInt8>(inout soType).toUIntNative() }),
            UInt64(unsafe { CPointer<UInt8>(inout optLen).toUIntNative() }))
        if (gr.isErr()) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(gr.errno())
            return -1
        }
        if (soType == NET_SOCK_STREAM) {
            let lr = netPalListen(rawFd, backlog)
            if (lr.isErr()) {
                let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
                let _ = netSockErrnoSet(lr.errno())
                return -1
            }
        }
        let np = netSchdfdNetpollAdd(rawFd)
        let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
        if (np != 0i32) { let _ = netSockErrnoSet(np); return -1 }
    } else {
        // UDP and RAW bind only (no listen)
        let entry = getSchdfdEntry(rawFd, false)
        let pin = schdfdPin(entry)
        if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1 }
        let br = netPalBind(rawFd, saPtr, saLen)
        schdfdDropRef(entry)
        if (br.isErr()) {
            let _ = netSockErrnoSet(br.errno())
            return -1
        }
    }

    return netSockHandleMake(UInt32(rawFd), netType, handleType)
}

// `CJ_MRT_SockListen` (`sock.cpp:213-243`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockListen(sock: Int64, backlog: Int32): Int64 {
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1
    }
    if (netType == NET_TYPE_UDP) {
        let _ = netSockErrnoSet(ERRNO_SOCK_NOT_REGISTERED)
        return -1
    }
    let lk = netSchdfdLock(rawFd, SCHDFD_EV_READ)
    if (lk != 0i32) {
        let _ = netSockErrnoSet(lk)
        return -1
    }
    let lr = netPalListen(rawFd, backlog)
    if (lr.isErr()) {
        let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
        let _ = netSockErrnoSet(lr.errno())
        return -1
    }
    let np = netSchdfdNetpollAdd(rawFd)
    let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
    if (np != 0i32) {
        let _ = netSockErrnoSet(np)
        return -1
    }
    return netSockHandleMake(UInt32(rawFd), netType, SOCK_HANDLE_LISTENER)
}

// `CJ_MRT_SockAcceptTimeout` (`sock.cpp:245-286`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockAcceptTimeout(sock: Int64, addrPtr: UInt64, timeoutNs: UInt64): Int64 {
    var netType: UInt32 = 0u32
    var inFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_LISTENER),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout inFd).toUIntNative() })) != 0i32) {
        return -1
    }
    if (netType == NET_TYPE_UDP) {
        let _ = netSockErrnoSet(ERRNO_SOCK_NOT_REGISTERED)
        return -1
    }

    var localStorage: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64) // 128B sockaddr_storage
    var localLen: UInt32 = NET_SOCKADDR_STORAGE_BYTES
    var saPtr: UInt64 = UInt64(unsafe { CPointer<UInt8>(inout localStorage).toUIntNative() })
    var saLenPtr: UInt64 = UInt64(unsafe { CPointer<UInt8>(inout localLen).toUIntNative() })
    if (addrPtr != 0u64 && rawReadU64(addrPtr) != 0u64) {
        saPtr = rawReadU64(addrPtr)
        saLenPtr = addrPtr + 8u64
    }

    let lk = netSchdfdLock(inFd, SCHDFD_EV_READ)
    if (lk != 0i32) {
        let _ = netSockErrnoSet(lk)
        return -1
    }

    let ddl = fdDeadline(timeoutNs)
    var outFd: Int32 = -1i32
    while (true) {
        if (netType == NET_TYPE_TCP) {
            let rem0 = fdRemaining(ddl)
            let shot = streamRead(inFd, IO_ACCEPT, 0u64, 0u32, 0i32, rem0 != 0u64)
            if (shot >= 0i32) {
                // Multishot accept cannot reuse a caller's sockaddr between CQEs.
                if (addrPtr != 0u64 && rawReadU64(addrPtr) != 0u64) {
                    let peer = netPalGetPeerName(shot, saPtr, saLenPtr)
                    if (peer.isErr()) {
                        let _ = netPalClose(shot)
                        if (peer.errno() == SOCK_LINUX_ENOTCONN) {
                            if (timeoutNs != SOCK_NO_TIMEOUT && fdRemaining(ddl) == 0u64) {
                                let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
                                let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
                                return -1
                            }
                            continue
                        }
                        let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
                        let _ = netSockErrnoSet(peer.errno())
                        return -1
                    }
                }
                outFd = shot
                break
            }
            if (shot != IO_FALLBACK) {
                let err = if (shot == -SYS_EAGAIN) { streamWait(inFd, fdRemaining(ddl), false) } else { -shot }
                if (err == 0i32 || err == IO_FALLBACK) { continue }
                let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
                let _ = netSockErrnoSet(mapWaitErr(err))
                return -1
            }
        }
        let r = netPalAccept4(inFd, saPtr, saLenPtr)
        if (r.isOk()) {
            outFd = r.valI32()
            break
        }
        let e = r.errno()
        if (e != SYS_EAGAIN) {
            if (isWinTransientAcceptErr(e)) {
                if (timeoutNs != SOCK_NO_TIMEOUT && fdRemaining(ddl) == 0u64) {
                    let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
                    let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
                    return -1
                }
                continue
            }
            let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(e)
            return -1
        }
        let rem = fdRemaining(ddl)
        if (timeoutNs != SOCK_NO_TIMEOUT && rem == 0u64) {
            let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
            return -1
        }
        @When[os == "Windows"]
        let result = winAccept(inFd, saPtr, saLenPtr, rem)
        @When[os != "Windows"]
        let result = socketCompletion(inFd, IO_ACCEPT, saPtr, saLenPtr, 0i32, rem)
        if (result != IO_FALLBACK) {
            if (result >= 0i32) { outFd = result; break }
            if (isWinTransientAcceptErr(-result)) {
                if (timeoutNs != SOCK_NO_TIMEOUT && fdRemaining(ddl) == 0u64) {
                    let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
                    let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
                    return -1
                }
                continue
            }
            let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(mapWaitErr(-result))
            return -1
        }
        let wErr = if (timeoutNs == SOCK_NO_TIMEOUT) {
            netSchdfdWaitInlock(inFd, SCHDFD_EV_READ)
        } else {
            netSchdfdWaitInlockTimeout(inFd, SCHDFD_EV_READ, fdRemaining(ddl))
        }
        if (wErr != 0i32) {
            let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(mapWaitErr(wErr))
            return -1
        }
    }
    let _ = netSchdfdUnlock(inFd, SCHDFD_EV_READ)

    let regErr = netSchdfdRegisterAndNetpollAdd(outFd)
    if (regErr != 0i32) {
        let _ = netPalClose(outFd)
        let _ = netSockErrnoSet(regErr)
        return -1
    }
    return netSockHandleMake(UInt32(outFd), netType, SOCK_HANDLE_CONNECTION)
}

// `CJ_MRT_SockAccept`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockAccept(sock: Int64, addrPtr: UInt64): Int64 {
    return netSockAcceptTimeout(sock, addrPtr, SOCK_NO_TIMEOUT)
}

// `CJ_MRT_SockConnectTimeout` (`sock.cpp:293-348`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockConnectTimeout(
    sock: Int64,
    localAddrPtr: UInt64,
    peerAddrPtr: UInt64,
    timeoutNs: UInt64
): Int64 {
    if (peerAddrPtr == 0u64 || rawReadU64(peerAddrPtr) == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1
    }
    var netType: UInt32 = 0u32
    var connFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout connFd).toUIntNative() })) != 0i32) {
        return -1
    }

    let peerSa = rawReadU64(peerAddrPtr)
    let peerLen = rawReadU32(peerAddrPtr + 8u64)

    if (netType == NET_TYPE_UDP) {
        if (localAddrPtr != 0u64 && rawReadU64(localAddrPtr) != 0u64) {
            let br = netPalBind(connFd, rawReadU64(localAddrPtr), rawReadU32(localAddrPtr + 8u64))
            if (br.isErr()) { let _ = netSockErrnoSet(br.errno()); return -1 }
        }
        let cr = netPalConnect(connFd, peerSa, peerLen)
        if (cr.isErr()) { let _ = netSockErrnoSet(cr.errno()); return -1 }
        return netSockHandleMake(UInt32(connFd), netType, SOCK_HANDLE_CONNECTION)
    }

    let lk = netSchdfdLock(connFd, SCHDFD_EV_WRITE)
    if (lk != 0i32) { let _ = netSockErrnoSet(lk); return -1 }

    if (localAddrPtr != 0u64 && rawReadU64(localAddrPtr) != 0u64) {
        let br = netPalBind(connFd, rawReadU64(localAddrPtr), rawReadU32(localAddrPtr + 8u64))
        if (br.isErr()) {
            let _ = netSchdfdUnlock(connFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(br.errno())
            return -1
        }
    }

    @When[os == "Windows"]
    let cr = winConnect(connFd, localAddrPtr != 0u64 && rawReadU64(localAddrPtr) != 0u64, peerSa, peerLen, timeoutNs)
    @When[os != "Windows"]
    let cr = netPalConnect(connFd, peerSa, peerLen)
    if (cr.isOk()) {
        let np = netSchdfdNetpollAdd(connFd)
        let _ = netSchdfdUnlock(connFd, SCHDFD_EV_WRITE)
        if (np != 0i32) { let _ = netSockErrnoSet(np); return -1 }
        return netSockHandleMake(UInt32(connFd), netType, SOCK_HANDLE_CONNECTION)
    }

    let cErr = cr.errno()
    if (cErr == NET_EINPROGRESS) {
        let np = netSchdfdNetpollAdd(connFd)
        if (np != 0i32) {
            let _ = netSchdfdUnlock(connFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(np)
            return -1
        }
        let wErr = if (timeoutNs == SOCK_NO_TIMEOUT) {
            netSchdfdWaitInlock(connFd, SCHDFD_EV_WRITE)
        } else {
            netSchdfdWaitInlockTimeout(connFd, SCHDFD_EV_WRITE, timeoutNs)
        }
        if (wErr != 0i32) {
            let _ = netSchdfdUnlock(connFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(mapWaitErr(wErr))
            return -1
        }
        var soErr: Int32 = 0i32
        var soLen: UInt32 = 4u32
        let gr = netPalGetSockOpt(connFd, NET_SOL_SOCKET, NET_SO_ERROR,
            UInt64(unsafe { CPointer<UInt8>(inout soErr).toUIntNative() }),
            UInt64(unsafe { CPointer<UInt8>(inout soLen).toUIntNative() }))
        let _ = netSchdfdUnlock(connFd, SCHDFD_EV_WRITE)
        if (gr.isErr()) { let _ = netSockErrnoSet(gr.errno()); return -1 }
        if (soErr != 0i32) { let _ = netSockErrnoSet(soErr); return -1 }
        return netSockHandleMake(UInt32(connFd), netType, SOCK_HANDLE_CONNECTION)
    }

    let _ = netSchdfdUnlock(connFd, SCHDFD_EV_WRITE)
    let _ = netSockErrnoSet(cErr)
    return -1
}

// `CJ_MRT_SockConnect`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockConnect(sock: Int64, localAddrPtr: UInt64, peerAddrPtr: UInt64): Int64 {
    return netSockConnectTimeout(sock, localAddrPtr, peerAddrPtr, SOCK_NO_TIMEOUT)
}

// `CJ_MRT_SockDisconnect` (`udpsock.cpp:17-37`: connect to AF_UNSPEC)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockDisconnect(sock: Int64, isIPv6: Bool): Int32 {
    let _ = isIPv6
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    var unspec: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64) // AF_UNSPEC == 0
    let uAddr = UInt64(unsafe { CPointer<UInt8>(inout unspec).toUIntNative() })
    let peerLen = netDisconnectAddrLen(uAddr, isIPv6)
    let r = netPalConnect(rawFd, uAddr, peerLen)
    if (r.isErr()) {
        // UDP disconnect via AF_UNSPEC may return EAFNOSUPPORT while succeeding;
        // domain DGRAM disconnect on Darwin may return ENOENT while succeeding.
        let e = r.errno()
        if (e != NET_EAFNOSUPPORT && !(netType == NET_TYPE_DOMAIN && e == SYS_ENOENT)) {
            let _ = netSockErrnoSet(e)
            return -1i32
        }
    }
    return 0i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netDisconnectAddrLen(uAddr: UInt64, isIPv6: Bool): UInt32 {
    let len: UInt32 = if (isIPv6) { 28u32 } else { 16u32 }
    netDarwinSockAddrWriteHeader(uAddr, UInt8(len), 0u8)
    return len
}

@When[os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netDisconnectAddrLen(_: UInt64, _: Bool): UInt32 {
    return NET_SOCKADDR_STORAGE_BYTES
}

// `CJ_MRT_SockClose`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockClose(sock: Int64): Int32 {
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    if (netSchdfdDeregister(rawFd) != 0i32) {
        // Only the caller that claimed LIVE -> BUSY may reset stream state
        // and close the descriptor after the last reference drains.
        let _ = netSockErrnoSet(9i32) // EBADF, as on Windows
        return -1i32
    }
    if (netType == NET_TYPE_TCP) { resetStreamHints(rawFd) }
    let cr = netPalClose(rawFd)
    if (cr.isErr()) {
        let _ = netSockErrnoSet(cr.errno())
        return -1i32
    }
    return 0i32
}

// `CJ_MRT_SockShutdown`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockShutdown(sock: Int64): Int32 {
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let entry = getSchdfdEntry(rawFd, false)
    let rc = schdfdPin(entry)
    if (rc != 0i32) { let _ = netSockErrnoSet(rc); return -1i32 }
    closeEntry(entry)
    let sr = netPalShutdown(rawFd, NET_SHUT_RDWR)
    schdfdDropRef(entry)
    if (sr.isErr()) {
        let _ = netSockErrnoSet(sr.errno())
        return -1i32
    }
    return 0i32
}
