// Layer 3e (`rt_net`) — Pure-Cangjie `SocketBuffer` & `std.net` Native Helpers
//
// Replaces C `stdlib/libs/std/net/native/socket_buffer.c` and `utils.c`:
//   - `CJ_SOCKET_BufferInit`, `CJ_SOCKET_BufferSetHandle`, `CJ_SOCKET_BufferRead`,
//     `CJ_SOCKET_BufferRecvFrom`, `CJ_SOCKET_BufferWrite`, `CJ_SOCKET_BufferSendto`,
//     `CJ_SOCKET_BufferRCopy`, `CJ_SOCKET_BufferWCopy`, `CJ_SOCKET_BufferClose`,
//     `CJ_SOCKET_ClampWindowSize`
//   - `CJ_SOCKET_TcpRecvNonBlock`, `CJ_GetOptionInt`, `CJ_SetOptionInt`
//   - `CJ_RawAddressCreate`, `CJ_RawAddressLenGet`, `CJ_RawAddressDestroy`
//
// Zero C/C++, zero libc `malloc`/`free` (uses `rt_sys.vmemCommitAnon` /
// `vmemRelease` off-heap pages), 100% `--freestanding` & `@NoHeapAlloc` clean.

package rt_net

import rt_sys.{sysCarrierTid, SYS_EINTR, SYS_EAGAIN, vmemCommitAnon, vmemRelease}
import rt_mem.{
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    rawMemCopy,
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicFetchAddU32,
    atomicFetchSubU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicCasValU64,
    atomicExchangeU64
}

// `struct SocketBuffer` layout (48 bytes):
//   rBufSize@0 (Int32), wBufSize@4 (Int32),
//   rBuf@8 (UInt64), wBuf@16 (UInt64),
//   handle@24 (atomic Int64), count@32 (atomic UInt32),
//   totalAllocBytes@40 (UInt64 — single contiguous vmem slab holding struct+rBuf+wBuf!)
const SB_OFF_RSIZE: UInt64 = 0u64
const SB_OFF_WSIZE: UInt64 = 4u64
const SB_OFF_RBUF: UInt64 = 8u64
const SB_OFF_WBUF: UInt64 = 16u64
const SB_OFF_HANDLE: UInt64 = 24u64
const SB_OFF_COUNT: UInt64 = 32u64
const SB_OFF_SLAB_BYTES: UInt64 = 40u64
const SB_HDR_BYTES: UInt64 = 64u64

const SB_MAX_BUF_BYTES: Int32 = 0x1000_0000i32 // 256 MiB cap per buffer
const SB_INVALID_HANDLE: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func sbAlignPage(n: UInt64): UInt64 {
    return (n + 4095u64) & (!4095u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketClampWindowSize(bufOff: UInt64, requestedSize: Int32, bufSize: Int32): Int32 {
    if (requestedSize <= 0i32 || bufSize <= 0i32) { return 0i32 }
    if (bufOff >= UInt64(bufSize)) { return 0i32 }
    let remaining = UInt64(bufSize) - bufOff
    if (UInt64(requestedSize) > remaining) {
        return Int32(remaining)
    }
    return requestedSize
}

// `CJ_SOCKET_BufferInit`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferInit(handle: Int64, rBufSize: Int32, wBufSize: Int32): UInt64 {
    if (handle == -1 || rBufSize <= 0i32 || wBufSize <= 0i32) { return 0u64 }
    if (rBufSize > SB_MAX_BUF_BYTES || wBufSize > SB_MAX_BUF_BYTES) { return 0u64 }
    let rSz = UInt64(rBufSize)
    let wSz = UInt64(wBufSize)
    let totalBytes = sbAlignPage(SB_HDR_BYTES + rSz + wSz)
    let slab = vmemCommitAnon(totalBytes)
    if (slab == 0u64) { return 0u64 }
    rawMemZero(slab, SB_HDR_BYTES)
    rawWriteU32(slab + SB_OFF_RSIZE, UInt32(rBufSize))
    rawWriteU32(slab + SB_OFF_WSIZE, UInt32(wBufSize))
    rawWriteU64(slab + SB_OFF_RBUF, slab + SB_HDR_BYTES)
    rawWriteU64(slab + SB_OFF_WBUF, slab + SB_HDR_BYTES + rSz)
    atomicStoreReleaseU64(netU64Ptr(slab + SB_OFF_HANDLE), UInt64(handle))
    atomicStoreReleaseU32(netU32Ptr(slab + SB_OFF_COUNT), 1u32)
    rawWriteU64(slab + SB_OFF_SLAB_BYTES, totalBytes)
    return slab
}

// `CJ_SOCKET_BufferSetHandle` (atomic handle-only swap without touching `count`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferSetHandle(sockBuf: UInt64, newHandle: Int64): UInt64 {
    if (sockBuf == 0u64) { return 0u64 }
    atomicStoreReleaseU64(netU64Ptr(sockBuf + SB_OFF_HANDLE), UInt64(newHandle))
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sbIncRef(sockBuf: UInt64): Bool {
    if (sockBuf == 0u64) { return true }
    let cntPtr = netU32Ptr(sockBuf + SB_OFF_COUNT)
    while (true) {
        let cur = atomicLoadAcquireU32(cntPtr)
        if (cur == 0u32) { return true }
        if (atomicCasValU32(cntPtr, cur, cur + 1u32) == cur) { break }
    }
    let handle = atomicLoadAcquireU64(netU64Ptr(sockBuf + SB_OFF_HANDLE))
    if (handle == SB_INVALID_HANDLE) {
        // Close may already have dropped its reference.
        let _ = sbDecRef(sockBuf)
        return true
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func sbDecRef(sockBuf: UInt64): Bool {
    let cntPtr = netU32Ptr(sockBuf + SB_OFF_COUNT)
    let prev = atomicFetchSubU32(cntPtr, 1u32)
    if (prev == 1u32) {
        atomicStoreReleaseU64(netU64Ptr(sockBuf + SB_OFF_HANDLE), SB_INVALID_HANDLE)
        let bytes = rawReadU64(sockBuf + SB_OFF_SLAB_BYTES)
        if (bytes > 0u64) {
            let _ = vmemRelease(sockBuf, bytes)
        }
        return true
    }
    return false
}

// Hold the slab reference across the entire call, including any parked
// RECV/SEND and its cancellation. The kernel only sees these off-heap
// addresses. A concurrent BufferClose cannot unmap them before the CQE.
// `CJ_SOCKET_BufferRead`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferRead(
    sockBuf: UInt64,
    bufOff: UInt64,
    readSize: Int32,
    timeout: Int64,
    flags: Int32
): Int32 {
    if (sbIncRef(sockBuf)) { return 0i32 }
    let handle = Int64(atomicLoadAcquireU64(netU64Ptr(sockBuf + SB_OFF_HANDLE)))
    let rSize = Int32(rawReadU32(sockBuf + SB_OFF_RSIZE))
    let maxRead = netSocketClampWindowSize(bufOff, readSize, rSize)
    if (maxRead == 0i32) {
        let _ = sbDecRef(sockBuf)
        return 0i32
    }
    let dst = rawReadU64(sockBuf + SB_OFF_RBUF) + bufOff
    let recvLen = if (timeout < 0) {
        netSockRecv(handle, dst, UInt32(maxRead), flags)
    } else {
        netSockRecvTimeout(handle, dst, UInt32(maxRead), flags, UInt64(timeout))
    }
    if (sbDecRef(sockBuf)) { return 0i32 }
    return recvLen
}

// `CJ_SOCKET_BufferRecvFrom`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferRecvFrom(
    sockBuf: UInt64,
    bufOff: UInt64,
    readSize: Int32,
    timeout: Int64,
    addrPtr: UInt64,
    flags: Int32
): Int32 {
    if (sbIncRef(sockBuf)) { return 0i32 }
    let handle = Int64(atomicLoadAcquireU64(netU64Ptr(sockBuf + SB_OFF_HANDLE)))
    let rSize = Int32(rawReadU32(sockBuf + SB_OFF_RSIZE))
    let maxRead = netSocketClampWindowSize(bufOff, readSize, rSize)
    if (maxRead == 0i32) {
        let _ = sbDecRef(sockBuf)
        return 0i32
    }
    let dst = rawReadU64(sockBuf + SB_OFF_RBUF) + bufOff
    let recvLen = if (timeout < 0) {
        netSockRecvfrom(handle, dst, UInt32(maxRead), flags, addrPtr)
    } else {
        netSockRecvfromTimeout(handle, dst, UInt32(maxRead), flags, addrPtr, UInt64(timeout))
    }
    if (sbDecRef(sockBuf)) { return 0i32 }
    return recvLen
}

// `CJ_SOCKET_BufferWrite`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferWrite(
    sockBuf: UInt64,
    bufOff: UInt64,
    writeSize: Int32,
    timeout: Int64,
    flags: Int32
): Int32 {
    if (sbIncRef(sockBuf)) { return 0i32 }
    let handle = Int64(atomicLoadAcquireU64(netU64Ptr(sockBuf + SB_OFF_HANDLE)))
    let wSize = Int32(rawReadU32(sockBuf + SB_OFF_WSIZE))
    let maxWrite = netSocketClampWindowSize(bufOff, writeSize, wSize)
    if (maxWrite == 0i32) {
        let _ = sbDecRef(sockBuf)
        return 0i32
    }
    let src = rawReadU64(sockBuf + SB_OFF_WBUF) + bufOff
    let sendLen = if (timeout < 0) {
        netSockSend(handle, src, UInt32(maxWrite), flags)
    } else {
        netSockSendTimeout(handle, src, UInt32(maxWrite), flags, UInt64(timeout))
    }
    let _ = sbDecRef(sockBuf)
    return sendLen
}

// `CJ_SOCKET_BufferSendto`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferSendto(
    sockBuf: UInt64,
    bufOff: UInt64,
    writeSize: Int32,
    timeout: Int64,
    addrPtr: UInt64,
    flags: Int32
): Int32 {
    if (sbIncRef(sockBuf)) { return 0i32 }
    let handle = Int64(atomicLoadAcquireU64(netU64Ptr(sockBuf + SB_OFF_HANDLE)))
    let wSize = Int32(rawReadU32(sockBuf + SB_OFF_WSIZE))
    let maxWrite = netSocketClampWindowSize(bufOff, writeSize, wSize)
    if (maxWrite == 0i32) {
        let _ = sbDecRef(sockBuf)
        return 0i32
    }
    let src = rawReadU64(sockBuf + SB_OFF_WBUF) + bufOff
    let sendLen = if (timeout < 0) {
        netSockSendto(handle, src, UInt32(maxWrite), flags, addrPtr)
    } else {
        netSockSendtoTimeout(handle, src, UInt32(maxWrite), flags, addrPtr, UInt64(timeout))
    }
    let _ = sbDecRef(sockBuf)
    return sendLen
}

// `CJ_SOCKET_BufferRCopy`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferRCopy(
    sockBuf: UInt64,
    arrBuf: UInt64,
    bufLen: Int64,
    copyLen: Int32
): Int32 {
    if (bufLen <= 0 || copyLen <= 0i32 || arrBuf == 0u64) { return 0i32 }
    if (sbIncRef(sockBuf)) { return 0i32 }
    let rSize = Int32(rawReadU32(sockBuf + SB_OFF_RSIZE))
    if (copyLen > rSize || Int64(copyLen) > bufLen) {
        let _ = sbDecRef(sockBuf)
        return -1i32
    }
    rawMemCopy(arrBuf, rawReadU64(sockBuf + SB_OFF_RBUF), UInt64(copyLen))
    let _ = sbDecRef(sockBuf)
    return copyLen
}

// `CJ_SOCKET_BufferWCopy`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferWCopy(
    sockBuf: UInt64,
    arrBuf: UInt64,
    bufLen: Int64,
    copyLen: Int32
): Int32 {
    if (bufLen <= 0 || copyLen <= 0i32 || arrBuf == 0u64) { return 0i32 }
    if (sbIncRef(sockBuf)) { return 0i32 }
    let wSize = Int32(rawReadU32(sockBuf + SB_OFF_WSIZE))
    if (copyLen > wSize || Int64(copyLen) > bufLen) {
        if (sbDecRef(sockBuf)) { return 0i32 }
        return -1i32
    }
    rawMemCopy(rawReadU64(sockBuf + SB_OFF_WBUF), arrBuf, UInt64(copyLen))
    if (sbDecRef(sockBuf)) { return 0i32 }
    return copyLen
}

// `CJ_SOCKET_BufferClose`
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSocketBufferClose(sockBuf: UInt64, knownHandle: Int64): Int32 {
    if (sockBuf == 0u64) { return -1i32 }
    let hPtr = netU64Ptr(sockBuf + SB_OFF_HANDLE)
    var handle: UInt64 = SB_INVALID_HANDLE
    if (knownHandle == -1) {
        handle = atomicExchangeU64(hPtr, SB_INVALID_HANDLE)
        if (handle == SB_INVALID_HANDLE) { return -1i32 }
    } else {
        let expect = UInt64(knownHandle)
        if (expect == SB_INVALID_HANDLE) { return -1i32 }
        let prev = atomicCasValU64(hPtr, expect, SB_INVALID_HANDLE)
        if (prev != expect) { return -1i32 }
        handle = expect
    }
    let _ = netSockClose(Int64(handle))
    let _ = sbDecRef(sockBuf)
    return 0i32
}

// `CJ_SOCKET_TcpRecvNonBlock` (`utils.c:31-51`: returns -2 on EAGAIN)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netTcpRecvNonBlock(sock: Int64, buf: UInt64, len: UInt32): Int32 {
    var netType: UInt32 = 0u32
    var rawFd: Int32 = -1i32
    if (netSockHandleParse(sock, Int32(SOCK_HANDLE_CONNECTION),
        UInt64(unsafe { CPointer<UInt8>(inout netType).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout rawFd).toUIntNative() })) != 0i32) {
        return -1i32
    }
    let entry = getSchdfdEntry(rawFd, false)
    let pin = schdfdPin(entry)
    if (pin != 0i32) {
        let _ = netSockErrnoSet(pin)
        return -1i32
    }
    var result: Int32 = -1i32
    while (true) {
        let r = netPalRecvfrom(rawFd, buf, UInt64(len), NET_MSG_DONTWAIT, 0u64, 0u64)
        if (r.isOk()) { result = r.valI32(); break }
        let e = r.errno()
        if (e == SYS_EINTR) { continue }
        if (e == SYS_EAGAIN) { result = -2i32; break }
        let _ = netSockErrnoSet(e)
        break
    }
    schdfdDropRef(entry)
    return result
}

// `CJ_GetOptionInt` (`utils.c:89-98`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netGetOptionInt(sock: Int64, level: Int32, optname: Int32): Int32 {
    var optval: Int32 = 0i32
    var optlen: Int32 = 4i32
    let rc = netSockOptionGet(
        sock, level, optname,
        UInt64(unsafe { CPointer<UInt8>(inout optval).toUIntNative() }),
        UInt64(unsafe { CPointer<UInt8>(inout optlen).toUIntNative() })
    )
    if (rc != 0i32) { return -1i32 }
    return optval
}

// `CJ_SetOptionInt` (`utils.c:100-105`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netSetOptionInt(sock: Int64, level: Int32, optname: Int32, optval: Int32): Int32 {
    var val = optval
    return netSockOptionSet(
        sock, level, optname,
        UInt64(unsafe { CPointer<UInt8>(inout val).toUIntNative() }),
        4i32
    )
}

// A bounded array of independent ownership slots avoids a freelist ABA
// race. Each carrier starts on its own cache line. Destruction can occur
// on any carrier. Excess pages go straight back to the OS.
var g_rawAddressPool = VArray<UInt64, $64>(repeat: 0u64)

@Frozen @OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rawAddressSlots(): UInt64 {
    let base = unsafe { UInt64(CPointer<UInt64>(inout g_rawAddressPool).toUIntNative()) }
    return base + (UInt64(sysCarrierTid()) & 7u64) * 64u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rawAddressPage(): UInt64 {
    let base = rawAddressSlots()
    var pos = base
    while (pos < base + 64u64) {
        let slot = netU64Ptr(pos)
        if (atomicLoadAcquireU64(slot) != 0u64) {
            let page = atomicExchangeU64(slot, 0u64)
            if (page != 0u64) { return page }
        }
        pos += 8u64
    }
    return vmemCommitAnon(4096u64)
}

// `CJ_RawAddressCreate` (`utils.c:112-127`): single off-heap 4 KiB page storing
// `NetSockAddr` at +0 (`sockaddr` pointing to +32, `addrLen` = size) and payload at +32.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netRawAddressCreate(arrPtr: UInt64, size: UInt32): UInt64 {
    if (arrPtr == 0u64 || size == 0u32 || size > 3968u32) { return 0u64 }
    let page = rawAddressPage()
    if (page == 0u64) { return 0u64 }
    let payload = page + 32u64
    rawWriteU64(page, payload)
    rawWriteU32(page + 8u64, size)
    rawMemCopy(payload, arrPtr, UInt64(size))
    return page
}

// `CJ_RawAddressLenGet` (`utils.c:129-132`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netRawAddressLenGet(addrPtr: UInt64): UInt32 {
    if (addrPtr == 0u64) { return 0u32 }
    return rawReadU32(addrPtr + 8u64)
}

// `CJ_RawAddressDestroy` (`utils.c:134-143`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netRawAddressDestroy(addrPtr: UInt64): UInt64 {
    if (addrPtr != 0u64) {
        // Preserve the zero-filled mapping contract, including padding.
        rawMemZero(addrPtr, 4096u64)
        let base = rawAddressSlots()
        var pos = base
        while (pos < base + 64u64) {
            let slot = netU64Ptr(pos)
            if (atomicLoadAcquireU64(slot) == 0u64 && atomicCasValU64(slot, 0u64, addrPtr) == 0u64) {
                return 0u64
            }
            pos += 8u64
        }
        let _ = vmemRelease(addrPtr, 4096u64)
    }
    return 0u64
}
