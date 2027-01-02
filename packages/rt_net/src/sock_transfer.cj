package rt_net

import rt_mem.{rawReadU32, rawReadU64}
import rt_sys.{SYS_EINTR, SYS_EAGAIN}

// The API, not the protocol or a non-null address, selects completion handling.
const SOCK_SEND = 0i32
const SOCK_RECV = 1i32
const SOCK_SENDTO = 2i32
const SOCK_RECVFROM = 3i32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sockTransferTimeout(sock: Int64, op: Int32, buf: UInt64, len: UInt32, flags: Int32,
    addrPtr: UInt64, timeoutNs: UInt64): Int32 {
    // Only sendto accepts an empty payload and requires a destination.
    if (buf == 0u64 || (op != SOCK_SENDTO && len == 0u32) ||
        (op == SOCK_SENDTO && (addrPtr == 0u64 || rawReadU64(addrPtr) == 0u64))) {
        let _ = netSockErrnoSet(ERRNO_SOCK_ARG_INVALID)
        return -1i32
    }
    var netType = 0u32
    var fd = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout fd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    if (op == SOCK_SENDTO && netType == NET_TYPE_TCP) {
        let _ = netSockErrnoSet(ERRNO_SOCK_NOT_REGISTERED)
        return -1i32
    }
    let addr = if (addrPtr != 0u64) { rawReadU64(addrPtr) } else { 0u64 }
    var dummyLen = 0u32
    // sendto takes a length; recvfrom writes back through a socklen_t pointer.
    let addrLen = if (op == SOCK_SENDTO) {
        UInt64(rawReadU32(addrPtr + 8u64))
    } else if (op == SOCK_RECVFROM && addr != 0u64) {
        addrPtr + 8u64
    } else if (op == SOCK_RECVFROM) {
        UInt64(unsafe { CPointer<UInt32>(inout dummyLen).toUIntNative() })
    } else { 0u64 }
    let event = if (op == SOCK_SEND || op == SOCK_SENDTO) { SCHDFD_EV_WRITE } else { SCHDFD_EV_READ }
    let tcpRead = op == SOCK_RECV && netType == NET_TYPE_TCP
    @When[os == "Linux" && env != "android" && env != "ohos"]
    let epollTcp = tcpRead && !hasStreamTable() && workerRing() == 0u64
    @When[os != "Linux" || env == "android" || env == "ohos"]
    let epollTcp = false

    // Only the blocking epoll receive window charges lock acquisition to its deadline.
    let deadline = if (epollTcp) { fdDeadline(timeoutNs) } else { 0u64 }
    let entry = getSchdfdEntry(fd, false)
    let lock = schdfdLockEntry(entry, event)
    if (lock != 0i32) { let _ = netSockErrnoSet(lock); return -1i32 }
    let result = if (epollTcp) {
        recvUntil(entry, fd, buf, len, flags, deadline)
    } else {
        transferLocked(fd, op, event, tcpRead, buf, len, flags, addr, addrLen, fdDeadline(timeoutNs))
    }
    let _ = schdfdUnlockEntry(entry, event)
    if (result >= 0i32) { return result }
    let _ = netSockErrnoSet(-result)
    return -1i32
}

// Return a byte count or negative errno. The caller owns the direction lock.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func transferLocked(fd: Int32, op: Int32, event: Int32, tcpRead: Bool, buf: UInt64, len: UInt32,
    flags: Int32, addr: UInt64, addrLen: UInt64, deadline: UInt64): Int32 {
    let kind = if (event == SCHDFD_EV_WRITE) { IO_WRITE } else { IO_READ }
    while (true) {
        // A split read may already have prefetched part of this stream.
        if (tcpRead) {
            let shot = streamRead(fd, IO_READ, buf, len, flags, false)
            if (shot != IO_FALLBACK) {
                if (shot >= 0i32) { return shot }
                let err = if (shot == -SYS_EAGAIN) { streamWait(fd, fdRemaining(deadline), false) } else { -shot }
                if (err == 0i32 || err == IO_FALLBACK) { continue }
                return -mapWaitErr(err)
            }
        }
        @When[os == "Windows"]
        let r = winTransfer(fd, kind, buf, UInt64(len), flags, addr, addrLen, fdRemaining(deadline))
        @When[os != "Windows"]
        let r = if (kind == IO_WRITE) {
            netPalSendto(fd, buf, UInt64(len), flags, addr, UInt32(addrLen))
        } else {
            netPalRecvfrom(fd, buf, UInt64(len), flags, addr, addrLen)
        }
        if (r.isOk()) { return r.valI32() }
        let err = r.errno()
        if (err != SYS_EINTR && err != SYS_EAGAIN) { return -err }
        var remaining = fdRemaining(deadline)
        if (remaining == 0u64) { return -ERRNO_SOCK_TIMEOUT }
        if (err == SYS_EINTR) { continue }
        if (op == SOCK_SEND || op == SOCK_RECV) {
            let result = socketCompletion(fd, kind, buf, UInt64(len), flags, remaining)
            if (result != IO_FALLBACK) {
                return if (result >= 0i32) { result } else { -mapWaitErr(-result) }
            }
            remaining = fdRemaining(deadline)
        }
        let wait = if (deadline == SOCK_NO_TIMEOUT) {
            netSchdfdWaitInlock(fd, event)
        } else {
            netSchdfdWaitInlockTimeout(fd, event, remaining)
        }
        if (wait != 0i32) { return -mapWaitErr(wait) }
    }
    return -ERRNO_SOCK_TIMEOUT
}
