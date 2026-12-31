// Layer 0b (`rt_sys`) — Complete Pure-Cangjie Darwin (macOS arm64/x64 & iOS arm64/sim) PAL.
//
// Targets:
//   - aarch64-apple-darwin          (os == "macOS", arch == "aarch64", 16 KiB pages)
//   - x86_64-apple-darwin           (os == "macOS", arch == "x86_64",   4 KiB pages)
//   - arm64-apple-ios11             (os == "iOS",   arch == "aarch64", 16 KiB pages, App Store safe)
//   - arm64-apple-ios11-simulator   (os == "iOS",   arch == "aarch64", env == "simulator")
//   - x86_64-apple-ios11-simulator  (os == "iOS",   arch == "x86_64",  env == "simulator")
//
// Design invariants:
//   - Zero C/C++ shims, zero managed heap allocations (`@NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`).
//   - Uses public Darwin libSystem C/Mach/POSIX ABI (never raw XNU syscall numbers).
//   - macOS uses `__ulock_wait2`/`__ulock_wake` for zero-overhead address parking and `mach_vm_remap`
//     for ZGC multi-mapping (`zPhysicalMemoryBacking_bsd.cpp:54-71`).
//   - iOS avoids private `__ulock_*` SPIs for App Store compliance, using a 64-bucket POSIX
//     `pthread_mutex_t` + `pthread_cond_t` wait table and public `vm_remap` (`<mach/vm_map.h>`).

package rt_sys

@When[os == "iOS"]
import rt_asm.*

// =============================================================================
// 1. Darwin Kernel & POSIX ABI Structs (64-bit LP64 arm64 & x86_64)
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
// 2. Darwin libSystem / POSIX / Mach / dyld Foreign Declarations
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
// 3. Darwin Platform Constants (Mman, Mach VM, Clock, Errno, Signals, kqueue)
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
// 4. Raw Memory Helpers (Layer 0b cannot import Layer 1a `rt_mem`)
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

// =============================================================================
// 5. Virtual Memory PAL (mmap / mprotect / madvise / Mach VM multi-mapping)
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDarwinTaskSelf(): UInt32 {
    return unsafe { task_self_trap() }
}

// Packs Darwin `VM_MAKE_TAG(tag)` into the `fd` argument of anonymous `mmap(2)`
// (`Base/SysCall.h:49-62`: `VM_MAKE_TAG(246)` tags Cangjie heap regions in `vmmap`/`xctrace`).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func darwinVmMakeTag(vmTag: Int32): Int32 {
    return Int32(UInt32(vmTag & 0xFFi32) << 24u32)
}

@When[os == "macOS" || os == "iOS"]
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

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMunmap(addr: UInt64, length: UInt64): SysResult {
    let r = unsafe { munmap(addr, UIntNative(length)) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMprotect(addr: UInt64, length: UInt64, prot: Int32): SysResult {
    let r = unsafe { mprotect(addr, UIntNative(length), prot) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMadvise(addr: UInt64, length: UInt64, advice: Int32): SysResult {
    let r = unsafe { madvise(addr, UIntNative(length), advice) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClose(fd: Int32): SysResult {
    let r = unsafe { close(fd) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysRead(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let r = Int64(unsafe { read(fd, buf, UIntNative(count)) })
    return if (r >= 0i64) { SysResult.make(r) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysWrite(fd: Int32, buf: CPointer<UInt8>, count: UInt64): SysResult {
    let r = Int64(unsafe { write(fd, buf, UIntNative(count)) })
    return if (r >= 0i64) { SysResult.make(r) } else { sysDarwinErrno() }
}

// Reserves address space without committing physical backing (`PROT_NONE | MAP_NORESERVE`).
// Aligns length up to Darwin's hardware page granularity (16 KiB on Apple Silicon, 4 KiB on x64).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserve(addrHint: UInt64, sizeBytes: UInt64): UInt64 {
    return vmemReserveTagged(addrHint, sizeBytes, DARWIN_VM_TAG_CANGJIE_HEAP)
}

// Reserves a VM-tagged anonymous range (e.g. `DARWIN_VM_TAG_CANGJIE_HEAP = 246`).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserveTagged(addrHint: UInt64, sizeBytes: UInt64, vmTag: Int32): UInt64 {
    if (sizeBytes == 0u64) { return 0u64 }
    let pgMask = DARWIN_DEFAULT_PAGE_SIZE - 1u64
    let alignedSize = (sizeBytes + pgMask) & (!pgMask)
    let flags = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE
    let fd = if (vmTag > 0i32) { darwinVmMakeTag(vmTag) } else { -1i32 }
    if (alignedSize < sizeBytes) { return 0u64 }
    let r = sysMmap(addrHint, alignedSize, VMEM_PROT_NONE, flags, fd, 0u64)
    if (!r.isOk()) { return 0u64 }
    if (addrHint != 0u64 && r.valU64() != addrHint) {
        let _ = sysMunmap(r.valU64(), alignedSize)
        return 0u64
    }
    return r.valU64()
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitAnon(sizeBytes: UInt64): UInt64 {
    if (sizeBytes == 0u64) { return 0u64 }
    let pgMask = DARWIN_DEFAULT_PAGE_SIZE - 1u64
    let alignedSize = (sizeBytes + pgMask) & (!pgMask)
    if (alignedSize < sizeBytes) { return 0u64 }
    let r = sysMmap(0u64, alignedSize, VMEM_PROT_RW,
        VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    return if (r.isOk()) { r.valU64() } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemCommitReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    // ZGC BSD pattern (`zPhysicalMemoryBacking_bsd.cpp:106`): commit in-place via
    // `mmap(MAP_FIXED | MAP_ANON | MAP_PRIVATE, PROT_READ | PROT_WRITE)` or `mprotect`.
    let r = sysMmap(addr, sizeBytes, VMEM_PROT_RW,
        VMEM_MAP_FIXED | VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS,
        darwinVmMakeTag(DARWIN_VM_TAG_CANGJIE_HEAP), 0u64)
    if (r.isOk()) { return true }
    return sysMprotect(addr, sizeBytes, VMEM_PROT_RW).isOk()
}

// Releases physical backing pages while keeping virtual reservation (`zPhysicalMemoryBacking_bsd.cpp:144`).
// Uses `MADV_FREE_REUSABLE` (reclaims dirty pages on Darwin), falling back to `MADV_FREE`.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDiscardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    if (sysMadvise(addr, sizeBytes, VMEM_MADV_FREE_REUSABLE).isOk()) {
        return true
    }
    return sysMadvise(addr, sizeBytes, VMEM_MADV_FREE).isOk()
}

// Unmaps backing memory while preserving the virtual address reservation (`zPhysicalMemoryBacking_bsd.cpp:173`).
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemUnmapKeepReserved(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    let r = sysMmap(addr, sizeBytes, VMEM_PROT_NONE,
        VMEM_MAP_FIXED | VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE,
        -1i32, 0u64)
    return r.isOk()
}

// ZGC colored-pointer multi-mapping alias (`zPhysicalMemoryBacking_bsd.cpp:54-71`):
// Maps physical backing at `[fromAddr, fromAddr + sizeBytes)` onto `[toAddr, toAddr + sizeBytes)`
// with shared physical pages (`copy = FALSE`, `VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE`).
@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDarwinRemap(fromAddr: UInt64, toAddr: UInt64, sizeBytes: UInt64): Bool {
    if (fromAddr == 0u64 || toAddr == 0u64 || sizeBytes == 0u64) { return false }
    var targetAddr = toAddr
    var curProt = 0i32
    var maxProt = 0i32
    let task = sysDarwinTaskSelf()
    let kr = unsafe {
        mach_vm_remap(
            task,
            CPointer<UInt64>(inout targetAddr),
            sizeBytes,
            0u64,
            DARWIN_VM_FLAGS_FIXED | DARWIN_VM_FLAGS_OVERWRITE,
            task,
            fromAddr,
            0i32,
            CPointer<Int32>(inout curProt),
            CPointer<Int32>(inout maxProt),
            DARWIN_VM_INHERIT_COPY
        )
    }
    return kr == DARWIN_KERN_SUCCESS
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemDarwinRemap(fromAddr: UInt64, toAddr: UInt64, sizeBytes: UInt64): Bool {
    if (fromAddr == 0u64 || toAddr == 0u64 || sizeBytes == 0u64) { return false }
    var targetAddr = toAddr
    var curProt = 0i32
    var maxProt = 0i32
    let task = sysDarwinTaskSelf()
    let kr = unsafe {
        vm_remap(
            task,
            CPointer<UInt64>(inout targetAddr),
            sizeBytes,
            0u64,
            DARWIN_VM_FLAGS_FIXED | DARWIN_VM_FLAGS_OVERWRITE,
            task,
            fromAddr,
            0i32,
            CPointer<Int32>(inout curProt),
            CPointer<Int32>(inout maxProt),
            DARWIN_VM_INHERIT_COPY
        )
    }
    return kr == DARWIN_KERN_SUCCESS
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemGuardPages(addr: UInt64, sizeBytes: UInt64): Bool {
    return sysMprotect(addr, sizeBytes, VMEM_PROT_NONE).isOk()
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemRelease(addr: UInt64, sizeBytes: UInt64): Bool {
    if (addr == 0u64 || sizeBytes == 0u64) { return false }
    return sysMunmap(addr, sizeBytes).isOk()
}

// =============================================================================
// 6. Clocks, Sleep, Process & Thread IDs
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func darwinTranslateClockId(clockId: Int32): Int32 {
    if (clockId == SYS_CLOCK_REALTIME) { return DARWIN_CLOCK_REALTIME }
    if (clockId == SYS_CLOCK_MONOTONIC) { return DARWIN_CLOCK_MONOTONIC }
    if (clockId == SYS_CLOCK_MONOTONIC_RAW) { return DARWIN_CLOCK_MONOTONIC_RAW }
    if (clockId == SYS_CLOCK_BOOTTIME) { return DARWIN_CLOCK_UPTIME_RAW }
    return clockId
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysClockGettime(clockId: Int32, tsPtr: CPointer<KernelTimespec>): SysResult {
    let r = unsafe { clock_gettime(darwinTranslateClockId(clockId), tsPtr) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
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

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysNanosleep(reqPtr: CPointer<KernelTimespec>, remPtr: CPointer<KernelTimespec>): SysResult {
    let r = unsafe { nanosleep(reqPtr, remPtr) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSchedYield(): Unit { let _ = unsafe { sched_yield() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetPid(): Int32 { return unsafe { getpid() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetTid(): Int32 {
    var tid = 0u64
    let r = unsafe { pthread_threadid_np(0u64, CPointer<UInt64>(inout tid)) }
    if (r != 0i32) { return -1i32 }
    let folded = UInt32((tid ^ (tid >> 31u64)) & 0x7FFF_FFFFu64)
    return if (folded == 0u32) { 1i32 } else { Int32(folded) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysGetTidU64(): UInt64 {
    var tid = 0u64
    let r = unsafe { pthread_threadid_np(0u64, CPointer<UInt64>(inout tid)) }
    if (r != 0i32) { return 0u64 }
    return tid
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysMachAbsoluteTicks(): UInt64 { return unsafe { mach_absolute_time() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysMachAbsoluteNanos(): UInt64 {
    var info = DarwinTimebaseInfo()
    let r = unsafe { mach_timebase_info(CPointer<DarwinTimebaseInfo>(inout info)) }
    if (r != 0i32 || info.denom == 0u32) { return 0u64 }
    let ticks = unsafe { mach_absolute_time() }
    if (info.numer == info.denom) { return ticks }
    // Avoid 64-bit multiplication overflow on long uptimes: split quotient and remainder.
    let numer = UInt64(info.numer)
    let denom = UInt64(info.denom)
    let q = ticks / denom
    let rem = ticks % denom
    if (numer > 0u64 && q > 0xffff_ffff_ffff_ffffu64 / numer) {
        return 0xffff_ffff_ffff_ffffu64
    }
    let whole = q * numer
    let frac = (rem * numer) / denom
    return if (frac >= 0xffff_ffff_ffff_ffffu64 - whole) { 0xffff_ffff_ffff_ffffu64 } else { whole + frac }
}

// =============================================================================
// 7. Address Parking PAL (macOS `__ulock_wait2` / iOS App-Store-Safe Condvar Table)
// =============================================================================

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWait32(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: UInt64): Int32 {
    let r = unsafe {
        __ulock_wait2(
            DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_NO_ERRNO,
            UInt64(uaddr.toUIntNative()),
            UInt64(expected),
            timeoutNs,
            0u64
        )
    }
    if (r >= 0i32 || r == -SYS_EINTR || r == -DARWIN_EAGAIN || r == -SYS_EAGAIN) {
        return 0i32
    }
    if (r == -DARWIN_ETIMEDOUT) {
        return -SYS_ETIMEDOUT
    }
    return -darwinNormalizeErrno(-r)
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeOne32(uaddr: CPointer<UInt32>): Int32 {
    let r = unsafe {
        __ulock_wake(
            DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_NO_ERRNO,
            UInt64(uaddr.toUIntNative()),
            0u64
        )
    }
    return if (r >= 0i32) { r } else { 0i32 }
}

@When[os == "macOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func osAddrWakeAll32(uaddr: CPointer<UInt32>): Int32 {
    let r = unsafe {
        __ulock_wake(
            DARWIN_UL_COMPARE_AND_WAIT | DARWIN_ULF_WAKE_ALL | DARWIN_ULF_NO_ERRNO,
            UInt64(uaddr.toUIntNative()),
            0u64
        )
    }
    return if (r >= 0i32) { r } else { 0i32 }
}

// iOS App-Store-safe 64-bucket striped wait table (zero private `__ulock_*` symbols!).
// Each bucket = 128 bytes: `pthread_mutex_t` (64B @ +0) + `pthread_cond_t` (48B @ +64) + 16B pad.
// Total = 64 * 128 = 8192 bytes (mapped once via anonymous mmap and published with atomic CAS).
@When[os == "iOS"]
const IOS_FUTEX_BUCKETS: UInt64 = 64u64
@When[os == "iOS"]
const IOS_FUTEX_BUCKET_STRIDE: UInt64 = 128u64
@When[os == "iOS"]
const IOS_FUTEX_COND_OFF: UInt64 = 64u64
@When[os == "iOS"]
const IOS_FUTEX_TABLE_BYTES: UInt64 = 16384u64

@When[os == "iOS"]
var g_iosFutexTable: UInt64 = 0u64

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func iosFutexTable(): UInt64 {
    let slotPtr = unsafe { CPointer<UInt64>(inout g_iosFutexTable) }
    let existing = asmAtomicLoadU64(slotPtr, 2i32)
    if (existing != 0u64) { return existing }
    let mem = vmemCommitAnon(IOS_FUTEX_TABLE_BYTES)
    if (mem == 0u64) { return 0u64 }
    let nullAttr = CPointer<UInt8>()
    var i = 0u64
    while (i < IOS_FUTEX_BUCKETS) {
        let b = mem + i * IOS_FUTEX_BUCKET_STRIDE
        let _ = unsafe { pthread_mutex_init(darwinBytePtr(b), nullAttr) }
        let _ = unsafe { pthread_cond_init(darwinBytePtr(b + IOS_FUTEX_COND_OFF), nullAttr) }
        i = i + 1u64
    }
    let prev = asmAtomicCasU64(slotPtr, 0u64, mem)
    if (prev == 0u64) { return mem }
    let _ = vmemRelease(mem, IOS_FUTEX_TABLE_BYTES)
    return prev
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func iosFutexBucket(table: UInt64, uaddr: UInt64): UInt64 {
    // Fibonacci hash of 4-byte-aligned address into [0, 63].
    let h = ((uaddr >> 2u64) * 0x9E37_79B9_7F4A_7C15u64) >> 58u64
    return table + (h & (IOS_FUTEX_BUCKETS - 1u64)) * IOS_FUTEX_BUCKET_STRIDE
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWait32(uaddr: CPointer<UInt32>, expected: UInt32, timeoutNs: UInt64): Int32 {
    let tbl = iosFutexTable()
    if (tbl == 0u64) {
        sysSchedYield()
        return 0i32
    }
    let bucket = iosFutexBucket(tbl, UInt64(uaddr.toUIntNative()))
    let mtx = darwinBytePtr(bucket)
    let cond = darwinBytePtr(bucket + IOS_FUTEX_COND_OFF)
    let _ = unsafe { pthread_mutex_lock(mtx) }
    var rc = 0i32
    if (asmAtomicLoadU32(uaddr, 2i32) == expected) {
        if (timeoutNs == 0u64) {
            let _ = unsafe { pthread_cond_wait(cond, mtx) }
        } else {
            var absTs = KernelTimespec()
            let _ = unsafe { clock_gettime(DARWIN_CLOCK_REALTIME, CPointer<KernelTimespec>(inout absTs)) }
            let addSec = timeoutNs / 1_000_000_000u64
            let addNsec = timeoutNs % 1_000_000_000u64
            let curNsec = if (absTs.tvNsec > 0) { UInt64(absTs.tvNsec) } else { 0u64 }
            let totalNsec = curNsec + addNsec
            let carrySec = totalNsec / 1_000_000_000u64
            absTs.tvNsec = Int64(totalNsec % 1_000_000_000u64)
            let totalAddSec = addSec + carrySec
            let baseSec = if (absTs.tvSec > 0) { absTs.tvSec } else { 0 }
            let maxRemSec = UInt64(0x7FFF_FFFF_FFFF_FFFFi64 - baseSec)
            if (totalAddSec >= maxRemSec) {
                absTs.tvSec = 0x7FFF_FFFF_FFFF_FFFFi64
            } else {
                absTs.tvSec = baseSec + Int64(totalAddSec)
            }
            let waitRc = unsafe { pthread_cond_timedwait(cond, mtx, CPointer<KernelTimespec>(inout absTs)) }
            if (waitRc == DARWIN_ETIMEDOUT) {
                rc = -SYS_ETIMEDOUT
            }
        }
    }
    let _ = unsafe { pthread_mutex_unlock(mtx) }
    return rc
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWakeOne32(uaddr: CPointer<UInt32>): Int32 {
    // Different addresses share a condition variable. A signal can pick
    // an unrelated waiter and leave the intended worker asleep forever.
    return osAddrWakeAll32(uaddr)
}

@When[os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func osAddrWakeAll32(uaddr: CPointer<UInt32>): Int32 {
    let tbl = iosFutexTable()
    if (tbl == 0u64) { return 0i32 }
    let bucket = iosFutexBucket(tbl, UInt64(uaddr.toUIntNative()))
    let mtx = darwinBytePtr(bucket)
    let cond = darwinBytePtr(bucket + IOS_FUTEX_COND_OFF)
    let _ = unsafe { pthread_mutex_lock(mtx) }
    let _ = unsafe { pthread_cond_broadcast(cond) }
    let _ = unsafe { pthread_mutex_unlock(mtx) }
    return 1i32
}

@When[os == "macOS" || os == "iOS"]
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

// =============================================================================
// 8. kqueue / kevent I/O Poller + Epoll Compatibility Bridge for `rt_sched`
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
    let r = unsafe {
        kevent(kq, changes, changeCount, events, eventCount, timeout)
    }
    return if (r == -1i32) { sysDarwinErrno() } else { SysResult.make(Int64(r)) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinKqueueAdd(kq: Int32, fd: Int32, filter: Int16, flags: UInt16, udata: UInt64): SysResult {
    var ev = DarwinKevent()
    ev.ident = UInt64(Int64(fd))
    ev.filter = filter
    ev.flags = flags
    ev.fflags = 0u32
    ev.data = 0i64
    ev.udata = udata
    let nullEv = CPointer<DarwinKevent>()
    let nullTs = CPointer<KernelTimespec>()
    let r = unsafe { kevent(kq, CPointer<DarwinKevent>(inout ev), 1i32, nullEv, 0i32, nullTs) }
    if (r == -1i32) { return sysDarwinErrno() }
    return SysResult.make(0i64)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinKqueueDel(kq: Int32, fd: Int32, filter: Int16): SysResult {
    var ev = DarwinKevent()
    ev.ident = UInt64(Int64(fd))
    ev.filter = filter
    ev.flags = DARWIN_EV_DELETE
    ev.fflags = 0u32
    ev.data = 0i64
    ev.udata = 0u64
    let nullEv = CPointer<DarwinKevent>()
    let nullTs = CPointer<KernelTimespec>()
    let r = unsafe { kevent(kq, CPointer<DarwinKevent>(inout ev), 1i32, nullEv, 0i32, nullTs) }
    if (r == -1i32) { return sysDarwinErrno() }
    return SysResult.make(0i64)
}

// `sysEpollCreate1` compatibility alias backed by `kqueue()` + `FD_CLOEXEC`.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysEpollCreate1(flags: Int32): SysResult {
    let _ = flags
    return sysPollCreate()
}

// =============================================================================
// 9. POSIX TLS, OS Thread Creation & Signal / Darwin ucontext Introspection
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsKeyAlloc(): UInt32 {
    var key = 0u64
    let r = unsafe { pthread_key_create(CPointer<UInt64>(inout key), 0u64) }
    return if (r == 0i32) { UInt32(key) } else { 0xFFFF_FFFFu32 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsGet(key: UInt32): UInt64 { return unsafe { pthread_getspecific(UInt64(key)) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysTlsSet(key: UInt32, value: UInt64): Bool {
    return unsafe { pthread_setspecific(UInt64(key), value) } == 0i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysThreadSelf(): UInt64 { return unsafe { pthread_self() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysThreadCreate(outThread: CPointer<UInt64>, stackSize: UInt64,
    startRoutine: UInt64, arg: UInt64): SysResult {
    // 64-bit Darwin `pthread_attr_t` is 64 bytes (`long __sig` + `char __opaque[56]`).
    var attrBuf: VArray<UInt64, $8> = VArray<UInt64, $8>(repeat: 0u64)
    let attrPtr = unsafe { CPointer<UInt8>(inout attrBuf) }
    var rc = unsafe { pthread_attr_init(attrPtr) }
    if (rc != 0i32) { return SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
    if (stackSize > 0u64) {
        let _ = unsafe { pthread_attr_setstacksize(attrPtr, UIntNative(stackSize)) }
    }
    rc = unsafe { pthread_create(outThread, attrPtr, startRoutine, arg) }
    let _ = unsafe { pthread_attr_destroy(attrPtr) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysThreadJoin(thread: UInt64, outRet: CPointer<UInt64>): SysResult {
    let rc = unsafe { pthread_join(thread, outRet) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysThreadDetach(thread: UInt64): SysResult {
    let rc = unsafe { pthread_detach(thread) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysThreadSetName(namePtr: CPointer<UInt8>): SysResult {
    let rc = unsafe { pthread_setname_np(namePtr) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSigaction(sig: Int32, act: CPointer<DarwinSigaction>, oldAct: CPointer<DarwinSigaction>): SysResult {
    let r = unsafe { sigaction(sig, act, oldAct) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSigaltstack(ss: CPointer<DarwinStackT>, oldSs: CPointer<DarwinStackT>): SysResult {
    let r = unsafe { sigaltstack(ss, oldSs) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysSigprocmask(how: Int32, set: CPointer<UInt32>, oldSet: CPointer<UInt32>): SysResult {
    let r = unsafe { sigprocmask(how, set, oldSet) }
    return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysPthreadKill(thread: UInt64, sig: Int32): SysResult {
    let rc = unsafe { pthread_kill(thread, sig) }
    return if (rc == 0i32) { SysResult.make(0i64) } else { SysResult.make(-Int64(darwinNormalizeErrno(rc))) }
}

// Darwin `ucontext_t` (`struct __darwin_ucontext`) layout on 64-bit arm64 & x86_64:
//   uc_onstack@0 (4B), uc_sigmask@4 (4B), uc_stack@8 (24B), uc_link@32 (8B),
//   uc_mcsize@40 (8B), uc_mcontext@48 (8B -> `struct __darwin_mcontext64*`).
@When[os == "macOS" || os == "iOS"]
public const DARWIN_UCONTEXT_OFF_MCONTEXT: UInt64 = 48u64

// arm64 `__darwin_mcontext64`: `__es` (16B @ +0: `__far@0`, `__esr@8`, `__exception@12`),
// `__ss` (`__darwin_arm_thread_state64` @ +16: `__x[0..28]@16..240`, `__fp@248`, `__lr@256`, `__sp@264`, `__pc@272`).
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_FAULT_ADDR: UInt64 = 0u64
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_TLS_REG: UInt64 = 240u64    // __ss.__x[28]
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_FP: UInt64 = 248u64         // __ss.__fp (x29)
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_LR: UInt64 = 256u64         // __ss.__lr (x30)
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_SP: UInt64 = 264u64         // __ss.__sp
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public const DARWIN_MCONTEXT_OFF_PC: UInt64 = 272u64         // __ss.__pc

// x86_64 `__darwin_mcontext64`: `__es` (16B @ +0: `__trapno@0`, `__cpu@2`, `__err@4`, `__faultvaddr@8`),
// `__ss` (`__darwin_x86_thread_state64` @ +16: `__rbp@64`, `__rsp@72`, `__r15@136`, `__rip@144`).
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_FAULT_ADDR: UInt64 = 8u64
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_FP: UInt64 = 64u64          // __ss.__rbp
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_SP: UInt64 = 72u64          // __ss.__rsp
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_TLS_REG: UInt64 = 136u64    // __ss.__r15
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_PC: UInt64 = 144u64         // __ss.__rip
@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
public const DARWIN_MCONTEXT_OFF_LR: UInt64 = 0u64           // x86_64 has no LR register

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDarwinUcontextMcontext(uctx: UInt64): UInt64 {
    if (uctx == 0u64) { return 0u64 }
    return darwinReadU64(uctx + DARWIN_UCONTEXT_OFF_MCONTEXT)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetPc(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_PC) } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextSetPc(uctx: UInt64, pc: UInt64): Bool {
    let mc = sysDarwinUcontextMcontext(uctx)
    if (mc == 0u64) { return false }
    darwinWriteU64(mc + DARWIN_MCONTEXT_OFF_PC, pc)
    return true
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetSp(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_SP) } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetFp(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_FP) } else { 0u64 }
}

@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetLr(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_LR) } else { 0u64 }
}

@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetLr(uctx: UInt64): UInt64 {
    let _ = uctx
    return 0u64
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetTlsReg(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_TLS_REG) } else { 0u64 }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinUcontextGetFaultAddr(uctx: UInt64): UInt64 {
    let mc = sysDarwinUcontextMcontext(uctx)
    return if (mc != 0u64) { darwinReadU64(mc + DARWIN_MCONTEXT_OFF_FAULT_ADDR) } else { 0u64 }
}

// =============================================================================
// 10. System Hardware Queries (`sysctlbyname` & `getloadavg`)
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinCpuCount(): UInt32 {
    // "hw.ncpu\0" = 0x007570636e2e7768 (little-endian)
    var nameWord = 0x007570636e2e7768u64
    var ncpu = 0u32
    var len = UIntNative(4)
    let rc = unsafe {
        sysctlbyname(
            CPointer<UInt8>(inout nameWord),
            CPointer<UInt8>(inout ncpu),
            CPointer<UIntNative>(inout len),
            CPointer<UInt8>(),
            UIntNative(0)
        )
    }
    if (rc == 0i32 && ncpu > 0u32) { return ncpu }
    return 1u32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinTotalMemoryBytes(): UInt64 {
    // "hw.memsize\0" = "hw.memsi" (0x69736d656d2e7768) + "ze\0" (0x000000000000657a)
    var nameWords: VArray<UInt64, $2> = [0x69736d656d2e7768u64, 0x000000000000657au64]
    var memSize = 0u64
    var len = UIntNative(8)
    let rc = unsafe {
        sysctlbyname(
            CPointer<UInt8>(inout nameWords),
            CPointer<UInt8>(inout memSize),
            CPointer<UIntNative>(inout len),
            CPointer<UInt8>(),
            UIntNative(0)
        )
    }
    if (rc == 0i32 && memSize > 0u64) { return memSize }
    return 1024u64 * 1024u64 * 1024u64
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinPageSize(): UInt64 {
    // "hw.pagesize\0" = "hw.pages" (0x73656761702e7768) + "ize\0" (0x0000000000657a69)
    var nameWords: VArray<UInt64, $2> = [0x73656761702e7768u64, 0x0000000000657a69u64]
    var pgSize = 0u32
    var len = UIntNative(4)
    let rc = unsafe {
        sysctlbyname(
            CPointer<UInt8>(inout nameWords),
            CPointer<UInt8>(inout pgSize),
            CPointer<UIntNative>(inout len),
            CPointer<UInt8>(),
            UIntNative(0)
        )
    }
    if (rc == 0i32 && pgSize >= 4096u32) { return UInt64(pgSize) }
    return DARWIN_DEFAULT_PAGE_SIZE
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDarwinLoadAvg(outPtr: CPointer<Float64>, nelem: Int32): Int32 {
    return unsafe { getloadavg(outPtr, nelem) }
}

// =============================================================================
// 11. Dynamic Loader & dyld Introspection Wrappers
// =============================================================================

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlOpen(path: CPointer<UInt8>, mode: Int32): UInt64 {
    return unsafe { dlopen(path, mode) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlSym(handle: UInt64, symbol: CPointer<UInt8>): UInt64 {
    return unsafe { dlsym(handle, symbol) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlClose(handle: UInt64): Int32 {
    return unsafe { dlclose(handle) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDlAddr(addr: UInt64, info: CPointer<DarwinDlInfo>): Bool {
    return unsafe { dladdr(addr, info) } != 0i32
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDyldImageCount(): UInt32 { return unsafe { _dyld_image_count() } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDyldImageHeader(index: UInt32): UInt64 { return unsafe { _dyld_get_image_header(index) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDyldImageSlide(index: UInt32): Int64 { return unsafe { _dyld_get_image_vmaddr_slide(index) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysDyldImageName(index: UInt32): CPointer<UInt8> { return unsafe { _dyld_get_image_name(index) } }

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDyldRegisterAddImage(callbackFn: UInt64): Unit {
    unsafe { _dyld_register_func_for_add_image(callbackFn) }
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysDyldRegisterRemoveImage(callbackFn: UInt64): Unit {
    unsafe { _dyld_register_func_for_remove_image(callbackFn) }
}

// =============================================================================
// 12. Cross-OS Syscall Compatibility Dispatch (feeds `clock_tls.cj`, `futex.cj`,
//     `poller.cj`, `elf_image.cj`, `rt_api/rt_base_os.cj`, `rt_sched/*`)
// =============================================================================

@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
const DARWIN_EPOLL_EV_SIZE: UInt64 = 12u64

@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
const DARWIN_EPOLL_EV_SIZE: UInt64 = 16u64

@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinEpollReadUdata(evAddr: UInt64): UInt64 {
    return UInt64(darwinReadU32(evAddr + 4u64)) | (UInt64(darwinReadU32(evAddr + 8u64)) << 32u64)
}

@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinEpollReadUdata(evAddr: UInt64): UInt64 {
    return darwinReadU64(evAddr + 8u64)
}

@When[(os == "macOS" || os == "iOS") && arch == "x86_64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinEpollWriteEntry(dst: UInt64, evMask: UInt32, udata: UInt64): Unit {
    darwinWriteU32(dst, evMask)
    darwinWriteU32(dst + 4u64, UInt32(udata & 0xFFFF_FFFFu64))
    darwinWriteU32(dst + 8u64, UInt32(udata >> 32u64))
}

@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func darwinEpollWriteEntry(dst: UInt64, evMask: UInt32, udata: UInt64): Unit {
    darwinWriteU32(dst, evMask)
    darwinWriteU32(dst + 4u64, 0u32)
    darwinWriteU64(dst + 8u64, udata)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func darwinEpollCtlCompat(kq: Int32, op: Int32, fd: Int32, evAddr: UInt64): SysResult {
    if (op == EPOLL_CTL_DEL) {
        let r1 = sysDarwinKqueueDel(kq, fd, DARWIN_EVFILT_READ)
        let r2 = sysDarwinKqueueDel(kq, fd, DARWIN_EVFILT_WRITE)
        return if (r1.isOk() || r2.isOk()) { SysResult.make(0i64) } else { r1 }
    }
    if (op != EPOLL_CTL_ADD && op != EPOLL_CTL_MOD) {
        return SysResult.make(-Int64(SYS_EINVAL))
    }
    if (evAddr == 0u64) { return SysResult.make(-Int64(SYS_EINVAL)) }
    let events = darwinReadU32(evAddr)
    let udata = darwinEpollReadUdata(evAddr)
    var kflags = DARWIN_EV_ADD | DARWIN_EV_ENABLE
    if ((events & EPOLLET) != 0u32) {
        kflags = kflags | DARWIN_EV_CLEAR
    }
    if ((events & EPOLLONESHOT) != 0u32) {
        kflags = kflags | DARWIN_EV_ONESHOT
    }
    let read = (events & (EPOLLIN | EPOLLRDHUP | EPOLLPRI)) != 0u32
    let write = (events & EPOLLOUT) != 0u32
    // kqueue keys each filter independently. Drop unrequested filters
    // and their old cookies, allowing absent or expired one-shot filters.
    if (op == EPOLL_CTL_MOD) {
        if (!read) {
            let del = sysDarwinKqueueDel(kq, fd, DARWIN_EVFILT_READ)
            if (del.isErr() && del.errno() != SYS_ENOENT) { return del }
        }
        if (!write) {
            let del = sysDarwinKqueueDel(kq, fd, DARWIN_EVFILT_WRITE)
            if (del.isErr() && del.errno() != SYS_ENOENT) { return del }
        }
    }
    var res = SysResult.make(0i64)
    if (read) {
        res = sysDarwinKqueueAdd(kq, fd, DARWIN_EVFILT_READ, kflags, udata)
        if (res.isErr()) { return res }
    }
    if (write) {
        res = sysDarwinKqueueAdd(kq, fd, DARWIN_EVFILT_WRITE, kflags, udata)
        if (res.isErr() && read && op == EPOLL_CTL_ADD) {
            let _ = sysDarwinKqueueDel(kq, fd, DARWIN_EVFILT_READ)
        }
    }
    return res
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func darwinEpollPwaitCompat(kq: Int32, eventsAddr: UInt64, maxEvents: Int32, timeoutMs: Int32): SysResult {
    if (eventsAddr == 0u64 || maxEvents <= 0i32) {
        return SysResult.make(-Int64(SYS_EINVAL))
    }
    // Only explicit sysEpollPwaitRaw callers need packed output. The
    // scheduler passes its native buffer straight to sysPollWait.
    // Keep the `@NoStackGrow` scratch array bounded to 1 KiB (32 * 32B).
    let cap = if (maxEvents > 32i32) { 32i32 } else { maxEvents }
    var kevRaw = VArray<DarwinKevent, $32>(repeat: DarwinKevent())
    let kevPtr = unsafe { CPointer<DarwinKevent>(inout kevRaw) }
    var ts = KernelTimespec()
    var tsPtr = CPointer<KernelTimespec>()
    if (timeoutMs >= 0i32) {
        ts.tvSec = Int64(timeoutMs / 1000i32)
        ts.tvNsec = Int64(timeoutMs % 1000i32) * 1000000i64
        tsPtr = unsafe { CPointer<KernelTimespec>(inout ts) }
    }
    let n = unsafe { kevent(kq, CPointer<DarwinKevent>(), 0i32, kevPtr, cap, tsPtr) }
    if (n < 0i32) { return sysDarwinErrno() }
    var i = 0i32
    while (i < n) {
        let kev = unsafe { (kevPtr + Int64(i)).read() }
        var evMask = 0u32
        if (kev.filter == DARWIN_EVFILT_READ) { evMask = evMask | EPOLLIN }
        if (kev.filter == DARWIN_EVFILT_WRITE) { evMask = evMask | EPOLLOUT }
        if ((kev.flags & DARWIN_EV_EOF) != 0u16) { evMask = evMask | EPOLLHUP | EPOLLRDHUP }
        if ((kev.flags & DARWIN_EV_ERROR) != 0u16) { evMask = evMask | EPOLLERR }
        let dst = eventsAddr + UInt64(i) * DARWIN_EPOLL_EV_SIZE
        darwinEpollWriteEntry(dst, evMask, kev.udata)
        i = i + 1i32
    }
    return SysResult.make(Int64(n))
}

@When[os == "macOS" || os == "iOS"]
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
    if (nr == SYS_NR_RT_SIGPROCMASK) {
        return sysSigprocmask(Int32(a0), CPointer<UInt32>(darwinBytePtr(UInt64(a1))),
            CPointer<UInt32>(darwinBytePtr(UInt64(a2))))
    }
    if (nr == SYS_NR_FUTEX) {
        let uaddr = CPointer<UInt32>(darwinBytePtr(UInt64(a0)))
        let op = Int32(a1) & 127i32
        if (op == FUTEX_WAIT) {
            if (a3 != 0) {
                let tsPtr = CPointer<KernelTimespec>(darwinBytePtr(UInt64(a3)))
                return SysResult.make(Int64(osAddrWaitTimed32(uaddr, UInt32(a2), tsPtr)))
            }
            return SysResult.make(Int64(osAddrWait32(uaddr, UInt32(a2), 0u64)))
        }
        if (op == FUTEX_WAKE) {
            let maxWake = Int32(a2)
            if (maxWake <= 0i32) {
                return SysResult.make(0i64)
            }
            if (maxWake == 1i32) {
                return SysResult.make(Int64(osAddrWakeOne32(uaddr)))
            }
            return SysResult.make(Int64(osAddrWakeAll32(uaddr)))
        }
        return SysResult.make(-Int64(SYS_ENOSYS))
    }
    if (nr == SYS_NR_CLOCK_GETTIME) {
        return sysClockGettime(Int32(a0), CPointer<KernelTimespec>(darwinBytePtr(UInt64(a1))))
    }
    if (nr == SYS_NR_NANOSLEEP) {
        return sysNanosleep(
            CPointer<KernelTimespec>(darwinBytePtr(UInt64(a0))),
            CPointer<KernelTimespec>(darwinBytePtr(UInt64(a1)))
        )
    }
    if (nr == SYS_NR_SCHED_YIELD) {
        sysSchedYield()
        return SysResult.make(0i64)
    }
    if (nr == SYS_NR_GETPID) { return SysResult.make(Int64(sysGetPid())) }
    if (nr == SYS_NR_GETTID) { return SysResult.make(Int64(sysGetTid())) }
    if (nr == SYS_NR_KILL) {
        let r = unsafe { kill(Int32(a0), Int32(a1)) }
        return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
    }
    if (nr == SYS_NR_TGKILL) {
        // Darwin has no tgkill(tgid, tid, sig); route self-thread signals via pthread_kill
        // only when both tgid and tid match, and cross-thread/process signals via kill(pid, sig).
        let tgid = Int32(a0)
        let tid = Int32(a1)
        let sig = Int32(a2)
        if (tgid == sysGetPid() && tid == sysGetTid()) {
            return sysPthreadKill(sysThreadSelf(), sig)
        }
        let r = unsafe { kill(tgid, sig) }
        return if (r == 0i32) { SysResult.make(0i64) } else { sysDarwinErrno() }
    }
    if (nr == SYS_NR_SCHED_GETAFFINITY) {
        // Synthesize Linux cpu_set_t bitmask from `sysctlbyname("hw.ncpu")` so
        // `rtApiOsInitProcessorCount()` works unchanged on macOS & iOS!
        let maskAddr = UInt64(a2)
        let maskBytes = UInt64(a1)
        if (maskAddr == 0u64 || maskBytes == 0u64) {
            return SysResult.make(-Int64(SYS_EINVAL))
        }
        var z = 0u64
        while (z < maskBytes) {
            darwinWriteU8(maskAddr + z, 0u8)
            z = z + 1u64
        }
        let ncpu = UInt64(sysDarwinCpuCount())
        let maxBits = maskBytes * 8u64
        let bits = if (ncpu < maxBits) { ncpu } else { maxBits }
        var b = 0u64
        while (b < bits) {
            let byteOff = b >> 3u64
            let bitMask = UInt8(1u32 << UInt32(b & 7u64))
            let cur = unsafe { darwinBytePtr(maskAddr + byteOff).read() }
            darwinWriteU8(maskAddr + byteOff, cur | bitMask)
            b = b + 1u64
        }
        return SysResult.make(0i64)
    }
    if (nr == SYS_NR_SYSINFO) {
        // Populate Linux `struct sysinfo` fields read by `rt_api/rt_base_os.cj`:
        //   loads[0..2] @ +8  (16.16 fixed-point from `getloadavg`)
        //   totalram    @ +32 (`sysctlbyname("hw.memsize")`)
        //   mem_unit    @ +104 (1)
        let infoAddr = UInt64(a0)
        if (infoAddr == 0u64) { return SysResult.make(-Int64(SYS_EFAULT)) }
        var avgs: VArray<Float64, $3> = [0.0, 0.0, 0.0]
        let nAvg = sysDarwinLoadAvg(unsafe { CPointer<Float64>(inout avgs) }, 3i32)
        var i = 0i32
        while (i < nAvg && i < 3i32) {
            let v = avgs[Int64(i)]
            let fixed = if (v > 0.0) { UInt64(v * 65536.0) } else { 0u64 }
            darwinWriteU64(infoAddr + 8u64 + UInt64(i) * 8u64, fixed)
            i = i + 1i32
        }
        darwinWriteU64(infoAddr + 32u64, sysDarwinTotalMemoryBytes())
        darwinWriteU32(infoAddr + 104u64, 1u32)
        return SysResult.make(0i64)
    }
    if (nr == SYS_NR_EPOLL_CREATE1) { return sysPollCreate() }
    if (nr == SYS_NR_EPOLL_CTL) {
        return darwinEpollCtlCompat(Int32(a0), Int32(a1), Int32(a2), UInt64(a3))
    }
    if (nr == SYS_NR_EPOLL_PWAIT) {
        return darwinEpollPwaitCompat(Int32(a0), UInt64(a1), Int32(a2), Int32(a3))
    }
    if (nr == SYS_NR_PRCTL) {
        // PR_SET_VMA / debug naming is a safe no-op on Darwin (VM tags are set at mmap time).
        return SysResult.make(0i64)
    }
    if (nr == SYS_NR_READ) {
        return sysRead(Int32(a0), darwinBytePtr(UInt64(a1)), UInt64(a2))
    }
    if (nr == SYS_NR_WRITE) {
        return sysWrite(Int32(a0), darwinBytePtr(UInt64(a1)), UInt64(a2))
    }
    if (nr == SYS_NR_CLOSE) {
        return sysClose(Int32(a0))
    }
    return SysResult.make(-Int64(SYS_ENOSYS))
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall0(nr: Int64): SysResult {
    return sysSyscall6(nr, 0, 0, 0, 0, 0, 0)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall1(nr: Int64, a0: Int64): SysResult {
    return sysSyscall6(nr, a0, 0, 0, 0, 0, 0)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall2(nr: Int64, a0: Int64, a1: Int64): SysResult {
    return sysSyscall6(nr, a0, a1, 0, 0, 0, 0)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall3(nr: Int64, a0: Int64, a1: Int64, a2: Int64): SysResult {
    return sysSyscall6(nr, a0, a1, a2, 0, 0, 0)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall4(nr: Int64, a0: Int64, a1: Int64, a2: Int64, a3: Int64): SysResult {
    return sysSyscall6(nr, a0, a1, a2, a3, 0, 0)
}

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysSyscall5(nr: Int64, a0: Int64, a1: Int64, a2: Int64, a3: Int64, a4: Int64): SysResult {
    return sysSyscall6(nr, a0, a1, a2, a3, a4, 0)
}


// sysFutexWaitRelNanos enters through the raw assembly ABI, even before
// scheduler hooks exist. Return the signed result in the scalar C ABI.
@When[os == "macOS" || os == "iOS"]
@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func cjDarwinSyscall6(nr: Int64, a0: Int64, a1: Int64, a2: Int64, a3: Int64, a4: Int64, a5: Int64): Int64 {
    return sysSyscall6(nr, a0, a1, a2, a3, a4, a5).raw
}
