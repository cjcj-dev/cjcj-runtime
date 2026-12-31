// Layer 0b Win64 PAL.  Win64 has no POSIX syscall ABI; all OS operations go
// through the documented Kernel32/Synchronization/WS2_32/Psapi/CRT entrypoints
// and the Win64 x64 ABI is kept in the target-selected rt_asm stubs.

package rt_sys

// =============================================================================
// 1. Win64 ABI Structs
// =============================================================================

@When[os == "Windows"]
@C
public struct WinPollFd {
    public var fd: IntNative = 0
    public var events: Int16 = 0i16
    public var revents: Int16 = 0i16
}

// Windows `OVERLAPPED_ENTRY` (32 bytes, Win64 ABI)
@When[os == "Windows"]
@C
public struct WinOverlappedEntry {
    public var lpCompletionKey: UInt64 = 0u64            // +0x00
    public var lpOverlapped: UInt64 = 0u64               // +0x08
    public var internalData: UInt64 = 0u64               // +0x10
    public var dwNumberOfBytesTransferred: UInt32 = 0u32 // +0x18
    public var _pad: UInt32 = 0u32                       // +0x1C
}

// Windows `SYSTEM_INFO` (48 bytes, Win64 ABI)
@When[os == "Windows"]
@C
public struct WinSystemInfo {
    public var dwOemId: UInt32 = 0u32                    // +0x00 (wProcessorArchitecture/wReserved)
    public var dwPageSize: UInt32 = 0u32                 // +0x04
    public var lpMinimumApplicationAddress: UInt64 = 0u64 // +0x08
    public var lpMaximumApplicationAddress: UInt64 = 0u64 // +0x10
    public var dwActiveProcessorMask: UInt64 = 0u64      // +0x18
    public var dwNumberOfProcessors: UInt32 = 0u32       // +0x20
    public var dwProcessorType: UInt32 = 0u32            // +0x24
    public var dwAllocationGranularity: UInt32 = 0u32    // +0x28
    public var wProcessorLevel: UInt16 = 0u16            // +0x2C
    public var wProcessorRevision: UInt16 = 0u16         // +0x2E
}

// Windows `MEMORYSTATUSEX` (64 bytes, Win64 ABI)
@When[os == "Windows"]
@C
public struct WinMemoryStatusEx {
    public var dwLength: UInt32 = 64u32                  // +0x00
    public var dwMemoryLoad: UInt32 = 0u32               // +0x04
    public var ullTotalPhys: UInt64 = 0u64               // +0x08
    public var ullAvailPhys: UInt64 = 0u64               // +0x10
    public var ullTotalPageFile: UInt64 = 0u64           // +0x18
    public var ullAvailPageFile: UInt64 = 0u64           // +0x20
    public var ullTotalVirtual: UInt64 = 0u64            // +0x28
    public var ullAvailVirtual: UInt64 = 0u64            // +0x30
    public var ullAvailExtendedVirtual: UInt64 = 0u64    // +0x38
}

// Windows `FILETIME` (8 bytes)
@When[os == "Windows"]
@C
public struct WinFileTime {
    public var dwLowDateTime: UInt32 = 0u32
    public var dwHighDateTime: UInt32 = 0u32
}

// Decoded Vectored Exception Handler (VEH) fault snapshot extracted from
// `EXCEPTION_POINTERS` (`EXCEPTION_RECORD` + Win64 `CONTEXT`).
@When[os == "Windows"]
@C
public struct WinVehFaultInfo {
    public var exceptionCode: UInt32 = 0u32
    public var _pad: UInt32 = 0u32
    public var accessType: UInt64 = 0u64
    public var faultAddr: UInt64 = 0u64
    public var rip: UInt64 = 0u64
    public var rsp: UInt64 = 0u64
    public var rbp: UInt64 = 0u64
    public var r15: UInt64 = 0u64
    public var isAccessViolation: Bool = false
    public var isStackOverflow: Bool = false
    public var isGuardPage: Bool = false
}

// =============================================================================
// 2. Win32 Foreign Entrypoints (Kernel32, Synchronization, WS2_32, Psapi, UCRT)
// =============================================================================

@When[os == "Windows"]
foreign {
    // Virtual memory & ZGC paging-file section multi-mapping (Kernel32)
    func VirtualAlloc(address: UInt64, size: UIntNative, allocationType: UInt32, protect: UInt32): UInt64
    func VirtualFree(address: UInt64, size: UIntNative, freeType: UInt32): Int32
    func VirtualProtect(address: UInt64, size: UIntNative, newProtect: UInt32, oldProtect: CPointer<UInt32>): Int32
    func CreateFileMappingW(hFile: UInt64, lpAttributes: UInt64, flProtect: UInt32,
        dwMaximumSizeHigh: UInt32, dwMaximumSizeLow: UInt32, lpName: UInt64): UInt64
    func MapViewOfFileEx(hFileMappingObject: UInt64, dwDesiredAccess: UInt32,
        dwFileOffsetHigh: UInt32, dwFileOffsetLow: UInt32, dwNumberOfBytesToMap: UIntNative,
        lpBaseAddress: UInt64): UInt64
    func UnmapViewOfFile(lpBaseAddress: UInt64): Bool
    func CloseHandle(hObject: UInt64): Bool
    func GetCurrentProcess(): UInt64

    // Process / Thread / Timing / Error (Kernel32)
    func GetLastError(): UInt32
    func GetCurrentProcessId(): UInt32
    func GetCurrentThreadId(): UInt32
    func SwitchToThread(): Bool
    func Sleep(milliseconds: UInt32): Unit
    func QueryPerformanceCounter(value: CPointer<Int64>): Bool
    func QueryPerformanceFrequency(value: CPointer<Int64>): Bool
    func GetSystemTimeAsFileTime(fileTime: CPointer<WinFileTime>): Unit
    func CreateThread(lpThreadAttributes: UInt64, dwStackSize: UIntNative, lpStartAddress: UInt64,
        lpParameter: UInt64, dwCreationFlags: UInt32, lpThreadId: CPointer<UInt32>): UInt64
    func _beginthreadex(security: UInt64, stackSize: UInt32, startAddress: UInt64,
        arglist: UInt64, initflag: UInt32, thrdaddr: CPointer<UInt32>): UInt64
    func WaitForSingleObject(hHandle: UInt64, dwMilliseconds: UInt32): UInt32
    func OpenProcess(dwDesiredAccess: UInt32, bInheritHandle: Bool, dwProcessId: UInt32): UInt64
    func TerminateProcess(hProcess: UInt64, uExitCode: UInt32): Bool
    func ExitProcess(uExitCode: UInt32): Unit

    // Address-based futex (`api-ms-win-core-synch-l1-2-0.dll` / `synchronization.lib`)
    func WaitOnAddress(address: UInt64, compareAddress: UInt64, addressSize: UIntNative,
        milliseconds: UInt32): Int32
    func WakeByAddressSingle(address: UInt64): Unit
    func WakeByAddressAll(address: UInt64): Unit

    // TLS (Kernel32)
    func TlsAlloc(): UInt32
    func TlsFree(index: UInt32): Bool
    func TlsGetValue(index: UInt32): UInt64
    func TlsSetValue(index: UInt32, value: UInt64): Int32

    // Netpoll: IOCP (Kernel32) + WSAPoll (WS2_32)
    func CreateIoCompletionPort(file: UInt64, existing: UInt64, completionKey: UInt64,
        concurrency: UInt32): UInt64
    func GetQueuedCompletionStatusEx(completionPort: UInt64, lpCompletionPortEntries: CPointer<WinOverlappedEntry>,
        ulCount: UInt32, ulNumEntriesRemoved: CPointer<UInt32>, dwMilliseconds: UInt32,
        fAlertable: Int32): Int32
    func PostQueuedCompletionStatus(completionPort: UInt64, dwNumberOfBytesTransferred: UInt32,
        dwCompletionKey: UInt64, lpOverlapped: UInt64): Int32
    func WSAGetLastError(): Int32
    func WSAPoll(fds: CPointer<WinPollFd>, count: UInt32, timeoutMs: Int32): Int32

    // Vectored Exception Handling (Kernel32)
    func AddVectoredExceptionHandler(first: UInt32, handler: UInt64): UInt64
    func RemoveVectoredExceptionHandler(handle: UInt64): UInt32

    // System Information (Kernel32)
    func GetSystemInfo(lpSystemInfo: CPointer<WinSystemInfo>): Unit
    func GlobalMemoryStatusEx(lpBuffer: CPointer<WinMemoryStatusEx>): Bool

    // Dynamic Modules (Kernel32 / Psapi)
    @FastNative
    func LoadLibraryA(lpLibFileName: CPointer<UInt8>): UInt64
    @FastNative
    func GetProcAddress(hModule: UInt64, lpProcName: CPointer<UInt8>): UInt64
    @FastNative
    func FreeLibrary(hLibModule: UInt64): Bool
    func GetModuleHandleA(lpModuleName: CPointer<UInt8>): UInt64
    func GetModuleFileNameA(hModule: UInt64, lpFilename: CPointer<UInt8>, nSize: UInt32): UInt32
    func EnumProcessModules(hProcess: UInt64, lphModule: CPointer<UInt64>, cb: UInt32,
        lpcbNeeded: CPointer<UInt32>): Bool

    // Low-level CRT I/O (UCRT / msvcrt)
    func _close(fd: Int32): Int32
    func _read(fd: Int32, buf: CPointer<UInt8>, count: UInt32): Int32
    func _write(fd: Int32, buf: CPointer<UInt8>, count: UInt32): Int32
}

// =============================================================================
// 3. Cross-OS PAL Flag & Win32 Constant Parity
// =============================================================================

@When[os == "Windows"]
public const VMEM_MAP_SHARED: Int32 = 0x01i32
@When[os == "Windows"]
public const VMEM_MAP_PRIVATE: Int32 = 0x02i32
@When[os == "Windows"]
public const VMEM_MAP_FIXED: Int32 = 0x10i32
@When[os == "Windows"]
public const VMEM_MAP_ANONYMOUS: Int32 = 0x20i32
@When[os == "Windows"]
public const VMEM_MAP_NORESERVE: Int32 = 0x4000i32
@When[os == "Windows"]
public const VMEM_MAP_HUGETLB: Int32 = 0i32
@When[os == "Windows"]
public const VMEM_MAP_FIXED_NOREPLACE: Int32 = 0x100000i32
@When[os == "Windows"]
public const VMEM_MADV_NORMAL: Int32 = 0i32
@When[os == "Windows"]
public const VMEM_MADV_DONTNEED: Int32 = 4i32
@When[os == "Windows"]
public const VMEM_MADV_FREE: Int32 = 8i32
@When[os == "Windows"]
public const VMEM_MADV_HUGEPAGE: Int32 = 14i32
@When[os == "Windows"]
public const VMEM_MADV_NOHUGEPAGE: Int32 = 15i32
@When[os == "Windows"]
public const VMEM_MADV_POPULATE_WRITE: Int32 = 23i32
@When[os == "Windows"]
public const VMEM_MADV_COLLAPSE: Int32 = 25i32

@When[os == "Windows"]
public const WIN_MEM_DECOMMIT: UInt32 = 0x00004000u32
@When[os == "Windows"]
public const WIN_MEM_RELEASE: UInt32 = 0x00008000u32
@When[os == "Windows"]
public const WIN_MEM_RESET: UInt32 = 0x00080000u32
@When[os == "Windows"]
public const WIN_MEM_PRESERVE_PLACEHOLDER: UInt32 = 0x00000002u32
@When[os == "Windows"]
public const WIN_MEM_COALESCE_PLACEHOLDERS: UInt32 = 0x00000001u32
@When[os == "Windows"]
public const WIN_SEC_RESERVE: UInt32 = 0x04000000u32
@When[os == "Windows"]
public const WIN_SEC_COMMIT: UInt32 = 0x08000000u32
@When[os == "Windows"]
public const WIN_FILE_MAP_WRITE: UInt32 = 0x0002u32
@When[os == "Windows"]
public const WIN_FILE_MAP_READ: UInt32 = 0x0004u32
@When[os == "Windows"]
public const WIN_FILE_MAP_ALL_ACCESS: UInt32 = 0x000F001Fu32
@When[os == "Windows"]
public const WIN_PAGE_NOACCESS: UInt32 = 0x01u32
@When[os == "Windows"]
public const WIN_PAGE_READONLY: UInt32 = 0x02u32
@When[os == "Windows"]
public const WIN_PAGE_READWRITE: UInt32 = 0x04u32
@When[os == "Windows"]
public const WIN_PAGE_EXECUTE_READ: UInt32 = 0x20u32
@When[os == "Windows"]
public const WIN_PAGE_EXECUTE_READWRITE: UInt32 = 0x40u32
@When[os == "Windows"]
public const WIN_PAGE_GUARD: UInt32 = 0x100u32
@When[os == "Windows"]
public const WIN_INFINITE: UInt32 = 0xFFFF_FFFFu32
@When[os == "Windows"]
public const WIN_ERROR_TIMEOUT: Int32 = 1460i32
@When[os == "Windows"]
public const WIN_WAIT_OBJECT_0: UInt32 = 0u32
@When[os == "Windows"]
public const WIN_WAIT_TIMEOUT: UInt32 = 258u32
@When[os == "Windows"]
public const WIN_WAIT_FAILED: UInt32 = 0xFFFF_FFFFu32
@When[os == "Windows"]
public const WIN_INVALID_HANDLE_VALUE: UInt64 = 0xffffffffffffffffu64
@When[os == "Windows"]
public const WIN_MAX_SIGNED_HANDLE: UInt64 = 0x7fffffffffffffffu64
@When[os == "Windows"]
public const WIN_PROCESS_TERMINATE: UInt32 = 0x0001u32
@When[os == "Windows"]
public const WIN_PROCESS_QUERY_LIMITED_INFORMATION: UInt32 = 0x1000u32

// Win64 VEH exception codes & return dispositions (`winnt.h`)
@When[os == "Windows"]
public const WIN_EXCEPTION_ACCESS_VIOLATION: UInt32 = 0xC0000005u32
@When[os == "Windows"]
public const WIN_EXCEPTION_STACK_OVERFLOW: UInt32 = 0xC00000FDu32
@When[os == "Windows"]
public const WIN_EXCEPTION_GUARD_PAGE: UInt32 = 0x80000001u32
@When[os == "Windows"]
public const WIN_EXCEPTION_INT_DIVIDE_BY_ZERO: UInt32 = 0xC0000094u32
@When[os == "Windows"]
public const WIN_EXCEPTION_ILLEGAL_INSTRUCTION: UInt32 = 0xC000001Du32
@When[os == "Windows"]
public const WIN_EXCEPTION_CONTINUE_EXECUTION: Int32 = -1i32
@When[os == "Windows"]
public const WIN_EXCEPTION_CONTINUE_SEARCH: Int32 = 0i32

// Win64 `EXCEPTION_POINTERS`, `EXCEPTION_RECORD`, and x64 `CONTEXT` field byte offsets (`winnt.h`).
@When[os == "Windows"]
public const WIN_EXCPTRS_OFF_RECORD: UInt64 = 0x00u64
@When[os == "Windows"]
public const WIN_EXCPTRS_OFF_CONTEXT: UInt64 = 0x08u64
@When[os == "Windows"]
public const WIN_EXCREC_OFF_CODE: UInt64 = 0x00u64
@When[os == "Windows"]
public const WIN_EXCREC_OFF_ADDR: UInt64 = 0x10u64
@When[os == "Windows"]
public const WIN_EXCREC_OFF_NUM_PARAMS: UInt64 = 0x18u64
@When[os == "Windows"]
public const WIN_EXCREC_OFF_INFO0: UInt64 = 0x20u64
@When[os == "Windows"]
public const WIN_EXCREC_OFF_INFO1: UInt64 = 0x28u64

@When[os == "Windows"]
public const WIN_CTX_OFF_RAX: UInt64 = 0x78u64
@When[os == "Windows"]
public const WIN_CTX_OFF_RCX: UInt64 = 0x80u64
@When[os == "Windows"]
public const WIN_CTX_OFF_RDX: UInt64 = 0x88u64
@When[os == "Windows"]
public const WIN_CTX_OFF_RBX: UInt64 = 0x90u64
@When[os == "Windows"]
public const WIN_CTX_OFF_RSP: UInt64 = 0x98u64
@When[os == "Windows"]
public const WIN_CTX_OFF_RBP: UInt64 = 0xA0u64
@When[os == "Windows"]
public const WIN_CTX_OFF_RSI: UInt64 = 0xA8u64
@When[os == "Windows"]
public const WIN_CTX_OFF_RDI: UInt64 = 0xB0u64
@When[os == "Windows"]
public const WIN_CTX_OFF_R8: UInt64 = 0xB8u64
@When[os == "Windows"]
public const WIN_CTX_OFF_R9: UInt64 = 0xC0u64
@When[os == "Windows"]
public const WIN_CTX_OFF_R10: UInt64 = 0xC8u64
@When[os == "Windows"]
public const WIN_CTX_OFF_R11: UInt64 = 0xD0u64
@When[os == "Windows"]
public const WIN_CTX_OFF_R12: UInt64 = 0xD8u64
@When[os == "Windows"]
public const WIN_CTX_OFF_R13: UInt64 = 0xE0u64
@When[os == "Windows"]
public const WIN_CTX_OFF_R14: UInt64 = 0xE8u64
@When[os == "Windows"]
public const WIN_CTX_OFF_R15: UInt64 = 0xF0u64
@When[os == "Windows"]
public const WIN_CTX_OFF_RIP: UInt64 = 0xF8u64

// Windows epoch (1601-01-01) to Unix epoch (1970-01-01) in 100ns ticks.
@When[os == "Windows"]
const WIN_EPOCH_DELTA_100NS: UInt64 = 116444736000000000u64

// =============================================================================
// 4. Internal Raw Memory Helpers (Zero rt_mem dependency)
// =============================================================================

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func winRawReadU32(addr: UInt64): UInt32 {
    let p = CPointer<UInt32>(unsafe { CPointer<UInt8>() + Int64(addr) })
    return unsafe { p.read() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func winRawReadU64(addr: UInt64): UInt64 {
    let p = CPointer<UInt64>(unsafe { CPointer<UInt8>() + Int64(addr) })
    return unsafe { p.read() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func winRawWriteU8(addr: UInt64, val: UInt8): Unit {
    let p = unsafe { CPointer<UInt8>() + Int64(addr) }
    unsafe { p.write(val) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func winRawWriteU32(addr: UInt64, val: UInt32): Unit {
    let p = CPointer<UInt32>(unsafe { CPointer<UInt8>() + Int64(addr) })
    unsafe { p.write(val) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func winRawWriteU64(addr: UInt64, val: UInt64): Unit {
    let p = CPointer<UInt64>(unsafe { CPointer<UInt8>() + Int64(addr) })
    unsafe { p.write(val) }
}

// =============================================================================
// 5. Error & Virtual Memory PAL (`VirtualAlloc`/`VirtualFree`/`VirtualProtect`/
//    `CreateFileMappingW`/`MapViewOfFileEx`)
// =============================================================================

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
    if (prot == VMEM_PROT_WRITE || prot == VMEM_PROT_RW) { return WIN_PAGE_READWRITE }
    if (prot == (VMEM_PROT_READ | VMEM_PROT_EXEC)) { return WIN_PAGE_EXECUTE_READ }
    return WIN_PAGE_EXECUTE_READWRITE
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMmap(addrHint: UInt64, length: UInt64, prot: Int32, flags: Int32,
    fd: Int32, offset: UInt64): SysResult {
    let _ = fd
    let _ = offset
    let allocType = if (prot == VMEM_PROT_NONE && (flags & VMEM_MAP_NORESERVE) != 0i32) {
        WIN_MEM_RESERVE
    } else {
        WIN_MEM_COMMIT | WIN_MEM_RESERVE
    }
    let p = unsafe { VirtualAlloc(addrHint, UIntNative(length), allocType, winProtect(prot)) }
    return if (p == 0u64) { sysWindowsError() } else { SysResult.make(Int64(p)) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMunmap(addr: UInt64, length: UInt64): SysResult {
    let _ = length
    return if (unsafe { VirtualFree(addr, 0, WIN_MEM_RELEASE) } != 0i32) { SysResult.make(0i64) } else { sysWindowsError() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMprotect(addr: UInt64, length: UInt64, prot: Int32): SysResult {
    var oldProt = 0u32
    let winProt = winProtect(prot)
    if (unsafe { VirtualProtect(addr, UIntNative(length), winProt,
        CPointer<UInt32>(inout oldProt)) } != 0i32) {
        return SysResult.make(0i64)
    }
    // Reserved-only regions (`MEM_RESERVE` via `VMEM_MAP_NORESERVE`) must be
    // committed before protection changes succeed on Windows.
    if (prot != VMEM_PROT_NONE) {
        let p = unsafe { VirtualAlloc(addr, UIntNative(length), WIN_MEM_COMMIT, winProt) }
        if (p != 0u64) { return SysResult.make(0i64) }
    }
    return sysWindowsError()
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMadvise(addr: UInt64, length: UInt64, advice: Int32): SysResult {
    if (advice == VMEM_MADV_DONTNEED || advice == VMEM_MADV_FREE) {
        let p = unsafe { VirtualAlloc(addr, UIntNative(length), WIN_MEM_RESET, WIN_PAGE_READWRITE) }
        return if (p != 0u64) { SysResult.make(0i64) } else { sysWindowsError() }
    }
    return SysResult.make(0i64)
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMemfdCreate(nameCStr: CPointer<UInt8>, flags: UInt32): SysResult {
    let _ = nameCStr
    let _ = flags
    let h = unsafe { CreateFileMappingW(WIN_INVALID_HANDLE_VALUE, 0u64, WIN_PAGE_READWRITE | WIN_SEC_RESERVE,
        0u32, UInt32(SYS_DEFAULT_PAGE_SIZE), 0u64) }
    return if (h == 0u64 || h > WIN_MAX_SIGNED_HANDLE) { sysWindowsError() } else { SysResult.make(Int64(h)) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysFallocate(fd: Int32, mode: Int32, offset: UInt64, length: UInt64): SysResult {
    let _ = fd
    let _ = mode
    let _ = offset
    let _ = length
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
    let n = if (count > 0x7FFF_FFFFu64) { 0x7FFF_FFFFu32 } else { UInt32(count) }
    let r = unsafe { _read(fd, buf, n) }
    return if (r >= 0i32) { SysResult.make(Int64(r)) } else { sysWindowsError() }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWrite(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let n = if (count > 0x7FFF_FFFFu64) { 0x7FFF_FFFFu32 } else { UInt32(count) }
    let r = unsafe { _write(fd, buf, n) }
    return if (r >= 0i32) { SysResult.make(Int64(r)) } else { sysWindowsError() }
}

// Reserves address space without committing physical pages (`MEM_RESERVE`).
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserve(addrHint: UInt64, sizeBytes: UInt64): UInt64 {
    let p = unsafe { VirtualAlloc(addrHint, UIntNative(sizeBytes), WIN_MEM_RESERVE, WIN_PAGE_NOACCESS) }
    return p
}

// Allocates and commits anonymous RW pages (`MEM_COMMIT | MEM_RESERVE`).
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitAnon(sizeBytes: UInt64): UInt64 {
    let p = unsafe { VirtualAlloc(0u64, UIntNative(sizeBytes), WIN_MEM_COMMIT | WIN_MEM_RESERVE, WIN_PAGE_READWRITE) }
    return p
}

// Commits a previously reserved page range in place (`VirtualAlloc(MEM_COMMIT)`).
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    let p = unsafe { VirtualAlloc(addr, UIntNative(sizeBytes), WIN_MEM_COMMIT, WIN_PAGE_READWRITE) }
    return p != 0u64
}

// Releases physical pages while retaining the virtual reservation (`MEM_DECOMMIT`).
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDiscardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    return unsafe { VirtualFree(addr, UIntNative(sizeBytes), WIN_MEM_DECOMMIT) } != 0i32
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
public func vmemRelease(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    return sysMunmap(addr, sizeBytes).isOk()
}

// ZGC multi-mapping / paging-file section backing helpers (`CreateFileMappingW` / `MapViewOfFileEx`).
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func winCreatePagingFileMapping(sizeBytes: UInt64, reserveOnly: Bool): UInt64 {
    let hi = UInt32(sizeBytes >> 32u64)
    let lo = UInt32(sizeBytes & 0xFFFF_FFFFu64)
    let prot = if (reserveOnly) { WIN_PAGE_READWRITE | WIN_SEC_RESERVE } else { WIN_PAGE_READWRITE | WIN_SEC_COMMIT }
    return unsafe { CreateFileMappingW(WIN_INVALID_HANDLE_VALUE, 0u64, prot, hi, lo, 0u64) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func winMapViewOfFileAt(mappingHandle: UInt64, fileOffset: UInt64, sizeBytes: UInt64, baseAddr: UInt64): UInt64 {
    let offHi = UInt32(fileOffset >> 32u64)
    let offLo = UInt32(fileOffset & 0xFFFF_FFFFu64)
    return unsafe { MapViewOfFileEx(mappingHandle, WIN_FILE_MAP_READ | WIN_FILE_MAP_WRITE,
        offHi, offLo, UIntNative(sizeBytes), baseAddr) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func winUnmapViewOfFile(baseAddr: UInt64): Bool {
    if (baseAddr == 0u64) { return false }
    return unsafe { UnmapViewOfFile(baseAddr) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func winCloseHandle(handle: UInt64): Bool {
    if (handle == 0u64 || handle == WIN_INVALID_HANDLE_VALUE) { return false }
    return unsafe { CloseHandle(handle) }
}

// =============================================================================
// 6. Monotonic & Realtime Clock, Sleep, Yield, PID/TID
// =============================================================================

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockGettime(clockId: Int32, tsPtr: CPointer<KernelTimespec>): SysResult {
    if (clockId == SYS_CLOCK_REALTIME) {
        var ft = WinFileTime()
        unsafe { GetSystemTimeAsFileTime(CPointer<WinFileTime>(inout ft)) }
        let ticks100ns = UInt64(ft.dwLowDateTime) | (UInt64(ft.dwHighDateTime) << 32u64)
        let unix100ns = if (ticks100ns >= WIN_EPOCH_DELTA_100NS) { ticks100ns - WIN_EPOCH_DELTA_100NS } else { 0u64 }
        var ts = KernelTimespec()
        ts.tvSec = Int64(unix100ns / 10000000u64)
        ts.tvNsec = Int64((unix100ns % 10000000u64) * 100u64)
        unsafe { tsPtr.write(ts) }
        return SysResult.make(0i64)
    }
    var counter = 0i64
    var frequency = 0i64
    if (!unsafe { QueryPerformanceCounter(CPointer<Int64>(inout counter)) } ||
        !unsafe { QueryPerformanceFrequency(CPointer<Int64>(inout frequency)) } || frequency <= 0i64) {
        return sysWindowsError()
    }
    var ts = KernelTimespec()
    let uCounter = if (counter < 0i64) { 0u64 } else { UInt64(counter) }
    let uFreq = UInt64(frequency)
    ts.tvSec = Int64(uCounter / uFreq)
    var rem = uCounter % uFreq
    var f = uFreq
    while (rem > 0xffff_ffff_ffff_ffffu64 / 1000000000u64) {
        rem = rem >> 1u64
        f = f >> 1u64
    }
    ts.tvNsec = Int64(if (f == 0u64) { 0u64 } else { (rem * 1000000000u64) / f })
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
    if (ts.tvSec < 0 || ts.tvNsec < 0) { return 0u64 }
    let sec = UInt64(ts.tvSec)
    let nsec = UInt64(ts.tvNsec)
    if (sec > 0xffff_ffff_ffff_ffffu64 / 1000000000u64) { return 0xffff_ffff_ffff_ffffu64 }
    let secNs = sec * 1000000000u64
    return if (nsec >= 0xffff_ffff_ffff_ffffu64 - secNs) { 0xffff_ffff_ffff_ffffu64 } else { secNs + nsec }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysNanosleep(reqPtr: CPointer<KernelTimespec>, remPtr: CPointer<KernelTimespec>): SysResult {
    let _ = remPtr
    let ts = unsafe { reqPtr.read() }
    if (ts.tvSec < 0 || ts.tvNsec < 0 || ts.tvNsec >= 1_000_000_000) {
        return SysResult.make(-Int64(SYS_EINVAL))
    }
    if (ts.tvSec == 0 && ts.tvNsec == 0) {
        unsafe { Sleep(0u32) }
        return SysResult.make(0i64)
    }
    let sec = UInt64(ts.tvSec)
    let nsecMs = (UInt64(ts.tvNsec) + 999_999u64) / 1_000_000u64
    let maxSec = !0u64 / 1000u64
    var remMs = if (sec > maxSec) {
        !0u64
    } else {
        let secMs = sec * 1000u64
        if (nsecMs >= !0u64 - secMs) { !0u64 } else { secMs + nsecMs }
    }
    let maxChunk = UInt64(WIN_INFINITE - 1u32)
    while (remMs > 0u64) {
        let chunk = if (remMs > maxChunk) { maxChunk } else { remMs }
        unsafe { Sleep(UInt32(chunk)) }
        remMs = remMs - chunk
    }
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
@Frozen
public func sysGetTidU64(): UInt64 { return UInt64(unsafe { GetCurrentThreadId() }) }

// =============================================================================
// 7. Address-Based Futex (`WaitOnAddress` / `WakeByAddressSingle` / `WakeByAddressAll`)
// =============================================================================

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWait32(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: UInt64): Int32 {
    var expectedValue = expected
    let timeoutMs: UInt32 = if (timeoutNs == 0u64) {
        WIN_INFINITE
    } else {
        let q = timeoutNs / 1_000_000u64
        let r = timeoutNs % 1_000_000u64
        let rounded = if (r != 0u64 && q < !0u64) { q + 1u64 } else { q }
        if (rounded >= UInt64(WIN_INFINITE)) { WIN_INFINITE - 1u32 } else { UInt32(rounded) }
    }
    let ok = unsafe { WaitOnAddress(UInt64(uaddr.toUIntNative()),
        UInt64(CPointer<UInt32>(inout expectedValue).toUIntNative()), UIntNative(4), timeoutMs) }
    if (ok != 0i32) { return 0i32 }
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
    if (ts.tvSec < 0 || ts.tvNsec < 0 || ts.tvNsec >= 1_000_000_000) {
        return -SYS_EINVAL
    }
    if (ts.tvSec == 0 && ts.tvNsec == 0) {
        return -SYS_ETIMEDOUT
    }
    let sec = UInt64(ts.tvSec)
    let nsec = UInt64(ts.tvNsec)
    let maxSec = !0u64 / 1_000_000_000u64
    let timeoutNs = if (sec > maxSec) {
        !0u64
    } else {
        let secNs = sec * 1_000_000_000u64
        if (nsec >= !0u64 - secNs) { !0u64 } else { secNs + nsec }
    }
    return osAddrWait32(uaddr, expected, timeoutNs)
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

// =============================================================================
// 8. TLS & OS Thread Spawn (`Tls*`, `CreateThread`, `_beginthreadex`)
// =============================================================================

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
public func sysTlsKeyFree(key: UInt32): Bool { return unsafe { TlsFree(key) } }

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
public func sysTlsSet(key: UInt32, value: UInt64): Bool { return unsafe { TlsSetValue(key, value) } != 0i32 }

// Spawns a native Windows OS thread via `CreateThread`. Returns HANDLE (0 on failure).
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysOsThreadCreate(entryFn: UInt64, arg: UInt64, stackSize: UInt64, outTid: CPointer<UInt32>): UInt64 {
    return unsafe { CreateThread(0u64, UIntNative(stackSize), entryFn, arg, 0u32, outTid) }
}

// Spawns a CRT-initialized Windows OS thread via `_beginthreadex`. Returns HANDLE (0 on failure).
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysOsThreadCreateCrt(entryFn: UInt64, arg: UInt64, stackSize: UInt32, outTid: CPointer<UInt32>): UInt64 {
    return unsafe { _beginthreadex(0u64, stackSize, entryFn, arg, 0u32, outTid) }
}

// Waits for an OS thread HANDLE to exit. Returns 0 on completion, -SYS_ETIMEDOUT on timeout, -SYS_EIO on error.
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysOsThreadJoin(threadHandle: UInt64, timeoutMs: UInt32): Int32 {
    if (threadHandle == 0u64) { return -SYS_EINVAL }
    let r = unsafe { WaitForSingleObject(threadHandle, timeoutMs) }
    if (r == WIN_WAIT_OBJECT_0) { return 0i32 }
    if (r == WIN_WAIT_TIMEOUT) { return -SYS_ETIMEDOUT }
    return -SYS_EIO
}

// =============================================================================
// 9. Netpoll PAL (IOCP: `CreateIoCompletionPort` / `GetQueuedCompletionStatusEx`
//    + `WSAPoll`)
// =============================================================================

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
public func sysPollAddHandle(iocpHandle: UInt64, fileHandle: UInt64, completionKey: UInt64): SysResult {
    let h = unsafe { CreateIoCompletionPort(fileHandle, iocpHandle, completionKey, 0u32) }
    return if (h == 0u64) { sysWindowsError() } else { SysResult.make(0i64) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPollWaitEx(iocpHandle: UInt64, entries: CPointer<WinOverlappedEntry>,
    maxEntries: UInt32, timeoutMs: UInt32): SysResult {
    var removed = 0u32
    let ok = unsafe { GetQueuedCompletionStatusEx(iocpHandle, entries, maxEntries,
        CPointer<UInt32>(inout removed), timeoutMs, 0i32) }
    if (ok != 0i32) {
        return SysResult.make(Int64(removed))
    }
    let err = unsafe { GetLastError() }
    if (err == WIN_WAIT_TIMEOUT) {
        return SysResult.make(0i64)
    }
    return sysWindowsError()
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPollPost(iocpHandle: UInt64, bytes: UInt32, completionKey: UInt64, overlapped: UInt64): Bool {
    return unsafe { PostQueuedCompletionStatus(iocpHandle, bytes, completionKey, overlapped) } != 0i32
}

// SysResult only recognizes -4095..-1. Keep retry and timeout codes
// comparable inside the PAL and transport other WSA codes reversibly.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysWsaError(e: Int32): SysResult {
    if (e == 10004i32) { return SysResult.make(-Int64(SYS_EINTR)) }
    if (e == 10035i32) { return SysResult.make(-Int64(SYS_EAGAIN)) }
    if (e == 10060i32) { return SysResult.make(-Int64(SYS_ETIMEDOUT)) }
    if (e >= 10000i32 && e < 12000i32) { return SysResult.make(-Int64(e - 8000i32)) }
    if (e > 0i32 && e < 2000i32) { return SysResult.make(-Int64(e)) }
    return SysResult.make(-Int64(SYS_EIO))
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysWsaMessageCode(e: Int32): Int32 {
    return if (e >= 2000i32 && e < 4000i32) { e + 8000i32 } else { e }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWsaPoll(fds: CPointer<WinPollFd>, count: UInt32, timeoutMs: Int32): SysResult {
    let r = unsafe { WSAPoll(fds, count, timeoutMs) }
    if (r < 0i32) { return sysWsaError(unsafe { WSAGetLastError() }) }
    return SysResult.make(Int64(r))
}

// Cross-OS epoll compatibility shims so `rt_sched/netpoll_live.cj` compiles cleanly on Win64.
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEpollCreate1(flags: Int32): SysResult {
    let _ = flags
    return sysPollCreate()
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEventfd2(initVal: UInt32, flags: Int32): SysResult {
    let _ = initVal
    let _ = flags
    return SysResult.make(-Int64(SYS_ENOSYS))
}

// =============================================================================
// 10. Vectored Exception Handling (VEH) & Win64 CONTEXT Register Extraction
// =============================================================================

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysVehInstall(first: Bool, handlerAddr: UInt64): UInt64 {
    let order = if (first) { 1u32 } else { 0u32 }
    return unsafe { AddVectoredExceptionHandler(order, handlerAddr) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysVehRemove(vehHandle: UInt64): Bool {
    if (vehHandle == 0u64) { return false }
    return unsafe { RemoveVectoredExceptionHandler(vehHandle) } != 0u32
}

// Extracts fault code, access type, faulting VA, and RIP/RSP/RBP/R15 from
// `EXCEPTION_POINTERS*` passed to a Windows VectoredExceptionHandler.
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysVehExtractFault(exceptionPointersAddr: UInt64): WinVehFaultInfo {
    var info = WinVehFaultInfo()
    if (exceptionPointersAddr == 0u64) { return info }
    let excRec = winRawReadU64(exceptionPointersAddr + WIN_EXCPTRS_OFF_RECORD)
    let ctxRec = winRawReadU64(exceptionPointersAddr + WIN_EXCPTRS_OFF_CONTEXT)
    if (excRec != 0u64) {
        let code = winRawReadU32(excRec + WIN_EXCREC_OFF_CODE)
        info.exceptionCode = code
        info.isAccessViolation = (code == WIN_EXCEPTION_ACCESS_VIOLATION)
        info.isStackOverflow = (code == WIN_EXCEPTION_STACK_OVERFLOW)
        info.isGuardPage = (code == WIN_EXCEPTION_GUARD_PAGE)
        let nparams = winRawReadU32(excRec + WIN_EXCREC_OFF_NUM_PARAMS)
        if (nparams >= 2u32) {
            info.accessType = winRawReadU64(excRec + WIN_EXCREC_OFF_INFO0)
            info.faultAddr = winRawReadU64(excRec + WIN_EXCREC_OFF_INFO1)
        } else {
            info.faultAddr = winRawReadU64(excRec + WIN_EXCREC_OFF_ADDR)
        }
    }
    if (ctxRec != 0u64) {
        info.rip = winRawReadU64(ctxRec + WIN_CTX_OFF_RIP)
        info.rsp = winRawReadU64(ctxRec + WIN_CTX_OFF_RSP)
        info.rbp = winRawReadU64(ctxRec + WIN_CTX_OFF_RBP)
        info.r15 = winRawReadU64(ctxRec + WIN_CTX_OFF_R15)
    }
    return info
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysVehSetContextRip(exceptionPointersAddr: UInt64, newRip: UInt64): Bool {
    if (exceptionPointersAddr == 0u64) { return false }
    let ctxRec = winRawReadU64(exceptionPointersAddr + WIN_EXCPTRS_OFF_CONTEXT)
    if (ctxRec == 0u64) { return false }
    winRawWriteU64(ctxRec + WIN_CTX_OFF_RIP, newRip)
    return true
}

// =============================================================================
// 11. System Information (`GetSystemInfo` / `GlobalMemoryStatusEx`)
// =============================================================================

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWinProcessorCount(): UInt32 {
    var si = WinSystemInfo()
    unsafe { GetSystemInfo(CPointer<WinSystemInfo>(inout si)) }
    return if (si.dwNumberOfProcessors > 0u32) { si.dwNumberOfProcessors } else { 1u32 }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWinPageSize(): UInt32 {
    var si = WinSystemInfo()
    unsafe { GetSystemInfo(CPointer<WinSystemInfo>(inout si)) }
    return if (si.dwPageSize > 0u32) { si.dwPageSize } else { UInt32(SYS_DEFAULT_PAGE_SIZE) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWinAllocationGranularity(): UInt32 {
    var si = WinSystemInfo()
    unsafe { GetSystemInfo(CPointer<WinSystemInfo>(inout si)) }
    return if (si.dwAllocationGranularity > 0u32) { si.dwAllocationGranularity } else { 65536u32 }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWinTotalPhysMemBytes(): UInt64 {
    var ms = WinMemoryStatusEx()
    ms.dwLength = 64u32
    if (!unsafe { GlobalMemoryStatusEx(CPointer<WinMemoryStatusEx>(inout ms)) }) {
        return 0u64
    }
    return ms.ullTotalPhys
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWinAvailPhysMemBytes(): UInt64 {
    var ms = WinMemoryStatusEx()
    ms.dwLength = 64u32
    if (!unsafe { GlobalMemoryStatusEx(CPointer<WinMemoryStatusEx>(inout ms)) }) {
        return 0u64
    }
    return ms.ullAvailPhys
}

// =============================================================================
// 12. Dynamic Modules (`LoadLibraryA` / `GetProcAddress` / `FreeLibrary` /
//     `GetModuleHandleA` / `EnumProcessModules`)
// =============================================================================

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlOpen(pathCStr: CPointer<UInt8>): UInt64 {
    return unsafe { LoadLibraryA(pathCStr) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlSym(moduleHandle: UInt64, symCStr: CPointer<UInt8>): UInt64 {
    if (moduleHandle == 0u64) { return 0u64 }
    return unsafe { GetProcAddress(moduleHandle, symCStr) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlClose(moduleHandle: UInt64): Bool {
    if (moduleHandle == 0u64) { return false }
    return unsafe { FreeLibrary(moduleHandle) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWinGetModuleHandle(nameCStr: CPointer<UInt8>): UInt64 {
    return unsafe { GetModuleHandleA(nameCStr) }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWinGetModuleFileName(moduleHandle: UInt64, outBuf: CPointer<UInt8>, bufCap: UInt32): UInt32 {
    return unsafe { GetModuleFileNameA(moduleHandle, outBuf, bufCap) }
}

// Enumerates loaded PE module handles in the current process. Returns number of handles written.
@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWinEnumModules(outHandles: CPointer<UInt64>, maxHandles: UInt32): UInt32 {
    if (outHandles.isNull() || maxHandles == 0u32) { return 0u32 }
    let cap = if (maxHandles > 0x1FFF_FFFFu32) { 0x1FFF_FFFFu32 } else { maxHandles }
    var cbNeeded = 0u32
    let hProc = unsafe { GetCurrentProcess() }
    let ok = unsafe { EnumProcessModules(hProc, outHandles, cap * 8u32,
        CPointer<UInt32>(inout cbNeeded)) }
    if (!ok) { return 0u32 }
    let count = cbNeeded / 8u32
    return if (count > cap) { cap } else { count }
}

// =============================================================================
// 13. Cross-OS Syscall Translation Bridge (`sysSyscall0`..`sysSyscall6`)
// =============================================================================
// Translates shared Linux-numbered PAL calls in `clock_tls.cj`, `futex.cj`,
// `poller.cj`, `rt_api`, `rt_sched`, and `rt_loader` to documented Win32 APIs
// so zero Linux `syscall` instructions are ever emitted or executed on Win64.

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSyscall6(
    nr: Int64,
    a0: Int64,
    a1: Int64,
    a2: Int64,
    a3: Int64,
    a4: Int64,
    a5: Int64
): SysResult {
    let _ = a4
    let _ = a5
    if (nr == SYS_NR_GETPID) {
        return SysResult.make(Int64(sysGetPid()))
    }
    if (nr == SYS_NR_GETTID) {
        return SysResult.make(Int64(sysGetTid()))
    }
    if (nr == SYS_NR_SCHED_YIELD) {
        sysSchedYield()
        return SysResult.make(0i64)
    }
    if (nr == SYS_NR_CLOSE) {
        return sysClose(Int32(a0))
    }
    if (nr == SYS_NR_READ) {
        return sysRead(Int32(a0), unsafe { CPointer<UInt8>() + a1 }, UInt64(a2))
    }
    if (nr == SYS_NR_WRITE) {
        return sysWrite(Int32(a0), unsafe { CPointer<UInt8>() + a1 }, UInt64(a2))
    }
    if (nr == SYS_NR_MMAP) {
        return sysMmap(UInt64(a0), UInt64(a1), Int32(a2), Int32(a3), Int32(a4), UInt64(a5))
    }
    if (nr == SYS_NR_MUNMAP) {
        return sysMunmap(UInt64(a0), UInt64(a1))
    }
    if (nr == SYS_NR_MPROTECT) {
        return sysMprotect(UInt64(a0), UInt64(a1), Int32(a2))
    }
    if (nr == SYS_NR_MADVISE) {
        return sysMadvise(UInt64(a0), UInt64(a1), Int32(a2))
    }
    if (nr == SYS_NR_CLOCK_GETTIME) {
        let tsPtr = CPointer<KernelTimespec>(unsafe { CPointer<UInt8>() + a1 })
        return sysClockGettime(Int32(a0), tsPtr)
    }
    if (nr == SYS_NR_NANOSLEEP) {
        let reqPtr = CPointer<KernelTimespec>(unsafe { CPointer<UInt8>() + a0 })
        let remPtr = CPointer<KernelTimespec>(unsafe { CPointer<UInt8>() + a1 })
        return sysNanosleep(reqPtr, remPtr)
    }
    if (nr == SYS_NR_FUTEX) {
        let uaddr = CPointer<UInt32>(unsafe { CPointer<UInt8>() + a0 })
        let op = Int32(a1) & 127i32
        if (op == FUTEX_WAIT) {
            if (a3 == 0) {
                return SysResult.make(Int64(osAddrWait32(uaddr, UInt32(a2), 0u64)))
            }
            let tsPtr = CPointer<KernelTimespec>(unsafe { CPointer<UInt8>() + a3 })
            return SysResult.make(Int64(osAddrWaitTimed32(uaddr, UInt32(a2), tsPtr)))
        }
        if (op == FUTEX_WAKE) {
            let maxWake = Int32(a2)
            if (maxWake <= 0i32) {
                return SysResult.make(0i64)
            }
            if (maxWake == 1i32) {
                let _ = osAddrWakeOne32(uaddr)
                return SysResult.make(1i64)
            }
            let _ = osAddrWakeAll32(uaddr)
            return SysResult.make(Int64(maxWake))
        }
        return SysResult.make(-Int64(SYS_ENOSYS))
    }
    if (nr == SYS_NR_SCHED_GETAFFINITY) {
        // Populate Linux-compatible CPU bitmask from `GetSystemInfo`.
        let cpusetSize = UInt64(a1)
        let maskAddr = UInt64(a2)
        if (maskAddr == 0u64 || cpusetSize == 0u64) {
            return SysResult.make(-Int64(SYS_EINVAL))
        }
        var z = 0u64
        while (z < cpusetSize) {
            winRawWriteU8(maskAddr + z, 0u8)
            z = z + 1u64
        }
        let ncpu = UInt64(sysWinProcessorCount())
        let maxBits = cpusetSize * 8u64
        let count = if (ncpu < maxBits) { ncpu } else { maxBits }
        var b = 0u64
        while (b < count) {
            let byteAddr = maskAddr + (b >> 3u64)
            let cur = unsafe { (CPointer<UInt8>() + Int64(byteAddr)).read() }
            winRawWriteU8(byteAddr, cur | UInt8(1u64 << (b & 7u64)))
            b = b + 1u64
        }
        return SysResult.make(Int64(cpusetSize))
    }
    if (nr == SYS_NR_SYSINFO) {
        // Populate Linux `struct sysinfo` totalram (+32), freeram (+40), mem_unit (+104).
        let infoAddr = UInt64(a0)
        if (infoAddr == 0u64) {
            return SysResult.make(-Int64(SYS_EINVAL))
        }
        var i = 0u64
        while (i < 112u64) {
            winRawWriteU8(infoAddr + i, 0u8)
            i = i + 1u64
        }
        var ms = WinMemoryStatusEx()
        ms.dwLength = 64u32
        if (!unsafe { GlobalMemoryStatusEx(CPointer<WinMemoryStatusEx>(inout ms)) }) {
            return sysWindowsError()
        }
        winRawWriteU64(infoAddr + 32u64, ms.ullTotalPhys)
        winRawWriteU64(infoAddr + 40u64, ms.ullAvailPhys)
        winRawWriteU32(infoAddr + 104u64, 1u32)
        return SysResult.make(0i64)
    }
    if (nr == SYS_NR_EPOLL_CREATE1) {
        return sysPollCreate()
    }
    if (nr == SYS_NR_EPOLL_CTL) {
        let iocp = UInt64(a0)
        let op = Int32(a1)
        let handle = UInt64(a2)
        if (op == EPOLL_CTL_ADD) {
            return sysPollAddHandle(iocp, handle, 0u64)
        }
        if (op == EPOLL_CTL_DEL) {
            return SysResult.make(0i64)
        }
        return SysResult.make(-Int64(SYS_ENOSYS))
    }
    if (nr == SYS_NR_EPOLL_PWAIT) {
        let iocp = UInt64(a0)
        let entries = CPointer<WinOverlappedEntry>(unsafe { CPointer<UInt8>() + a1 })
        let maxEvents = UInt32(a2)
        let timeoutMs = if (Int32(a3) < 0i32) { WIN_INFINITE } else { UInt32(a3) }
        return sysPollWaitEx(iocp, entries, maxEvents, timeoutMs)
    }
    if (nr == SYS_NR_KILL || nr == SYS_NR_TGKILL) {
        // SIGKILL(9) / SIGTERM(15) terminate target process; signal 0 probes liveness.
        let pid = UInt32(a0)
        let sig = if (nr == SYS_NR_KILL) { Int32(a1) } else { Int32(a2) }
        if (sig == 0i32) {
            if (pid == unsafe { GetCurrentProcessId() }) {
                return SysResult.make(0i64)
            }
            let h = unsafe { OpenProcess(WIN_PROCESS_QUERY_LIMITED_INFORMATION, false, pid) }
            if (h == 0u64) { return sysWindowsError() }
            let _ = unsafe { CloseHandle(h) }
            return SysResult.make(0i64)
        }
        if (sig == 9i32 || sig == 15i32) {
            if (pid == unsafe { GetCurrentProcessId() }) {
                unsafe { ExitProcess(1u32) }
                return SysResult.make(0i64)
            }
            let h = unsafe { OpenProcess(WIN_PROCESS_TERMINATE, false, pid) }
            if (h == 0u64) { return sysWindowsError() }
            let ok = unsafe { TerminateProcess(h, 1u32) }
            let _ = unsafe { CloseHandle(h) }
            return if (ok) { SysResult.make(0i64) } else { sysWindowsError() }
        }
        return SysResult.make(-Int64(SYS_ENOSYS))
    }
    return SysResult.make(-Int64(SYS_ENOSYS))
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall0(nr: Int64): SysResult {
    return sysSyscall6(nr, 0, 0, 0, 0, 0, 0)
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall1(nr: Int64, a0: Int64): SysResult {
    return sysSyscall6(nr, a0, 0, 0, 0, 0, 0)
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall2(nr: Int64, a0: Int64, a1: Int64): SysResult {
    return sysSyscall6(nr, a0, a1, 0, 0, 0, 0)
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall3(nr: Int64, a0: Int64, a1: Int64, a2: Int64): SysResult {
    return sysSyscall6(nr, a0, a1, a2, 0, 0, 0)
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall4(nr: Int64, a0: Int64, a1: Int64, a2: Int64, a3: Int64): SysResult {
    return sysSyscall6(nr, a0, a1, a2, a3, 0, 0)
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall5(nr: Int64, a0: Int64, a1: Int64, a2: Int64, a3: Int64, a4: Int64): SysResult {
    return sysSyscall6(nr, a0, a1, a2, a3, a4, 0)
}

// Raw scheduler primitives call cj_sys_syscall6 directly. Route those
// calls through the same Win32 PAL as typed clock and address waits.
@When[os == "Windows"]
@FastNative
foreign func cj_win_set_syscall_hook(fn: UInt64): Unit

@When[os == "Windows"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSchedulerCall(nr: Int64, a: Int64, b: Int64, c: Int64, d: Int64, e: Int64, f: Int64): Int64 {
    // schedSleepNanos uses x64 clock_nanosleep(CLOCK_MONOTONIC, 0, req, rem).
    if (nr == 230 && b == 0) { return sysSyscall6(SYS_NR_NANOSLEEP, c, d, 0, 0, 0, 0).raw }
    return sysSyscall6(nr, a, b, c, d, e, f).raw
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func winInstallSchedulerPal(): Unit {
    let fn: CFunc<(Int64, Int64, Int64, Int64, Int64, Int64, Int64) -> Int64> = winSchedulerCall
    unsafe { cj_win_set_syscall_hook(UInt64(CPointer<Unit>(fn).toUIntNative())) }
}

@When[os == "Windows"]
@FastNative
foreign func CancelIoEx(handle: UInt64, overlapped: UInt64): Int32
@When[os == "Windows"]
@FastNative
foreign func SetFileCompletionNotificationModes(handle: UInt64, flags: UInt8): Int32

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func winCancelIo(handle: UInt64, overlapped: UInt64): Unit {
    let _ = unsafe { CancelIoEx(handle, overlapped) }
}

@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func winSkipCompletion(handle: UInt64): Bool {
    // FILE_SKIP_COMPLETION_PORT_ON_SUCCESS | FILE_SKIP_SET_EVENT_ON_HANDLE
    return unsafe { SetFileCompletionNotificationModes(handle, 3u8) } != 0i32
}
