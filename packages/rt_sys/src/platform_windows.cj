// Layer 0b Win64 PAL.  Win64 has no POSIX syscall ABI; all OS operations go
// through the documented Kernel32/WS2_32 entrypoints and the x64 ABI is kept in
// the target-selected rt_asm stubs.

package rt_sys

@When[os == "Windows"]
@C
public struct WinPollFd {
    public var fd: IntNative = 0
    public var events: Int16 = 0i16
    public var revents: Int16 = 0i16
}

@When[os == "Windows"]
foreign {
    func VirtualAlloc(address: UInt64, size: UIntNative, allocationType: UInt32, protect: UInt32): UInt64
    func VirtualFree(address: UInt64, size: UIntNative, freeType: UInt32): Bool
    func VirtualProtect(address: UInt64, size: UIntNative, newProtect: UInt32, oldProtect: CPointer<UInt32>): Bool
    func GetLastError(): UInt32
    func GetCurrentProcessId(): UInt32
    func GetCurrentThreadId(): UInt32
    func SwitchToThread(): Bool
    func Sleep(milliseconds: UInt32): Unit
    func QueryPerformanceCounter(value: CPointer<Int64>): Bool
    func QueryPerformanceFrequency(value: CPointer<Int64>): Bool
    func WaitOnAddress(address: UInt64, compareAddress: UInt64, addressSize: UIntNative,
        milliseconds: UInt32): Bool
    func WakeByAddressSingle(address: UInt64): Unit
    func WakeByAddressAll(address: UInt64): Unit
    func TlsAlloc(): UInt32
    func TlsGetValue(index: UInt32): UInt64
    func TlsSetValue(index: UInt32, value: UInt64): Bool
    func CreateIoCompletionPort(file: UInt64, existing: UInt64, completionKey: UInt64,
        concurrency: UInt32): UInt64
    func WSAPoll(fds: CPointer<WinPollFd>, count: UInt32, timeoutMs: Int32): Int32
    func _close(fd: Int32): Int32
    func _read(fd: Int32, buf: CPointer<UInt8>, count: UInt32): Int32
    func _write(fd: Int32, buf: CPointer<UInt8>, count: UInt32): Int32
}

@When[os == "Windows"]
public const VMEM_MAP_SHARED: Int32 = 0x01i32
@When[os == "Windows"]
public const VMEM_MAP_PRIVATE: Int32 = 0x02i32
@When[os == "Windows"]
public const VMEM_MAP_FIXED: Int32 = 0x10i32
@When[os == "Windows"]
public const VMEM_MAP_ANONYMOUS: Int32 = 0x20i32
@When[os == "Windows"]
public const VMEM_MAP_NORESERVE: Int32 = 0i32
@When[os == "Windows"]
public const VMEM_MAP_FIXED_NOREPLACE: Int32 = 0i32
@When[os == "Windows"]
public const VMEM_MADV_NORMAL: Int32 = 0i32
@When[os == "Windows"]
public const VMEM_MADV_DONTNEED: Int32 = 0i32
@When[os == "Windows"]
public const VMEM_MADV_FREE: Int32 = 0i32

@When[os == "Windows"]
public const WIN_MEM_RELEASE: UInt32 = 0x00008000u32
@When[os == "Windows"]
public const WIN_PAGE_NOACCESS: UInt32 = 0x01u32
@When[os == "Windows"]
public const WIN_PAGE_READONLY: UInt32 = 0x02u32
@When[os == "Windows"]
public const WIN_PAGE_READWRITE: UInt32 = 0x04u32
@When[os == "Windows"]
public const WIN_PAGE_EXECUTE_READWRITE: UInt32 = 0x40u32
@When[os == "Windows"]
public const WIN_INFINITE: UInt32 = 0xFFFF_FFFFu32
@When[os == "Windows"]
public const WIN_ERROR_TIMEOUT: Int32 = 1460i32
@When[os == "Windows"]
public const WIN_INVALID_HANDLE_VALUE: UInt64 = 0xffffffffffffffffu64
@When[os == "Windows"]
public const WIN_MAX_SIGNED_HANDLE: UInt64 = 0x7fffffffffffffffu64

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWindowsError(): SysResult {
    let e = Int64(unsafe { GetLastError() })
    return if (e > 0i64 && e <= 4095i64) { SysResult.make(-e) } else { SysResult.make(-Int64(SYS_EIO)) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func winProtect(prot: Int32): UInt32 {
    if (prot == VMEM_PROT_NONE) { return WIN_PAGE_NOACCESS }
    if (prot == VMEM_PROT_READ) { return WIN_PAGE_READONLY }
    if (prot == VMEM_PROT_RW) { return WIN_PAGE_READWRITE }
    return WIN_PAGE_EXECUTE_READWRITE
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMmap(addrHint: UInt64, length: UInt64, prot: Int32, flags: Int32,
    fd: Int32, offset: UInt64): SysResult {
    let _ = flags
    let _ = fd
    let _ = offset
    let p = unsafe { VirtualAlloc(addrHint, UIntNative(length), WIN_MEM_COMMIT | WIN_MEM_RESERVE, winProtect(prot)) }
    return if (p == 0u64) { sysWindowsError() } else { SysResult.make(Int64(p)) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMunmap(addr: UInt64, length: UInt64): SysResult {
    let _ = length
    return if (unsafe { VirtualFree(addr, 0, WIN_MEM_RELEASE) }) { SysResult.make(0i64) } else { sysWindowsError() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMprotect(addr: UInt64, length: UInt64, prot: Int32): SysResult {
    var oldProt = 0u32
    return if (unsafe { VirtualProtect(addr, UIntNative(length), winProtect(prot),
        CPointer<UInt32>(inout oldProt)) }) {
        SysResult.make(0i64)
    } else { sysWindowsError() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMadvise(addr: UInt64, length: UInt64, advice: Int32): SysResult {
    let _ = addr
    let _ = length
    let _ = advice
    return SysResult.make(0i64)
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClose(fd: Int32): SysResult {
    let r = unsafe { _close(fd) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysWindowsError() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysRead(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let r = unsafe { _read(fd, buf, UInt32(count)) }
    return if (r >= 0i32) { SysResult.make(Int64(r)) } else { sysWindowsError() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWrite(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let r = unsafe { _write(fd, buf, UInt32(count)) }
    return if (r >= 0i32) { SysResult.make(Int64(r)) } else { sysWindowsError() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserve(addrHint: UInt64, sizeBytes: UInt64): UInt64 {
    let r = sysMmap(addrHint, sizeBytes, VMEM_PROT_NONE, VMEM_MAP_PRIVATE, -1i32, 0u64)
    return if (r.isOk()) { r.valU64() } else { 0u64 }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitAnon(sizeBytes: UInt64): UInt64 {
    let r = sysMmap(0u64, sizeBytes, VMEM_PROT_RW, VMEM_MAP_PRIVATE, -1i32, 0u64)
    return if (r.isOk()) { r.valU64() } else { 0u64 }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMprotect(addr, sizeBytes, VMEM_PROT_RW).isOk()
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDiscardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    let _ = addr
    let _ = sizeBytes
    return true
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemGuardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMprotect(addr, sizeBytes, VMEM_PROT_NONE).isOk()
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemRelease(addr: UInt64, sizeBytes: UInt64): Bool { return sysMunmap(addr, sizeBytes).isOk() }

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockGettime(clockId: Int32, tsPtr: CPointer<KernelTimespec>): SysResult {
    let _ = clockId
    var counter = 0i64
    var frequency = 0i64
    if (!unsafe { QueryPerformanceCounter(CPointer<Int64>(inout counter)) } ||
        !unsafe { QueryPerformanceFrequency(CPointer<Int64>(inout frequency)) } || frequency <= 0i64) {
        return sysWindowsError()
    }
    var ts = KernelTimespec()
    ts.tvSec = counter / frequency
    ts.tvNsec = ((counter % frequency) * 1000000000i64) / frequency
    unsafe { tsPtr.write(ts) }
    return SysResult.make(0i64)
}

@When[os == "Windows"]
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

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysNanosleep(reqPtr: CPointer<KernelTimespec>, remPtr: CPointer<KernelTimespec>): SysResult {
    let _ = remPtr
    let ts = unsafe { reqPtr.read() }
    unsafe { Sleep(UInt32((ts.tvSec * 1000i64 + ts.tvNsec / 1000000i64))) }
    return SysResult.make(0i64)
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSchedYield(): Unit { let _ = unsafe { SwitchToThread() } }

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetPid(): Int32 { return Int32(unsafe { GetCurrentProcessId() }) }

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetTid(): Int32 { return Int32(unsafe { GetCurrentThreadId() }) }

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWait32(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: UInt64): Int32 {
    var expectedValue = expected
    let timeoutMs = if (timeoutNs == 0u64) { WIN_INFINITE } else {
        UInt32((timeoutNs + 999999u64) / 1000000u64)
    }
    let ok = unsafe { WaitOnAddress(UInt64(uaddr.toUIntNative()),
        UInt64(CPointer<UInt32>(inout expectedValue).toUIntNative()), UIntNative(4), timeoutMs) }
    if (ok) { return 0i32 }
    return if (unsafe { GetLastError() } == UInt32(WIN_ERROR_TIMEOUT)) { -SYS_ETIMEDOUT } else { 0i32 }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWaitTimed32(uaddr: CPointer<UInt32>, expected: UInt32,
    tsPtr: CPointer<KernelTimespec>): Int32 {
    let ts = unsafe { tsPtr.read() }
    return osAddrWait32(uaddr, expected, UInt64(ts.tvSec) * 1000000000u64 + UInt64(ts.tvNsec))
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeOne32(uaddr: CPointer<UInt32>): Int32 {
    unsafe { WakeByAddressSingle(UInt64(uaddr.toUIntNative())) }
    return 0i32
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeAll32(uaddr: CPointer<UInt32>): Int32 {
    unsafe { WakeByAddressAll(UInt64(uaddr.toUIntNative())) }
    return 0i32
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsKeyAlloc(): UInt32 { return unsafe { TlsAlloc() } }

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsGet(key: UInt32): UInt64 { return unsafe { TlsGetValue(key) } }

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsSet(key: UInt32, value: UInt64): Bool { return unsafe { TlsSetValue(key, value) } }

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPollCreate(): SysResult {
    let handle = unsafe { CreateIoCompletionPort(WIN_INVALID_HANDLE_VALUE, 0u64, 0u64, 0u32) }
    return if (handle == 0u64 || handle > WIN_MAX_SIGNED_HANDLE) {
        sysWindowsError()
    } else {
        SysResult.make(Int64(handle))
    }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWsaPoll(fds: CPointer<WinPollFd>, count: UInt32, timeoutMs: Int32): SysResult {
    let r = unsafe { WSAPoll(fds, count, timeoutMs) }
    return if (r >= 0i32) { SysResult.make(Int64(r)) } else { sysWindowsError() }
}
