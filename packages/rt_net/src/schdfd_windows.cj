// The native Win64 scheduler ABI takes SOCKET or HANDLE. Check the
// full value before narrowing to the scheduler's descriptor index.
package rt_net

@When[os == "Windows"]
import rt_sched.{schedLiveSchdpollAdd, schedLiveSchdpollDel}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdpollAdd(fd: UInt64): UInt64 {
    if (fd > 0x7fff_ffffu64) { return 0u64 }
    return schedLiveSchdpollAdd(Int32(fd))
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdpollDel(sch: UInt64, fd: UInt64, pd: UInt64, state: Int32): Int32 {
    if (fd > 0x7fff_ffffu64) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return schedLiveSchdpollDel(sch, Int32(fd), pd, state)
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdRegister(fd: UInt64): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdRegister(Int32(fd))
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdRegisterAndNetpollAdd(fd: UInt64): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdRegisterAndNetpollAdd(Int32(fd))
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdNetpollAdd(fd: UInt64): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdNetpollAdd(Int32(fd))
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdDeregister(fd: UInt64): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdDeregister(Int32(fd))
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdLock(fd: UInt64, event: Int32): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdLock(Int32(fd), event)
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdUnlock(fd: UInt64, event: Int32): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdUnlock(Int32(fd), event)
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdWait(fd: UInt64, event: Int32): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdWait(Int32(fd), event)
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdWaitInlock(fd: UInt64, event: Int32): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdWaitInlock(Int32(fd), event)
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdWaitTimeout(fd: UInt64, event: Int32, timeout: UInt64): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdWaitTimeout(Int32(fd), event, timeout)
}

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchdfdWaitInlockTimeout(fd: UInt64, event: Int32, timeout: UInt64): Int32 {
    if (fd > UInt64(SCHDFD_MAX_FD)) { return ERRNO_SCHDFD_FD_OVERLIMIT }
    return netSchdfdWaitInlockTimeout(Int32(fd), event, timeout)
}
