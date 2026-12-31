// One completion port per scheduler. NP_CONSUMER serializes access to the
// batch buffer, including the monitor's non-blocking probes.
package rt_sched

@When[os == "Windows"]
import rt_sys.{WinOverlappedEntry, sysPollCreate, sysPollAddHandle, sysPollWaitEx,
    sysPollPost, winCloseHandle, winSkipCompletion, winCancelIo}
@When[os == "Windows"]
import rt_mem.{rawReadU64, rawWriteU64, rawWriteU32, atomicLoadAcquireU32, atomicLoadAcquireU64,
    atomicCasValU64, atomicStoreReleaseU32, atomicStoreReleaseU64}

// Each direction owns a Win64 OVERLAPPED for the lifetime of the entry.
// The timers, descriptor and operations never move, even across GC.
@When[os == "Windows"]
const WIN_READ = SCHDFD_WRITE_TIMER + TN_SIZE
@When[os == "Windows"]
const WIN_WRITE = WIN_READ + 32u64
@When[os == "Windows"]
public const SCHDFD_ENTRY_BYTES = WIN_WRITE + 32u64
@When[os == "Windows"]
const WIN_SKIP_SUCCESS = 8u32
@When[os == "Windows"]
const NETPOLL_BREAK_KEY = PD_NETPOLL_BREAK

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollCreate(): UInt64 {
    let np = schedCalloc(NP_EVENTS + 32u64 * UInt64(POLL_EVENTS))
    if (np == 0u64) { return 0u64 }
    let port = sysPollCreate()
    if (port.isErr()) { schedFree(np); return 0u64 }
    rawWriteU64(np, port.valU64())
    return np
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollExit(np: UInt64): UInt64 {
    if (np != 0u64) {
        let _ = winCloseHandle(rawReadU64(np))
        schedFree(np)
    }
    return 0u64
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollAdd(np: UInt64, fd: Int32, key: UInt64, events: UInt32): Int32 {
    return unsafe { winNetpollAdd(np, UInt64(fd), key, events) }
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winNetpollAdd(np: UInt64, fd: UInt64, key: UInt64, _: UInt32): Int32 {
    if (np == 0u64) { return ERRNO_NETPOLL_UNINIT }
    let rc = sysPollAddHandle(rawReadU64(np), fd, key)
    return if (rc.isErr()) { rc.errno() } else { 0i32 }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSetCompletionModes(fd: Int32, pd: UInt64): Unit {
    if (winSkipCompletion(UInt64(fd))) { rawWriteU32(pd + PD_FLAGS, PD_INLINE | WIN_SKIP_SUCCESS) }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollDel(np: UInt64, _: Int32): Int32 {
    return unsafe { winNetpollDel(np, 0u64) }
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winNetpollDel(np: UInt64, _: UInt64): Int32 {
    // Only closesocket releases the association.
    return if (np == 0u64) { ERRNO_NETPOLL_UNINIT } else { 0i32 }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveNetpollWait(np: UInt64, addr: UInt64, count: Int32, ms: Int32): Int32 {
    if (np == 0u64 || addr == 0u64 || count <= 0i32) { return -1i32 }
    let entries = CPointer<WinOverlappedEntry>(u64ToU8Ptr(addr))
    let n = if (count > POLL_EVENTS) { POLL_EVENTS } else { count }
    let token = workerCall(MN_ENTER_SAFE, 0u64, 0u64)
    let r = sysPollWaitEx(rawReadU64(np), entries, UInt32(n), UInt32(ms))
    let _ = workerCall(MN_LEAVE_SAFE, token, 0u64)
    return if (r.isErr()) { -1i32 } else { r.valI32() }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func transferBreak(np: UInt64, _: Bool): Unit {
    if (!sysPollPost(rawReadU64(np), 0u32, NETPOLL_BREAK_KEY, 0u64)) {
        atomicStoreReleaseU32(u64ToU32Ptr(np + NP_BREAK_PENDING), 0u32)
    }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedWinOverlapped(pd: UInt64, ev: Int32): UInt64 {
    return pd - SCHDFD_POLL_OFF + (if (ev == SCHDPOLL_READ) { WIN_READ } else { WIN_WRITE })
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func pollOwned(sch: UInt64, np: UInt64, out: UInt64, capacity: UInt32, ms: Int32): Int32 {
    if (capacity == 0u32 || out == 0u64 ||
        atomicLoadAcquireU32(u64ToU32Ptr(sch + SCH_OFF_STATE)) == SCHD_STATE_SUSPENDING) { return 0i32 }
    let n = schedLiveNetpollWait(np, np + NP_EVENTS, Int32(capacity), ms)
    var ready = 0i32
    var i = 0i32
    while (i < n) {
        let entry = np + NP_EVENTS + UInt64(i) * 32u64
        let key = rawReadU64(entry)
        let ov = rawReadU64(entry + 8u64)
        i += 1i32
        if (key == NETPOLL_BREAK_KEY) {
            atomicStoreReleaseU32(u64ToU32Ptr(np + NP_BREAK_PENDING), 0u32)
            continue
        }
        if (ov == 0u64 || (key & 3u64) != PD_SOCKET_TAG) { continue }
        let pd = pinSocketEvent(np, key)
        if (pd == 0u64) { continue }
        let ev = if (ov == schedWinOverlapped(pd, SCHDPOLL_READ)) { SCHDPOLL_READ } else { SCHDPOLL_WRITE }
        // Failed and cancelled packets must be delivered too. The submitter
        // retrieves status and bytes with WSAGetOverlappedResult.
        if (ov == schedWinOverlapped(pd, ev)) {
            let task = pollUnblock(pd, ev, true)
            if (task != 0u64) {
                rawWriteU64(out + UInt64(ready) * 8u64, task)
                ready += 1i32
            }
        }
        atomicStoreReleaseU64(u64ToU64Ptr(pd + PD_COOKIE), key)
    }
    if (rawReadU64(sch + SCH_OFF_NP_CLOSING_PD) != 0u64) { schdpollFreeClosingPds(sch) }
    return if (n < 0i32) { n } else { ready }
}

// The submitting task retains its direction lock and Schdfd reference
// until the packet is consumed. A timeout or close wakes it to cancel,
// then it parks again even if CancelIoEx reports ERROR_NOT_FOUND (a
// completion may already be in another worker's batch).
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedWinAwait(pd: UInt64, fd: Int32, ev: Int32, mask: UInt64, immediate: Bool): Unit {
    let flags = u64ToU32Ptr(pd + PD_FLAGS)
    if (immediate && (atomicLoadAcquireU32(flags) & WIN_SKIP_SUCCESS) != 0u32) { return }
    let bit = if (ev == SCHDPOLL_READ) { 1u32 } else { 2u32 }
    let addr = pollWaiter(pd, ev)
    let slot = u64ToU64Ptr(addr)
    let park: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampPollWaitPark
    let ov = schedWinOverlapped(pd, ev)
    var cancelled = false
    while (true) {
        if (atomicCasValU64(slot, PD_READY, PD_NOWAIT) == PD_READY) {
            // Guard against a stale completion packet waking a still-pending overlapped op (STATUS_PENDING = 0x103).
            if (immediate || (atomicLoadAcquireU64(u64ToU64Ptr(ov)) & 0xFFFF_FFFFu64) != 0x103u64) { return }
            continue
        }
        if (atomicCasValU64(slot, PD_NOWAIT, PD_WAIT) != PD_NOWAIT) { continue }
        if (!cancelled && ((atomicLoadAcquireU32(flags) | atomicLoadAcquireU32(u64ToU32Ptr(mask))) & bit) != 0u32) {
            cancelled = true
            winCancelIo(UInt64(fd), ov)
        }
        let _ = schedLiveCJThreadPark(UInt64(CPointer<Unit>(park).toUIntNative()), 0u32, addr)
    }
}
