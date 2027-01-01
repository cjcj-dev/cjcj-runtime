// Layer 3e (`rt_net`) — OS Socket PAL (`net_pal.cj`).
//
// Zero-C++, zero-libc direct Linux kernel socket syscalls (`x86_64` & `aarch64`)
// via `rt_sys.sysSyscall*`, with clean `@When[os == "macOS" || os == "iOS"]` (kqueue/POSIX)
// and `@When[os == "Windows"]` (Winsock2/WSAPoll/IOCP) PAL hooks.
//
// Every function is `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`.

package rt_net

import rt_sys.{
    SysResult,
    SYS_EINTR,
    SYS_EINVAL,
    sysClose
}
@When[os == "Linux" || env == "ohos"]
import rt_sys.{sysSyscall2, sysSyscall3, sysSyscall4, sysSyscall5, sysSyscall6}
@When[os == "Windows"]
import rt_sys.{WinPollFd, sysWsaPoll, sysWsaError, sysWsaMessageCode, sysSchedYield, SYS_EAGAIN, SYS_ETIMEDOUT, SYS_EIO}
@When[os == "Windows"]
import rt_mem.{atomicLoadAcquireU32, atomicStoreReleaseU32, atomicCasValU32}
@When[os == "Windows"]
import rt_sched.schedOnWorker
import rt_mem.rawReadU32
import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}
@When[os == "Linux" || env == "ohos"]
import rt_sys.{sysPoll1, POLLIN, POLLOUT, POLLRDHUP, POLLERR, POLLHUP}

// =============================================================================
// 1. Common POSIX / Linux Socket Constants & ABI Structs
// =============================================================================

public const NET_AF_UNSPEC: Int32 = 0i32
public const NET_AF_UNIX: Int32 = 1i32
public const NET_AF_INET: Int32 = 2i32
@When[os == "Windows"]
public const NET_AF_INET6: Int32 = 23i32
@When[os == "macOS" || os == "iOS"]
public const NET_AF_INET6: Int32 = 30i32
@When[os != "Windows" && os != "macOS" && os != "iOS"]
public const NET_AF_INET6: Int32 = 10i32

public const NET_SOCK_STREAM: Int32 = 1i32
public const NET_SOCK_DGRAM: Int32 = 2i32
public const NET_SOCK_RAW: Int32 = 3i32

@When[os != "macOS" && os != "iOS"]
public const NET_SOCK_NONBLOCK: Int32 = 0x800i32
@When[os != "macOS" && os != "iOS"]
public const NET_SOCK_CLOEXEC: Int32 = 0x80000i32
@When[os == "macOS" || os == "iOS"]
public const NET_SOCK_NONBLOCK: Int32 = 0i32
@When[os == "macOS" || os == "iOS"]
public const NET_SOCK_CLOEXEC: Int32 = 0i32

public const NET_SOL_TCP: Int32 = 6i32
public const NET_TCP_NODELAY: Int32 = 1i32

@When[os != "Windows" && os != "macOS" && os != "iOS"]
public const NET_SOL_SOCKET: Int32 = 1i32
@When[os != "Windows" && os != "macOS" && os != "iOS"]
public const NET_SO_REUSEADDR: Int32 = 2i32
@When[os != "Windows" && os != "macOS" && os != "iOS"]
public const NET_SO_TYPE: Int32 = 3i32
@When[os != "Windows" && os != "macOS" && os != "iOS"]
public const NET_SO_ERROR: Int32 = 4i32
@When[os != "Windows" && os != "macOS" && os != "iOS"]
public const NET_SO_KEEPALIVE: Int32 = 9i32

@When[os != "macOS" && os != "iOS"]
public const NET_SO_SNDBUF: Int32 = 7i32
@When[os != "macOS" && os != "iOS"]
public const NET_SO_RCVBUF: Int32 = 8i32
@When[os != "macOS" && os != "iOS"]
public const NET_SO_LINGER: Int32 = 13i32
@When[os != "macOS" && os != "iOS"]
public const NET_SO_REUSEPORT: Int32 = 15i32
@When[os != "macOS" && os != "iOS"]
public const NET_TCP_KEEPIDLE: Int32 = 4i32
@When[os != "macOS" && os != "iOS"]
public const NET_TCP_KEEPINTVL: Int32 = 5i32
@When[os != "macOS" && os != "iOS"]
public const NET_TCP_KEEPCNT: Int32 = 6i32

@When[os == "Windows"]
public const NET_SOL_SOCKET: Int32 = 65535i32
@When[os == "Windows"]
public const NET_SO_REUSEADDR: Int32 = 4i32
@When[os == "Windows"]
public const NET_SO_TYPE: Int32 = 4104i32
@When[os == "Windows"]
public const NET_SO_ERROR: Int32 = 4103i32
@When[os == "Windows"]
public const NET_SO_KEEPALIVE: Int32 = 8i32

@When[os == "macOS" || os == "iOS"]
public const NET_SOL_SOCKET: Int32 = 0xFFFFi32
@When[os == "macOS" || os == "iOS"]
public const NET_SO_REUSEADDR: Int32 = 0x0004i32
@When[os == "macOS" || os == "iOS"]
public const NET_SO_KEEPALIVE: Int32 = 0x0008i32
@When[os == "macOS" || os == "iOS"]
public const NET_SO_LINGER: Int32 = 0x0080i32
@When[os == "macOS" || os == "iOS"]
public const NET_SO_REUSEPORT: Int32 = 0x0200i32
@When[os == "macOS" || os == "iOS"]
public const NET_SO_SNDBUF: Int32 = 0x1001i32
@When[os == "macOS" || os == "iOS"]
public const NET_SO_RCVBUF: Int32 = 0x1002i32
@When[os == "macOS" || os == "iOS"]
public const NET_SO_ERROR: Int32 = 0x1007i32
@When[os == "macOS" || os == "iOS"]
public const NET_SO_TYPE: Int32 = 0x1008i32
@When[os == "macOS" || os == "iOS"]
public const NET_TCP_KEEPIDLE: Int32 = 0x0010i32
@When[os == "macOS" || os == "iOS"]
public const NET_TCP_KEEPINTVL: Int32 = 0x0101i32
@When[os == "macOS" || os == "iOS"]
public const NET_TCP_KEEPCNT: Int32 = 0x0102i32

public const NET_SHUT_RD: Int32 = 0i32
public const NET_SHUT_WR: Int32 = 1i32
public const NET_SHUT_RDWR: Int32 = 2i32

@When[os != "macOS" && os != "iOS"]
public const NET_MSG_DONTWAIT: Int32 = 0x40i32
@When[os != "macOS" && os != "iOS"]
public const NET_MSG_NOSIGNAL: Int32 = 0x4000i32
@When[os == "macOS" || os == "iOS"]
public const NET_MSG_DONTWAIT: Int32 = 0x0080i32
@When[os == "macOS" || os == "iOS"]
public const NET_MSG_NOSIGNAL: Int32 = 0i32

public const NET_EPIPE: Int32 = 32i32

@When[os != "macOS" && os != "iOS"]
public const NET_ENOTSOCK: Int32 = 88i32
@When[os != "macOS" && os != "iOS"]
public const NET_EAFNOSUPPORT: Int32 = 97i32
@When[os != "macOS" && os != "iOS"]
public const NET_ECONNABORTED: Int32 = 103i32
@When[os != "macOS" && os != "iOS"]
public const NET_ECONNRESET: Int32 = 104i32
@When[os != "macOS" && os != "iOS"]
public const NET_EISCONN: Int32 = 106i32
@When[os != "macOS" && os != "iOS"]
public const NET_ECONNREFUSED: Int32 = 111i32
@When[os != "macOS" && os != "iOS"]
public const NET_EALREADY: Int32 = 114i32
@When[os != "macOS" && os != "iOS"]
public const NET_EINPROGRESS: Int32 = 115i32

@When[os == "macOS" || os == "iOS"]
public const NET_EINPROGRESS: Int32 = 36i32
@When[os == "macOS" || os == "iOS"]
public const NET_EALREADY: Int32 = 37i32
@When[os == "macOS" || os == "iOS"]
public const NET_ENOTSOCK: Int32 = 38i32
@When[os == "macOS" || os == "iOS"]
public const NET_EAFNOSUPPORT: Int32 = 47i32
@When[os == "macOS" || os == "iOS"]
public const NET_ECONNABORTED: Int32 = 53i32
@When[os == "macOS" || os == "iOS"]
public const NET_ECONNRESET: Int32 = 54i32
@When[os == "macOS" || os == "iOS"]
public const NET_EISCONN: Int32 = 56i32
@When[os == "macOS" || os == "iOS"]
public const NET_ECONNREFUSED: Int32 = 61i32

public const NET_SOCKADDR_STORAGE_BYTES: UInt32 = 128u32

// Exact C ABI of `struct SockAddr` (`sock.h:61-64`):
//   sockaddr @ +0 (8B pointer), addrLen @ +8 (4B socklen_t), pad @ +12 -> 16B
@C
public struct NetSockAddr {
    public var sockaddr: UInt64 = 0u64
    public var addrLen: UInt32 = 0u32
    public var _pad: UInt32 = 0u32
}

// Exact C ABI of `struct SockKeepAliveCfg` (`sock.h:69-75`, 16B)
@C
public struct NetKeepAliveCfg {
    public var keepAlive: UInt32 = 0u32
    public var idle: UInt32 = 0u32
    public var interval: UInt32 = 0u32
    public var count: UInt32 = 0u32
}

// =============================================================================
// 2. Architecture-Exact Linux Socket Syscall Numbers (x86_64 & aarch64)
// =============================================================================

@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_SOCKET: Int64 = 41
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_CONNECT: Int64 = 42
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_ACCEPT4: Int64 = 288
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_SENDTO: Int64 = 44
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_RECVFROM: Int64 = 45
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_SHUTDOWN: Int64 = 48
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_BIND: Int64 = 49
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_LISTEN: Int64 = 50
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_GETSOCKNAME: Int64 = 51
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_GETPEERNAME: Int64 = 52
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_SETSOCKOPT: Int64 = 54
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_GETSOCKOPT: Int64 = 55
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const SYS_NR_FCNTL: Int64 = 72

@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_SOCKET: Int64 = 198
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_BIND: Int64 = 200
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_LISTEN: Int64 = 201
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_CONNECT: Int64 = 203
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_GETSOCKNAME: Int64 = 204
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_GETPEERNAME: Int64 = 205
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_SENDTO: Int64 = 206
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_RECVFROM: Int64 = 207
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_SETSOCKOPT: Int64 = 208
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_GETSOCKOPT: Int64 = 209
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_SHUTDOWN: Int64 = 210
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_ACCEPT4: Int64 = 242
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const SYS_NR_FCNTL: Int64 = 25

// =============================================================================
// 3. Linux Direct-Syscall Socket PAL (`x86_64` & `aarch64`)
// =============================================================================

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalCreateSocket(domain: Int32, sockType: Int32, protocol: Int32): SysResult {
    let flags = sockType | NET_SOCK_NONBLOCK | NET_SOCK_CLOEXEC
    return sysSyscall3(SYS_NR_SOCKET, Int64(domain), Int64(flags), Int64(protocol))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalBind(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    return sysSyscall3(SYS_NR_BIND, Int64(fd), Int64(addrPtr), Int64(addrLen))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalListen(fd: Int32, backlog: Int32): SysResult {
    return sysSyscall2(SYS_NR_LISTEN, Int64(fd), Int64(backlog))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalAccept4(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    while (true) {
        let r = sysSyscall4(
            SYS_NR_ACCEPT4,
            Int64(fd),
            Int64(addrPtr),
            Int64(addrLenPtr),
            Int64(NET_SOCK_NONBLOCK | NET_SOCK_CLOEXEC)
        )
        if (r.isErr()) {
            let e = r.errno()
            if (e == SYS_EINTR || e == NET_ECONNABORTED) {
                continue
            }
        }
        return r
    }
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalConnect(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    return sysSyscall3(SYS_NR_CONNECT, Int64(fd), Int64(addrPtr), Int64(addrLen))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSendto(
    fd: Int32,
    buf: UInt64,
    len: UInt64,
    flags: Int32,
    destAddr: UInt64,
    destLen: UInt32
): SysResult {
    return sysSyscall6(
        SYS_NR_SENDTO,
        Int64(fd),
        Int64(buf),
        Int64(len),
        Int64(flags | NET_MSG_NOSIGNAL),
        Int64(destAddr),
        Int64(destLen)
    )
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalRecvfrom(
    fd: Int32,
    buf: UInt64,
    len: UInt64,
    flags: Int32,
    srcAddr: UInt64,
    srcLenPtr: UInt64
): SysResult {
    return sysSyscall6(
        SYS_NR_RECVFROM,
        Int64(fd),
        Int64(buf),
        Int64(len),
        Int64(flags),
        Int64(srcAddr),
        Int64(srcLenPtr)
    )
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalShutdown(fd: Int32, how: Int32): SysResult {
    return sysSyscall2(SYS_NR_SHUTDOWN, Int64(fd), Int64(how))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalClose(fd: Int32): SysResult {
    return sysClose(fd)
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetSockOpt(
    fd: Int32,
    level: Int32,
    optname: Int32,
    optval: UInt64,
    optlen: UInt32
): SysResult {
    return sysSyscall5(
        SYS_NR_SETSOCKOPT,
        Int64(fd),
        Int64(level),
        Int64(optname),
        Int64(optval),
        Int64(optlen)
    )
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockOpt(
    fd: Int32,
    level: Int32,
    optname: Int32,
    optval: UInt64,
    optlenPtr: UInt64
): SysResult {
    return sysSyscall5(
        SYS_NR_GETSOCKOPT,
        Int64(fd),
        Int64(level),
        Int64(optname),
        Int64(optval),
        Int64(optlenPtr)
    )
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    return sysSyscall3(SYS_NR_GETSOCKNAME, Int64(fd), Int64(addrPtr), Int64(addrLenPtr))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetPeerName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    return sysSyscall3(SYS_NR_GETPEERNAME, Int64(fd), Int64(addrPtr), Int64(addrLenPtr))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalKeepAliveSet(fd: Int32, cfgPtr: UInt64): Int32 {
    if (cfgPtr == 0u64) { return SYS_EINVAL }
    let keepAlive = rawReadU32(cfgPtr)
    let r0 = netPalSetSockOpt(fd, NET_SOL_SOCKET, NET_SO_KEEPALIVE, cfgPtr, 4u32)
    if (r0.isErr()) { return r0.errno() }
    if (keepAlive == 0u32) { return 0i32 }
    let r1 = netPalSetSockOpt(fd, NET_SOL_TCP, NET_TCP_KEEPIDLE, cfgPtr + 4u64, 4u32)
    if (r1.isErr()) { return r1.errno() }
    let r2 = netPalSetSockOpt(fd, NET_SOL_TCP, NET_TCP_KEEPINTVL, cfgPtr + 8u64, 4u32)
    if (r2.isErr()) { return r2.errno() }
    let r3 = netPalSetSockOpt(fd, NET_SOL_TCP, NET_TCP_KEEPCNT, cfgPtr + 12u64, 4u32)
    if (r3.isErr()) { return r3.errno() }
    return 0i32
}

// Standalone readiness waits may block while the caller owns an fd lock.
// Only the PAL touches the stack-resident wait arguments while parked.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalWaitFdReady(fd: Int32, isWrite: Bool, timeoutNs: UInt64): Int32 {
    let tok = syncEnterSaferegion()
    let rc = netPalPoll(fd, isWrite, timeoutNs)
    syncLeaveSaferegion(tok)
    return rc
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netPalPoll(fd: Int32, isWrite: Bool, timeoutNs: UInt64): Int32 {
    let events = if (isWrite) { POLLOUT } else { POLLIN | POLLRDHUP }
    return sysPoll1(fd, events | POLLERR | POLLHUP, timeoutNs)
}

// Cross-OS convenience PAL wrappers
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netPalAccept(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    return netPalAccept4(fd, addrPtr, addrLenPtr)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netPalSend(fd: Int32, buf: UInt64, len: UInt64, flags: Int32): SysResult {
    return netPalSendto(fd, buf, len, flags, 0u64, 0u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netPalRecv(fd: Int32, buf: UInt64, len: UInt64, flags: Int32): SysResult {
    return netPalRecvfrom(fd, buf, len, flags, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetReuseAddr(fd: Int32, enable: Bool): SysResult {
    var val: Int32 = if (enable) { 1i32 } else { 0i32 }
    let ptr = UInt64(unsafe { CPointer<Int32>(inout val).toUIntNative() })
    return netPalSetSockOpt(fd, NET_SOL_SOCKET, NET_SO_REUSEADDR, ptr, 4u32)
}

@When[os != "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetReusePort(fd: Int32, enable: Bool): SysResult {
    var val: Int32 = if (enable) { 1i32 } else { 0i32 }
    let ptr = UInt64(unsafe { CPointer<Int32>(inout val).toUIntNative() })
    return netPalSetSockOpt(fd, NET_SOL_SOCKET, NET_SO_REUSEPORT, ptr, 4u32)
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetReusePort(_: Int32, _: Bool): SysResult {
    return SysResult.make(-Int64(ERRNO_SOCK_NOT_SUPPORTED))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetTcpNoDelay(fd: Int32, enable: Bool): SysResult {
    var val: Int32 = if (enable) { 1i32 } else { 0i32 }
    let ptr = UInt64(unsafe { CPointer<Int32>(inout val).toUIntNative() })
    return netPalSetSockOpt(fd, NET_SOL_TCP, NET_TCP_NODELAY, ptr, 4u32)
}

// =============================================================================
// 4. Darwin (`kqueue` / POSIX) PAL — Implemented in `net_pal_darwin.cj`
// =============================================================================

// =============================================================================
// 5. Windows (`Winsock2` / `WSAPoll` / IOCP) PAL Hooks
// =============================================================================

@When[os == "Windows"]
foreign {
    func WSAStartup(version: UInt16, data: UInt64): Int32
    func WSAGetLastError(): Int32
    func WSASocketW(domain: Int32, kind: Int32, protocol: Int32, info: UInt64, group: UInt32, flags: UInt32): UInt64
    func ioctlsocket(fd: UInt64, cmd: UInt32, arg: CPointer<UInt32>): Int32
    func closesocket(fd: UInt64): Int32
    func bind(fd: UInt64, addr: UInt64, len: UInt32): Int32
    func listen(fd: UInt64, backlog: Int32): Int32
    func accept(fd: UInt64, addr: UInt64, len: UInt64): UInt64
    func connect(fd: UInt64, addr: UInt64, len: UInt32): Int32
    func shutdown(fd: UInt64, how: Int32): Int32
    func getsockname(fd: UInt64, addr: UInt64, len: UInt64): Int32
    func getpeername(fd: UInt64, addr: UInt64, len: UInt64): Int32
    func setsockopt(fd: UInt64, level: Int32, opt: Int32, val: UInt64, len: UInt32): Int32
    func getsockopt(fd: UInt64, level: Int32, opt: Int32, val: UInt64, len: UInt64): Int32
    func WSASend(fd: UInt64, vec: UInt64, count: UInt32, bytes: UInt64, flags: Int32, ov: UInt64, cb: UInt64): Int32
    func WSARecv(fd: UInt64, vec: UInt64, count: UInt32, bytes: UInt64, flags: UInt64, ov: UInt64, cb: UInt64): Int32
    func WSASendTo(fd: UInt64, vec: UInt64, count: UInt32, bytes: UInt64, flags: Int32,
        addr: UInt64, len: UInt32, ov: UInt64, cb: UInt64): Int32
    func WSARecvFrom(fd: UInt64, vec: UInt64, count: UInt32, bytes: UInt64, flags: UInt64,
        addr: UInt64, len: UInt64, ov: UInt64, cb: UInt64): Int32
    func WSAIoctl(fd: UInt64, code: UInt32, input: UInt64, n: UInt32, output: UInt64, size: UInt32,
        bytes: CPointer<UInt32>, ov: UInt64, cb: UInt64): Int32
    func WSAGetOverlappedResult(fd: UInt64, ov: UInt64, bytes: CPointer<UInt32>, wait: Int32,
        flags: CPointer<UInt32>): Int32
}

@When[os == "Windows"]
var g_wsaStarted = 0u32

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSockWinInit(): UInt64 {
    let state = unsafe { CPointer<UInt32>(inout g_wsaStarted) }
    while (atomicLoadAcquireU32(state) != 2u32) {
        if (atomicCasValU32(state, 0u32, 1u32) == 0u32) {
            var data = VArray<UInt64, $64>(repeat: 0u64)
            let rc = unsafe { WSAStartup(0x202u16, UInt64(CPointer<UInt64>(inout data).toUIntNative())) }
            atomicStoreReleaseU32(state, if (rc == 0i32) { 2u32 } else { 0u32 })
            return UInt64(rc)
        }
        sysSchedYield()
    }
    return 0u64
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winError(e: Int32): SysResult {
    // ConnectEx completion can also report ERROR_CONNECTION_REFUSED.
    if (e == 1225i32 || e == 10061i32) { return SysResult.make(-Int64(NET_ECONNREFUSED)) }
    if (e == 10047i32) { return SysResult.make(-Int64(NET_EAFNOSUPPORT)) }
    return sysWsaError(e)
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winResult(rc: Int32): SysResult {
    return if (rc < 0i32) { winError(unsafe { WSAGetLastError() }) } else { SysResult.make(Int64(rc)) }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winNonblock(fd: UInt64): SysResult {
    if (fd == !0u64) { return winError(unsafe { WSAGetLastError() }) }
    var yes = 1u32
    let rc = winResult(unsafe { ioctlsocket(fd, 0x8004667eu32, CPointer<UInt32>(inout yes)) })
    if (rc.isErr() || fd > UInt64(SCHDFD_MAX_FD)) {
        let _ = unsafe { closesocket(fd) }
        return if (rc.isErr()) { rc } else { SysResult.make(-24) }
    }
    return SysResult.make(Int64(fd))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalCreateSocket(domain: Int32, sockType: Int32, protocol: Int32): SysResult {
    if (netSockWinInit() != 0u64) { return SysResult.make(-Int64(SYS_EIO)) }
    let r = winNonblock(unsafe { WSASocketW(domain, sockType, protocol, 0u64, 0u32, 1u32) })
    if (r.isOk() && sockType == NET_SOCK_DGRAM) {
        // Disable SIO_UDP_CONNRESET (0x9800000C) so ICMP port-unreachable errors do not
        // poison subsequent UDP recvfrom calls with WSAECONNRESET.
        var enable: UInt32 = 0u32
        var bytes: UInt32 = 0u32
        let _ = unsafe {
            WSAIoctl(UInt64(r.valI32()), 0x9800000Cu32,
                UInt64(CPointer<UInt32>(inout enable).toUIntNative()), 4u32,
                0u64, 0u32, CPointer<UInt32>(inout bytes), 0u64, 0u64)
        }
    }
    return r
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalBind(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    return winResult(unsafe { bind(UInt64(fd), addrPtr, addrLen) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalListen(fd: Int32, backlog: Int32): SysResult {
    return winResult(unsafe { listen(UInt64(fd), backlog) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalAccept4(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    return winNonblock(unsafe { accept(UInt64(fd), addrPtr, addrLenPtr) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalConnect(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    let r = winResult(unsafe { connect(UInt64(fd), addrPtr, addrLen) })
    return if (r.raw == -Int64(SYS_EAGAIN)) { SysResult.make(-Int64(NET_EINPROGRESS)) } else { r }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSendto(fd: Int32, buf: UInt64, len: UInt64, flags: Int32, destAddr: UInt64, destLen: UInt32): SysResult {
    return winNonblockingIO(fd, IO_WRITE, buf, len, flags, destAddr, UInt64(destLen))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalRecvfrom(fd: Int32, buf: UInt64, len: UInt64, flags: Int32, srcAddr: UInt64, srcLenPtr: UInt64): SysResult {
    return winNonblockingIO(fd, IO_READ, buf, len, flags, srcAddr, srcLenPtr)
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalShutdown(fd: Int32, how: Int32): SysResult {
    return winResult(unsafe { shutdown(UInt64(fd), how) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalClose(fd: Int32): SysResult {
    return winResult(unsafe { closesocket(UInt64(fd)) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetSockOpt(fd: Int32, level: Int32, optname: Int32, optval: UInt64, optlen: UInt32): SysResult {
    return winResult(unsafe { setsockopt(UInt64(fd), level, optname, optval, optlen) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockOpt(fd: Int32, level: Int32, optname: Int32, optval: UInt64, optlenPtr: UInt64): SysResult {
    return winResult(unsafe { getsockopt(UInt64(fd), level, optname, optval, optlenPtr) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    return winResult(unsafe { getsockname(UInt64(fd), addrPtr, addrLenPtr) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetPeerName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    return winResult(unsafe { getpeername(UInt64(fd), addrPtr, addrLenPtr) })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalKeepAliveSet(fd: Int32, cfgPtr: UInt64): Int32 {
    let on = netPalSetSockOpt(fd, NET_SOL_SOCKET, NET_SO_KEEPALIVE, cfgPtr, 4u32)
    if (on.isErr() || rawReadU32(cfgPtr) == 0u32) { return on.errno() }
    let idle = netPalSetSockOpt(fd, NET_SOL_TCP, 3i32, cfgPtr + 4u64, 4u32)
    if (idle.isErr()) { return idle.errno() }
    let interval = netPalSetSockOpt(fd, NET_SOL_TCP, 17i32, cfgPtr + 8u64, 4u32)
    if (interval.isErr()) { return interval.errno() }
    return netPalSetSockOpt(fd, NET_SOL_TCP, 16i32, cfgPtr + 12u64, 4u32).errno()
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netPalPoll(fd: Int32, isWrite: Bool, timeoutNs: UInt64): Int32 {
    var p = WinPollFd()
    p.fd = IntNative(fd)
    p.events = if (isWrite) { 0x10i16 } else { 0x100i16 }
    let ms = if (timeoutNs == !0u64) {
        -1i32
    } else if (timeoutNs == 0u64) {
        0i32
    } else {
        let q = timeoutNs / 1_000_000u64
        let r = timeoutNs % 1_000_000u64
        let rounded = if (r != 0u64 && q < !0u64) { q + 1u64 } else { q }
        if (rounded > 0x7FFF_FFFFu64) { 0x7FFF_FFFFi32 } else { Int32(rounded) }
    }
    let r = sysWsaPoll(unsafe { CPointer<WinPollFd>(inout p) }, 1u32, ms)
    return if (r.isErr()) { -sysWsaMessageCode(r.errno()) } else { r.valI32() }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netPalWritev(fd: Int32, p1: UInt64, n1: UInt32, p2: UInt64, n2: UInt32): SysResult {
    var vec: VArray<UInt64, $4> = [UInt64(n1), p1, UInt64(n2), p2]
    var bytes = 0u32
    let rc = unsafe { WSASend(UInt64(fd), UInt64(CPointer<UInt64>(inout vec).toUIntNative()), 2u32,
        UInt64(CPointer<UInt32>(inout bytes).toUIntNative()), 0i32, 0u64, 0u64) }
    return if (rc == 0i32) { SysResult.make(Int64(bytes)) } else { winResult(rc) }
}

// sendmsg gives writev semantics with per-call DONTWAIT and NOSIGNAL.
// Both iovecs and the LP64 msghdr live only for this syscall.
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
const NET_NR_SENDMSG = 46i64
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
const NET_NR_SENDMSG = 211i64

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netPalWritev(fd: Int32, ptr1: UInt64, len1: UInt32, ptr2: UInt64, len2: UInt32): SysResult {
    var vec: VArray<UInt64, $4> = [ptr1, UInt64(len1), ptr2, UInt64(len2)]
    let iov = unsafe { UInt64(CPointer<UInt64>(inout vec).toUIntNative()) }
    var msg: VArray<UInt64, $7> = [0, 0, iov, 2, 0, 0, 0]
    let addr = unsafe { Int64(CPointer<UInt64>(inout msg).toUIntNative()) }
    return sysSyscall3(NET_NR_SENDMSG, Int64(fd), addr, Int64(NET_MSG_DONTWAIT | NET_MSG_NOSIGNAL))
}

@When[os != "Linux" && env != "ohos" && os != "Windows" && os != "macOS" && os != "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netPalWritev(_: Int32, _: UInt64, _: UInt32, _: UInt64, _: UInt32): SysResult {
    return SysResult.make(-Int64(ERRNO_SOCK_NOT_SUPPORTED))
}

// A racing close must not recycle the socket number inside a borrowed
// nonblocking call. The split API needs a reference but must never park.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winNonblockingIO(fd: Int32, ev: Int32, buf: UInt64, len: UInt64, flags: Int32,
    addr: UInt64, addrLen: UInt64): SysResult {
    let entry = getSchdfdEntry(fd, false)
    if (schdfdPin(entry) != 0i32) { return SysResult.make(-9) }
    let result = winTransfer(fd, ev, buf, len, flags, addr, addrLen, 0u64)
    schdfdDropRef(entry)
    return result
}

// ns == 0 is the split nonblocking API. Never submit an OVERLAPPED
// referencing borrowed managed spans. SocketBuffer supplies stable storage.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winTransfer(fd: Int32, ev: Int32, buf: UInt64, len: UInt64, flags: Int32,
    addr: UInt64, addrLen: UInt64, ns: UInt64): SysResult {
    // MSG_PEEK requires a synchronous call. Sockets are nonblocking,
    // so a miss follows the caller's normal EAGAIN readiness loop.
    let peek = ev == IO_READ && (flags & 2i32) != 0i32
    let ov = if (peek) { 0u64 } else { winBegin(fd, ev, ns) }
    var vec: VArray<UInt64, $2> = [len, buf]
    var bytes = 0u32
    var mode = flags & !(NET_MSG_DONTWAIT | NET_MSG_NOSIGNAL)
    let v = UInt64(unsafe { CPointer<UInt64>(inout vec).toUIntNative() })
    let n = UInt64(unsafe { CPointer<UInt32>(inout bytes).toUIntNative() })
    let f = UInt64(unsafe { CPointer<Int32>(inout mode).toUIntNative() })
    let s = UInt64(fd)
    let rc = unsafe {
        if (ev == IO_READ) {
            if (addr == 0u64) { WSARecv(s, v, 1u32, n, f, ov, 0u64) }
            else { WSARecvFrom(s, v, 1u32, n, f, addr, addrLen, ov, 0u64) }
        } else {
            if (addr == 0u64) { WSASend(s, v, 1u32, n, mode, ov, 0u64) }
            else { WSASendTo(s, v, 1u32, n, mode, addr, UInt32(addrLen), ov, 0u64) }
        }
    }
    return winComplete(fd, ev, ov, rc, bytes, ns)
}

// Extension addresses are provider-specific. Ask the owning socket.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winExtension(fd: Int32, accepting: Bool): UInt64 {
    var guid: VArray<UInt64, $2> = [0x4660ddf325a207b9u64, 0x3e06748ce576e98eu64] // WSAID_CONNECTEX
    if (accepting) {
        guid[0] = 0x11cfcbacb5367df1u64
        guid[1] = 0x92a1485f8000ca95u64 // WSAID_ACCEPTEX
    }
    var fn = 0u64
    var n = 0u32
    let rc = unsafe { WSAIoctl(UInt64(fd), 0xc8000006u32, UInt64(CPointer<UInt64>(inout guid).toUIntNative()),
        16u32, UInt64(CPointer<UInt64>(inout fn).toUIntNative()), 8u32, CPointer<UInt32>(inout n), 0u64, 0u64) }
    return if (rc == 0i32) { fn } else { 0u64 }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winAccept(fd: Int32, sa: UInt64, length: UInt64, ns: UInt64): Int32 {
    let ov = winBegin(fd, IO_READ, ns)
    if (ov == 0u64) { return IO_FALLBACK }
    let fn = winExtension(fd, true)
    if (fn == 0u64) { return IO_FALLBACK }
    let acceptEx = CFunc<(UInt64, UInt64, UInt64, UInt32, UInt32, UInt32, UInt64, UInt64) -> Int32>(
        unsafe { CPointer<Unit>(CPointer<UInt8>() + Int64(fn)) })
    var addresses = VArray<UInt64, $36>(repeat: 0u64)
    let data = UInt64(unsafe { CPointer<UInt64>(inout addresses).toUIntNative() })
    var size = 128u32
    let name = netPalGetSockName(fd, data, UInt64(unsafe { CPointer<UInt32>(inout size).toUIntNative() }))
    if (name.isErr()) { return -name.errno() }
    let family = Int32(rawReadU32(data) & 0xffffu32)
    if (family != 2i32 && family != 23i32) { return IO_FALLBACK }
    let client = netPalCreateSocket(family, NET_SOCK_STREAM, 0i32)
    if (client.isErr()) { return -client.errno() }
    var bytes = 0u32
    var listener = UInt64(fd)
    let ok = unsafe { acceptEx(listener, client.valU64(), data, 0u32, 144u32, 144u32,
        UInt64(CPointer<UInt32>(inout bytes).toUIntNative()), ov) }
    var result = winComplete(fd, IO_READ, ov, if (ok == 0i32) { -1i32 } else { 0i32 }, bytes, ns)
    if (!result.isErr()) {
        result = netPalSetSockOpt(client.valI32(), NET_SOL_SOCKET, 0x700bi32,
            UInt64(unsafe { CPointer<UInt64>(inout listener).toUIntNative() }), 8u32)
    }
    if (!result.isErr() && sa != 0u64) { result = netPalGetPeerName(client.valI32(), sa, length) }
    if (!result.isErr()) { return client.valI32() }
    let _ = netPalClose(client.valI32())
    return if (result.errno() == SYS_ETIMEDOUT) { -ERRNO_SCHDFD_TIMEOUT } else { -result.errno() }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winConnect(fd: Int32, bound: Bool, sa: UInt64, length: UInt32, ns: UInt64): SysResult {
    let family = if (sa != 0u64) { UInt64(rawReadU32(sa) & 0xffffu32) } else { 0u64 }
    if (!schedOnWorker() || (family != 2u64 && family != 23u64)) { return netPalConnect(fd, sa, length) }
    if (ns == 0u64) { return SysResult.make(-Int64(SYS_ETIMEDOUT)) }
    if (netSchdfdNetpollAdd(fd) != 0i32) { return SysResult.make(-Int64(SYS_EIO)) }
    let ov = winBegin(fd, IO_WRITE, ns)
    let fn = winExtension(fd, false)
    if (fn == 0u64 || ov == 0u64) { return netPalConnect(fd, sa, length) }
    let connectEx = CFunc<(UInt64, UInt64, UInt32, UInt64, UInt32, UInt64, UInt64) -> Int32>(
        unsafe { CPointer<Unit>(CPointer<UInt8>() + Int64(fn)) })
    if (!bound) {
        var local = VArray<UInt64, $16>(repeat: 0u64)
        local[0] = UInt64(rawReadU32(sa) & 0xffffu32)
        let br = netPalBind(fd, UInt64(unsafe { CPointer<UInt64>(inout local).toUIntNative() }),
            if (local[0] == 2u64) { 16u32 } else { 28u32 })
        if (br.isErr()) { return br }
    }
    var bytes = 0u32
    let ok = unsafe { connectEx(UInt64(fd), sa, length, 0u64, 0u32,
        UInt64(CPointer<UInt32>(inout bytes).toUIntNative()), ov) }
    let result = winComplete(fd, IO_WRITE, ov, if (ok == 0i32) { -1i32 } else { 0i32 }, bytes, ns)
    if (result.isErr()) { return result }
    return netPalSetSockOpt(fd, NET_SOL_SOCKET, 0x7010i32, 0u64, 0u32)
}
