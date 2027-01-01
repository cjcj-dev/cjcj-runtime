// Datagram sendto and recvfrom.

package rt_net

import rt_sys.{SYS_EINTR, SYS_EAGAIN}
import rt_mem.{rawReadU32, rawReadU64}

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
