// Darwin ABI structs, libSystem declarations, constants and raw memory helpers.
// 
// Every macOS and iOS PAL file in this package builds on these declarations. They call
// libSystem because Darwin has no stable syscall ABI.

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// Darwin Kernel & POSIX ABI Structs (64-bit LP64 arm64 & x86_64)
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@C
public struct DarwinKevent {
    public var ident: UInt64 = 0u64     // +0  uintptr_t
    public var filter: Int16 = 0i16     // +8  int16_t
    public var flags: UInt16 = 0u16     // +10 uint16_t
    public var fflags: UInt32 = 0u32    // +12 uint32_t
    public var data: Int64 = 0i64       // +16 intptr_t
    public var udata: UInt64 = 0u64     // +24 void* (total = 32 bytes)
}

@When[os == "macOS" || os == "iOS"]
public type DarwinPollEvent = DarwinKevent

@When[os == "macOS" || os == "iOS"]
@C
public struct DarwinTimebaseInfo {
    public var numer: UInt32 = 0u32
    public var denom: UInt32 = 0u32
}

// 64-bit Darwin `struct sigaction` (16 bytes: handler@0, sa_mask@8 [u32], sa_flags@12 [i32])
@When[os == "macOS" || os == "iOS"]
@C
public struct DarwinSigaction {
    public var handler: UInt64 = 0u64
    public var mask: UInt32 = 0u32
    public var flags: Int32 = 0i32
}

// 64-bit Darwin `stack_t` (24 bytes)
@When[os == "macOS" || os == "iOS"]
@C
public struct DarwinStackT {
    public var ssSp: UInt64 = 0u64
    public var ssSize: UInt64 = 0u64
    public var ssFlags: Int32 = 0i32
    public var _pad: Int32 = 0i32
}

// 64-bit Darwin `Dl_info` (32 bytes)
@When[os == "macOS" || os == "iOS"]
@C
public struct DarwinDlInfo {
    public var dliFname: UInt64 = 0u64
    public var dliFbase: UInt64 = 0u64
    public var dliSname: UInt64 = 0u64
    public var dliSaddr: UInt64 = 0u64
}

// =============================================================================
// Darwin libSystem / POSIX / Mach / dyld Foreign Declarations
// =============================================================================

@When[os == "macOS" || os == "iOS"]
foreign {
    // Virtual memory & file I/O
    func mmap(address: UInt64, length: UIntNative, prot: Int32, flags: Int32,
        fd: Int32, offset: IntNative): UInt64
    func munmap(address: UInt64, length: UIntNative): Int32
    func mprotect(address: UInt64, length: UIntNative, prot: Int32): Int32
    func madvise(address: UInt64, length: UIntNative, advice: Int32): Int32
    func __error(): CPointer<Int32>
    func close(fd: Int32): Int32
    func read(fd: Int32, buf: CPointer<UInt8>, count: UIntNative): IntNative
    func write(fd: Int32, buf: CPointer<UInt8>, count: UIntNative): IntNative
    func cj_darwin_fcntl(fd: Int32, cmd: Int32, arg: Int32): Int32

    // Mach VM primitives (public on macOS & iOS 64-bit)
    func task_self_trap(): UInt32
    func vm_allocate(targetTask: UInt32, address: CPointer<UInt64>, size: UInt64, flags: Int32): Int32
    func vm_deallocate(targetTask: UInt32, address: UInt64, size: UInt64): Int32
    func vm_protect(targetTask: UInt32, address: UInt64, size: UInt64, setMax: Int32, newProt: Int32): Int32
    func vm_remap(targetTask: UInt32, targetAddress: CPointer<UInt64>, size: UInt64, mask: UInt64,
        flags: Int32, srcTask: UInt32, srcAddress: UInt64, copy: Int32,
        curProt: CPointer<Int32>, maxProt: CPointer<Int32>, inheritance: UInt32): Int32

    // Time, scheduling, process & thread IDs
    func nanosleep(req: CPointer<KernelTimespec>, rem: CPointer<KernelTimespec>): Int32
    func sched_yield(): Int32
    func getpid(): Int32
    func pthread_threadid_np(thread: UInt64, tid: CPointer<UInt64>): Int32
    func clock_gettime(clockId: Int32, ts: CPointer<KernelTimespec>): Int32
    func mach_absolute_time(): UInt64
    func mach_timebase_info(info: CPointer<DarwinTimebaseInfo>): Int32

    // kqueue / kevent
    func kqueue(): Int32
    func kevent(kq: Int32, changes: CPointer<DarwinKevent>, nchanges: Int32,
        events: CPointer<DarwinKevent>, nevents: Int32, timeout: CPointer<KernelTimespec>): Int32

    // POSIX threads, TLS & synchronization
    func pthread_key_create(key: CPointer<UInt64>, destructor: UInt64): Int32
    func pthread_getspecific(key: UInt64): UInt64
    func pthread_setspecific(key: UInt64, value: UInt64): Int32
    func pthread_self(): UInt64
    func pthread_create(thread: CPointer<UInt64>, attr: CPointer<UInt8>,
        startRoutine: UInt64, arg: UInt64): Int32
    func pthread_join(thread: UInt64, retval: CPointer<UInt64>): Int32
    func pthread_detach(thread: UInt64): Int32
    func pthread_attr_init(attr: CPointer<UInt8>): Int32
    func pthread_attr_destroy(attr: CPointer<UInt8>): Int32
    func pthread_attr_setstacksize(attr: CPointer<UInt8>, stacksize: UIntNative): Int32
    func pthread_setname_np(name: CPointer<UInt8>): Int32
    func pthread_mutex_init(mutex: CPointer<UInt8>, attr: CPointer<UInt8>): Int32
    func pthread_mutex_lock(mutex: CPointer<UInt8>): Int32
    func pthread_mutex_unlock(mutex: CPointer<UInt8>): Int32
    func pthread_cond_init(cond: CPointer<UInt8>, attr: CPointer<UInt8>): Int32
    func pthread_cond_wait(cond: CPointer<UInt8>, mutex: CPointer<UInt8>): Int32
    func pthread_cond_timedwait(cond: CPointer<UInt8>, mutex: CPointer<UInt8>,
        abstime: CPointer<KernelTimespec>): Int32
    func pthread_cond_broadcast(cond: CPointer<UInt8>): Int32

    // POSIX signals
    func sigaction(sig: Int32, act: CPointer<DarwinSigaction>, oldAct: CPointer<DarwinSigaction>): Int32
    func sigaltstack(ss: CPointer<DarwinStackT>, oldSs: CPointer<DarwinStackT>): Int32
    func sigprocmask(how: Int32, set: CPointer<UInt32>, oldSet: CPointer<UInt32>): Int32
    func kill(pid: Int32, sig: Int32): Int32
    func pthread_kill(thread: UInt64, sig: Int32): Int32

    // System hardware info
    func sysctlbyname(name: CPointer<UInt8>, oldp: CPointer<UInt8>, oldlenp: CPointer<UIntNative>,
        newp: CPointer<UInt8>, newlen: UIntNative): Int32
    func getloadavg(loadavg: CPointer<Float64>, nelem: Int32): Int32

    // Dynamic linker & dyld image registry
    func dladdr(addr: UInt64, info: CPointer<DarwinDlInfo>): Int32
    func _dyld_image_count(): UInt32
    func _dyld_get_image_header(imageIndex: UInt32): UInt64
    func _dyld_get_image_vmaddr_slide(imageIndex: UInt32): Int64
    func _dyld_get_image_name(imageIndex: UInt32): CPointer<UInt8>
    func _dyld_register_func_for_add_image(funcPtr: UInt64): Unit
    func _dyld_register_func_for_remove_image(funcPtr: UInt64): Unit
}

// macOS-only fast ulock SPI & `mach_vm_remap` (excluded on iOS for App Store compliance)
@When[os == "macOS"]
foreign {
    func __ulock_wait2(operation: UInt32, address: UInt64, value: UInt64,
        timeoutNs: UInt64, value2: UInt64): Int32
    func __ulock_wake(operation: UInt32, address: UInt64, wakeValue: UInt64): Int32
    func mach_vm_remap(targetTask: UInt32, targetAddress: CPointer<UInt64>, size: UInt64, mask: UInt64,
        flags: Int32, srcTask: UInt32, srcAddress: UInt64, copy: Int32,
        curProt: CPointer<Int32>, maxProt: CPointer<Int32>, inheritance: UInt32): Int32
}

// =============================================================================
// Darwin Platform Constants (Mman, Mach VM, Clock, Errno, Signals, kqueue)
// =============================================================================

@When[os == "macOS" || os == "iOS"]
public const VMEM_MAP_SHARED: Int32 = 0x01i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MAP_PRIVATE: Int32 = 0x02i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MAP_FIXED: Int32 = 0x10i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MAP_ANONYMOUS: Int32 = 0x1000i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MAP_NORESERVE: Int32 = 0x40i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MAP_HUGETLB: Int32 = 0i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MAP_FIXED_NOREPLACE: Int32 = 0x10i32

@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_NORMAL: Int32 = 0i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_DONTNEED: Int32 = 4i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_FREE: Int32 = 5i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_FREE_REUSABLE: Int32 = 7i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_FREE_REUSE: Int32 = 8i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_HUGEPAGE: Int32 = 0i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_NOHUGEPAGE: Int32 = 0i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_POPULATE_WRITE: Int32 = 0i32
@When[os == "macOS" || os == "iOS"]
public const VMEM_MADV_COLLAPSE: Int32 = 0i32

@When[os == "macOS" || os == "iOS"]
public const DARWIN_MAP_FAILED: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

// Apple Silicon uses 16 KiB hardware pages; Intel Darwin uses 4 KiB pages.
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_DEFAULT_PAGE_SIZE: UInt64 = 16384u64
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_DEFAULT_PAGE_SIZE: UInt64 = 4096u64

// Mach VM flags (`<mach/vm_statistics.h>`, `<mach/vm_inherit.h>`, `zPhysicalMemoryBacking_bsd.cpp:64`)
@When[os == "macOS" || os == "iOS"]
public const DARWIN_VM_FLAGS_FIXED: Int32 = 0x0000i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_VM_FLAGS_ANYWHERE: Int32 = 0x0001i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_VM_FLAGS_OVERWRITE: Int32 = 0x4000i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_VM_INHERIT_COPY: UInt32 = 1u32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_KERN_SUCCESS: Int32 = 0i32

// Darwin `<time.h>` clock IDs (distinct from Linux `CLOCK_MONOTONIC = 1`!)
@When[os == "macOS" || os == "iOS"]
public const DARWIN_CLOCK_REALTIME: Int32 = 0i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_CLOCK_MONOTONIC: Int32 = 6i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_CLOCK_MONOTONIC_RAW: Int32 = 4i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_CLOCK_UPTIME_RAW: Int32 = 8i32

// Darwin `<sys/errno.h>` deltas vs Linux `SYS_*`
@When[os == "macOS" || os == "iOS"]
public const DARWIN_EAGAIN: Int32 = 35i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_ETIMEDOUT: Int32 = 60i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_ENOSYS: Int32 = 78i32

// Darwin `<sys/fcntl.h>`
@When[os == "macOS" || os == "iOS"]
public const DARWIN_F_SETFD: Int32 = 2i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_FD_CLOEXEC: Int32 = 1i32

// Darwin `<sys/event.h>` extra flags
@When[os == "macOS" || os == "iOS"]
public const DARWIN_EV_DISABLE: UInt16 = 0x0008u16
@When[os == "macOS" || os == "iOS"]
public const DARWIN_EV_ONESHOT: UInt16 = 0x0010u16
@When[os == "macOS" || os == "iOS"]
public const DARWIN_EV_EOF: UInt16 = 0x8000u16
@When[os == "macOS" || os == "iOS"]
public const DARWIN_EV_ERROR: UInt16 = 0x4000u16
@When[os == "macOS" || os == "iOS"]
public const DARWIN_EVFILT_USER: Int16 = -10i16
@When[os == "macOS" || os == "iOS"]
public const DARWIN_NOTE_TRIGGER: UInt32 = 0x01000000u32

// Darwin `<sys/signal.h>` constants
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGILL: Int32 = 4i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGTRAP: Int32 = 5i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGABRT: Int32 = 6i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGFPE: Int32 = 8i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGBUS: Int32 = 10i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGSEGV: Int32 = 11i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGPIPE: Int32 = 13i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGUSR1: Int32 = 30i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIGUSR2: Int32 = 31i32

@When[os == "macOS" || os == "iOS"]
public const DARWIN_SA_ONSTACK: Int32 = 0x0001i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SA_RESTART: Int32 = 0x0002i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SA_RESETHAND: Int32 = 0x0004i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SA_NODEFER: Int32 = 0x0010i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SA_SIGINFO: Int32 = 0x0040i32

@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIG_BLOCK: Int32 = 1i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIG_UNBLOCK: Int32 = 2i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_SIG_SETMASK: Int32 = 3i32

// Darwin `<dlfcn.h>` constants
@When[os == "macOS" || os == "iOS"]
public const DARWIN_RTLD_LAZY: Int32 = 0x1i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_RTLD_NOW: Int32 = 0x2i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_RTLD_LOCAL: Int32 = 0x4i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_RTLD_GLOBAL: Int32 = 0x8i32
@When[os == "macOS" || os == "iOS"]
public const DARWIN_RTLD_DEFAULT: UInt64 = 0xFFFF_FFFF_FFFF_FFFEu64 // (void*)-2

// =============================================================================
// Raw Memory Helpers (Layer 0b cannot import Layer 1a `rt_mem`)
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinBytePtr(addr: UInt64): CPointer<UInt8> {
    return unsafe { CPointer<UInt8>() + Int64(addr) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinReadU32(addr: UInt64): UInt32 {
    return unsafe { CPointer<UInt32>(darwinBytePtr(addr)).read() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinWriteU32(addr: UInt64, val: UInt32): Unit {
    unsafe { CPointer<UInt32>(darwinBytePtr(addr)).write(val) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinReadU64(addr: UInt64): UInt64 {
    return unsafe { CPointer<UInt64>(darwinBytePtr(addr)).read() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinWriteU64(addr: UInt64, val: UInt64): Unit {
    unsafe { CPointer<UInt64>(darwinBytePtr(addr)).write(val) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinWriteU8(addr: UInt64, val: UInt8): Unit {
    unsafe { darwinBytePtr(addr).write(val) }
}

// Normalizes Darwin errno to the canonical `SYS_*` errno domain used by upper layers.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func darwinNormalizeErrno(e: Int32): Int32 {
    if (e == DARWIN_EAGAIN) { return SYS_EAGAIN }
    if (e == DARWIN_ETIMEDOUT) { return SYS_ETIMEDOUT }
    if (e == DARWIN_ENOSYS) { return SYS_ENOSYS }
    if (e > 0i32 && e <= 4095i32) { return e }
    return SYS_EIO
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinErrno(): SysResult {
    let p = unsafe { __error() }
    if (p.isNull()) {
        return SysResult.make(-Int64(SYS_EINVAL))
    }
    let e = unsafe { p.read() }
    return SysResult.make(-Int64(darwinNormalizeErrno(e)))
}
