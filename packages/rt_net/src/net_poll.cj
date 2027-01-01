// Runtime netpoll entry points for `std.net`.

package rt_net

import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}
import rt_sched.{schedLiveNetpollCreate, schedLiveNetpollExit, schedLiveNetpollWait}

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
public func netPollWait(npfd: UInt64, eventsAddr: UInt64, maxEvents: Int32, timeoutMs: Int32): Int32 {
    if (timeoutMs == 0i32) { return schedLiveNetpollWait(npfd, eventsAddr, maxEvents, timeoutMs) }
    let tok = syncEnterSaferegion()
    let rc = schedLiveNetpollWait(npfd, eventsAddr, maxEvents, timeoutMs)
    syncLeaveSaferegion(tok)
    return rc
}
