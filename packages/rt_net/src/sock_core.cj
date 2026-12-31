// Layer 3e (`rt_net`) — Pure-Cangjie AIO Socket Core (TCP / UDP / Domain / Raw)
//
// Complete zero-C++ replacement for `libcangjie-aio.a`:
//   - `CJThread/src/aio/sock/src/sock.cpp`
//   - `CJThread/src/aio/tcpsock/src/{tcpsock_common,linux/tcpsock}.cpp`
//   - `CJThread/src/aio/udpsock/src/{udpsock_common,linux/udpsock}.cpp`
//   - `CJThread/src/aio/domainsock/src/{domainsock_common,linux/domainsock}.cpp`
//   - `CJThread/src/aio/rawsock/src/{rawsock_common,linux/rawsock}.cpp`
//
// Preserves 100% binary compatibility with `std.net` (`socket_ffi_cjnative.cj`):
//   - Handle bit packing: `(handleType << 38) | ((netType & 0x3F) << 32) | fd`
//   - Exact error codes (`ERRNO_SOCK_ARG_INVALID=0x100C0000` .. `ERRNO_SOCK_EAGAIN=0x100C0007`)
//   - Per-CJThread `coErrno` via `rt_sched.schedLiveCJThreadErrno{Get,Set}`
//   - Non-blocking I/O + `Schdfd` epoll/timer park & timeout handling
//
// Every function is `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`.

package rt_net

@When[os == "Windows"]
import rt_sys.{SYS_ETIMEDOUT, sysWsaMessageCode}
import rt_sys.{SYS_EINTR, SYS_EAGAIN, SYS_ENOENT}
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}
import rt_mem.{
    rawReadU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64
}
import rt_sched.{
    schedLiveCJThreadErrnoGet,
    schedLiveCJThreadErrnoSet,
    schedLiveNetpollCreate,
    schedLiveNetpollExit,
    schedLiveNetpollAdd,
    schedLiveNetpollDel,
    schedLiveNetpollWait,
    schedLiveSchdpollNotifyAdd,
    schedLiveSchdpollNotifyDel
}

// =============================================================================
// 1. Exact Error Codes, Net Types & Handle Bit Layout (`sock.h`, `sock_impl.h`)
// =============================================================================

public const ERRNO_SOCK_ARG_INVALID: Int32 = 0x100C0000i32
public const ERRNO_SOCK_NOT_SUPPORTED: Int32 = 0x100C0001i32
public const ERRNO_SOCK_NOT_REGISTERED: Int32 = 0x100C0002i32
public const ERRNO_SOCK_HANDLE_INVALID: Int32 = 0x100C0003i32
public const ERRNO_SOCK_FD_NUM_OVER_LIMIT: Int32 = 0x100C0004i32
public const ERRNO_SOCK_TIMEOUT: Int32 = 0x100C0005i32
public const ERRNO_SOCK_CREATE: Int32 = 0x100C0006i32
public const ERRNO_SOCK_EAGAIN: Int32 = 0x100C0007i32

// Linux ENOTCONN (`<asm-generic/errno.h>`) for transient peer disconnect on io_uring multishot accept.
const SOCK_LINUX_ENOTCONN: Int32 = 107i32

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func isWinTransientAcceptErr(e: Int32): Bool {
    // WSAECONNRESET (2054), WSAECONNABORTED (2053), ERROR_NETNAME_DELETED (64), WSAENOTCONN (2057)
    return e == 2054i32 || e == 2053i32 || e == 64i32 || e == 2057i32
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func isWinTransientAcceptErr(_: Int32): Bool { return false }

public const NET_TYPE_TCP: UInt32 = 0u32
public const NET_TYPE_UDP: UInt32 = 1u32
public const NET_TYPE_DOMAIN: UInt32 = 2u32
public const NET_TYPE_RAW: UInt32 = 3u32
public const NET_TYPE_BUTT: UInt32 = 4u32

public const SOCK_HANDLE_INIT: UInt32 = 0u32
public const SOCK_HANDLE_LISTENER: UInt32 = 1u32
public const SOCK_HANDLE_CONNECTION: UInt32 = 2u32
public const SOCK_HANDLE_BUTT: UInt32 = 3u32

public const SOCK_HANDLE_TYPE_SHIFT: UInt64 = 38u64
public const SOCK_NET_TYPE_SHIFT: UInt64 = 32u64
public const SOCK_FD_MASK: UInt64 = 0xFFFF_FFFFu64
public const SOCK_NET_TYPE_MASK: UInt64 = 0x3Fu64

const SOCK_NO_TIMEOUT: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

// Protocol registration bitmask (bits 0..3 for TCP/UDP/DOMAIN/RAW; auto-enabled on init or create)
public var g_netProtoInitMask: UInt32 = 0xFu32

// =============================================================================
// 2. Errno & Handle Bit-Packing Helpers
// =============================================================================

// `CJ_SockErrnoSet`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockErrnoSet(err: Int32): UInt64 {
    @When[os == "Windows"]
    let code = if (err == SYS_ETIMEDOUT) { ERRNO_SOCK_TIMEOUT }
        else if (err == NET_ECONNREFUSED) { 10061i32 }
        else if (err == NET_EAFNOSUPPORT) { 10047i32 }
        else { sysWsaMessageCode(err) }
    @When[os != "Windows"]
    let code = err
    return schedLiveCJThreadErrnoSet(code)
}

// `CJ_SockErrnoGet`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockErrnoGet(): Int32 {
    return schedLiveCJThreadErrnoGet()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netSockHandleMake(rawFd: UInt32, netType: UInt32, handleType: UInt32): Int64 {
    let v = (UInt64(handleType) << SOCK_HANDLE_TYPE_SHIFT) |
        ((UInt64(netType) & SOCK_NET_TYPE_MASK) << SOCK_NET_TYPE_SHIFT) |
        (UInt64(rawFd) & SOCK_FD_MASK)
    return Int64(v)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netSockFdGet(handle: Int64): Int32 {
    return Int32(UInt64(handle) & SOCK_FD_MASK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netSockNetTypeGet(handle: Int64): UInt32 {
    return UInt32((UInt64(handle) >> SOCK_NET_TYPE_SHIFT) & SOCK_NET_TYPE_MASK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netSockHandleTypeGet(handle: Int64): UInt32 {
    return UInt32(UInt64(handle) >> SOCK_HANDLE_TYPE_SHIFT)
}

// `CJ_SockStrToNetType` (`sock.cpp:59-83`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockStrToNetType(netStr: UInt64): UInt32 {
    if (netStr == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return NET_TYPE_BUTT
    }
    let b0 = rawReadU8(netStr)
    if (b0 == 116u8) {
        // "tcp"
        if (rawReadU8(netStr + 1u64) == 99u8 &&
            rawReadU8(netStr + 2u64) == 112u8 &&
            rawReadU8(netStr + 3u64) == 0u8) {
            return NET_TYPE_TCP
        }
    } else if (b0 == 117u8) {
        // "udp"
        if (rawReadU8(netStr + 1u64) == 100u8 &&
            rawReadU8(netStr + 2u64) == 112u8 &&
            rawReadU8(netStr + 3u64) == 0u8) {
            return NET_TYPE_UDP
        }
    } else if (b0 == 114u8) {
        // "raw"
        if (rawReadU8(netStr + 1u64) == 97u8 &&
            rawReadU8(netStr + 2u64) == 119u8 &&
            rawReadU8(netStr + 3u64) == 0u8) {
            return NET_TYPE_RAW
        }
    } else if (b0 == 100u8) {
        // "domain"
        if (rawReadU8(netStr + 1u64) == 111u8 &&
            rawReadU8(netStr + 2u64) == 109u8 &&
            rawReadU8(netStr + 3u64) == 97u8 &&
            rawReadU8(netStr + 4u64) == 105u8 &&
            rawReadU8(netStr + 5u64) == 110u8 &&
            rawReadU8(netStr + 6u64) == 0u8) {
            return NET_TYPE_DOMAIN
        }
    }
    let _ = netSockErrnoSet(ERRNO_SOCK_NOT_SUPPORTED)
    return NET_TYPE_BUTT
}

// `CJ_SockHandleParse` (`sock.cpp:111-128`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockHandleParse(
    sock: Int64,
    expect: Int32,
    outNetTypePtr: UInt64,
    outFdPtr: UInt64
): Int32 {
    if (sock < 0) {
        let _ = netSockErrnoSet(ERRNO_SOCK_HANDLE_INVALID)
        return -1i32
    }
    let nType = netSockNetTypeGet(sock)
    if (nType >= NET_TYPE_BUTT) {
        let _ = netSockErrnoSet(ERRNO_SOCK_HANDLE_INVALID)
        return -1i32
    }
    if (UInt32(expect) != SOCK_HANDLE_BUTT && netSockHandleTypeGet(sock) != UInt32(expect)) {
        let _ = netSockErrnoSet(ERRNO_SOCK_HANDLE_INVALID)
        return -1i32
    }
    if (outNetTypePtr != 0u64) { rawWriteU32(outNetTypePtr, nType) }
    if (outFdPtr != 0u64) { rawWriteU32(outFdPtr, UInt32(netSockFdGet(sock))) }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func mapWaitErr(err: Int32): Int32 {
    if (err == ERRNO_SCHDFD_TIMEOUT) { return ERRNO_SOCK_TIMEOUT }
    return err
}

// =============================================================================
// 3. Protocol Init Entrypoints (`CJ_MRT_{Tcp,Udp,Raw,Domain}sockInit`, `CJ_SockWinInit`)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netTcpsockInit(): Int32 {
    let _ = netSchdfdInit()
    g_netProtoInitMask = g_netProtoInitMask | (1u32 << NET_TYPE_TCP)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netUdpsockInit(): Int32 {
    let _ = netSchdfdInit()
    g_netProtoInitMask = g_netProtoInitMask | (1u32 << NET_TYPE_UDP)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netRawsockInit(): Int32 {
    let _ = netSchdfdInit()
    g_netProtoInitMask = g_netProtoInitMask | (1u32 << NET_TYPE_RAW)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netDomainsockInit(): Int32 {
    let _ = netSchdfdInit()
    g_netProtoInitMask = g_netProtoInitMask | (1u32 << NET_TYPE_DOMAIN)
    return 0i32
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockWinInit(): UInt64 {
    return 0u64
}

// =============================================================================
// 4. Socket Creation, Bind, Listen, Accept, Connect, Disconnect, Close, Shutdown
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

// =============================================================================
// 5. Stream & Datagram I/O (Send/Recv/Sendto/Recvfrom + NonBlock + Wait)
// =============================================================================

// `CJ_MRT_SockSendTimeout`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockSendTimeout(
    sock: Int64,
    buf: UInt64,
    len: UInt32,
    flags: Int32,
    timeoutNs: UInt64
): Int32 {
    if (buf == 0u64 || len == 0u32) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let lk = netSchdfdLock(rawFd, SCHDFD_EV_WRITE)
    if (lk != 0i32) { let _ = netSockErrnoSet(lk); return -1i32 }
    let ddl = fdDeadline(timeoutNs)
    while (true) {
        @When[os == "Windows"]
        let r = winTransfer(rawFd, IO_WRITE, buf, UInt64(len), flags, 0u64, 0u64, fdRemaining(ddl))
        @When[os != "Windows"]
        let r = netPalSendto(rawFd, buf, UInt64(len), flags, 0u64, 0u32)
        if (r.isOk()) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            return r.valI32()
        }
        let e = r.errno()
        if (e == SYS_EINTR) {
            if (timeoutNs != SOCK_NO_TIMEOUT && fdRemaining(ddl) == 0u64) {
                let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
                let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
                return -1i32
            }
            continue
        }
        if (e != SYS_EAGAIN) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(e)
            return -1i32
        }
        let rem = fdRemaining(ddl)
        if (timeoutNs != SOCK_NO_TIMEOUT && rem == 0u64) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
            return -1i32
        }
        let result = socketCompletion(rawFd, IO_WRITE, buf, UInt64(len), flags, rem)
        if (result != IO_FALLBACK) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            if (result >= 0i32) { return result }
            let _ = netSockErrnoSet(mapWaitErr(-result))
            return -1
        }
        let wErr = if (timeoutNs == SOCK_NO_TIMEOUT) {
            netSchdfdWaitInlock(rawFd, SCHDFD_EV_WRITE)
        } else {
            netSchdfdWaitInlockTimeout(rawFd, SCHDFD_EV_WRITE, fdRemaining(ddl))
        }
        if (wErr != 0i32) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(mapWaitErr(wErr))
            return -1i32
        }
    }
    let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
    return -1i32
}

// `CJ_MRT_SockSend`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockSend(sock: Int64, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    return netSockSendTimeout(sock, buf, len, flags, SOCK_NO_TIMEOUT)
}

// `CJ_MRT_SockSendNonBlock`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockSendNonBlock(sock: Int64, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    if (buf == 0u64 || len == 0u32) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    // The split API has no direction lock. Keep one generation pinned
    // across SQ publication, CQ consumption and any sendto fallback.
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    let result = sendNonBlockPinned(rawFd, netType, buf, len, flags)
    schdfdDropRef(entry)
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sendNonBlockPinned(rawFd: Int32, netType: UInt32, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    if (netType == NET_TYPE_TCP && flags == 0i32 && hasStreamTable()) {
        let rc = flushWithSend(rawFd, buf, len)
        if (rc != IO_FALLBACK) {
            if (rc >= 0i32) { return rc }
            let _ = netSockErrnoSet(if (rc == -SYS_EAGAIN) { ERRNO_SOCK_EAGAIN } else { -rc })
            return -1i32
        }
    }
    while (true) {
        let r = netPalSendto(rawFd, buf, UInt64(len), flags | NET_MSG_DONTWAIT, 0u64, 0u32)
        if (r.isOk()) { return r.valI32() }
        let e = r.errno()
        if (e == SYS_EINTR) { continue }
        if (e == SYS_EAGAIN) {
            let _ = netSockErrnoSet(ERRNO_SOCK_EAGAIN)
        } else {
            let _ = netSockErrnoSet(e)
        }
        return -1i32
    }
    return -1i32
}

// `CJ_MRT_SockWaitSendTimeout`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockWaitSendTimeout(sock: Int64, timeoutNs: UInt64): Int32 {
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let wErr = if (timeoutNs == SOCK_NO_TIMEOUT) {
        netSchdfdWait(rawFd, SCHDFD_EV_WRITE)
    } else {
        netSchdfdWaitTimeout(rawFd, SCHDFD_EV_WRITE, timeoutNs)
    }
    if (wErr != 0i32) {
        let _ = netSockErrnoSet(mapWaitErr(wErr))
        return -1i32
    }
    return 0i32
}

// `CJ_MRT_SockWaitSend`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockWaitSend(sock: Int64): Int32 {
    return netSockWaitSendTimeout(sock, SOCK_NO_TIMEOUT)
}

// `CJ_MRT_SockRecvTimeout`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockRecvTimeout(
    sock: Int64,
    buf: UInt64,
    len: UInt32,
    flags: Int32,
    timeoutNs: UInt64
): Int32 {
    if (buf == 0u64 || len == 0u32) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    @When[os == "Linux" && env != "android" && env != "ohos"]
    let epollTcp = netType == NET_TYPE_TCP && !hasStreamTable() && workerRing() == 0u64
    @When[os != "Linux" || env == "android" || env == "ohos"]
    let epollTcp = false
    if (epollTcp) {
        // The blocking ABI owns a stable native window for the whole
        // operation. Never retain a split nonblocking caller's buffer.
        let ddl = fdDeadline(timeoutNs)
        let entry = getSchdfdEntry(rawFd, false)
        let lock = schdfdLockEntry(entry, SCHDFD_EV_READ)
        if (lock != 0i32) { let _ = netSockErrnoSet(lock); return -1i32 }
        let result = recvUntil(entry, rawFd, buf, len, flags, ddl)
        let _ = schdfdUnlockEntry(entry, SCHDFD_EV_READ)
        if (result >= 0i32) { return result }
        let _ = netSockErrnoSet(-result)
        return -1i32
    }
    let lk = netSchdfdLock(rawFd, SCHDFD_EV_READ)
    if (lk != 0i32) { let _ = netSockErrnoSet(lk); return -1i32 }
    let ddl = fdDeadline(timeoutNs)
    while (true) {
        // A previous split read may have prefetched part of this stream.
        if (netType == NET_TYPE_TCP) {
            let shot = streamRead(rawFd, IO_READ, buf, len, flags, false)
            if (shot != IO_FALLBACK) {
                if (shot >= 0i32) {
                    let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
                    return shot
                }
                let err = if (shot == -SYS_EAGAIN) { streamWait(rawFd, fdRemaining(ddl), false) } else { -shot }
                if (err == 0i32 || err == IO_FALLBACK) { continue }
                let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
                let _ = netSockErrnoSet(mapWaitErr(err))
                return -1i32
            }
        }
        @When[os == "Windows"]
        let r = winTransfer(rawFd, IO_READ, buf, UInt64(len), flags, 0u64, 0u64, fdRemaining(ddl))
        @When[os != "Windows"]
        let r = netPalRecvfrom(rawFd, buf, UInt64(len), flags, 0u64, 0u64)
        if (r.isOk()) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            return r.valI32()
        }
        let e = r.errno()
        if (e == SYS_EINTR) {
            if (timeoutNs != SOCK_NO_TIMEOUT && fdRemaining(ddl) == 0u64) {
                let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
                let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
                return -1i32
            }
            continue
        }
        if (e != SYS_EAGAIN) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(e)
            return -1i32
        }
        let rem = fdRemaining(ddl)
        if (timeoutNs != SOCK_NO_TIMEOUT && rem == 0u64) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
            return -1i32
        }
        let result = socketCompletion(rawFd, IO_READ, buf, UInt64(len), flags, rem)
        if (result != IO_FALLBACK) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            if (result >= 0i32) { return result }
            let _ = netSockErrnoSet(mapWaitErr(-result))
            return -1
        }
        let wErr = if (timeoutNs == SOCK_NO_TIMEOUT) {
            netSchdfdWaitInlock(rawFd, SCHDFD_EV_READ)
        } else {
            netSchdfdWaitInlockTimeout(rawFd, SCHDFD_EV_READ, fdRemaining(ddl))
        }
        if (wErr != 0i32) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(mapWaitErr(wErr))
            return -1i32
        }
    }
    let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
    return -1i32
}

// `CJ_MRT_SockRecv`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockRecv(sock: Int64, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    return netSockRecvTimeout(sock, buf, len, flags, SOCK_NO_TIMEOUT)
}

// `CJ_MRT_SockRecvNonBlock`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockRecvNonBlock(sock: Int64, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    if (buf == 0u64 || len == 0u32) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    let result = recvNonBlockPinned(rawFd, netType, buf, len, flags)
    schdfdDropRef(entry)
    return result
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func recvNonBlockPinned(rawFd: Int32, netType: UInt32, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    if (netType == NET_TYPE_TCP) {
        let shot = streamRead(rawFd, IO_READ, buf, len, flags, true)
        if (shot != IO_FALLBACK) {
            if (shot >= 0i32) { return shot }
            let _ = netSockErrnoSet(if (shot == -SYS_EAGAIN) { ERRNO_SOCK_EAGAIN } else { -shot })
            return -1i32
        }
    }
    let result = recvNow(rawFd, buf, len, flags)
    if (result >= 0i32) { return result }
    if (result == -SYS_EAGAIN && netType == NET_TYPE_TCP) { noteReadMiss(rawFd, flags) }
    let _ = netSockErrnoSet(if (result == -SYS_EAGAIN) { ERRNO_SOCK_EAGAIN } else { -result })
    return -1i32
}

// Return byte count (including EOF) or a negative errno. No intermediate
// writes to task-local errno while a blocking receive retries.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func recvNow(fd: Int32, buf: UInt64, len: UInt32, flags: Int32): Int32 {
    while (true) {
        let r = netPalRecvfrom(fd, buf, UInt64(len), flags | NET_MSG_DONTWAIT, 0u64, 0u64)
        if (r.isOk()) { return r.valI32() }
        if (r.errno() != SYS_EINTR) { return -r.errno() }
    }
    return -SYS_EINTR
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func recvUntil(entry: UInt64, fd: Int32, buf: UInt64, len: UInt32, flags: Int32, ddl: UInt64): Int32 {
    while (true) {
        let result = recvNow(fd, buf, len, flags)
        if (result != -SYS_EAGAIN) { return result }
        let err = waitLocked(entry, fd, SCHDFD_EV_READ, fdRemaining(ddl), ddl)
        if (err != 0i32) { return -mapWaitErr(err) }
    }
    return -ERRNO_SOCK_TIMEOUT
}

// `CJ_MRT_SockWaitRecvTimeout`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockWaitRecvTimeout(sock: Int64, timeoutNs: UInt64): Int32 {
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    // A readiness poll cannot see bytes already selected by multishot.
    if (netType == NET_TYPE_TCP && hasStreamTable()) {
        let entry = getSchdfdEntry(rawFd, false)
        let lk = schdfdLockEntry(entry, SCHDFD_EV_READ)
        if (lk != 0i32) { let _ = netSockErrnoSet(lk); return -1i32 }
        let rc = streamWait(rawFd, timeoutNs, true)
        let err = if (rc == IO_FALLBACK) {
            schdfdWaitCore(entry, rawFd, SCHDFD_EV_READ, timeoutNs)
        } else { rc }
        let _ = schdfdUnlockEntry(entry, SCHDFD_EV_READ)
        if (err == 0i32) { return 0i32 }
        let _ = netSockErrnoSet(mapWaitErr(err))
        return -1i32
    }
    let wErr = if (timeoutNs == SOCK_NO_TIMEOUT) {
        netSchdfdWait(rawFd, SCHDFD_EV_READ)
    } else {
        netSchdfdWaitTimeout(rawFd, SCHDFD_EV_READ, timeoutNs)
    }
    if (wErr != 0i32) {
        let _ = netSockErrnoSet(mapWaitErr(wErr))
        return -1i32
    }
    return 0i32
}

// `CJ_MRT_SockWaitRecv`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockWaitRecv(sock: Int64): Int32 {
    return netSockWaitRecvTimeout(sock, SOCK_NO_TIMEOUT)
}

// `CJ_SockSendtoTimeout`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockSendtoTimeout(
    sock: Int64,
    buf: UInt64,
    len: UInt32,
    flags: Int32,
    toAddrPtr: UInt64,
    timeoutNs: UInt64
): Int32 {
    if (buf == 0u64 || toAddrPtr == 0u64 || rawReadU64(toAddrPtr) == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    if (netType == NET_TYPE_TCP) {
        let _ = netSockErrnoSet(ERRNO_SOCK_NOT_REGISTERED)
        return -1i32
    }
    let saPtr = rawReadU64(toAddrPtr)
    let saLen = rawReadU32(toAddrPtr + 8u64)
    let lk = netSchdfdLock(rawFd, SCHDFD_EV_WRITE)
    if (lk != 0i32) { let _ = netSockErrnoSet(lk); return -1i32 }
    let ddl = fdDeadline(timeoutNs)
    while (true) {
        @When[os == "Windows"]
        let r = winTransfer(rawFd, IO_WRITE, buf, UInt64(len), flags, saPtr, UInt64(saLen), fdRemaining(ddl))
        @When[os != "Windows"]
        let r = netPalSendto(rawFd, buf, UInt64(len), flags, saPtr, saLen)
        if (r.isOk()) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            return r.valI32()
        }
        let e = r.errno()
        if (e == SYS_EINTR) {
            if (timeoutNs != SOCK_NO_TIMEOUT && fdRemaining(ddl) == 0u64) {
                let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
                let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
                return -1i32
            }
            continue
        }
        if (e != SYS_EAGAIN) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(e)
            return -1i32
        }
        let rem = fdRemaining(ddl)
        if (timeoutNs != SOCK_NO_TIMEOUT && rem == 0u64) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
            return -1i32
        }
        let wErr = if (timeoutNs == SOCK_NO_TIMEOUT) {
            netSchdfdWaitInlock(rawFd, SCHDFD_EV_WRITE)
        } else {
            netSchdfdWaitInlockTimeout(rawFd, SCHDFD_EV_WRITE, rem)
        }
        if (wErr != 0i32) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
            let _ = netSockErrnoSet(mapWaitErr(wErr))
            return -1i32
        }
    }
    let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_WRITE)
    return -1i32
}

// `CJ_MRT_SockSendto`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockSendto(
    sock: Int64,
    buf: UInt64,
    len: UInt32,
    flags: Int32,
    toAddrPtr: UInt64
): Int32 {
    return netSockSendtoTimeout(sock, buf, len, flags, toAddrPtr, SOCK_NO_TIMEOUT)
}

// `CJ_MRT_SockSendtoNonBlock`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockSendtoNonBlock(
    sock: Int64,
    buf: UInt64,
    len: UInt32,
    flags: Int32,
    toAddrPtr: UInt64
): Int32 {
    if (buf == 0u64 || toAddrPtr == 0u64 || rawReadU64(toAddrPtr) == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let saPtr = rawReadU64(toAddrPtr)
    let saLen = rawReadU32(toAddrPtr + 8u64)
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    var result: Int32 = -1i32
    while (true) {
        let r = netPalSendto(rawFd, buf, UInt64(len), flags | NET_MSG_DONTWAIT, saPtr, saLen)
        if (r.isOk()) { result = r.valI32(); break }
        let e = r.errno()
        if (e == SYS_EINTR) { continue }
        let _ = netSockErrnoSet(if (e == SYS_EAGAIN) { ERRNO_SOCK_EAGAIN } else { e })
        break
    }
    schdfdDropRef(entry)
    return result
}

// `CJ_MRT_SockRecvfromTimeout`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockRecvfromTimeout(
    sock: Int64,
    buf: UInt64,
    len: UInt32,
    flags: Int32,
    fromAddrPtr: UInt64,
    timeoutNs: UInt64
): Int32 {
    if (buf == 0u64 || len == 0u32) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    var dummyLen: UInt32 = 0u32
    let saPtr = if (fromAddrPtr != 0u64 && rawReadU64(fromAddrPtr) != 0u64) {
        rawReadU64(fromAddrPtr)
    } else {
        0u64
    }
    let saLenPtr = if (saPtr != 0u64) {
        fromAddrPtr + 8u64
    } else {
        UInt64(unsafe { CPointer<UInt8>(inout dummyLen).toUIntNative() })
    }

    let lk = netSchdfdLock(rawFd, SCHDFD_EV_READ)
    if (lk != 0i32) { let _ = netSockErrnoSet(lk); return -1i32 }
    let ddl = fdDeadline(timeoutNs)
    while (true) {
        @When[os == "Windows"]
        let r = winTransfer(rawFd, IO_READ, buf, UInt64(len), flags, saPtr, saLenPtr, fdRemaining(ddl))
        @When[os != "Windows"]
        let r = netPalRecvfrom(rawFd, buf, UInt64(len), flags, saPtr, saLenPtr)
        if (r.isOk()) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            return r.valI32()
        }
        let e = r.errno()
        if (e == SYS_EINTR) {
            if (timeoutNs != SOCK_NO_TIMEOUT && fdRemaining(ddl) == 0u64) {
                let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
                let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
                return -1i32
            }
            continue
        }
        if (e != SYS_EAGAIN) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(e)
            return -1i32
        }
        let rem = fdRemaining(ddl)
        if (timeoutNs != SOCK_NO_TIMEOUT && rem == 0u64) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(ERRNO_SOCK_TIMEOUT)
            return -1i32
        }
        let wErr = if (timeoutNs == SOCK_NO_TIMEOUT) {
            netSchdfdWaitInlock(rawFd, SCHDFD_EV_READ)
        } else {
            netSchdfdWaitInlockTimeout(rawFd, SCHDFD_EV_READ, rem)
        }
        if (wErr != 0i32) {
            let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
            let _ = netSockErrnoSet(mapWaitErr(wErr))
            return -1i32
        }
    }
    let _ = netSchdfdUnlock(rawFd, SCHDFD_EV_READ)
    return -1i32
}

// `CJ_SockRecvfrom`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockRecvfrom(
    sock: Int64,
    buf: UInt64,
    len: UInt32,
    flags: Int32,
    fromAddrPtr: UInt64
): Int32 {
    return netSockRecvfromTimeout(sock, buf, len, flags, fromAddrPtr, SOCK_NO_TIMEOUT)
}

// `CJ_MRT_SockRecvfromNonBlock`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockRecvfromNonBlock(
    sock: Int64,
    buf: UInt64,
    len: UInt32,
    flags: Int32,
    fromAddrPtr: UInt64
): Int32 {
    if (buf == 0u64 || len == 0u32) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    var dummyLen: UInt32 = 0u32
    let saPtr = if (fromAddrPtr != 0u64 && rawReadU64(fromAddrPtr) != 0u64) {
        rawReadU64(fromAddrPtr)
    } else {
        0u64
    }
    let saLenPtr = if (saPtr != 0u64) {
        fromAddrPtr + 8u64
    } else {
        UInt64(unsafe { CPointer<UInt8>(inout dummyLen).toUIntNative() })
    }
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    var result: Int32 = -1i32
    while (true) {
        let r = netPalRecvfrom(rawFd, buf, UInt64(len), flags | NET_MSG_DONTWAIT, saPtr, saLenPtr)
        if (r.isOk()) { result = r.valI32(); break }
        let e = r.errno()
        if (e == SYS_EINTR) { continue }
        let _ = netSockErrnoSet(if (e == SYS_EAGAIN) { ERRNO_SOCK_EAGAIN } else { e })
        break
    }
    schdfdDropRef(entry)
    return result
}

// =============================================================================
// 6. KeepAlive, Local/Peer Address, Socket Options & Netpoll Wrappers
// =============================================================================

// `CJ_SockKeepAliveSet`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockKeepAliveSet(sock: Int64, cfgPtr: UInt64): Int32 {
    if (cfgPtr == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    if (netType != NET_TYPE_TCP) {
        let _ = netSockErrnoSet(ERRNO_SOCK_NOT_REGISTERED)
        return -1i32
    }
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    let err = netPalKeepAliveSet(rawFd, cfgPtr)
    schdfdDropRef(entry)
    if (err != 0i32) {
        let _ = netSockErrnoSet(err)
        return -1i32
    }
    return 0i32
}

// `CJ_MRT_SockLocalAddrGet`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockLocalAddrGet(sock: Int64, addrPtr: UInt64): Int32 {
    if (addrPtr == 0u64 || rawReadU64(addrPtr) == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    let r = netPalGetSockName(rawFd, rawReadU64(addrPtr), addrPtr + 8u64)
    schdfdDropRef(entry)
    if (r.isErr()) {
        let _ = netSockErrnoSet(r.errno())
        return -1i32
    }
    return 0i32
}

// `CJ_MRT_SockPeerAddrGet`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockPeerAddrGet(sock: Int64, addrPtr: UInt64): Int32 {
    if (addrPtr == 0u64 || rawReadU64(addrPtr) == 0u64) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    let r = netPalGetPeerName(rawFd, rawReadU64(addrPtr), addrPtr + 8u64)
    schdfdDropRef(entry)
    if (r.isErr()) {
        let _ = netSockErrnoSet(r.errno())
        return -1i32
    }
    return 0i32
}

// `CJ_SockOptionSet`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockOptionSet(
    sock: Int64,
    level: Int32,
    optname: Int32,
    optval: UInt64,
    optlen: Int32
): Int32 {
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    let r = netPalSetSockOpt(rawFd, level, optname, optval, UInt32(optlen))
    schdfdDropRef(entry)
    if (r.isErr()) {
        let _ = netSockErrnoSet(r.errno())
        return -1i32
    }
    return 0i32
}

// `CJ_SockOptionGet`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockOptionGet(
    sock: Int64,
    level: Int32,
    optname: Int32,
    optval: UInt64,
    optlenPtr: UInt64
): Int32 {
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_BUTT),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) { let _ = netSockErrnoSet(pin); return -1i32 }
    let r = netPalGetSockOpt(rawFd, level, optname, optval, optlenPtr)
    schdfdDropRef(entry)
    if (r.isErr()) {
        let _ = netSockErrnoSet(r.errno())
        return -1i32
    }
    return 0i32
}

// Netpoll / Notify direct exports (mirroring `NetPoll*` / `CJ_Netpoll*` surface)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollCreate(): UInt64 {
    return schedLiveNetpollCreate()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollExit(npfd: UInt64): UInt64 {
    return schedLiveNetpollExit(npfd)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollAdd(npfd: UInt64, fd: Int32, data: UInt64, events: UInt32): Int32 {
    return schedLiveNetpollAdd(npfd, fd, data, events)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollDel(npfd: UInt64, fd: Int32): Int32 {
    return schedLiveNetpollDel(npfd, fd)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollWait(npfd: UInt64, eventsAddr: UInt64, maxEvents: Int32, timeoutMs: Int32): Int32 {
    if (timeoutMs == 0i32) { return schedLiveNetpollWait(npfd, eventsAddr, maxEvents, timeoutMs) }
    let tok = syncEnterSaferegion()
    let rc = schedLiveNetpollWait(npfd, eventsAddr, maxEvents, timeoutMs)
    syncLeaveSaferegion(tok)
    return rc
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollNotifyAdd(fd: Int32, events: Int32, fnPtr: UInt64, arg: UInt64): UInt64 {
    return schedLiveSchdpollNotifyAdd(fd, events, fnPtr, arg)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollNotifyDel(fd: Int32, pd: UInt64): Int32 {
    return schedLiveSchdpollNotifyDel(fd, pd)
}

// Raw fd, borrowed spans. Never park or retain either pointer. A short
// result counts bytes across both spans, starting with the first.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockWritevNonBlock(fd: Int32, ptr1: UInt64, len1: UInt32, ptr2: UInt64, len2: UInt32): Int32 {
    if ((len1 != 0u32 && ptr1 == 0u64) || (len2 != 0u32 && ptr2 == 0u64) || (len1 | len2) == 0u32) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    let entry = getSchdfdEntry(fd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) {
        let _ = netSockErrnoSet(pin)
        return -1i32
    }
    var result: Int32 = -1i32
    while (true) {
        let r = netPalWritev(fd, ptr1, len1, ptr2, len2)
        if (r.isOk()) { result = r.valI32(); break }
        let e = r.errno()
        if (e == SYS_EINTR) { continue }
        let _ = netSockErrnoSet(if (e == SYS_EAGAIN) { ERRNO_SOCK_EAGAIN } else { e })
        break
    }
    schdfdDropRef(entry)
    return result
}
