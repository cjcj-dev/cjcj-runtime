// Layer 0b (`rt_sys`) — Android Bionic (`aarch64-linux-android23+`) & OpenHarmony musl
// (`aarch64-linux-ohos`, `x86_64-linux-ohos`) Platform Abstraction Layer Deltas.
//
// Both Android and OpenHarmony share the Linux kernel syscall ABI (`syscall_linux.cj`,
// `vmem.cj`, `futex.cj`, `clock_tls.cj`, `poller.cj`) because `cjc` sets `os == "Linux"`
// alongside `env == "android"` / `env == "ohos"`.
//
// This file adds their `dlopen` flags and the OpenHarmony ArkTS interop hooks
// (`RegisterArkTSInteropCallbacks`, `CJ_MRT_ARKTS_CreateEngine`).

package rt_sys

// Dynamic loader dlopen flags on Android Bionic / OHOS musl (`<dlfcn.h>`)
@When[env == "android" || env == "ohos"]
public const MOBILE_RTLD_NOW: Int32 = 0x0002i32
@When[env == "android" || env == "ohos"]
public const MOBILE_RTLD_GLOBAL: Int32 = 0x0100i32

// =============================================================================
// OpenHarmony ArkTS Interop Runtime Hook Surface (`Common/ArkTSInterop.cpp`)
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
