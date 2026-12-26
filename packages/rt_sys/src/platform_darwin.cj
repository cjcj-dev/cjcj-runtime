// Layer 0b Darwin PAL.  These declarations deliberately use the platform C ABI
// rather than Linux syscall numbers: Darwin has no stable public syscall ABI.

package rt_sys

@When[os == "macOS"]
@C
public struct DarwinKevent {
    public var ident: UInt64 = 0u64
    public var filter: Int16 = 0i16
    public var flags: UInt16 = 0u16
    public var fflags: UInt32 = 0u32
    public var data: Int64 = 0i64
    public var udata: UInt64 = 0u64
}

@When[os == "macOS"]
@C
public struct DarwinTimebaseInfo {
    public var numer: UInt32 = 0u32
    public var denom: UInt32 = 0u32
}

@When[os == "macOS"]
foreign {
    func mmap(address: UInt64, length: UIntNative, prot: Int32, flags: Int32,
        fd: Int32, offset: IntNative): UInt64
    func munmap(address: UInt64, length: UIntNative): Int32
    func mprotect(address: UInt64, length: UIntNative, prot: Int32): Int32
    func madvise(address: UInt64, length: UIntNative, advice: Int32): Int32
    func __error(): CPointer<Int32>
    func close(fd: Int32): Int32
    func read(fd: Int32, buf: CPointer<UInt8>, count: UIntNative): IntNative
    func write(fd: Int32, buf: CPointer<UInt8>, count: UIntNative): IntNative
    func nanosleep(req: CPointer<KernelTimespec>, rem: CPointer<KernelTimespec>): Int32
    func sched_yield(): Int32
    func getpid(): Int32
    func pthread_threadid_np(thread: UInt64, tid: CPointer<UInt64>): Int32
    func clock_gettime(clockId: Int32, ts: CPointer<KernelTimespec>): Int32
    func mach_absolute_time(): UInt64
    func mach_timebase_info(info: CPointer<DarwinTimebaseInfo>): Int32
    func __ulock_wait2(operation: UInt32, address: UInt64, value: UInt64,
        timeoutNs: UInt64, value2: UInt64): Int32
    func __ulock_wake(operation: UInt32, address: UInt64, wakeValue: UInt64): Int32
    func kqueue(): Int32
    func kevent(kq: Int32, changes: CPointer<DarwinKevent>, nchanges: Int32,
        events: CPointer<DarwinKevent>, nevents: Int32, timeout: CPointer<KernelTimespec>): Int32
    func pthread_key_create(key: CPointer<UInt32>, destructor: UInt64): Int32
    func pthread_getspecific(key: UInt32): UInt64
    func pthread_setspecific(key: UInt32, value: UInt64): Int32
}

@When[os == "macOS"]
public const VMEM_MAP_SHARED: Int32 = 0x01i32
@When[os == "macOS"]
public const VMEM_MAP_PRIVATE: Int32 = 0x02i32
@When[os == "macOS"]
public const VMEM_MAP_FIXED: Int32 = 0x10i32
@When[os == "macOS"]
public const VMEM_MAP_ANONYMOUS: Int32 = 0x1000i32
@When[os == "macOS"]
public const VMEM_MAP_NORESERVE: Int32 = 0x40i32
@When[os == "macOS"]
public const VMEM_MAP_FIXED_NOREPLACE: Int32 = 0x10i32
@When[os == "macOS"]
public const VMEM_MADV_NORMAL: Int32 = 0i32
@When[os == "macOS"]
public const VMEM_MADV_DONTNEED: Int32 = 4i32
@When[os == "macOS"]
public const VMEM_MADV_FREE: Int32 = 5i32

@When[os == "macOS"]
public const DARWIN_MAP_FAILED: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinErrno(): SysResult {
    let p = unsafe { __error() }
    if (p.isNull()) {
        return SysResult.make(-Int64(SYS_EINVAL))
    }
    let e = Int64(unsafe { p.read() })
    return if (e > 0i64 && e <= 4095i64) { SysResult.make(-e) } else { SysResult.make(-Int64(SYS_EIO)) }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMmap(addrHint: UInt64, length: UInt64, prot: Int32, flags: Int32,
    fd: Int32, offset: UInt64): SysResult {
    let p = unsafe { mmap(addrHint, UIntNative(length), prot, flags, fd, IntNative(offset)) }
    if (p == DARWIN_MAP_FAILED) {
        return sysDarwinErrno()
    }
    return SysResult.make(Int64(p))
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMunmap(addr: UInt64, length: UInt64): SysResult {
    let r = unsafe { munmap(addr, UIntNative(length)) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMprotect(addr: UInt64, length: UInt64, prot: Int32): SysResult {
    let r = unsafe { mprotect(addr, UIntNative(length), prot) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMadvise(addr: UInt64, length: UInt64, advice: Int32): SysResult {
    let r = unsafe { madvise(addr, UIntNative(length), advice) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClose(fd: Int32): SysResult {
    let r = unsafe { close(fd) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysRead(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let r = Int64(unsafe { read(fd, buf, UIntNative(count)) })
    return if (r >= 0i64) { SysResult.make(r) } else { sysDarwinErrno() }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWrite(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let r = Int64(unsafe { write(fd, buf, UIntNative(count)) })
    return if (r >= 0i64) { SysResult.make(r) } else { sysDarwinErrno() }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserve(addrHint: UInt64, sizeBytes: UInt64): UInt64 {
    var flags = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE
    if (addrHint != 0u64) {
        flags = flags | VMEM_MAP_FIXED
    }
    let r = sysMmap(addrHint, sizeBytes, VMEM_PROT_NONE, flags, -1i32, 0u64)
    return if (r.isOk()) { r.valU64() } else { 0u64 }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitAnon(sizeBytes: UInt64): UInt64 {
    let r = sysMmap(0u64, sizeBytes, VMEM_PROT_RW,
        VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    return if (r.isOk()) { r.valU64() } else { 0u64 }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMprotect(addr, sizeBytes, VMEM_PROT_RW).isOk()
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDiscardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMadvise(addr, sizeBytes, VMEM_MADV_DONTNEED).isOk()
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemGuardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMprotect(addr, sizeBytes, VMEM_PROT_NONE).isOk()
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemRelease(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    return sysMunmap(addr, sizeBytes).isOk()
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockGettime(clockId: Int32, tsPtr: CPointer<KernelTimespec>): SysResult {
    let r = unsafe { clock_gettime(clockId, tsPtr) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockMonotonicNanos(scratchTs: CPointer<KernelTimespec>): UInt64 {
    let r = sysClockGettime(SYS_CLOCK_MONOTONIC, scratchTs)
    if (r.isErr()) { return 0u64 }
    let ts = unsafe { scratchTs.read() }
    return UInt64(ts.tvSec) * 1000000000u64 + UInt64(ts.tvNsec)
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysNanosleep(reqPtr: CPointer<KernelTimespec>, remPtr: CPointer<KernelTimespec>): SysResult {
    let r = unsafe { nanosleep(reqPtr, remPtr) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSchedYield(): Unit { let _ = unsafe { sched_yield() } }

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetPid(): Int32 { return unsafe { getpid() } }

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetTid(): Int32 {
    var tid = 0u64
    let r = unsafe { pthread_threadid_np(0u64, CPointer<UInt64>(inout tid)) }
    return if (r == 0i32) { Int32(tid) } else { -1i32 }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysMachAbsoluteTicks(): UInt64 { return unsafe { mach_absolute_time() } }

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysMachAbsoluteNanos(): UInt64 {
    var info = DarwinTimebaseInfo()
    let r = unsafe { mach_timebase_info(CPointer<DarwinTimebaseInfo>(inout info)) }
    if (r != 0i32 || info.denom == 0u32) { return 0u64 }
    return (unsafe { mach_absolute_time() } * UInt64(info.numer)) / UInt64(info.denom)
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWait32(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: UInt64): Int32 {
    var ns = timeoutNs
    let r = unsafe { __ulock_wait2(DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_NO_ERRNO,
        UInt64(uaddr.toUIntNative()), UInt64(expected), ns, 0u64) }
    if (r == 0i32 || r == -4i32 || r == -11i32) { return 0i32 }
    return if (r == -60i32) { -SYS_ETIMEDOUT } else { r }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWaitTimed32(uaddr: CPointer<UInt32>, expected: UInt32,
    tsPtr: CPointer<KernelTimespec>): Int32 {
    let ts = unsafe { tsPtr.read() }
    return osAddrWait32(uaddr, expected,
        UInt64(ts.tvSec) * 1000000000u64 + UInt64(ts.tvNsec))
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeOne32(uaddr: CPointer<UInt32>): Int32 {
    let r = unsafe { __ulock_wake(DARWIN_UL_COMPARE_AND_WAIT, UInt64(uaddr.toUIntNative()), 0u64) }
    return if (r >= 0i32) { r } else { 0i32 }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeAll32(uaddr: CPointer<UInt32>): Int32 {
    let r = unsafe { __ulock_wake(DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_WAKE_ALL,
        UInt64(uaddr.toUIntNative()), 0u64) }
    return if (r >= 0i32) { r } else { 0i32 }
}

@When[os == "macOS"]
@C
public struct DarwinPollEvent {
    public var ident: UInt64 = 0u64
    public var filter: Int16 = 0i16
    public var flags: UInt16 = 0u16
    public var fflags: UInt32 = 0u32
    public var data: Int64 = 0i64
    public var udata: UInt64 = 0u64
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPollCreate(): SysResult {
    let r = unsafe { kqueue() }
    return if (r == -1i32) { sysDarwinErrno() } else { SysResult.make(Int64(r)) }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPollWait(kq: Int32, changes: CPointer<DarwinPollEvent>, changeCount: Int32,
    events: CPointer<DarwinPollEvent>, eventCount: Int32, timeout: CPointer<KernelTimespec>): SysResult {
    let r = unsafe { kevent(kq, CPointer<DarwinKevent>(changes), changeCount,
        CPointer<DarwinKevent>(events), eventCount, timeout) }
    return if (r == -1i32) { sysDarwinErrno() } else { SysResult.make(Int64(r)) }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsKeyAlloc(): UInt32 {
    var key = 0u32
    let r = unsafe { pthread_key_create(CPointer<UInt32>(inout key), 0u64) }
    return if (r == 0i32) { key } else { 0xFFFF_FFFFu32 }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsGet(key: UInt32): UInt64 { return unsafe { pthread_getspecific(key) } }

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsSet(key: UInt32, value: UInt64): Bool {
    return unsafe { pthread_setspecific(key, value) } == 0i32
}
