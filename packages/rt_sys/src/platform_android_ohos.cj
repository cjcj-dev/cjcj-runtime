// Layer 0b (`rt_sys`) — Android Bionic (`aarch64-linux-android23+`) & OpenHarmony musl
// (`aarch64-linux-ohos`, `x86_64-linux-ohos`) Platform Abstraction Layer Deltas.
//
// Both Android and OpenHarmony share the Linux kernel syscall ABI (`syscall_linux.cj`,
// `vmem.cj`, `futex.cj`, `clock_tls.cj`, `poller.cj`) because `cjc` sets `os == "Linux"`
// alongside `env == "android"` / `env == "ohos"`.
//
// This module captures the verified Bionic / OHOS-musl runtime deltas audited against
// `runtime/src/Base/{SysCall.*,MemUtils.cpp}`, `runtime/src/Loader/ElfUnloadQuiescence.cpp`,
// `runtime/src/Signal/SignalStack.cpp`, and `runtime/src/Common/ArkTSInterop.cpp`:
//   1. Android API 23..28 seccomp-BPF safety (`SYS_memfd_create` blocked pre-API 29,
//      `MAP_FIXED_NOREPLACE` fallback on Linux < 4.17 kernels).
//   2. Kernel VMA anonymous naming (`prctl(PR_SET_VMA, PR_SET_VMA_ANON_NAME, ...)`)
//      supported on Android & OHOS kernels (`Base/SysCall.h:35-43`).
//   3. Pointer-authentication VA strip masks (`39-bit` Android vs `48-bit` OHOS,
//      `Base/MemUtils.cpp:57-61`).
//   4. Bionic / OHOS-musl dynamic loader inspection (`dl_iterate_phdr`, `libc.so` vs glibc
//      `libc.so.6`, no `dlmopen`/`dladdr1`).
//   5. OpenHarmony ArkTS interop hook surface (`RegisterArkTSInteropCallbacks`,
//      `CJ_MRT_ARKTS_CreateEngine`, `Common/ArkTSInterop.cpp:15-86`).

package rt_sys

// =============================================================================
// 1. Mobile Target Identification & Kernel/PAC Constants
// =============================================================================

@When[env == "android"]
public const PLATFORM_IS_ANDROID: Bool = true
@When[env == "android"]
public const PLATFORM_IS_OHOS: Bool = false
// Android API 23..28 seccomp policy blocks SYS_memfd_create (SIGSYS/ENOSYS); use anon mmap fallback.
@When[env == "android"]
public const PLATFORM_SECCOMP_ALLOWS_MEMFD: Bool = false
// Android app seccomp-BPF blocks SYS_io_uring_setup (425) with SIGSYS; stay on epoll.
@When[env == "android"]
public const PLATFORM_SECCOMP_ALLOWS_IO_URING: Bool = false
// Base/MemUtils.cpp:60: Android ARM64 VA width for PAC strip = 39 bits.
@When[env == "android"]
public const PLATFORM_PAC_VA_MASK: UInt64 = (1u64 << 39u64) - 1u64

@When[env == "ohos"]
public const PLATFORM_IS_ANDROID: Bool = false
@When[env == "ohos"]
public const PLATFORM_IS_OHOS: Bool = true
@When[env == "ohos"]
public const PLATFORM_SECCOMP_ALLOWS_MEMFD: Bool = true
// OHOS appspawn seccomp policy restricts SYS_io_uring_setup; stay on epoll.
@When[env == "ohos"]
public const PLATFORM_SECCOMP_ALLOWS_IO_URING: Bool = false
// Base/MemUtils.cpp:58: OHOS ARM64 VA width for PAC strip = 48 bits.
@When[env == "ohos"]
public const PLATFORM_PAC_VA_MASK: UInt64 = (1u64 << 48u64) - 1u64

// Android & OHOS kernel VMA tagging (`Base/SysCall.h:35-43`)
@When[env == "android" || env == "ohos"]
public const MOBILE_PR_SET_VMA: Int32 = 0x53564D41i32
@When[env == "android" || env == "ohos"]
public const MOBILE_PR_SET_VMA_ANON_NAME: UInt64 = 0u64

// Dynamic loader dlopen flags on Android Bionic / OHOS musl (`<dlfcn.h>`)
@When[env == "android" || env == "ohos"]
public const MOBILE_RTLD_NOW: Int32 = 0x0002i32
@When[env == "android" || env == "ohos"]
public const MOBILE_RTLD_GLOBAL: Int32 = 0x0100i32

// =============================================================================
// 2. Android / OHOS Seccomp-Safe Memory, VMA Naming & Dynamic Loader Helpers
// =============================================================================

// Tags an anonymous VMA region for Android/OHOS smaps/hprof diagnostics (`MRT_PRCTL`).
@When[env == "android" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMobileSetVmaAnonName(addr: UInt64, length: UInt64, nameCStr: CPointer<UInt8>): SysResult {
    return sysPrctl(
        MOBILE_PR_SET_VMA,
        MOBILE_PR_SET_VMA_ANON_NAME,
        addr,
        length,
        UInt64(nameCStr.toUIntNative())
    )
}

// Android API 23+ seccomp-safe `memfd_create`: avoids triggering SIGSYS on Android
// seccomp-BPF profiles that disallow SYS_memfd_create, returning `-ENOSYS` cleanly so
// ZGC physical backing falls back to anonymous shared/private mmap.
@When[env == "android" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMobileSafeMemfdCreate(nameCStr: CPointer<UInt8>, flags: UInt32): SysResult {
    if (!PLATFORM_SECCOMP_ALLOWS_MEMFD) {
        return SysResult.make(-Int64(SYS_ENOSYS))
    }
    return sysMemfdCreate(nameCStr, flags)
}

// Android API 23+ & OHOS virtual reservation with fallback for Linux < 4.17 kernels
// that do not recognize `MAP_FIXED_NOREPLACE` (returns `EINVAL` or ignores hint).
@When[env == "android" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func vmemReserveMobileSafe(addrHint: UInt64, sizeBytes: UInt64): UInt64 {
    let baseFlags = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE
    if (addrHint != 0u64) {
        let fixedRes = sysMmap(
            addrHint,
            sizeBytes,
            VMEM_PROT_NONE,
            baseFlags | VMEM_MAP_FIXED_NOREPLACE,
            -1i32,
            0u64
        )
        if (fixedRes.isOk()) {
            let got = fixedRes.valU64()
            if (got != addrHint) {
                let _ = sysMunmap(got, sizeBytes)
                return 0u64
            }
            return got
        }
        // Fallback to advisory hint without MAP_FIXED_NOREPLACE; accept only exact placement.
        let hintRes = sysMmap(addrHint, sizeBytes, VMEM_PROT_NONE, baseFlags, -1i32, 0u64)
        if (hintRes.isErr()) {
            return 0u64
        }
        let got = hintRes.valU64()
        if (got != addrHint) {
            let _ = sysMunmap(got, sizeBytes)
            return 0u64
        }
        return got
    }
    let res = sysMmap(0u64, sizeBytes, VMEM_PROT_NONE, baseFlags, -1i32, 0u64)
    if (res.isErr()) {
        return 0u64
    }
    return res.valU64()
}

// Strips ARM64 pointer authentication bits using the target OS VA width (39b Android / 48b OHOS).
@When[env == "android" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
public func sysMobileStripPac(ptr: UInt64): UInt64 {
    return ptr & PLATFORM_PAC_VA_MASK
}

// Bionic (API >= 21) and OHOS musl both provide `dl_iterate_phdr` for ELF image enumeration
// (`Loader/ElfUnloadQuiescence.cpp:287, 418`).
@When[env == "android" || env == "ohos"]
foreign {
    func dl_iterate_phdr(
        callback: CFunc<(CPointer<Unit>, UIntNative, CPointer<Unit>) -> Int32>,
        data: CPointer<Unit>
    ): Int32
}

@When[env == "android" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func sysMobileDlIteratePhdr(
    callback: CFunc<(CPointer<Unit>, UIntNative, CPointer<Unit>) -> Int32>,
    data: CPointer<Unit>
): Int32 {
    return unsafe { dl_iterate_phdr(callback, data) }
}

// =============================================================================
// 3. OpenHarmony ArkTS Interop Runtime Hook Surface (`Common/ArkTSInterop.cpp`)
// =============================================================================

@When[env == "ohos"]
@C
public struct ArkTSInteropCallbacks {
    public var createEngine: CFunc<() -> CPointer<Unit>> = CFunc<() -> CPointer<Unit>>(CPointer<Unit>())
    public var updateStackInfo: CFunc<(UInt64, CPointer<Unit>, UInt32) -> Unit> =
        CFunc<(UInt64, CPointer<Unit>, UInt32) -> Unit>(CPointer<Unit>())
    public var getContext: CFunc<(CPointer<Unit>) -> UInt64> = CFunc<(CPointer<Unit>) -> UInt64>(CPointer<Unit>())
}

@When[env == "ohos"]
foreign {
    @FastNative
    func cj_atomic_cas_u32(ptr: CPointer<UInt32>, expected: UInt32, desired: UInt32): UInt32
    @FastNative
    func cj_atomic_store_u32(ptr: CPointer<UInt32>, val: UInt32, order: Int32): Unit
}

@When[env == "ohos"]
var g_arktsLock: UInt32 = 0u32
@When[env == "ohos"]
var g_arktsReady: UInt8 = 0u8
@When[env == "ohos"]
var g_arktsCallbacks: ArkTSInteropCallbacks = ArkTSInteropCallbacks()
@When[env == "ohos"]
var g_arktsVmRegistered: UInt64 = 0u64

@When[env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func arktsSpinLock(): Unit {
    while (unsafe { cj_atomic_cas_u32(inout g_arktsLock, 0u32, 1u32) } != 0u32) {}
}

@When[env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func arktsSpinUnlock(): Unit {
    unsafe { cj_atomic_store_u32(inout g_arktsLock, 0u32, 3i32) }
}

// Registers OHOS ArkTS interop callbacks (`Common/ArkTSInterop.cpp:54-64`).
@When[env == "ohos"]
@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func RegisterArkTSInteropCallbacks(callbacks: CPointer<ArkTSInteropCallbacks>): Unit {
    if (callbacks.isNull()) { return }
    let cb = unsafe { callbacks.read(0) }
    if (CPointer<Unit>(cb.createEngine).isNull() ||
        CPointer<Unit>(cb.updateStackInfo).isNull() ||
        CPointer<Unit>(cb.getContext).isNull()) {
        return
    }
    arktsSpinLock()
    g_arktsCallbacks = cb
    g_arktsReady = 1u8
    arktsSpinUnlock()
}

// Resolves `libark_interop.z.so` lazily outside `arktsSpinLock()` so `dlopen`/`dlsym`
// cannot deadlock with dynamic linker locks or recursive registration callbacks.
@When[env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func resolveArkTSCallbacks(outCb: CPointer<ArkTSInteropCallbacks>): Bool {
    arktsSpinLock()
    if (g_arktsReady != 0u8) {
        unsafe { outCb.write(g_arktsCallbacks) }
        arktsSpinUnlock()
        return true
    }
    arktsSpinUnlock()

    // "libark_interop.z.so\0" (20 bytes)
    var libName: VArray<UInt8, $24> = [
        108u8, 105u8, 98u8, 97u8, 114u8, 107u8, 95u8, 105u8,
        110u8, 116u8, 101u8, 114u8, 111u8, 112u8, 46u8, 122u8,
        46u8, 115u8, 111u8, 0u8, 0u8, 0u8, 0u8, 0u8
    ]
    let handle = unsafe { dlopen(inout libName, MOBILE_RTLD_NOW | MOBILE_RTLD_GLOBAL) }
    if (handle == 0u64) { return false }

    // "ARKTS_CreateEngine\0" (19 bytes)
    var sCreate: VArray<UInt8, $24> = [
        65u8, 82u8, 75u8, 84u8, 83u8, 95u8, 67u8, 114u8,
        101u8, 97u8, 116u8, 101u8, 69u8, 110u8, 103u8, 105u8,
        110u8, 101u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8
    ]
    // "ARKTS_UpdateStackInfo\0" (22 bytes)
    var sUpdate: VArray<UInt8, $24> = [
        65u8, 82u8, 75u8, 84u8, 83u8, 95u8, 85u8, 112u8,
        100u8, 97u8, 116u8, 101u8, 83u8, 116u8, 97u8, 99u8,
        107u8, 73u8, 110u8, 102u8, 111u8, 0u8, 0u8, 0u8
    ]
    // "ARKTS_GetContext\0" (17 bytes)
    var sGetCtx: VArray<UInt8, $24> = [
        65u8, 82u8, 75u8, 84u8, 83u8, 95u8, 71u8, 101u8,
        116u8, 67u8, 111u8, 110u8, 116u8, 101u8, 120u8, 116u8,
        0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8, 0u8
    ]

    let pCreate = unsafe { dlsym(handle, inout sCreate) }
    let pUpdate = unsafe { dlsym(handle, inout sUpdate) }
    let pGetCtx = unsafe { dlsym(handle, inout sGetCtx) }
    if (pCreate == 0u64 || pUpdate == 0u64 || pGetCtx == 0u64) {
        unsafe { let _ = dlclose(handle) }
        return false
    }
    var cb = ArkTSInteropCallbacks()
    cb.createEngine = CFunc<() -> CPointer<Unit>>(unsafe { CPointer<Unit>(CPointer<UInt8>() + Int64(pCreate)) })
    cb.updateStackInfo = CFunc<(UInt64, CPointer<Unit>, UInt32) -> Unit>(unsafe { CPointer<Unit>(CPointer<UInt8>() + Int64(pUpdate)) })
    cb.getContext = CFunc<(CPointer<Unit>) -> UInt64>(unsafe { CPointer<Unit>(CPointer<UInt8>() + Int64(pGetCtx)) })

    arktsSpinLock()
    var lostRace = false
    if (g_arktsReady == 0u8) {
        g_arktsCallbacks = cb
        g_arktsReady = 1u8
        unsafe { outCb.write(cb) }
    } else {
        unsafe { outCb.write(g_arktsCallbacks) }
        lostRace = true
    }
    arktsSpinUnlock()
    if (lostRace) {
        unsafe { let _ = dlclose(handle) }
    }
    return true
}

// OHOS ArkTS runtime engine creation entry point (`Common/ArkTSInterop.cpp:66-85`).
@When[env == "ohos"]
@C
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func CJ_MRT_ARKTS_CreateEngine(): CPointer<Unit> {
    var cb = ArkTSInteropCallbacks()
    let ok = resolveArkTSCallbacks(unsafe { CPointer<ArkTSInteropCallbacks>(inout cb) })
    if (!ok) {
        return CPointer<Unit>()
    }
    let res = unsafe { cb.createEngine() }
    if (res.isNull()) {
        return res
    }
    let arkVm = unsafe { cb.getContext(res) }
    if (arkVm != 0u64) {
        g_arktsVmRegistered = arkVm
    }
    return res
}
