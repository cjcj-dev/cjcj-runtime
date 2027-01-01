// Keepalive, socket addresses and socket options.

package rt_net

import rt_mem.{rawReadU64}

// =============================================================================
// KeepAlive, Local/Peer Address, Socket Options & Netpoll Wrappers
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
