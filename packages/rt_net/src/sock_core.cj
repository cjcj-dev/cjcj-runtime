// Socket error codes, handle packing and protocol initialization used by `std.net`.
// 
// A handle is `(handleType << 38) | ((netType & 0x3F) << 32) | fd`. Errors are stored in
// the calling CJThread.

package rt_net

@When[os == "Windows"]
import rt_sys.{SYS_ETIMEDOUT, sysWsaMessageCode}
import rt_mem.{rawReadU8, rawWriteU32}
import rt_sched.{schedLiveCJThreadErrnoGet, schedLiveCJThreadErrnoSet}

// =============================================================================
// Exact Error Codes, Net Types & Handle Bit Layout (`sock.h`, `sock_impl.h`)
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
// Errno & Handle Bit-Packing Helpers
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
// Protocol Init Entrypoints (`CJ_MRT_{Tcp,Udp,Raw,Domain}sockInit`, `CJ_SockWinInit`)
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
