// Process signals. Windows has no POSIX signals, so it supports only the
// terminating requests that the runtime raises on itself.

package rt_sys

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysKill(pid: Int32, sig: Int32): SysResult {
    return sysSyscall2(SYS_NR_KILL, Int64(pid), Int64(sig))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysKill(pid: Int32, sig: Int32): SysResult {
    return if (unsafe { kill(pid, sig) } == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

// Delivers `sig` to the calling thread.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysRaise(sig: Int32): SysResult {
    return sysSyscall3(SYS_NR_TGKILL, Int64(sysGetPid()), Int64(sysGetTid()), Int64(sig))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysRaise(sig: Int32): SysResult { return sysPthreadKill(sysThreadSelf(), sig) }

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysRaise(sig: Int32): SysResult {
    if (sig == 0i32) { return SysResult.make(0i64) }
    if (sig == 9i32 || sig == 15i32) { unsafe { ExitProcess(1u32) } }
    return SysResult.make(-Int64(SYS_ENOSYS))
}

// Removes `sig` (1..32) from the calling thread's blocked set.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysUnblockSignal(sig: Int32): SysResult {
    var mask = 1u64 << UInt64(sig - 1i32)
    let addr = unsafe { Int64(CPointer<UInt64>(inout mask).toUIntNative()) }
    return sysSyscall4(SYS_NR_RT_SIGPROCMASK, 1, addr, 0, 8) // SIG_UNBLOCK
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysUnblockSignal(sig: Int32): SysResult {
    var mask = 1u32 << UInt32(sig - 1i32)
    return sysSigprocmask(DARWIN_SIG_UNBLOCK, unsafe { CPointer<UInt32>(inout mask) }, CPointer<UInt32>())
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysUnblockSignal(_: Int32): SysResult { return SysResult.make(-Int64(SYS_ENOSYS)) }
