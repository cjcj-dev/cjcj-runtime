// Layer 3e (`rt_net`) — Native Darwin (macOS & iOS) POSIX/BSD Socket PAL.
//
// Targets:
//   - aarch64-apple-darwin
//   - x86_64-apple-darwin
//   - arm64-apple-ios11
//   - arm64-apple-ios11-simulator
//   - x86_64-apple-ios11-simulator
//
// Design invariants:
//   - Pure Cangjie `--freestanding`, zero C/C++ shims, zero raw XNU syscall numbers.
//   - Uses public Darwin `libSystem` BSD socket / POSIX symbols only (App Store safe).
//   - `fcntl` is invoked exclusively through `cj_darwin_fcntl` (`rt_asm`) so variadic
//     third arguments obey Apple AAPCS64 stack-passing and x86_64 SysV `%al = 0`.
//   - Every created or accepted socket is configured non-blocking (`O_NONBLOCK`),
//     close-on-exec (`FD_CLOEXEC`), and `SO_NOSIGPIPE` (Darwin has no `SOCK_NONBLOCK`,
//     `SOCK_CLOEXEC`, `accept4`, or `MSG_NOSIGNAL`).
//   - Every function is `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`.

package rt_net

import rt_sys.{SYS_EAGAIN, SYS_EBADF, SYS_EINTR, SYS_EINVAL, SYS_EIO}
import rt_mem.{rawReadU8, rawWriteU8, rawReadU32, rawMemCopy}
@When[os == "macOS" || os == "iOS"]
import rt_sys.{KernelTimespec, SysResult, sysClockMonotonicNanos, sysClose}

// =============================================================================
// 1. Verified Darwin Socket / fcntl / poll / Errno ABI Constants
//    (cross-checked against XNU & Go `syscall/zerrors_darwin_{arm64,amd64}.go`)
// =============================================================================

public const DARWIN_AF_UNSPEC: Int32 = 0i32
public const DARWIN_AF_UNIX: Int32 = 1i32
public const DARWIN_AF_INET: Int32 = 2i32
public const DARWIN_AF_INET6: Int32 = 30i32

public const DARWIN_SOL_SOCKET: Int32 = 0xFFFFi32
public const DARWIN_SO_REUSEADDR: Int32 = 0x0004i32
public const DARWIN_SO_KEEPALIVE: Int32 = 0x0008i32
public const DARWIN_SO_BROADCAST: Int32 = 0x0020i32
public const DARWIN_SO_LINGER: Int32 = 0x0080i32
public const DARWIN_SO_LINGER_SEC: Int32 = 0x1080i32
public const DARWIN_SO_REUSEPORT: Int32 = 0x0200i32
public const DARWIN_SO_SNDBUF: Int32 = 0x1001i32
public const DARWIN_SO_RCVBUF: Int32 = 0x1002i32
public const DARWIN_SO_ERROR: Int32 = 0x1007i32
public const DARWIN_SO_TYPE: Int32 = 0x1008i32
public const DARWIN_SO_NOSIGPIPE: Int32 = 0x1022i32

public const DARWIN_IPPROTO_TCP: Int32 = 6i32
public const DARWIN_TCP_NODELAY: Int32 = 0x0001i32
public const DARWIN_TCP_KEEPALIVE: Int32 = 0x0010i32
public const DARWIN_TCP_KEEPINTVL: Int32 = 0x0101i32
public const DARWIN_TCP_KEEPCNT: Int32 = 0x0102i32

public const DARWIN_F_GETFD: Int32 = 1i32
public const DARWIN_F_SETFD: Int32 = 2i32
public const DARWIN_F_GETFL: Int32 = 3i32
public const DARWIN_F_SETFL: Int32 = 4i32
public const DARWIN_FD_CLOEXEC: Int32 = 1i32
public const DARWIN_O_NONBLOCK: Int32 = 0x0004i32

public const DARWIN_MSG_DONTWAIT: Int32 = 0x0080i32

public const DARWIN_EINTR: Int32 = 4i32
public const DARWIN_EPIPE: Int32 = 32i32
public const DARWIN_EAGAIN: Int32 = 35i32
public const DARWIN_EWOULDBLOCK: Int32 = 35i32
public const DARWIN_EINPROGRESS: Int32 = 36i32
public const DARWIN_EALREADY: Int32 = 37i32
public const DARWIN_ENOTSOCK: Int32 = 38i32
public const DARWIN_EAFNOSUPPORT: Int32 = 47i32
public const DARWIN_ECONNABORTED: Int32 = 53i32
public const DARWIN_ECONNRESET: Int32 = 54i32
public const DARWIN_EISCONN: Int32 = 56i32
public const DARWIN_ETIMEDOUT: Int32 = 60i32
public const DARWIN_ECONNREFUSED: Int32 = 61i32

public const DARWIN_POLLIN: Int16 = 0x0001i16
public const DARWIN_POLLOUT: Int16 = 0x0004i16
public const DARWIN_POLLERR: Int16 = 0x0008i16
public const DARWIN_POLLHUP: Int16 = 0x0010i16
public const DARWIN_POLLNVAL: Int16 = 0x0020i16

// Darwin LP64 `struct iovec` (16 bytes)
@C
public struct DarwinIovec {
    public var iovBase: UInt64 = 0u64   // +0
    public var iovLen: UInt64 = 0u64    // +8
}

// Darwin LP64 `struct msghdr` (48 bytes; distinct from Linux 56-byte msghdr!)
@C
public struct DarwinMsghdr {
    public var msgName: UInt64 = 0u64        // +0
    public var msgNamelen: UInt32 = 0u32     // +8
    public var _pad0: UInt32 = 0u32          // +12
    public var msgIov: UInt64 = 0u64         // +16
    public var msgIovlen: Int32 = 0i32       // +24
    public var _pad1: UInt32 = 0u32          // +28
    public var msgControl: UInt64 = 0u64     // +32
    public var msgControllen: UInt32 = 0u32  // +40
    public var msgFlags: Int32 = 0i32        // +44
}

// Darwin `struct pollfd` (8 bytes)
@C
public struct DarwinPollFd {
    public var fd: Int32 = 0i32
    public var events: Int16 = 0i16
    public var revents: Int16 = 0i16
}

// =============================================================================
// 2. Portable Darwin Errno / SockOpt / SockAddr Conversion Helpers
//    (callable from both Darwin PAL and Linux-host unit tests)
// =============================================================================

// Normalizes Darwin socket errno for `sock_core`:
//   - Maps Darwin `EAGAIN`/`EWOULDBLOCK` (35) to canonical `SYS_EAGAIN` (11) so
//     all `e == SYS_EAGAIN` checks in `sock_core` / `sock_buffer` match.
//   - Preserves all other positive Darwin errnos (`EINPROGRESS=36`, `EALREADY=37`,
//     `EISCONN=56`, `ECONNABORTED=53`, `ECONNRESET=54`, `ETIMEDOUT=60`,
//     `ECONNREFUSED=61`, `EPIPE=32`, `EINTR=4`, ...) verbatim so `std.net`'s
//     `strerror_r` formats native Darwin errors accurately.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netDarwinNormalizeSockErrno(e: Int32): Int32 {
    if (e == DARWIN_EAGAIN) { return SYS_EAGAIN }
    if (e > 0i32 && e <= 4095i32) { return e }
    return SYS_EIO
}

// Translates portable/Linux `(level, optname)` pairs to Darwin native values.
// Already-Darwin `(SOL_SOCKET=0xFFFF, ...)` and unknown pairs pass through unchanged.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netDarwinSockOptFromLinux(level: Int32, optname: Int32): (Int32, Int32) {
    if (level == 1i32) {
        let opt = if (optname == 2i32) { DARWIN_SO_REUSEADDR }
            else if (optname == 3i32) { DARWIN_SO_TYPE }
            else if (optname == 4i32) { DARWIN_SO_ERROR }
            else if (optname == 6i32) { DARWIN_SO_BROADCAST }
            else if (optname == 7i32) { DARWIN_SO_SNDBUF }
            else if (optname == 8i32) { DARWIN_SO_RCVBUF }
            else if (optname == 9i32) { DARWIN_SO_KEEPALIVE }
            else if (optname == 13i32) { DARWIN_SO_LINGER_SEC }
            else if (optname == 15i32) { DARWIN_SO_REUSEPORT }
            else { optname }
        return (DARWIN_SOL_SOCKET, opt)
    }
    if (level == DARWIN_IPPROTO_TCP) {
        let opt = if (optname == 1i32) { DARWIN_TCP_NODELAY }
            else if (optname == 4i32) { DARWIN_TCP_KEEPALIVE }
            else if (optname == 5i32) { DARWIN_TCP_KEEPINTVL }
            else if (optname == 6i32) { DARWIN_TCP_KEEPCNT }
            else { optname }
        return (DARWIN_IPPROTO_TCP, opt)
    }
    return (level, optname)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netDarwinSockAddrWriteHeader(saAddr: UInt64, saLen: UInt8, saFamily: UInt8): Unit {
    if (saAddr == 0u64) { return }
    rawWriteU8(saAddr, saLen)
    rawWriteU8(saAddr + 1u64, saFamily)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netDarwinSockAddrReadLen(saAddr: UInt64): UInt8 {
    if (saAddr == 0u64) { return 0u8 }
    return rawReadU8(saAddr)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func netDarwinSockAddrReadFamily(saAddr: UInt64): UInt8 {
    if (saAddr == 0u64) { return 0u8 }
    return rawReadU8(saAddr + 1u64)
}

// Dropping sun_path bytes past `keepLen` is harmless when they are padding or follow
// the terminator of a pathname; otherwise the address would name a different socket.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netUnixPathTruncated(srcAddr: UInt64, srcLen: UInt32, keepLen: UInt32): Bool {
    var i = 2u32
    if (rawReadU8(srcAddr + 2u64) != 0u8) { // a leading NUL is a Linux abstract name, not a terminator
        while (i < keepLen) {
            if (rawReadU8(srcAddr + UInt64(i)) == 0u8) { return false }
            i += 1u32
        }
    }
    i = keepLen
    while (i < srcLen) {
        if (rawReadU8(srcAddr + UInt64(i)) != 0u8) { return true }
        i += 1u32
    }
    return false
}

// Converts a Linux `struct sockaddr` (16-bit LE `sa_family` @ +0, `AF_INET6=10`)
// into a Darwin `struct sockaddr` (`sa_len` @ +0, `sa_family` @ +1, `AF_INET6=30`).
// Returns bytes written, or 0 on invalid arguments.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netDarwinSockAddrFromLinux(
    srcAddr: UInt64,
    srcLen: UInt32,
    dstAddr: UInt64,
    dstCap: UInt32
): UInt32 {
    if (srcAddr == 0u64 || dstAddr == 0u64 || srcLen < 2u32 || dstCap < srcLen) {
        return 0u32
    }
    let linuxFamily = UInt16(rawReadU8(srcAddr)) | (UInt16(rawReadU8(srcAddr + 1u64)) << 8u16)
    let darwinFamily: UInt8 = if (linuxFamily == 10u16) {
        UInt8(DARWIN_AF_INET6)
    } else {
        UInt8(linuxFamily & 0xFFu16)
    }
    let copyLen = if (darwinFamily == UInt8(DARWIN_AF_UNIX) && srcLen > 106u32) { 106u32 } else { srcLen }
    if (dstCap < copyLen) { return 0u32 }
    if (copyLen < srcLen && netUnixPathTruncated(srcAddr, srcLen, copyLen)) { return 0u32 }
    let outLenByte: UInt8 = if (copyLen > 255u32) { 255u8 } else { UInt8(copyLen) }
    rawWriteU8(dstAddr, outLenByte)
    rawWriteU8(dstAddr + 1u64, darwinFamily)
    if (copyLen > 2u32) {
        rawMemCopy(dstAddr + 2u64, srcAddr + 2u64, UInt64(copyLen - 2u32))
    }
    return copyLen
}

// Converts a Darwin `struct sockaddr` (`sa_len` @ +0, `sa_family` @ +1, `AF_INET6=30`)
// into a Linux `struct sockaddr` (16-bit LE `sa_family` @ +0, `AF_INET6=10`).
// Returns bytes written, or 0 on invalid arguments.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netDarwinSockAddrToLinux(
    srcAddr: UInt64,
    srcLen: UInt32,
    dstAddr: UInt64,
    dstCap: UInt32
): UInt32 {
    if (srcAddr == 0u64 || dstAddr == 0u64 || srcLen < 2u32 || dstCap < srcLen) {
        return 0u32
    }
    let darwinFamily = rawReadU8(srcAddr + 1u64)
    let linuxFamily: UInt16 = if (darwinFamily == UInt8(DARWIN_AF_INET6)) {
        10u16
    } else {
        UInt16(darwinFamily)
    }
    rawWriteU8(dstAddr, UInt8(linuxFamily & 0xFFu16))
    rawWriteU8(dstAddr + 1u64, UInt8((linuxFamily >> 8u16) & 0xFFu16))
    if (srcLen > 2u32) {
        rawMemCopy(dstAddr + 2u64, srcAddr + 2u64, UInt64(srcLen - 2u32))
    }
    return srcLen
}

// =============================================================================
// 3. Darwin libSystem BSD Socket Foreign Declarations
// =============================================================================

@When[os == "macOS" || os == "iOS"]
foreign {
    func __error(): CPointer<Int32>
    func cj_darwin_fcntl(fd: Int32, cmd: Int32, arg: Int32): Int32
    func socket(domain: Int32, sockType: Int32, protocol: Int32): Int32
    func bind(fd: Int32, addr: CPointer<UInt8>, addrLen: UInt32): Int32
    func listen(fd: Int32, backlog: Int32): Int32
    func accept(fd: Int32, addr: CPointer<UInt8>, addrLen: CPointer<UInt32>): Int32
    func connect(fd: Int32, addr: CPointer<UInt8>, addrLen: UInt32): Int32
    func recv(fd: Int32, buf: CPointer<UInt8>, len: UIntNative, flags: Int32): IntNative
    func send(fd: Int32, buf: CPointer<UInt8>, len: UIntNative, flags: Int32): IntNative
    func recvfrom(fd: Int32, buf: CPointer<UInt8>, len: UIntNative, flags: Int32,
        srcAddr: CPointer<UInt8>, addrLen: CPointer<UInt32>): IntNative
    func sendto(fd: Int32, buf: CPointer<UInt8>, len: UIntNative, flags: Int32,
        destAddr: CPointer<UInt8>, addrLen: UInt32): IntNative
    func sendmsg(fd: Int32, msg: CPointer<DarwinMsghdr>, flags: Int32): IntNative
    func shutdown(fd: Int32, how: Int32): Int32
    func getsockopt(fd: Int32, level: Int32, optname: Int32,
        optval: CPointer<UInt8>, optlen: CPointer<UInt32>): Int32
    func setsockopt(fd: Int32, level: Int32, optname: Int32,
        optval: CPointer<UInt8>, optlen: UInt32): Int32
    func getsockname(fd: Int32, addr: CPointer<UInt8>, addrLen: CPointer<UInt32>): Int32
    func getpeername(fd: Int32, addr: CPointer<UInt8>, addrLen: CPointer<UInt32>): Int32
    func poll(fds: CPointer<DarwinPollFd>, nfds: UInt32, timeoutMs: Int32): Int32
}

// =============================================================================
// 4. Darwin Socket PAL Helpers & Implementations
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func darwinU8Ptr(addr: UInt64): CPointer<UInt8> {
    if (addr == 0u64) { return CPointer<UInt8>() }
    return unsafe { CPointer<UInt8>() + Int64(addr) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func darwinU32Ptr(addr: UInt64): CPointer<UInt32> {
    return CPointer<UInt32>(darwinU8Ptr(addr))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func darwinSockErrno(): SysResult {
    let p = unsafe { __error() }
    if (p.isNull()) {
        return SysResult.make(-Int64(SYS_EINVAL))
    }
    let raw = unsafe { p.read() }
    return SysResult.make(-Int64(netDarwinNormalizeSockErrno(raw)))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalFcntl(fd: Int32, cmd: Int32, arg: Int32): SysResult {
    let r = unsafe { cj_darwin_fcntl(fd, cmd, arg) }
    return if (r < 0i32) { darwinSockErrno() } else { SysResult.make(Int64(r)) }
}

// Applies Darwin's non-atomic equivalents of Linux `SOCK_CLOEXEC | SOCK_NONBLOCK`
// plus `SO_NOSIGPIPE` (since Darwin has no `MSG_NOSIGNAL`).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func darwinConfigureNewSocket(fd: Int32): SysResult {
    let fdFlags = unsafe { cj_darwin_fcntl(fd, DARWIN_F_GETFD, 0i32) }
    if (fdFlags < 0i32) { return darwinSockErrno() }
    if (unsafe { cj_darwin_fcntl(fd, DARWIN_F_SETFD, fdFlags | DARWIN_FD_CLOEXEC) } < 0i32) {
        return darwinSockErrno()
    }
    let flFlags = unsafe { cj_darwin_fcntl(fd, DARWIN_F_GETFL, 0i32) }
    if (flFlags < 0i32) { return darwinSockErrno() }
    if (unsafe { cj_darwin_fcntl(fd, DARWIN_F_SETFL, flFlags | DARWIN_O_NONBLOCK) } < 0i32) {
        return darwinSockErrno()
    }
    var one: Int32 = 1i32
    let _ = unsafe {
        setsockopt(fd, DARWIN_SOL_SOCKET, DARWIN_SO_NOSIGPIPE,
            CPointer<UInt8>(inout one), 4u32)
    }
    return SysResult.make(0i64)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalCreateSocket(domain: Int32, sockType: Int32, protocol: Int32): SysResult {
    let cleanType = sockType & 0xFFi32
    let fd = unsafe { socket(domain, cleanType, protocol) }
    if (fd < 0i32) { return darwinSockErrno() }
    let cfg = darwinConfigureNewSocket(fd)
    if (cfg.isErr()) {
        let _ = sysClose(fd)
        return cfg
    }
    return SysResult.make(Int64(fd))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalBind(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    let r = unsafe { bind(fd, darwinU8Ptr(addrPtr), addrLen) }
    return if (r == 0i32) { SysResult.make(0i64) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalListen(fd: Int32, backlog: Int32): SysResult {
    let r = unsafe { listen(fd, backlog) }
    return if (r == 0i32) { SysResult.make(0i64) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalAccept4(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    while (true) {
        let connFd = unsafe {
            accept(fd, darwinU8Ptr(addrPtr), darwinU32Ptr(addrLenPtr))
        }
        if (connFd < 0i32) {
            let err = darwinSockErrno()
            let e = err.errno()
            if (e == SYS_EINTR || e == DARWIN_ECONNABORTED) {
                continue
            }
            return err
        }
        let cfg = darwinConfigureNewSocket(connFd)
        if (cfg.isErr()) {
            let _ = sysClose(connFd)
            return cfg
        }
        return SysResult.make(Int64(connFd))
    }
    return SysResult.make(-Int64(SYS_EINVAL))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalConnect(fd: Int32, addrPtr: UInt64, addrLen: UInt32): SysResult {
    let r = unsafe { connect(fd, darwinU8Ptr(addrPtr), addrLen) }
    return if (r == 0i32) { SysResult.make(0i64) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSendto(
    fd: Int32,
    buf: UInt64,
    len: UInt64,
    flags: Int32,
    destAddr: UInt64,
    destLen: UInt32
): SysResult {
    let n = if (destAddr == 0u64 && destLen == 0u32) {
        Int64(unsafe { send(fd, darwinU8Ptr(buf), UIntNative(len), flags) })
    } else {
        Int64(unsafe {
            sendto(fd, darwinU8Ptr(buf), UIntNative(len), flags, darwinU8Ptr(destAddr), destLen)
        })
    }
    return if (n >= 0i64) { SysResult.make(n) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalRecvfrom(
    fd: Int32,
    buf: UInt64,
    len: UInt64,
    flags: Int32,
    srcAddr: UInt64,
    srcLenPtr: UInt64
): SysResult {
    let n = if (srcAddr == 0u64) {
        Int64(unsafe { recv(fd, darwinU8Ptr(buf), UIntNative(len), flags) })
    } else {
        Int64(unsafe {
            recvfrom(fd, darwinU8Ptr(buf), UIntNative(len), flags, darwinU8Ptr(srcAddr), darwinU32Ptr(srcLenPtr))
        })
    }
    return if (n >= 0i64) { SysResult.make(n) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalShutdown(fd: Int32, how: Int32): SysResult {
    let r = unsafe { shutdown(fd, how) }
    return if (r == 0i32) { SysResult.make(0i64) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalClose(fd: Int32): SysResult {
    return sysClose(fd)
}

// std.net uses the native option number but reads and writes whole seconds.
// XNU's SO_LINGER uses ticks, so use the seconds variant in both directions.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func darwinSockOptName(level: Int32, optname: Int32): Int32 {
    if (level == DARWIN_SOL_SOCKET && optname == DARWIN_SO_LINGER) { return DARWIN_SO_LINGER_SEC }
    return optname
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalSetSockOpt(
    fd: Int32,
    level: Int32,
    optname: Int32,
    optval: UInt64,
    optlen: UInt32
): SysResult {
    let r = unsafe { setsockopt(fd, level, darwinSockOptName(level, optname), darwinU8Ptr(optval), optlen) }
    return if (r == 0i32) { SysResult.make(0i64) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockOpt(
    fd: Int32,
    level: Int32,
    optname: Int32,
    optval: UInt64,
    optlenPtr: UInt64
): SysResult {
    let r = unsafe { getsockopt(fd, level, darwinSockOptName(level, optname), darwinU8Ptr(optval), darwinU32Ptr(optlenPtr)) }
    return if (r == 0i32) { SysResult.make(0i64) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetSockName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    let r = unsafe { getsockname(fd, darwinU8Ptr(addrPtr), darwinU32Ptr(addrLenPtr)) }
    return if (r == 0i32) { SysResult.make(0i64) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalGetPeerName(fd: Int32, addrPtr: UInt64, addrLenPtr: UInt64): SysResult {
    let r = unsafe { getpeername(fd, darwinU8Ptr(addrPtr), darwinU32Ptr(addrLenPtr)) }
    return if (r == 0i32) { SysResult.make(0i64) } else { darwinSockErrno() }
}

// Mirrors `CJThread/src/aio/tcpsock/src/macos/tcpsock.cpp`:
//   SO_KEEPALIVE (0x0008), TCP_KEEPALIVE (0x0010), TCP_KEEPINTVL (0x0101), TCP_KEEPCNT (0x0102).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPalKeepAliveSet(fd: Int32, cfgPtr: UInt64): Int32 {
    if (cfgPtr == 0u64) { return SYS_EINVAL }
    let keepAlive = rawReadU32(cfgPtr)
    let r0 = netPalSetSockOpt(fd, DARWIN_SOL_SOCKET, DARWIN_SO_KEEPALIVE, cfgPtr, 4u32)
    if (r0.isErr()) { return r0.errno() }
    if (keepAlive == 0u32) { return 0i32 }
    let r1 = netPalSetSockOpt(fd, DARWIN_IPPROTO_TCP, DARWIN_TCP_KEEPALIVE, cfgPtr + 4u64, 4u32)
    if (r1.isErr()) { return r1.errno() }
    let r2 = netPalSetSockOpt(fd, DARWIN_IPPROTO_TCP, DARWIN_TCP_KEEPINTVL, cfgPtr + 8u64, 4u32)
    if (r2.isErr()) { return r2.errno() }
    let r3 = netPalSetSockOpt(fd, DARWIN_IPPROTO_TCP, DARWIN_TCP_KEEPCNT, cfgPtr + 12u64, 4u32)
    if (r3.isErr()) { return r3.errno() }
    return 0i32
}

// Non-blocking 2-span scatter-gather write via Darwin `sendmsg(MSG_DONTWAIT)`.
// `SO_NOSIGPIPE` is set at socket creation/accept time, avoiding `SIGPIPE`.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netPalWritev(fd: Int32, ptr1: UInt64, len1: UInt32, ptr2: UInt64, len2: UInt32): SysResult {
    var iovs = VArray<DarwinIovec, $2>(repeat: DarwinIovec())
    var count = 0i32
    if (len1 != 0u32) {
        var v0 = DarwinIovec()
        v0.iovBase = ptr1
        v0.iovLen = UInt64(len1)
        iovs[Int64(count)] = v0
        count += 1i32
    }
    if (len2 != 0u32) {
        var v1 = DarwinIovec()
        v1.iovBase = ptr2
        v1.iovLen = UInt64(len2)
        iovs[Int64(count)] = v1
        count += 1i32
    }
    var msg = DarwinMsghdr()
    msg.msgIov = UInt64(unsafe { CPointer<DarwinIovec>(inout iovs).toUIntNative() })
    msg.msgIovlen = count
    let n = Int64(unsafe { sendmsg(fd, CPointer<DarwinMsghdr>(inout msg), DARWIN_MSG_DONTWAIT) })
    return if (n >= 0i64) { SysResult.make(n) } else { darwinSockErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func darwinTimeoutNsToPollMs(timeoutNs: UInt64): Int32 {
    if (timeoutNs == !0u64) { return -1i32 }
    if (timeoutNs == 0u64) { return 0i32 }
    let q = timeoutNs / 1_000_000u64
    let r = timeoutNs % 1_000_000u64
    let ms = if (r != 0u64 && q < !0u64) { q + 1u64 } else { q }
    return if (ms > 0x7FFF_FFFFu64) { 0x7FFF_FFFFi32 } else { Int32(ms) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func netPalPoll(fd: Int32, isWrite: Bool, timeoutNs: UInt64): Int32 {
    if (fd < 0i32) { return -SYS_EBADF }
    var pfd = DarwinPollFd()
    pfd.fd = fd
    pfd.events = (if (isWrite) { DARWIN_POLLOUT } else { DARWIN_POLLIN }) | DARWIN_POLLERR | DARWIN_POLLHUP
    let finite = timeoutNs != !0u64 && timeoutNs > 0u64
    var ts = KernelTimespec()
    let startNs = if (finite) {
        sysClockMonotonicNanos(unsafe { CPointer<KernelTimespec>(inout ts) })
    } else {
        0u64
    }
    var remainingNs = timeoutNs
    while (true) {
        pfd.revents = 0i16
        let ms = darwinTimeoutNsToPollMs(remainingNs)
        let rc = unsafe { poll(CPointer<DarwinPollFd>(inout pfd), 1u32, ms) }
        if (rc < 0i32) {
            let err = darwinSockErrno().errno()
            if (err == SYS_EINTR) {
                if (finite) {
                    let nowNs = sysClockMonotonicNanos(unsafe { CPointer<KernelTimespec>(inout ts) })
                    let elapsed = nowNs - startNs
                    if (elapsed >= timeoutNs) { return 0i32 }
                    remainingNs = timeoutNs - elapsed
                }
                continue
            }
            return -err
        }
        if ((pfd.revents & DARWIN_POLLNVAL) != 0i16) { return -SYS_EBADF }
        // poll() takes at most 2^31-1 ms, so a longer deadline needs more than one wait.
        if (rc == 0i32 && finite && ms == 0x7FFF_FFFFi32) {
            let nowNs = sysClockMonotonicNanos(unsafe { CPointer<KernelTimespec>(inout ts) })
            let elapsed = nowNs - startNs
            if (elapsed >= timeoutNs) { return 0i32 }
            remainingNs = timeoutNs - elapsed
            continue
        }
        return rc
    }
    return 0i32
}
