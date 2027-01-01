// Darwin kqueue and kevent.

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// kqueue / kevent I/O Poller
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPollCreate(): SysResult {
    let kq = unsafe { kqueue() }
    if (kq == -1i32) { return sysDarwinErrno() }
    if (unsafe { cj_darwin_fcntl(kq, DARWIN_F_SETFD, DARWIN_FD_CLOEXEC) } < 0i32) {
        let err = sysDarwinErrno()
        let _ = sysClose(kq)
        return err
    }
    return SysResult.make(Int64(kq))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPollWait(kq: Int32, changes: CPointer<DarwinPollEvent>, changeCount: Int32,
    events: CPointer<DarwinPollEvent>, eventCount: Int32, timeout: CPointer<KernelTimespec>): SysResult {
    let r = unsafe { kevent(kq, changes, changeCount, events, eventCount, timeout) }
    return if (r == -1i32) { sysDarwinErrno() } else { SysResult.make(Int64(r)) }
}
