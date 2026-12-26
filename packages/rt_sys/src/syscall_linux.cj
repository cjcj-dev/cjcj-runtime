// Layer 0b (`rt_sys`) — Direct Linux Kernel Syscall Routing & Error Decoding
//
// Replaces libc syscall wrappers, `__errno_location@plt` TLS lookups, and
// `CJThread/src/syscall/src/linux/*/syscall_wrap.S` (99-102 LOC) with direct
// register-level `rt_asm.asmSyscall6` traps returning value-typed `SysResult`.

package rt_sys

import rt_asm.*

// =============================================================================
// 1. POSIX / Linux Kernel Errno Constants (positive values)
// =============================================================================

public const SYS_EPERM: Int32 = 1i32
public const SYS_ENOENT: Int32 = 2i32
public const SYS_ESRCH: Int32 = 3i32
public const SYS_EINTR: Int32 = 4i32
public const SYS_EIO: Int32 = 5i32
public const SYS_EBADF: Int32 = 9i32
public const SYS_EAGAIN: Int32 = 11i32
public const SYS_EWOULDBLOCK: Int32 = 11i32
public const SYS_ENOMEM: Int32 = 12i32
public const SYS_EACCES: Int32 = 13i32
public const SYS_EFAULT: Int32 = 14i32
public const SYS_EBUSY: Int32 = 16i32
public const SYS_EEXIST: Int32 = 17i32
public const SYS_EINVAL: Int32 = 22i32
public const SYS_ENOSPC: Int32 = 28i32
public const SYS_ENOSYS: Int32 = 38i32
public const SYS_ETIMEDOUT: Int32 = 110i32

// =============================================================================
// 2. Architecture-Exact Linux Kernel Syscall Numbers (x86_64 & aarch64)
// =============================================================================

@When[arch == "x86_64"]
public const SYS_NR_READ: Int64 = 0
@When[arch == "x86_64"]
public const SYS_NR_WRITE: Int64 = 1
@When[arch == "x86_64"]
public const SYS_NR_CLOSE: Int64 = 3
@When[arch == "x86_64"]
public const SYS_NR_MMAP: Int64 = 9
@When[arch == "x86_64"]
public const SYS_NR_MPROTECT: Int64 = 10
@When[arch == "x86_64"]
public const SYS_NR_MUNMAP: Int64 = 11
@When[arch == "x86_64"]
public const SYS_NR_RT_SIGACTION: Int64 = 13
@When[arch == "x86_64"]
public const SYS_NR_RT_SIGPROCMASK: Int64 = 14
@When[arch == "x86_64"]
public const SYS_NR_SCHED_YIELD: Int64 = 24
@When[arch == "x86_64"]
public const SYS_NR_MREMAP: Int64 = 25
@When[arch == "x86_64"]
public const SYS_NR_MADVISE: Int64 = 28
@When[arch == "x86_64"]
public const SYS_NR_NANOSLEEP: Int64 = 35
@When[arch == "x86_64"]
public const SYS_NR_GETPID: Int64 = 39
@When[arch == "x86_64"]
public const SYS_NR_KILL: Int64 = 62
@When[arch == "x86_64"]
<<<<<<< HEAD
public const SYS_NR_SYSINFO: Int64 = 99
=======
public const SYS_NR_PRCTL: Int64 = 157
>>>>>>> 04dc5f2 (feat(rt_sched): implement live pure-Cangjie M:N CJThread scheduler, netpoll, timer wheel, and signal stack)
@When[arch == "x86_64"]
public const SYS_NR_GETTID: Int64 = 186
@When[arch == "x86_64"]
public const SYS_NR_FUTEX: Int64 = 202
@When[arch == "x86_64"]
public const SYS_NR_SCHED_GETAFFINITY: Int64 = 204
@When[arch == "x86_64"]
public const SYS_NR_CLOCK_GETTIME: Int64 = 228
@When[arch == "x86_64"]
public const SYS_NR_EPOLL_CTL: Int64 = 233
@When[arch == "x86_64"]
public const SYS_NR_TGKILL: Int64 = 234
@When[arch == "x86_64"]
public const SYS_NR_EPOLL_PWAIT: Int64 = 281
@When[arch == "x86_64"]
public const SYS_NR_FALLOCATE: Int64 = 285
@When[arch == "x86_64"]
public const SYS_NR_EVENTFD2: Int64 = 290
@When[arch == "x86_64"]
public const SYS_NR_EPOLL_CREATE1: Int64 = 291
@When[arch == "x86_64"]
public const SYS_NR_MEMFD_CREATE: Int64 = 319

@When[arch == "aarch64"]
public const SYS_NR_EPOLL_CREATE1: Int64 = 20
@When[arch == "aarch64"]
public const SYS_NR_EPOLL_CTL: Int64 = 21
@When[arch == "aarch64"]
public const SYS_NR_EPOLL_PWAIT: Int64 = 22
@When[arch == "aarch64"]
public const SYS_NR_EVENTFD2: Int64 = 19
@When[arch == "aarch64"]
public const SYS_NR_FALLOCATE: Int64 = 47
@When[arch == "aarch64"]
public const SYS_NR_CLOSE: Int64 = 57
@When[arch == "aarch64"]
public const SYS_NR_READ: Int64 = 63
@When[arch == "aarch64"]
public const SYS_NR_WRITE: Int64 = 64
@When[arch == "aarch64"]
public const SYS_NR_FUTEX: Int64 = 98
@When[arch == "aarch64"]
public const SYS_NR_NANOSLEEP: Int64 = 101
@When[arch == "aarch64"]
public const SYS_NR_CLOCK_GETTIME: Int64 = 113
@When[arch == "aarch64"]
public const SYS_NR_SCHED_GETAFFINITY: Int64 = 123
@When[arch == "aarch64"]
public const SYS_NR_SCHED_YIELD: Int64 = 124
@When[arch == "aarch64"]
public const SYS_NR_KILL: Int64 = 129
@When[arch == "aarch64"]
public const SYS_NR_TGKILL: Int64 = 131
@When[arch == "aarch64"]
<<<<<<< HEAD
=======
public const SYS_NR_RT_SIGACTION: Int64 = 134
@When[arch == "aarch64"]
public const SYS_NR_RT_SIGPROCMASK: Int64 = 135
@When[arch == "aarch64"]
public const SYS_NR_PRCTL: Int64 = 167
@When[arch == "aarch64"]
>>>>>>> 04dc5f2 (feat(rt_sched): implement live pure-Cangjie M:N CJThread scheduler, netpoll, timer wheel, and signal stack)
public const SYS_NR_GETPID: Int64 = 172
@When[arch == "aarch64"]
public const SYS_NR_GETTID: Int64 = 178
@When[arch == "aarch64"]
public const SYS_NR_SYSINFO: Int64 = 179
@When[arch == "aarch64"]
public const SYS_NR_MUNMAP: Int64 = 215
@When[arch == "aarch64"]
public const SYS_NR_MREMAP: Int64 = 216
@When[arch == "aarch64"]
public const SYS_NR_MMAP: Int64 = 222
@When[arch == "aarch64"]
public const SYS_NR_MPROTECT: Int64 = 226
@When[arch == "aarch64"]
public const SYS_NR_MADVISE: Int64 = 233
@When[arch == "aarch64"]
public const SYS_NR_MEMFD_CREATE: Int64 = 279

// =============================================================================
// 3. Zero-Allocation Value-Type Syscall Result (`[-4095, -1]` Linux ABI)
// =============================================================================

@C
public struct SysResult {
    public var raw: Int64 = 0

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public static func make(v: Int64): SysResult {
        var r = SysResult()
        r.raw = v
        return r
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func isErr(): Bool {
        return raw < 0 && raw >= -4095
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func isOk(): Bool {
        return !(raw < 0 && raw >= -4095)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func errno(): Int32 {
        if (raw < 0 && raw >= -4095) {
            return Int32(-raw)
        }
        return 0i32
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func valU64(): UInt64 {
        return UInt64(raw)
    }

    @OverflowWrapping
    @NoHeapAlloc
    @NoStackGrow
    @NoWriteBarrierRec
    @Frozen
    public func valI32(): Int32 {
        return Int32(raw)
    }
}

// =============================================================================
// 4. Arity-Specialized Zero-Libc Syscall Helpers
// =============================================================================

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall0(nr: Int64): SysResult {
    return SysResult.make(asmSyscall6(nr, 0, 0, 0, 0, 0, 0))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall1(nr: Int64, a0: Int64): SysResult {
    return SysResult.make(asmSyscall6(nr, a0, 0, 0, 0, 0, 0))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall2(nr: Int64, a0: Int64, a1: Int64): SysResult {
    return SysResult.make(asmSyscall6(nr, a0, a1, 0, 0, 0, 0))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall3(nr: Int64, a0: Int64, a1: Int64, a2: Int64): SysResult {
    return SysResult.make(asmSyscall6(nr, a0, a1, a2, 0, 0, 0))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall4(nr: Int64, a0: Int64, a1: Int64, a2: Int64, a3: Int64): SysResult {
    return SysResult.make(asmSyscall6(nr, a0, a1, a2, a3, 0, 0))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall5(nr: Int64, a0: Int64, a1: Int64, a2: Int64, a3: Int64, a4: Int64): SysResult {
    return SysResult.make(asmSyscall6(nr, a0, a1, a2, a3, a4, 0))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall6(
    nr: Int64,
    a0: Int64,
    a1: Int64,
    a2: Int64,
    a3: Int64,
    a4: Int64,
    a5: Int64
): SysResult {
    return SysResult.make(asmSyscall6(nr, a0, a1, a2, a3, a4, a5))
}
