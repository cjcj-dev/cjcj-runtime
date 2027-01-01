// Stream send, receive and readiness waits.

package rt_net

import rt_sys.{SYS_EINTR, SYS_EAGAIN}

// =============================================================================
// Stream & Datagram I/O (Send/Recv/Sendto/Recvfrom + NonBlock + Wait)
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
