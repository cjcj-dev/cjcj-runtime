// Runtime netpoll entry points for `std.net`.

package rt_net

import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}
import rt_sched.{
    schedLiveNetpollCreate, schedLiveNetpollExit, schedLiveNetpollAdd, schedLiveNetpollDel,
    schedLiveNetpollWait, schedLiveSchdpollNotifyAdd, schedLiveSchdpollNotifyDel
}

// Netpoll / Notify direct exports (mirroring `NetPoll*` / `CJ_Netpoll*` surface)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollCreate(): UInt64 {
    return schedLiveNetpollCreate()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollExit(npfd: UInt64): UInt64 {
    return schedLiveNetpollExit(npfd)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollAdd(npfd: UInt64, fd: Int32, data: UInt64, events: UInt32): Int32 {
    return schedLiveNetpollAdd(npfd, fd, data, events)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollDel(npfd: UInt64, fd: Int32): Int32 {
    return schedLiveNetpollDel(npfd, fd)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollWait(npfd: UInt64, eventsAddr: UInt64, maxEvents: Int32, timeoutMs: Int32): Int32 {
    if (timeoutMs == 0i32) { return schedLiveNetpollWait(npfd, eventsAddr, maxEvents, timeoutMs) }
    let tok = syncEnterSaferegion()
    let rc = schedLiveNetpollWait(npfd, eventsAddr, maxEvents, timeoutMs)
    syncLeaveSaferegion(tok)
    return rc
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollNotifyAdd(fd: Int32, events: Int32, fnPtr: UInt64, arg: UInt64): UInt64 {
    return schedLiveSchdpollNotifyAdd(fd, events, fnPtr, arg)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollNotifyDel(fd: Int32, pd: UInt64): Int32 {
    return schedLiveSchdpollNotifyDel(fd, pd)
}
