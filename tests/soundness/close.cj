package rt_net

import rt_mem.{atomicLoadAcquireU64, rawReadU32}
import rt_sys.sysSchedYield

@FastNative
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, fn: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@FastNative
foreign func pthread_join(id: UInt64, result: CPointer<UInt64>): Int32
@FastNative
foreign func socketpair(domain: Int32, kind: Int32, protocol: Int32, pair: CPointer<Int32>): Int32

@C
func closeSocket(handle: UInt64): UInt64 {
    return UInt64(netSockClose(Int64(handle)))
}

// Hold the same reference as a pending SEND. Once the first close is
// draining, neither a second closer nor a fresh send may reach the OS.
@C
func closeRace(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    let fd = fds[0]
    let sock = netSockHandleMake(UInt32(fd), NET_TYPE_TCP, SOCK_HANDLE_CONNECTION)
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    let entry = getSchdfdEntry(fd, false)
    if (schdfdPin(entry) != 0i32) { return 3 }
    var thread = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout thread), 0u64, closeSocket, UInt64(sock)) } != 0i32) { return 4 }
    while ((atomicLoadAcquireU64(netU64Ptr(entry + FD_OFF_REF)) & SCHDFD_CLOSING_BIT) == 0u64) {
        sysSchedYield()
    }
    if (netSockClose(sock) != -1i32) { return 5 }
    var byte = 1u8
    let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
    if (netSockSendNonBlock(sock, buf, 1u32, 0i32) != -1i32) { return 6 }
    if (netSockRecvNonBlock(sock, buf, 1u32, 0i32) != -1i32) { return 13 }
    if (netTcpRecvNonBlock(sock, buf, 1u32) != -1i32) { return 14 }
    if (netSockRecvfromNonBlock(sock, buf, 1u32, 0i32, 0u64) != -1i32) { return 15 }
    if (netSockWritevNonBlock(fd, buf, 1u32, 0u64, 0u32) != -1i32) { return 16 }
    if (netPalSendto(fd, buf, 1u64, 0i32, 0u64, 0u32).isErr()) { return 7 }
    schdfdDropRef(entry)
    var result = 1u64
    if (unsafe { pthread_join(thread, CPointer<UInt64>(inout result)) } != 0i32 || result != 0u64) { return 8 }
    // Reuse the number outside Schdfd. A stale handle must leave it alone.
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 9 }
    if (fds[0] != fd || netSockClose(sock) != -1i32) { return 10 }
    if (netSockSendNonBlock(sock, buf, 1u32, 0i32) != -1i32) { return 11 }
    if (netSockRecvNonBlock(sock, buf, 1u32, 0i32) != -1i32) { return 17 }
    if (netTcpRecvNonBlock(sock, buf, 1u32) != -1i32) { return 18 }
    if (netSockRecvfromNonBlock(sock, buf, 1u32, 0i32, 0u64) != -1i32) { return 19 }
    if (netSockWritevNonBlock(fd, buf, 1u32, 0u64, 0u32) != -1i32) { return 20 }
    if (netSchdfdRegister(fd) != 0i32 || netSockSendNonBlock(sock, buf, 1u32, 0i32) != 1i32) { return 12 }
    return netSockClose(sock)
}

@FastNative
foreign func shutdown(fd: Int32, how: Int32): Int32

@C
func recvWindow(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    let fd = fds[0]
    let sock = netSockHandleMake(UInt32(fd), NET_TYPE_TCP, SOCK_HANDLE_CONNECTION)
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    var byte = 42u8
    let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
    if (netSockRecvNonBlock(sock, buf, 1u32, 0i32) != -1i32 || netSockErrnoGet() != ERRNO_SOCK_EAGAIN) { return 3 }
    let until = fdDeadline(50000000u64)
    if (netSockRecvTimeout(sock, buf, 1u32, 0i32, 50000000u64) != -1i32 ||
        netSockErrnoGet() != ERRNO_SOCK_TIMEOUT || fdRemaining(until) != 0u64) { return 4 }
    if (netPalSendto(fds[1], buf, 1u64, 0i32, 0u64, 0u32).isErr() ||
        unsafe { shutdown(fds[1], 1i32) } != 0i32) { return 5 }
    byte = 0u8
    if (netSockRecvTimeout(sock, buf, 1u32, 0i32, 0u64) != 1i32 || byte != 42u8) { return 6 }
    if (netSockRecv(sock, buf, 1u32, 0i32) != 0i32) { return 7 }
    return netSockClose(sock)
}

@C
func zeroTimeoutReady(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    let fd = fds[0]
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    if (netSchdfdWaitTimeout(fd, SCHDFD_EV_READ, 0u64) != ERRNO_SCHDFD_TIMEOUT) { return 3 }
    var byte = 42u8
    let buf = UInt64(unsafe { CPointer<UInt8>(inout byte).toUIntNative() })
    if (netPalSendto(fds[1], buf, 1u64, 0i32, 0u64, 0u32).isErr()) { return 4 }
    if (netSchdfdWaitTimeout(fd, SCHDFD_EV_READ, 0u64) != 0i32) { return 5 }
    if (schdfdWaitUntil(getSchdfdEntry(fd, false), fd, SCHDFD_EV_READ, 10u64, 1u64) != 0i32) { return 6 }
    if (fdDeadline(!0u64 - 1u64) != !0u64 - 1u64 || fdDeadline(!0u64) != !0u64) { return 7 }
    return netSockClose(netSockHandleMake(UInt32(fd), NET_TYPE_TCP, SOCK_HANDLE_CONNECTION))
}

// Regression test for Wave-2B1 Bug #6: double netSocketBufferClose while an active
// I/O operation holds a reference must NOT double-decrement count / unmap the slab.
@C
func sockBufDoubleClose(): Int32 {
    var fds = VArray<Int32, $2>(repeat: 0i32)
    if (unsafe { socketpair(NET_AF_UNIX, NET_SOCK_STREAM, 0i32, CPointer<Int32>(inout fds)) } != 0i32) { return 1 }
    let fd = fds[0]
    let sock = netSockHandleMake(UInt32(fd), NET_TYPE_TCP, SOCK_HANDLE_CONNECTION)
    if (netSchdfdRegister(fd) != 0i32) { return 2 }
    let sb = netSocketBufferInit(sock, 4096i32, 4096i32)
    if (sb == 0u64) { return 3 }
    // Simulate an active reader/writer holding a slab reference (count: 1 -> 2).
    if (sbIncRef(sb)) { return 4 }
    // First close owns the handle transition and drops the owner ref (count: 2 -> 1).
    if (netSocketBufferClose(sb, -1) != 0i32) { return 5 }
    // Second concurrent close must see SB_INVALID_HANDLE, return -1, and keep count == 1.
    if (netSocketBufferClose(sb, -1) != -1i32) { return 6 }
    if (rawReadU32(sb + SB_OFF_COUNT) != 1u32) { return 7 }
    // Active reader/writer finishing drops the final reference and releases the slab.
    if (!sbDecRef(sb)) { return 8 }
    let _ = netPalClose(fds[1])
    return 0i32
}
