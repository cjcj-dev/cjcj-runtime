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
    EPOLL_CLOEXEC,
    EPOLL_CTL_ADD,
    EPOLLIN,
    EPOLLOUT,
    EPOLLERR,
    EPOLLHUP,
    EPOLLRDHUP,
    sysClose,
    sysEpollCreate1,
    sysEpollCtlRaw,
    sysEpollPwaitRaw,
    sysSyscall2,
    sysSyscall3,
    sysSyscall4,
    sysSyscall5,
    sysSyscall6
}
import rt_mem.{
    rawReadU32,
    rawWriteU32
}

// =============================================================================
// 1. Common POSIX / Linux Socket Constants & ABI Structs
// =============================================================================

public const NET_AF_UNSPEC: Int32 = 0i32
public const NET_AF_UNIX: Int32 = 1i32
public const NET_AF_INET: Int32 = 2i32
public const NET_AF_INET6: Int32 = 10i32

public const NET_SOCK_STREAM: Int32 = 1i32
public const NET_SOCK_DGRAM: Int32 = 2i32
public const NET_SOCK_RAW: Int32 = 3i32

public const NET_SOCK_NONBLOCK: Int32 = 0x800i32
public const NET_SOCK_CLOEXEC: Int32 = 0x80000i32

public const NET_SOL_SOCKET: Int32 = 1i32
public const NET_SOL_TCP: Int32 = 6i32
public const NET_SO_REUSEADDR: Int32 = 2i32
public const NET_SO_TYPE: Int32 = 3i32
public const NET_SO_ERROR: Int32 = 4i32
public const NET_SO_KEEPALIVE: Int32 = 9i32

public const NET_TCP_NODELAY: Int32 = 1i32
public const NET_TCP_KEEPIDLE: Int32 = 4i32
public const NET_TCP_KEEPINTVL: Int32 = 5i32
public const NET_TCP_KEEPCNT: Int32 = 6i32

public const NET_SHUT_RD: Int32 = 0i32
public const NET_SHUT_WR: Int32 = 1i32
public const NET_SHUT_RDWR: Int32 = 2i32

public const NET_MSG_DONTWAIT: Int32 = 0x40i32
public const NET_MSG_NOSIGNAL: Int32 = 0x4000i32

public const NET_EPIPE: Int32 = 32i32
public const NET_ENOTSOCK: Int32 = 88i32
public const NET_ECONNABORTED: Int32 = 103i32
public const NET_ECONNREFUSED: Int32 = 111i32
public const NET_EINPROGRESS: Int32 = 115i32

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

@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func netPalWriteEpollEvent(buf: UInt64, events: UInt32, data: UInt64): Unit {
    rawWriteU32(buf, events)
    rawWriteU32(buf + 4u64, UInt32(data & 0xFFFF_FFFFu64))
    rawWriteU32(buf + 8u64, UInt32(data >> 32u64))
}

@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func netPalWriteEpollEvent(buf: UInt64, events: UInt32, data: UInt64): Unit {
    rawWriteU32(buf, events)
    rawWriteU32(buf + 4u64, 0u32)
    rawWriteU32(buf + 8u64, UInt32(data & 0xFFFF_FFFFu64))
    rawWriteU32(buf + 12u64, UInt32(data >> 32u64))
}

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

// Standalone Linux `epoll_pwait` readiness waiter used when no M:N carrier is active.
// Returns: 1 = ready, 0 = timed out, -errno = error.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalWaitFdReady(fd: Int32, isWrite: Bool, timeoutNs: UInt64): Int32 {
    let epRes = sysEpollCreate1(EPOLL_CLOEXEC)
    if (epRes.isErr()) { return -epRes.errno() }
    let epfd = epRes.valI32()
    var evBuf: VArray<UInt64, $2> = VArray<UInt64, $2>(repeat: 0u64)
    let evAddr = UInt64(unsafe { CPointer<UInt8>(inout evBuf).toUIntNative() })
    let evMask = if (isWrite) {
        EPOLLOUT | EPOLLERR | EPOLLHUP
    } else {
        EPOLLIN | EPOLLRDHUP | EPOLLERR | EPOLLHUP
    }
    netPalWriteEpollEvent(evAddr, evMask, UInt64(Int64(fd)))
    let addRes = sysEpollCtlRaw(epfd, EPOLL_CTL_ADD, fd, evAddr)
    if (addRes.isErr()) {
        let _ = sysClose(epfd)
        return -addRes.errno()
    }

    var timeoutMs: Int32 = -1i32
    if (timeoutNs != 0xFFFF_FFFF_FFFF_FFFFu64) {
        if (timeoutNs == 0u64) {
            timeoutMs = 0i32
        } else {
            let ms = (timeoutNs + 999999u64) / 1000000u64
            timeoutMs = if (ms > 0x7FFF_FFFFu64) { 0x7FFF_FFFFi32 } else { Int32(ms) }
        }
    }

    var outBuf: VArray<UInt64, $2> = VArray<UInt64, $2>(repeat: 0u64)
    let outAddr = UInt64(unsafe { CPointer<UInt8>(inout outBuf).toUIntNative() })
    while (true) {
        let wRes = sysEpollPwaitRaw(epfd, outAddr, 1i32, timeoutMs)
        if (wRes.isErr()) {
            let e = wRes.errno()
            if (e == SYS_EINTR) { continue }
            let _ = sysClose(epfd)
            return -e
        }
        let n = wRes.valI32()
        let _ = sysClose(epfd)
        return if (n > 0i32) { 1i32 } else { 0i32 }
    }
    let _ = sysClose(epfd)
    return 0i32
}

// =============================================================================
// 4. Darwin (`kqueue` / POSIX) PAL Hooks
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalCreateSocket(domain: Int32, sockType: Int32, protocol: Int32): SysResult {
    let _ = domain
    let _ = sockType
    let _ = protocol
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalBind(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLen
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalListen(fd: Int32, backlog: Int32): SysResult {
    let _ = fd; let _ = backlog
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalAccept4(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalConnect(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLen
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSendto(fd: Int32, buf: UInt64, len: UInt64, flags: Int32, destAddr: UInt64, destLen: UInt32): SysResult {
    let _ = fd; let _ = buf; let _ = len; let _ = flags; let _ = destAddr; let _ = destLen
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalRecvfrom(fd: Int32, buf: UInt64, len: UInt64, flags: Int32, srcAddr: UInt64, srcLenPtr: UInt64): SysResult {
    let _ = fd; let _ = buf; let _ = len; let _ = flags; let _ = srcAddr; let _ = srcLenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalShutdown(fd: Int32, how: Int32): SysResult {
    let _ = fd; let _ = how
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalClose(fd: Int32): SysResult {
    return sysClose(fd)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetSockOpt(fd: Int32, level: Int32, optname: Int32, optval: UInt64, optlen: UInt32): SysResult {
    let _ = fd; let _ = level; let _ = optname; let _ = optval; let _ = optlen
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockOpt(fd: Int32, level: Int32, optname: Int32, optval: UInt64, optlenPtr: UInt64): SysResult {
    let _ = fd; let _ = level; let _ = optname; let _ = optval; let _ = optlenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetPeerName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalKeepAliveSet(fd: Int32, cfgPtr: UInt64): Int32 {
    let _ = fd; let _ = cfgPtr
    return SYS_EINVAL
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalWaitFdReady(fd: Int32, isWrite: Bool, timeoutNs: UInt64): Int32 {
    let _ = fd; let _ = isWrite; let _ = timeoutNs
    return -SYS_EINVAL
}

// =============================================================================
// 5. Windows (`Winsock2` / `WSAPoll` / IOCP) PAL Hooks
// =============================================================================

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalCreateSocket(domain: Int32, sockType: Int32, protocol: Int32): SysResult {
    let _ = domain; let _ = sockType; let _ = protocol
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalBind(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLen
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalListen(fd: Int32, backlog: Int32): SysResult {
    let _ = fd; let _ = backlog
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalAccept4(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalConnect(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLen
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSendto(fd: Int32, buf: UInt64, len: UInt64, flags: Int32, destAddr: UInt64, destLen: UInt32): SysResult {
    let _ = fd; let _ = buf; let _ = len; let _ = flags; let _ = destAddr; let _ = destLen
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalRecvfrom(fd: Int32, buf: UInt64, len: UInt64, flags: Int32, srcAddr: UInt64, srcLenPtr: UInt64): SysResult {
    let _ = fd; let _ = buf; let _ = len; let _ = flags; let _ = srcAddr; let _ = srcLenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalShutdown(fd: Int32, how: Int32): SysResult {
    let _ = fd; let _ = how
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalClose(fd: Int32): SysResult {
    return sysClose(fd)
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetSockOpt(fd: Int32, level: Int32, optname: Int32, optval: UInt64, optlen: UInt32): SysResult {
    let _ = fd; let _ = level; let _ = optname; let _ = optval; let _ = optlen
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockOpt(fd: Int32, level: Int32, optname: Int32, optval: UInt64, optlenPtr: UInt64): SysResult {
    let _ = fd; let _ = level; let _ = optname; let _ = optval; let _ = optlenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetPeerName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    let _ = fd; let _ = addrPtr; let _ = addrLenPtr
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalKeepAliveSet(fd: Int32, cfgPtr: UInt64): Int32 {
    let _ = fd; let _ = cfgPtr
    return SYS_EINVAL
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalWaitFdReady(fd: Int32, isWrite: Bool, timeoutNs: UInt64): Int32 {
    let _ = fd; let _ = isWrite; let _ = timeoutNs
    return -SYS_EINVAL
}
