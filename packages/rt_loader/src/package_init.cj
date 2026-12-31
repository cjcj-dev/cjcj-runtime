// Layer 1c (`rt_loader`) — Pure-Cangjie Package Initialization State Machine & Pre-Init.
//
// Byte-exact pure-Cangjie replacement for:
//   - `Loader/PackageInit.h` / `Loader/PackageInit.cpp`
//     (`CJ_MCC_PackageInitBegin`, `CJ_MCC_PackageInitComplete`, `CJ_MCC_PackageInitFail`,
//      `CJ_MCC_PackageInitAbort`, `PackageInitTable::OwnerExit`)
//   - `CangjieRuntime.cpp:56-60` / `LoaderManager.cpp:564` / `CjFileLoader.cpp:1175-1200`
//     (`CJ_MRT_PreInitializePackage`)
//
// Concurrency contract (matching HotSpot `instanceKlass.cpp:1441-1498, 1653`):
//   - Keyed by logical CJThread identity (`LOADER_HOOK_CURRENT_THREAD`, fallback `sysGetTid()`).
//   - Waiter graph detects cycles (`PKG_INIT_CYCLE`) before parking on per-unit futex word.
//   - Reentrant entry by the active owner returns `PKG_INIT_REENTRANT` (distinct from `Ready`).
//   - Monotonic opaque owner tokens never alias after image reload.
//   - `Complete` / `Fail` release-store terminal status before waking every waiter.
//   - Zero managed heap allocation, zero libc, zero `CJ_MCC_C2NStub`.

package rt_loader

import rt_asm.cjTrap
import rt_sys.{
    sysGetTid,
    sysMunmap,
    sysWrite,
    osAddrWait32,
    osAddrWakeAll32
}
@When[os == "Linux" || env == "ohos"]
import rt_sys.{sysSyscall1}
import rt_mem.{
    FutexMutex,
    futexMutexInit,
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicFetchAddU32,
    atomicLoadAcquireU64,
    atomicCasValU64,
    rawReadU32,
    rawReadU64,
    rawWriteU32,
    rawWriteU64,
    rawMemZero
}

@When[(os == "Linux" || env == "ohos") && arch == "x86_64"]
const PI_SYS_EXIT_GROUP: Int64 = 231
@When[(os == "Linux" || env == "ohos") && arch == "aarch64"]
const PI_SYS_EXIT_GROUP: Int64 = 94

// `PackageInitResult` (`Loader/PackageInit.h:15-17`)
public const PKG_INIT_EXECUTE: UInt32 = 0u32
public const PKG_INIT_READY: UInt32 = 1u32
public const PKG_INIT_FAILED: UInt32 = 2u32
public const PKG_INIT_REENTRANT: UInt32 = 3u32
public const PKG_INIT_CYCLE: UInt32 = 4u32
public const PKG_INIT_UNAVAILABLE: UInt32 = 5u32

// `PackageInitFailure` (`Loader/PackageInit.h:18`)
public const PKG_FAIL_BODY_EXCEPTION: UInt32 = 1u32
public const PKG_FAIL_OWNER_EXIT: UInt32 = 2u32
public const PKG_FAIL_RUNTIME_FAILURE: UInt32 = 3u32

// Internal `InitStatus` (`Loader/PackageInit.cpp:24`)
const PI_STATUS_UNINITIALIZED: UInt32 = 0u32
const PI_STATUS_INITIALIZING: UInt32 = 1u32
const PI_STATUS_INITIALIZED: UInt32 = 2u32
const PI_STATUS_FAILED: UInt32 = 3u32

// Off-heap coordinator slab layout (power-of-two table capacities).
const PI_MAX_UNITS: UInt64 = 16384u64
const PI_UNIT_BYTES: UInt64 = 64u64
const PI_MAX_WAITERS: UInt64 = 4096u64
const PI_WAITER_BYTES: UInt64 = 16u64
const PI_MAX_TOKENS: UInt64 = 4096u64
const PI_TOKEN_BYTES: UInt64 = 16u64

// Coordinator header offsets (size = 64B).
const PI_HDR_LOCK: UInt64 = 0u64
const PI_HDR_UNIT_COUNT: UInt64 = 8u64
const PI_HDR_NEXT_TOKEN: UInt64 = 16u64
const PI_HDR_ACTIVE_TOKENS: UInt64 = 24u64
const PI_HDR_UNITS_ADDR: UInt64 = 32u64
const PI_HDR_WAITERS_ADDR: UInt64 = 40u64
const PI_HDR_TOKENS_ADDR: UInt64 = 48u64
const PI_HDR_BYTES: UInt64 = 64u64
const PI_COORD_BYTES: UInt64 = PI_HDR_BYTES + PI_MAX_UNITS * PI_UNIT_BYTES +
    PI_MAX_WAITERS * PI_WAITER_BYTES + PI_MAX_TOKENS * PI_TOKEN_BYTES

// Per-unit `PackageInitState` offsets (64B).
const PI_U_PACKAGE: UInt64 = 0u64
const PI_U_UNIT: UInt64 = 8u64
const PI_U_OWNER: UInt64 = 16u64
const PI_U_PHASE: UInt64 = 24u64
const PI_U_STATUS: UInt64 = 28u64
const PI_U_FAILURE: UInt64 = 32u64
const PI_U_FUTEX: UInt64 = 36u64
const PI_U_IMAGE_HDR: UInt64 = 40u64

// Per-waiter edge `{ caller: UInt64, stateAddr: UInt64 }` (16B).
const PI_W_CALLER: UInt64 = 0u64
const PI_W_STATE: UInt64 = 8u64

// Per-active-token `{ token: UInt64, stateAddr: UInt64 }` (16B).
const PI_T_TOKEN: UInt64 = 0u64
const PI_T_STATE: UInt64 = 8u64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func piU32Ptr(addr: UInt64): CPointer<UInt32> {
    return unsafe { CPointer<UInt32>(CPointer<UInt8>() + Int64(addr)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func piLockPtr(coord: UInt64): CPointer<FutexMutex> {
    return unsafe { CPointer<FutexMutex>(CPointer<UInt8>() + Int64(coord + PI_HDR_LOCK)) }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piCurrentThreadId(): UInt64 {
    let hook = loaderGetRuntimeHook(LOADER_HOOK_CURRENT_THREAD)
    if (hook != 0u64) {
        let tid = loaderCallHook3(LOADER_HOOK_CURRENT_THREAD, 0u64, 0u64, 0u64)
        if (tid != 0u64) {
            return tid
        }
    }
    // Do not inspect the managed-TLS register here when running on the host
    // carrier before a CJThread has been installed.  On x86_64 that register
    // is callee-saved and may contain an unrelated host value; treating it as
    // a ThreadLocalData pointer can fault during compiler startup.  The hook
    // above covers managed threads, while the OS tid is the correct fallback
    // for the bootstrap carrier.
    let tid = sysGetTid()
    if (tid > 0i32) {
        return UInt64(tid)
    }
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piCoordinatorPeek(): UInt64 {
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    let slotPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(reg + REG_OFF_PKG_INIT)) }
    return atomicLoadAcquireU64(slotPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piCoordinator(): UInt64 {
    let reg = loaderRegistry()
    if (reg == 0u64) {
        return 0u64
    }
    let slotPtr = unsafe { CPointer<UInt64>(CPointer<UInt8>() + Int64(reg + REG_OFF_PKG_INIT)) }
    let cur = atomicLoadAcquireU64(slotPtr)
    if (cur != 0u64) {
        return cur
    }
    let mem = anonMap(PI_COORD_BYTES)
    if (mem == 0u64) {
        return 0u64
    }
    return piInitAndPublishCoordinator(slotPtr, mem)
}

// The caller owns the new mapping until the CAS transfers it to the registry.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func piInitAndPublishCoordinator(slotPtr: CPointer<UInt64>, mem: UInt64): UInt64 {
    futexMutexInit(piLockPtr(mem))
    rawWriteU64(mem + PI_HDR_NEXT_TOKEN, 1u64)
    let unitsAddr = mem + PI_HDR_BYTES
    let waitersAddr = unitsAddr + PI_MAX_UNITS * PI_UNIT_BYTES
    let tokensAddr = waitersAddr + PI_MAX_WAITERS * PI_WAITER_BYTES
    rawWriteU64(mem + PI_HDR_UNITS_ADDR, unitsAddr)
    rawWriteU64(mem + PI_HDR_WAITERS_ADDR, waitersAddr)
    rawWriteU64(mem + PI_HDR_TOKENS_ADDR, tokensAddr)
    let prev = atomicCasValU64(slotPtr, 0u64, mem)
    if (prev == 0u64) {
        return mem
    }
    let _ = sysMunmap(mem, pageRound(PI_COORD_BYTES))
    return prev
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piFindWaiterEdge(coord: UInt64, caller: UInt64): UInt64 {
    let waiters = rawReadU64(coord + PI_HDR_WAITERS_ADDR)
    var i = 0u64
    while (i < PI_MAX_WAITERS) {
        let e = waiters + i * PI_WAITER_BYTES
        if (rawReadU64(e + PI_W_CALLER) == caller) {
            return rawReadU64(e + PI_W_STATE)
        }
        i = i + 1u64
    }
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piSetWaiterEdge(coord: UInt64, caller: UInt64, stateAddr: UInt64): Bool {
    let waiters = rawReadU64(coord + PI_HDR_WAITERS_ADDR)
    var freeSlot = 0u64
    var i = 0u64
    while (i < PI_MAX_WAITERS) {
        let e = waiters + i * PI_WAITER_BYTES
        let c = rawReadU64(e + PI_W_CALLER)
        if (c == caller) {
            rawWriteU64(e + PI_W_STATE, stateAddr)
            return true
        }
        if (c == 0u64 && freeSlot == 0u64) {
            freeSlot = e
        }
        i = i + 1u64
    }
    if (freeSlot != 0u64) {
        rawWriteU64(freeSlot + PI_W_CALLER, caller)
        rawWriteU64(freeSlot + PI_W_STATE, stateAddr)
        return true
    }
    return false
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piClearWaiterEdge(coord: UInt64, caller: UInt64): Unit {
    let waiters = rawReadU64(coord + PI_HDR_WAITERS_ADDR)
    var i = 0u64
    while (i < PI_MAX_WAITERS) {
        let e = waiters + i * PI_WAITER_BYTES
        if (rawReadU64(e + PI_W_CALLER) == caller) {
            rawWriteU64(e + PI_W_CALLER, 0u64)
            rawWriteU64(e + PI_W_STATE, 0u64)
            return
        }
        i = i + 1u64
    }
}

// `PackageInit.cpp:102-117` (`HasCycle`): walks `owner -> waitingOn[owner] -> owner`.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piHasCycle(coord: UInt64, caller: UInt64, targetState: UInt64): Bool {
    var owner = rawReadU64(targetState + PI_U_OWNER)
    var hops = 0u64
    while (owner != 0u64 && hops < PI_MAX_WAITERS) {
        if (owner == caller) {
            return true
        }
        let nextState = piFindWaiterEdge(coord, owner)
        if (nextState == 0u64 ||
            atomicLoadAcquireU32(piU32Ptr(nextState + PI_U_STATUS)) != PI_STATUS_INITIALIZING) {
            return false
        }
        owner = rawReadU64(nextState + PI_U_OWNER)
        hops = hops + 1u64
    }
    return false
}

// `PackageInit.cpp:122-131` (`Publish`): release-store terminal state before waking waiters.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piPublish(stateAddr: UInt64, status: UInt32, failure: UInt32): Unit {
    rawWriteU32(stateAddr + PI_U_FAILURE, failure)
    rawWriteU64(stateAddr + PI_U_OWNER, 0u64)
    atomicStoreReleaseU32(piU32Ptr(stateAddr + PI_U_STATUS), status)
    let futexPtr = piU32Ptr(stateAddr + PI_U_FUTEX)
    let _ = atomicFetchAddU32(futexPtr, 1u32)
    let _ = osAddrWakeAll32(futexPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piBindToken(coord: UInt64, token: UInt64, stateAddr: UInt64): Bool {
    let tokens = rawReadU64(coord + PI_HDR_TOKENS_ADDR)
    var i = 0u64
    while (i < PI_MAX_TOKENS) {
        let e = tokens + i * PI_TOKEN_BYTES
        if (rawReadU64(e + PI_T_TOKEN) == 0u64) {
            rawWriteU64(e + PI_T_TOKEN, token)
            rawWriteU64(e + PI_T_STATE, stateAddr)
            rawWriteU64(coord + PI_HDR_ACTIVE_TOKENS, rawReadU64(coord + PI_HDR_ACTIVE_TOKENS) + 1u64)
            return true
        }
        i = i + 1u64
    }
    return false
}

// Resets a unit slot's fields while keeping PI_U_FUTEX monotonically increasing
// so a waiter racing with purge/reuse never observes a recycled futex sequence
// and sleeps indefinitely in osAddrWait32.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piResetUnitPreserveFutex(u: UInt64): Unit {
    rawMemZero(u, PI_U_FUTEX)
    rawMemZero(u + PI_U_IMAGE_HDR, PI_UNIT_BYTES - PI_U_IMAGE_HDR)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piFindOrCreateUnit(coord: UInt64, packageEntry: UInt64, unitEntry: UInt64, phase: UInt32): UInt64 {
    let units = rawReadU64(coord + PI_HDR_UNITS_ADDR)
    let count = rawReadU64(coord + PI_HDR_UNIT_COUNT)
    var freeSlot = 0u64
    var i = 0u64
    while (i < count) {
        let u = units + i * PI_UNIT_BYTES
        let pkg = rawReadU64(u + PI_U_PACKAGE)
        if (pkg == 0u64) {
            if (freeSlot == 0u64) {
                freeSlot = u
            }
        } else if (pkg == packageEntry &&
            rawReadU64(u + PI_U_UNIT) == unitEntry &&
            rawReadU32(u + PI_U_PHASE) == phase) {
            return u
        }
        i = i + 1u64
    }
    var dst = freeSlot
    if (dst == 0u64) {
        if (count >= PI_MAX_UNITS) { // BOUNDED_CACHE_OK: fail-closed; loaderPackageInitBegin maps 0u64 to PKG_INIT_UNAVAILABLE
            return 0u64
        }
        dst = units + count * PI_UNIT_BYTES
        rawWriteU64(coord + PI_HDR_UNIT_COUNT, count + 1u64)
    }
    piResetUnitPreserveFutex(dst)
    rawWriteU64(dst + PI_U_PACKAGE, packageEntry)
    rawWriteU64(dst + PI_U_UNIT, unitEntry)
    rawWriteU32(dst + PI_U_PHASE, phase)
    rawWriteU64(dst + PI_U_IMAGE_HDR, loaderImageForPC(packageEntry))
    return dst
}

// `CJ_MCC_PackageInitBegin(packageEntry, unitEntry, phase, ownerToken*) -> PackageInitResult`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPackageInitBegin(
    packageEntry: UInt64,
    unitEntry: UInt64,
    phase: UInt32,
    ownerTokenPtr: UInt64
): UInt32 {
    if (ownerTokenPtr == 0u64) {
        return PKG_INIT_UNAVAILABLE
    }
    rawWriteU64(ownerTokenPtr, 0u64)
    if (packageEntry == 0u64 || unitEntry == 0u64 || phase > 1u32) {
        return PKG_INIT_UNAVAILABLE
    }
    let coord = piCoordinator()
    if (coord == 0u64) {
        return PKG_INIT_UNAVAILABLE
    }
    let caller = piCurrentThreadId()
    let lock = piLockPtr(coord)
    futexMutexLock(lock)
    let stateAddr = piFindOrCreateUnit(coord, packageEntry, unitEntry, phase)
    if (stateAddr == 0u64) {
        futexMutexUnlock(lock)
        return PKG_INIT_UNAVAILABLE
    }
    while (atomicLoadAcquireU32(piU32Ptr(stateAddr + PI_U_STATUS)) == PI_STATUS_INITIALIZING &&
        rawReadU64(stateAddr + PI_U_OWNER) != caller) {
        if (piHasCycle(coord, caller, stateAddr)) {
            futexMutexUnlock(lock)
            return PKG_INIT_CYCLE
        }
        let futexPtr = piU32Ptr(stateAddr + PI_U_FUTEX)
        let seq = atomicLoadAcquireU32(futexPtr)
        if (!piSetWaiterEdge(coord, caller, stateAddr)) {
            futexMutexUnlock(lock)
            return PKG_INIT_UNAVAILABLE
        }
        futexMutexUnlock(lock)
        if (atomicLoadAcquireU32(piU32Ptr(stateAddr + PI_U_STATUS)) == PI_STATUS_INITIALIZING) {
            let (safeIn, safeTok) = loaderEnterSafe()
            let _ = osAddrWait32(futexPtr, seq, 0u64)
            loaderLeaveSafe(safeIn, safeTok)
        }
        futexMutexLock(lock)
        piClearWaiterEdge(coord, caller)
        if (rawReadU64(stateAddr + PI_U_PACKAGE) != packageEntry ||
            rawReadU64(stateAddr + PI_U_UNIT) != unitEntry ||
            rawReadU32(stateAddr + PI_U_PHASE) != phase) {
            futexMutexUnlock(lock)
            return PKG_INIT_UNAVAILABLE
        }
    }
    let st = atomicLoadAcquireU32(piU32Ptr(stateAddr + PI_U_STATUS))
    if (st == PI_STATUS_INITIALIZING) {
        futexMutexUnlock(lock)
        return PKG_INIT_REENTRANT
    }
    if (st == PI_STATUS_INITIALIZED) {
        futexMutexUnlock(lock)
        return PKG_INIT_READY
    }
    if (st == PI_STATUS_FAILED) {
        futexMutexUnlock(lock)
        return PKG_INIT_FAILED
    }
    let token = rawReadU64(coord + PI_HDR_NEXT_TOKEN)
    if (token == 0xFFFF_FFFF_FFFF_FFFFu64) {
        futexMutexUnlock(lock)
        return PKG_INIT_UNAVAILABLE
    }
    if (!piBindToken(coord, token, stateAddr)) {
        futexMutexUnlock(lock)
        return PKG_INIT_UNAVAILABLE
    }
    rawWriteU64(coord + PI_HDR_NEXT_TOKEN, token + 1u64)
    rawWriteU64(stateAddr + PI_U_OWNER, caller)
    atomicStoreReleaseU32(piU32Ptr(stateAddr + PI_U_STATUS), PI_STATUS_INITIALIZING)
    rawWriteU64(ownerTokenPtr, token)
    futexMutexUnlock(lock)
    return PKG_INIT_EXECUTE
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piFinishToken(ownerToken: UInt64, status: UInt32, failure: UInt32): UInt64 {
    if (ownerToken == 0u64) {
        return 0u64
    }
    let coord = piCoordinatorPeek()
    if (coord == 0u64) {
        return 0u64
    }
    let caller = piCurrentThreadId()
    let lock = piLockPtr(coord)
    futexMutexLock(lock)
    let tokens = rawReadU64(coord + PI_HDR_TOKENS_ADDR)
    var i = 0u64
    while (i < PI_MAX_TOKENS) {
        let e = tokens + i * PI_TOKEN_BYTES
        if (rawReadU64(e + PI_T_TOKEN) == ownerToken) {
            let stateAddr = rawReadU64(e + PI_T_STATE)
            if (stateAddr != 0u64 && rawReadU64(stateAddr + PI_U_OWNER) == caller) {
                piPublish(stateAddr, status, failure)
                rawWriteU64(e + PI_T_TOKEN, 0u64)
                rawWriteU64(e + PI_T_STATE, 0u64)
                let active = rawReadU64(coord + PI_HDR_ACTIVE_TOKENS)
                if (active > 0u64) {
                    rawWriteU64(coord + PI_HDR_ACTIVE_TOKENS, active - 1u64)
                }
                futexMutexUnlock(lock)
                return 1u64
            }
            break
        }
        i = i + 1u64
    }
    futexMutexUnlock(lock)
    return 0u64
}

// `CJ_MCC_PackageInitComplete(ownerToken)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPackageInitComplete(ownerToken: UInt64): UInt64 {
    return piFinishToken(ownerToken, PI_STATUS_INITIALIZED, 0u32)
}

// `CJ_MCC_PackageInitFail(ownerToken, failureCode)`
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPackageInitFail(ownerToken: UInt64, failureCode: UInt32): UInt64 {
    return piFinishToken(ownerToken, PI_STATUS_FAILED, failureCode)
}

// `PackageInitTable::OwnerExit()`: fails any active tokens owned by the exiting thread.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPackageInitOwnerExit(): UInt64 {
    let coord = piCoordinatorPeek()
    if (coord == 0u64) {
        return 0u64
    }
    let caller = piCurrentThreadId()
    let lock = piLockPtr(coord)
    futexMutexLock(lock)
    if (rawReadU64(coord + PI_HDR_ACTIVE_TOKENS) == 0u64) {
        futexMutexUnlock(lock)
        return 0u64
    }
    let tokens = rawReadU64(coord + PI_HDR_TOKENS_ADDR)
    var failedCount = 0u64
    var i = 0u64
    while (i < PI_MAX_TOKENS) {
        let e = tokens + i * PI_TOKEN_BYTES
        if (rawReadU64(e + PI_T_TOKEN) != 0u64) {
            let stateAddr = rawReadU64(e + PI_T_STATE)
            if (stateAddr != 0u64 && rawReadU64(stateAddr + PI_U_OWNER) == caller) {
                piPublish(stateAddr, PI_STATUS_FAILED, PKG_FAIL_OWNER_EXIT)
                rawWriteU64(e + PI_T_TOKEN, 0u64)
                rawWriteU64(e + PI_T_STATE, 0u64)
                let active = rawReadU64(coord + PI_HDR_ACTIVE_TOKENS)
                if (active > 0u64) {
                    rawWriteU64(coord + PI_HDR_ACTIVE_TOKENS, active - 1u64)
                }
                failedCount = failedCount + 1u64
            }
        }
        i = i + 1u64
    }
    piClearWaiterEdge(coord, caller)
    futexMutexUnlock(lock)
    return failedCount
}

// Purges completed/failed package-init entries belonging to an unloaded image.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPackageInitPurgeImage(hdr: UInt64): UInt64 {
    let coord = piCoordinatorPeek()
    if (coord == 0u64 || hdr == 0u64) {
        return 0u64
    }
    let lock = piLockPtr(coord)
    futexMutexLock(lock)
    let units = rawReadU64(coord + PI_HDR_UNITS_ADDR)
    let count = rawReadU64(coord + PI_HDR_UNIT_COUNT)
    var purged = 0u64
    var i = 0u64
    while (i < count) {
        let u = units + i * PI_UNIT_BYTES
        if (rawReadU64(u + PI_U_PACKAGE) != 0u64 &&
            rawReadU64(u + PI_U_IMAGE_HDR) == hdr &&
            atomicLoadAcquireU32(piU32Ptr(u + PI_U_STATUS)) != PI_STATUS_INITIALIZING) {
            piResetUnitPreserveFutex(u)
            let futexPtr = piU32Ptr(u + PI_U_FUTEX)
            let _ = atomicFetchAddU32(futexPtr, 1u32)
            let _ = osAddrWakeAll32(futexPtr)
            purged = purged + 1u64
        }
        i = i + 1u64
    }
    futexMutexUnlock(lock)
    return purged
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piExitProcess(code: Int64): Unit {
    let _ = sysSyscall1(PI_SYS_EXIT_GROUP, code)
    cjTrap()
}

@When[os == "macOS" || os == "iOS"]
@FastNative
foreign func _exit(status: Int32): Unit

@When[os == "macOS" || os == "iOS"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piExitProcess(code: Int64): Unit {
    unsafe { _exit(Int32(code)) }
    cjTrap()
}

@When[os == "Windows"]
@FastNative
foreign func ExitProcess(uExitCode: UInt32): Unit

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piExitProcess(code: Int64): Unit {
    unsafe { ExitProcess(UInt32(code)) }
    cjTrap()
}

@When[os != "Linux" && env != "ohos" && os != "macOS" && os != "iOS" && os != "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func piExitProcess(_: Int64): Unit {
    cjTrap()
}

// `CJ_MCC_PackageInitAbort(packageEntry, unitEntry, phase, beginResult)`
// Writes a concise native message to stderr and terminates with exit code 70
// (or invokes `LOADER_HOOK_ABORT` when installed for test/host interception).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPackageInitAbort(
    packageEntry: UInt64,
    unitEntry: UInt64,
    phase: UInt32,
    beginResult: UInt32
): UInt64 {
    let abortHook = loaderGetRuntimeHook(LOADER_HOOK_ABORT)
    if (abortHook != 0u64) {
        let packed = (UInt64(phase) << 32u64) | UInt64(beginResult)
        return loaderCallHook3(LOADER_HOOK_ABORT, packageEntry, unitEntry, packed)
    }
    loaderReportInitFailure()
    piExitProcess(70)
    return 70u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func loaderReportInitFailure(): Unit {
    // Emit "package init failed\n" directly to stderr (fd=2) without libc or heap.
    let buf = loaderArenaAlloc(32u64)
    if (buf != 0u64) {
        // Exact 20-byte ASCII: "package init failed\n"
        rawWriteU64(buf, 0x206567616B636170u64)         // "package "
        rawWriteU64(buf + 8u64, 0x6961662074696E69u64)  // "init fai"
        rawWriteU32(buf + 16u64, 0x0A64656Cu32)         // "led\n"
        let _ = sysWrite(2i32, unsafe { CPointer<UInt8>() + Int64(buf) }, 20u64)
    }
}

// `CJ_MRT_PreInitializePackage(address)`: checks SDK compatibility for the
// image registered at `address` and triggers `IncompatiblePackageException` via
// runtime hook when incompatible (`CangjieRuntime.cpp:56-60`, `CjFileLoader.cpp:1175-1200`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func loaderPreInitializePackage(address: UInt64): UInt64 {
    if (address == 0u64) {
        return 0u64
    }
    let reg = loaderRegistryPeek()
    if (reg == 0u64) {
        return 0u64
    }
    let lock = registryLock(reg)
    futexMutexLock(lock)
    let idx = findSlotLocked(reg, address)
    if (idx < 0) {
        futexMutexUnlock(lock)
        return 0u64
    }
    let slot = loaderSlotAddr(reg, idx)
    let flags = rawReadU64(slot + SLOT_OFF_FLAGS)
    if ((flags & SLOT_FLAG_COMPATIBLE) != 0u64) {
        futexMutexUnlock(lock)
        return 1u64
    }
    let gcStatus = rawReadU64(slot + SLOT_OFF_GCFLAGS_STATUS)
    futexMutexUnlock(lock)
    // Verify the header is valid and carries a non-null SDK version string if present.
    if (!cjHeaderIsValid(address)) {
        let _ = loaderCallHook3(LOADER_HOOK_THROW_EXCEPTION, 1u64, address, 0u64)
        return 0u64
    }
    if (gcStatus != 0u64) {
        let _ = loaderCallHook3(LOADER_HOOK_THROW_EXCEPTION, 1u64, address, gcStatus)
        return 0u64
    }
    return if (loaderSlotUpdateFlags(address, SLOT_FLAG_COMPATIBLE, 0u64)) { 1u64 } else { 0u64 }
}
