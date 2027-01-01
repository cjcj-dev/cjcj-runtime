// Layer 0b (`rt_sys`) — Linux `epoll` / `ppoll` / `eventfd` PAL.
//
// Darwin drives `kevent` and Windows drives IOCP through their own platform files.
// Neither target accepts epoll operations.
//
// Replaces `CJThread/src/runtime/netpoll/src/{linux,macos,windows}/netpoll.cpp`
// (which currently uses `malloc`/`free`, `pthread_mutex_t`, and C function-pointer
// indirections) with direct zero-allocation syscalls.
//
// CRITICAL KERNEL ABI NOTE (verified empirically on x86_64 Linux):
//   - On x86_64 Linux, `struct epoll_event` is `__EPOLL_PACKED` = **12 bytes**
//     (`events: u32 @ +0`, `data: u64 @ +4`, align 4). Using a 16-byte struct corrupts
//     every event at index >= 1 returned by `epoll_pwait`!
//   - Because cjc 0.0.6 loses `@C[packed]` alignment across imported CJO boundaries,
//     `EpollEventX64` represents the 64-bit `data` payload as `(dataLo: UInt32, dataHi: UInt32)`,
//     guaranteeing `sizeOf<EpollEventX64>() == 12` and `alignOf == 4` across all packages!
//   - On AArch64 Linux, `struct epoll_event` is NOT packed = **16 bytes** (`EpollEventA64`).

package rt_sys

// Single-fd Linux poll. These masks fit in the signed short fields of pollfd.
public const POLLIN: Int16 = 0x001i16
public const POLLOUT: Int16 = 0x004i16
public const POLLERR: Int16 = 0x008i16
public const POLLHUP: Int16 = 0x010i16
const POLLNVAL: Int16 = 0x020i16
public const POLLRDHUP: Int16 = 0x2000i16

@When[os == "Linux" || env == "ohos"]
@C
struct KernelPollFd {
    var fd: Int32 = 0i32
    var events: Int16 = 0i16
    var revents: Int16 = 0i16
}

// Return 1 for readiness, 0 for timeout, or a negative errno. The raw
// Linux ppoll syscall writes the remaining interval back on EINTR. Reuse
// that same timespec on retry so a signal cannot restart the full timeout.
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysPoll1(fd: Int32, events: Int16, timeoutNs: UInt64): Int32 {
    if (fd < 0i32) { return -SYS_EBADF }
    var pfd = KernelPollFd()
    pfd.fd = fd
    pfd.events = events
    let ptr = unsafe { Int64(CPointer<KernelPollFd>(inout pfd).toUIntNative()) }
    var ts = KernelTimespec.fromNanos(timeoutNs)
    let timeout = if (timeoutNs == !0u64) { 0 } else {
        unsafe { Int64(CPointer<KernelTimespec>(inout ts).toUIntNative()) }
    }
    while (true) {
        let r = sysSyscall5(SYS_NR_PPOLL, ptr, 1, timeout, 0, 8)
        if (r.isErr()) {
            if (r.errno() == SYS_EINTR) { continue }
            return -r.errno()
        }
        if ((pfd.revents & POLLNVAL) != 0i16) { return -SYS_EBADF }
        return r.valI32()
    }
    return 0i32
}

// Linux `epoll` & `eventfd2` constants
public const EPOLL_CLOEXEC: Int32 = 0x80000i32
public const EPOLL_CTL_ADD: Int32 = 1i32
public const EPOLL_CTL_DEL: Int32 = 2i32
public const EPOLL_CTL_MOD: Int32 = 3i32

public const EPOLLIN: UInt32 = 0x001u32
public const EPOLLPRI: UInt32 = 0x002u32
public const EPOLLOUT: UInt32 = 0x004u32
public const EPOLLERR: UInt32 = 0x008u32
public const EPOLLHUP: UInt32 = 0x010u32
public const EPOLLRDHUP: UInt32 = 0x2000u32
public const EPOLLONESHOT: UInt32 = 0x40000000u32
public const EPOLLET: UInt32 = 0x80000000u32

public const EFD_SEMAPHORE: Int32 = 0x1i32
public const EFD_NONBLOCK: Int32 = 0x800i32
public const EFD_CLOEXEC: Int32 = 0x80000i32

// Darwin `kqueue` constants (for cross-OS `OsPoller` parity)
public const DARWIN_EVFILT_READ: Int16 = -1i16
public const DARWIN_EVFILT_WRITE: Int16 = -2i16
public const DARWIN_EV_ADD: UInt16 = 0x0001u16
public const DARWIN_EV_DELETE: UInt16 = 0x0002u16
public const DARWIN_EV_ENABLE: UInt16 = 0x0004u16
public const DARWIN_EV_CLEAR: UInt16 = 0x0020u16

// Exact 12-byte Linux x86_64 `struct epoll_event` ABI
@When[os == "Linux" || env == "ohos"]
@C
public struct EpollEventX64 {
    public var events: UInt32 = 0u32    // +0
    public var dataLo: UInt32 = 0u32    // +4
    public var dataHi: UInt32 = 0u32    // +8 (total = 12 bytes, align 4)

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func make(evMask: UInt32, userData: UInt64): EpollEventX64 {
        var ev = EpollEventX64()
        ev.events = evMask
        ev.dataLo = UInt32(userData & 0xFFFF_FFFFu64)
        ev.dataHi = UInt32(userData >> 32u64)
        return ev
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func dataU64(): UInt64 {
        return UInt64(dataLo) | (UInt64(dataHi) << 32u64)
    }
}

// Exact 16-byte Linux AArch64 `struct epoll_event` ABI
@When[os == "Linux" || env == "ohos"]
@C
public struct EpollEventA64 {
    public var events: UInt32 = 0u32    // +0
    public var _pad: UInt32 = 0u32      // +4
    public var data: UInt64 = 0u64      // +8 (total = 16 bytes, align 8)
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEpollCreate1(flags: Int32): SysResult {
    return sysSyscall1(SYS_NR_EPOLL_CREATE1, Int64(flags))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEpollCtlX64(
    epfd: Int32,
    op: Int32,
    fd: Int32,
    evPtr: CPointer<EpollEventX64>
): SysResult {
    return sysSyscall4(
        SYS_NR_EPOLL_CTL,
        Int64(epfd),
        Int64(op),
        Int64(fd),
        Int64(evPtr.toUIntNative())
    )
}

// `epoll_pwait(epfd, events, maxevents, timeoutMs, NULL, 8)` — works identically on x86_64 & aarch64
// (`SYS_epoll_wait` is absent on aarch64 Linux; `epoll_pwait` with null sigmask is universal).
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEpollPwaitX64(
    epfd: Int32,
    eventsPtr: CPointer<EpollEventX64>,
    maxEvents: Int32,
    timeoutMs: Int32
): SysResult {
    return sysSyscall6(
        SYS_NR_EPOLL_PWAIT,
        Int64(epfd),
        Int64(eventsPtr.toUIntNative()),
        Int64(maxEvents),
        Int64(timeoutMs),
        0,
        8
    )
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEventfd2(initVal: UInt32, flags: Int32): SysResult {
    return sysSyscall2(SYS_NR_EVENTFD2, Int64(initVal), Int64(flags))
}

// Raw-address epoll helpers for architecture-neutral runtime callers (avoids CPointer<EpollEventX64>
// vs CPointer<EpollEventA64> type mismatch across x86_64 and AArch64 targets).
@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEpollCtlRaw(epfd: Int32, op: Int32, fd: Int32, evAddr: UInt64): SysResult {
    return sysSyscall4(SYS_NR_EPOLL_CTL, Int64(epfd), Int64(op), Int64(fd), Int64(evAddr))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEpollPwaitRaw(epfd: Int32, eventsAddr: UInt64, maxEvents: Int32, timeoutMs: Int32): SysResult {
    return sysSyscall6(SYS_NR_EPOLL_PWAIT, Int64(epfd), Int64(eventsAddr), Int64(maxEvents), Int64(timeoutMs), 0, 8)
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPrctl(option: Int32, a2: UInt64, a3: UInt64, a4: UInt64, a5: UInt64): SysResult {
    return sysSyscall5(SYS_NR_PRCTL, Int64(option), Int64(a2), Int64(a3), Int64(a4), Int64(a5))
}
