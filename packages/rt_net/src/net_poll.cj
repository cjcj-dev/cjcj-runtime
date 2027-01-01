// Runtime netpoll entry points for `std.net`.

package rt_net

import rt_sched.{schedLiveNetpollCreate, schedLiveNetpollExit}

// Netpoll / Notify direct exports (mirroring `NetPoll*` / `CJ_Netpoll*` surface)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollCreate(): UInt64 {
    return schedLiveNetpollCreate()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func netPollExit(npfd: UInt64): UInt64 {
    return schedLiveNetpollExit(npfd)
}
