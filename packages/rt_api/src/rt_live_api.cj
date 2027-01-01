// Layer 4 (`rt_api`) — Pure-Cangjie Live Runtime Lifecycle, Args, Task Handles & Leaf APIs
//
// Cuts over `CangjieRuntimeApi.cpp`, `CangjieRuntime.h` (`SetCommandLinesArgs`,
// `GetCommandLineArgs`, `SetGCThreshold`), `Base/LogFile.cpp` (`MRT_DumpLog`),
// and leaf `CompilerCalls.cpp` (`MCC_SetGCThreshold`, `CJ_MCC_SetGCThreshold`,
// `MCC_StartCpuProfiling`, `MCC_StopCpuProfiling`, `CJ_MCC_Signal*`) into direct
// pure-Cangjie `_CN6rt_api*` exports behind `CJCJ_SELFHOST_CORE_API`.
//
// ABI rule (same as `rt_sync/src/sync_live.cj`):
//   Cangjie `Unit` return takes a hidden return-slot pointer in the first register.
//   Every entry bound to a C `void` symbol therefore returns `UInt64` (0u64) instead.
//
// Zero libc malloc, zero C++ STL (`std::mutex`, `std::condition_variable`, `std::set`),
// zero managed heap allocations, 100% `--freestanding`-clean.

package rt_api

import rt_sync.{syncEnterSaferegion, syncLeaveSaferegion}
import rt_zgc_cycle.zRuntimeSetGCThreshold
import rt_sched.{
    schedLiveSignalAddHandler, schedLiveSignalRemoveHandler,
    schedLiveKeyCreate, schedLiveSetSpecific, schedLiveGetSpecific
}
import rt_loader.{
    loaderLoadCJLibrary, loaderInitCJLibrary, loaderLoadCJLibraryWithInit, loaderFindCJSymbol, loaderUnloadCJLibrary
}
@When[os != "Windows"]
import rt_sys.{sysKill, sysRaise}
import rt_sys.{
    SYS_ETIMEDOUT,
    sysGetPid,
    sysGetTid,
    osAddrWait32,
    osAddrWaitTimed32,
    osAddrWakeAll32,
    vmemCommitAnon,
    vmemRelease
}
import rt_mem.{
    futexMutexLock,
    futexMutexUnlock,
    atomicLoadAcquireU32,
    atomicStoreReleaseU32,
    atomicCasValU32,
    atomicExchangeU32,
    atomicLoadAcquireU64,
    atomicStoreReleaseU64,
    atomicFetchAddU64,
    rawReadU8,
    rawWriteU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    rawMemCopy
}

@FastNative
foreign func cj_api_hook_call(op: UInt64, a0: UInt64, a1: UInt64, a2: UInt64, a3: UInt64): UInt64

// Hook indices — MUST match `g_apiHooks[]` in `CangjieRuntimeApi.cpp` (`static_assert` verified).
const API_HOOK_LOG_ERROR: UInt64 = 0u64             // (code, arg0, arg1, 0)
const API_HOOK_INIT_START: UInt64 = 1u64            // (configPtr, 0, 0, 0) -> RTErrorCode (0 on ok)
const API_HOOK_INIT_FINISH: UInt64 = 2u64           // (0, 0, 0, 0) -> 0
const API_HOOK_FINI_RUN: UInt64 = 3u64              // (0, 0, 0, 0) -> RTErrorCode
const API_HOOK_IS_CURR_SCHED: UInt64 = 4u64         // (scheduler, 0, 0, 0) -> 0/1
const API_HOOK_INIT_UI_SCHED: UInt64 = 5u64         // (0, 0, 0, 0) -> scheduler
const API_HOOK_RUN_UI_SCHED: UInt64 = 6u64          // (timeout, 0, 0, 0) -> rc
const API_HOOK_GET_SCHEDULER: UInt64 = 7u64         // (0, 0, 0, 0) -> scheduler
const API_HOOK_SUBMIT_TASK: UInt64 = 8u64           // (slotPtr, scheduler, dataPtr, num) -> 0/1 ok
const API_HOOK_TASK_WAIT_ENTER: UInt64 = 9u64       // (0, 0, 0, 0) -> token (bit0=safe, bit1=syscall)
const API_HOOK_TASK_WAIT_EXIT: UInt64 = 10u64       // (token, 0, 0, 0) -> 0
const API_HOOK_TASK_FREE_PENDING: UInt64 = 11u64    // (pendingObj, 0, 0, 0) -> 0
const API_HOOK_CREATE_CJTHREAD: UInt64 = 12u64      // (func, arg, data, num) -> SemiCJThreadHandle
const API_HOOK_CJTHREAD_OP: UInt64 = 13u64          // (subOp, co, 0, 0) -> result
const API_HOOK_SCHED_CTRL: UInt64 = 14u64           // (subOp, a0, a1, a2) -> result
const API_HOOK_NETPOLL_ADD: UInt64 = 15u64          // (fd, events, func, arg) -> handle
const API_HOOK_NETPOLL_DEL: UInt64 = 16u64          // (fd, pd, 0, 0) -> rc
const API_HOOK_REG_STACK_CB: UInt64 = 18u64         // (uFunc, 0, 0, 0) -> 0
const API_HOOK_REG_ARKVM: UInt64 = 19u64            // (vm, 0, 0, 0) -> 0
const API_HOOK_RELEASE_FREE_HEAP: UInt64 = 22u64    // (keepBytes, 0, 0, 0) -> size_t
const API_HOOK_DEMANGLE: UInt64 = 23u64             // (funcName, 0, 0, 0) -> char*
const API_HOOK_DUMP_HEAP: UInt64 = 24u64            // (fd, 0, 0, 0) -> 0
const API_HOOK_FORCE_GC: UInt64 = 25u64             // (0, 0, 0, 0) -> 0
const API_HOOK_BLOCKING_SYSCALL: UInt64 = 26u64     // (isEnter, 0, 0, 0) -> 0/1
const API_HOOK_SET_GC_THRESHOLD: UInt64 = 27u64     // (thresholdKB, 0, 0, 0) -> 0
const API_HOOK_CPU_PROF: UInt64 = 28u64             // (isStop, fd, 0, 0) -> 0/1
const API_HOOK_DUMP_LOG: UInt64 = 29u64             // (message, 0, 0, 0) -> 0
const API_HOOK_SIGNAL_C_OP: UInt64 = 30u64          // (subOp, a0, a1, a2) -> result
const API_HOOK_SEM_WAIT: UInt64 = 31u64             // (semPtr, 0, 0, 0) -> 0
const API_HOOK_SEM_TRYWAIT: UInt64 = 32u64          // (semPtr, 0, 0, 0) -> 0/1
const API_HOOK_INIT_INTERPRETER: UInt64 = 34u64     // (paramPtr, 0, 0, 0) -> RTErrorCode

// Error codes matching `enum RTErrorCode` (`Cangjie.h:187`)
public const RT_E_OK: Int32 = 0i32
public const RT_E_ARGS: Int32 = -1i32
public const RT_E_TIMEOUT: Int32 = -2i32
public const RT_E_STATE: Int32 = -3i32
public const RT_E_FAILED: Int32 = -4i32

// Error log message codes passed to `API_HOOK_LOG_ERROR`
const ERR_ALREADY_FINISHED_INIT: UInt64 = 1u64
const ERR_ALREADY_INITED: UInt64 = 2u64
const ERR_NOT_INITED_FINI: UInt64 = 3u64
const ERR_ALREADY_FINISHED_FINI: UInt64 = 4u64
const ERR_BAD_CO_STACK_SIZE: UInt64 = 5u64
const ERR_BAD_REGION_SIZE: UInt64 = 6u64
const ERR_NOT_INITED_UI_INIT: UInt64 = 7u64
const ERR_FAIL_UI_SCHED: UInt64 = 8u64
const ERR_NOT_INITED_UI_RUN: UInt64 = 9u64
const ERR_NOT_INITED_ARGS: UInt64 = 10u64
const ERR_ARGS_NOT_SET_WARN: UInt64 = 11u64
const ERR_NULL_TASK_FUNC: UInt64 = 12u64
const ERR_NOT_INITED_TASK: UInt64 = 13u64
const ERR_FINISHED_TASK: UInt64 = 14u64
const ERR_NULL_SCHEDULE: UInt64 = 15u64
const ERR_TASK_ALLOC_FAIL: UInt64 = 16u64
const ERR_ZERO_GC_THRESHOLD: UInt64 = 21u64

// Exact byte offsets of `struct RuntimeParam` (168 bytes, verified on LP64 x86_64 & aarch64)
const RP_SIZE_BYTES: UInt64 = 168u64
const RP_OFF_REGION_SIZE: UInt64 = 0u64
const RP_OFF_HEAP_SIZE: UInt64 = 8u64
const RP_OFF_HEAP_SIZE_SET: UInt64 = 40u64
const RP_OFF_SOFT_HEAP_SIZE: UInt64 = 48u64
const RP_OFF_SOFT_HEAP_SIZE_SET: UInt64 = 56u64
const RP_OFF_GC_PARAM: UInt64 = 64u64
const RP_OFF_BACKUP_GC_INTERVAL: UInt64 = 88u64
const RP_OFF_LOG_LEVEL: UInt64 = 136u64
const RP_OFF_TH_STACK_SIZE: UInt64 = 144u64
const RP_OFF_CO_STACK_SIZE: UInt64 = 152u64
const RP_OFF_PROCESSOR_NUM: UInt64 = 160u64

const ONE_SECOND_NS: UInt64 = 1000000000u64
const MAX_CO_STACK_KB: UInt64 = 1024u64 * 1024u64 // 1 GB
const MIN_CO_STACK_KB: UInt64 = 64u64
const MIN_REGION_KB: UInt64 = 4u64
const MAX_REGION_KB: UInt64 = 2048u64

// Command-line deep-copy limits. These bounds are deliberately independent of
// the host's address space so malformed argv input cannot drive unbounded scans
// or wrapping allocation arithmetic.
public const RT_API_CMD_ARGS_MAX: UInt64 = 65536u64
public const RT_API_CMD_ARG_MAX_BYTES: UInt64 = 1024u64 * 1024u64
public const RT_API_CMD_TOTAL_MAX_BYTES: UInt64 = 16u64 * 1024u64 * 1024u64
const RT_API_U64_MAX: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func apiHook(op: UInt64, a0: UInt64, a1: UInt64, a2: UInt64, a3: UInt64): UInt64 {
    return unsafe { cj_api_hook_call(op, a0, a1, a2, a3) }
}

// =============================================================================
// 1. Pure-Cangjie Command-Line Args Off-Heap Deep Copy Storage
// =============================================================================
// Replaces `CangjieRuntime::SetCommandLinesArgs` / `GetCommandLineArgs` (`CangjieRuntime.h:56-67`)
// and `SetCJCommandLineArgs` (`CangjieRuntimeApi.cpp:345-363`). Zero `new[]`, zero `malloc`.

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiCStrLenBounded(cstr: UInt64, maxLen: UInt64): UInt64 {
    if (cstr == 0u64) {
        return 0u64
    }
    if (maxLen >= RT_API_U64_MAX || cstr > RT_API_U64_MAX - maxLen) {
        return RT_API_U64_MAX
    }
    var n: UInt64 = 0u64
    while (n < maxLen) {
        if (rawReadU8(cstr + n) == 0u8) {
            return n
        }
        n = n + 1u64
    }
    // Check the terminator at the first byte beyond the permitted payload so
    // an exactly-maxLen string remains valid while longer strings are rejected.
    if (rawReadU8(cstr + n) == 0u8) {
        return n
    }
    return maxLen + 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCmdArgsSet(argc: Int32, argv: UInt64): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RT_E_FAILED
    }
    if (argc <= 0i32 || argv == 0u64) {
        return RT_E_OK
    }
    let n = UInt64(argc)
    if (n > RT_API_CMD_ARGS_MAX || n > RT_API_U64_MAX - 1u64) {
        return RT_E_ARGS
    }
    let ptrSlots = n + 1u64
    if (ptrSlots > RT_API_U64_MAX / 8u64) {
        return RT_E_ARGS
    }
    // Pass 1: compute total bytes for `(n + 1)` pointer table + all bounded strings.
    let ptrTableBytes = ptrSlots * 8u64
    if (argv > RT_API_U64_MAX - ptrTableBytes) {
        return RT_E_ARGS
    }
    var strTotal: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (i < n) {
        let sPtr = rawReadU64(argv + i * 8u64)
        let sLen = rtApiCStrLenBounded(sPtr, RT_API_CMD_ARG_MAX_BYTES)
        if (sLen > RT_API_CMD_ARG_MAX_BYTES || sLen >= RT_API_U64_MAX) {
            return RT_E_ARGS
        }
        let stringBytes = sLen + 1u64
        if (strTotal > RT_API_CMD_TOTAL_MAX_BYTES - stringBytes) {
            return RT_E_ARGS
        }
        strTotal = strTotal + stringBytes
        i = i + 1u64
    }
    if (ptrTableBytes > RT_API_CMD_TOTAL_MAX_BYTES - strTotal) {
        return RT_E_ARGS
    }
    let rawTotal = ptrTableBytes + strTotal
    if (rawTotal > RT_API_U64_MAX - 4095u64) {
        return RT_E_ARGS
    }
    let allocBytes = (rawTotal + 4095u64) & (!4095u64)
    if (allocBytes == 0u64 || allocBytes > RT_API_CMD_TOTAL_MAX_BYTES) {
        return RT_E_ARGS
    }
    let buf = vmemCommitAnon(allocBytes)
    if (buf == 0u64) {
        return RT_E_FAILED
    }
    if (buf > RT_API_U64_MAX - allocBytes) {
        let _ = vmemRelease(buf, allocBytes)
        return RT_E_ARGS
    }
    rawMemZero(buf, ptrTableBytes)
    // Pass 2: deep-copy every string into contiguous off-heap buffer & populate pointer table.
    var cursor = buf + ptrTableBytes
    i = 0u64
    while (i < n) {
        let sPtr = rawReadU64(argv + i * 8u64)
        let sLen = rtApiCStrLenBounded(sPtr, RT_API_CMD_ARG_MAX_BYTES)
        if (sLen > RT_API_CMD_ARG_MAX_BYTES || sLen >= RT_API_U64_MAX) {
            let _ = vmemRelease(buf, allocBytes)
            return RT_E_ARGS
        }
        rawWriteU64(buf + i * 8u64, cursor)
        if (sLen > 0u64) {
            rawMemCopy(cursor, sPtr, sLen)
        }
        rawWriteU8(cursor + sLen, 0u8)
        cursor = cursor + sLen + 1u64
        i = i + 1u64
    }
    rawWriteU64(buf + n * 8u64, 0u64) // NULL sentinel

    let lockPtr = liveMutexPtr(slab + LOFF_CMD_LOCK)
    futexMutexLock(lockPtr)
    let oldAddr = rawReadU64(slab + LOFF_CMD_SLAB_ADDR)
    let oldBytes = rawReadU64(slab + LOFF_CMD_SLAB_BYTES)
    rawWriteU32(slab + LOFF_CMD_ARGC, UInt32(argc))
    rawWriteU64(slab + LOFF_CMD_SLAB_ADDR, buf)
    rawWriteU64(slab + LOFF_CMD_SLAB_BYTES, allocBytes)
    atomicStoreReleaseU64(liveU64Ptr(slab + LOFF_CMD_ARGV_PTR), buf)
    futexMutexUnlock(lockPtr)

    if (oldAddr != 0u64 && oldBytes != 0u64) {
        let _ = vmemRelease(oldAddr, oldBytes)
    }
    return RT_E_OK
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCmdArgsGet(): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    return atomicLoadAcquireU64(liveU64Ptr(slab + LOFF_CMD_ARGV_PTR))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCmdArgsCount(): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0i32
    }
    let lockPtr = liveMutexPtr(slab + LOFF_CMD_LOCK)
    futexMutexLock(lockPtr)
    let c = Int32(rawReadU32(slab + LOFF_CMD_ARGC))
    futexMutexUnlock(lockPtr)
    return c
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCmdArgsFree(): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    let lockPtr = liveMutexPtr(slab + LOFF_CMD_LOCK)
    futexMutexLock(lockPtr)
    let oldAddr = rawReadU64(slab + LOFF_CMD_SLAB_ADDR)
    let oldBytes = rawReadU64(slab + LOFF_CMD_SLAB_BYTES)
    rawWriteU32(slab + LOFF_CMD_ARGC, 0u32)
    rawWriteU64(slab + LOFF_CMD_SLAB_ADDR, 0u64)
    rawWriteU64(slab + LOFF_CMD_SLAB_BYTES, 0u64)
    atomicStoreReleaseU64(liveU64Ptr(slab + LOFF_CMD_ARGV_PTR), 0u64)
    futexMutexUnlock(lockPtr)
    if (oldAddr != 0u64 && oldBytes != 0u64) {
        let _ = vmemRelease(oldAddr, oldBytes)
    }
    return 0u64
}

// =============================================================================
// 2. Pure-Cangjie Futex-Backed Async Task Handle Pool (Replaces `FutureImpl` + `futureSet`)
// =============================================================================
// Each `ApiTaskSlot` is 64 bytes (cache-line aligned) allocated from an off-heap slab.
// Zero `std::set`, zero `std::mutex`, zero `std::condition_variable`, zero C++ `new`.

const TASK_SLOT_BYTES: UInt64 = 64u64
const TASK_POOL_DEFAULT_CAP: UInt64 = 4096u64 // 4096 * 64B = 256 KiB off-heap slab
const TASK_SLOT_MAGIC: UInt64 = 0x434A_5441_534B_4831u64 // "CJTASKH1"

const TASK_STATE_WAITING: UInt32 = 0u32
const TASK_STATE_DONE: UInt32 = 1u32
const TASK_STATE_RELEASED: UInt32 = 2u32

// Offsets inside each 64-byte `ApiTaskSlot`:
const TSOFF_MAGIC: UInt64 = 0u64        // UInt64
const TSOFF_STATE: UInt64 = 8u64        // UInt32 (futex wait word)
const TSOFF_LOCK: UInt64 = 12u64        // FutexMutex (4B)
const TSOFF_FN: UInt64 = 16u64          // UInt64 (CJTaskFunc)
const TSOFF_ARG: UInt64 = 24u64         // UInt64 (void* arg)
const TSOFF_RES: UInt64 = 32u64         // UInt64 (void* res)
const TSOFF_PENDING: UInt64 = 40u64     // UInt64 (opaque PendingTask*)
const TSOFF_NEXT_FREE: UInt64 = 48u64   // UInt64 (intrusive freelist link)

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func taskPoolEnsureLocked(slab: UInt64): Bool {
    if (rawReadU64(slab + LOFF_TASK_POOL_ADDR) != 0u64) {
        return true
    }
    let bytes = TASK_POOL_DEFAULT_CAP * TASK_SLOT_BYTES
    let pool = vmemCommitAnon(bytes)
    if (pool == 0u64) {
        return false
    }
    rawMemZero(pool, bytes)
    var i: UInt64 = 0u64
    while (i + 1u64 < TASK_POOL_DEFAULT_CAP) {
        let curSlot = pool + i * TASK_SLOT_BYTES
        let nextSlot = pool + (i + 1u64) * TASK_SLOT_BYTES
        rawWriteU64(curSlot + TSOFF_NEXT_FREE, nextSlot)
        i = i + 1u64
    }
    rawWriteU64(pool + (TASK_POOL_DEFAULT_CAP - 1u64) * TASK_SLOT_BYTES + TSOFF_NEXT_FREE, 0u64)
    rawWriteU64(slab + LOFF_TASK_POOL_CAP, TASK_POOL_DEFAULT_CAP)
    rawWriteU64(slab + LOFF_TASK_FREE_HEAD, pool)
    atomicStoreReleaseU64(liveU64Ptr(slab + LOFF_TASK_POOL_ADDR), pool)
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func taskSlotInPool(slab: UInt64, handle: UInt64): Bool {
    if (handle == 0u64) {
        return false
    }
    let pool = atomicLoadAcquireU64(liveU64Ptr(slab + LOFF_TASK_POOL_ADDR))
    if (pool == 0u64) {
        return false
    }
    let cap = rawReadU64(slab + LOFF_TASK_POOL_CAP)
    let end = pool + cap * TASK_SLOT_BYTES
    if (handle < pool || handle >= end) {
        return false
    }
    if (((handle - pool) & (TASK_SLOT_BYTES - 1u64)) != 0u64) {
        return false
    }
    return atomicLoadAcquireU64(liveU64Ptr(handle + TSOFF_MAGIC)) == TASK_SLOT_MAGIC
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTaskSlotAlloc(fnPtr: UInt64, argPtr: UInt64): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    let lockPtr = liveMutexPtr(slab + LOFF_TASK_LOCK)
    futexMutexLock(lockPtr)
    if (!taskPoolEnsureLocked(slab)) {
        futexMutexUnlock(lockPtr)
        return 0u64
    }
    let slot = rawReadU64(slab + LOFF_TASK_FREE_HEAD)
    if (slot == 0u64) {
        futexMutexUnlock(lockPtr)
        return 0u64
    }
    rawWriteU64(slab + LOFF_TASK_FREE_HEAD, rawReadU64(slot + TSOFF_NEXT_FREE))
    rawWriteU64(slot + TSOFF_NEXT_FREE, 0u64)
    rawWriteU32(slot + TSOFF_STATE, TASK_STATE_WAITING)
    rawWriteU32(slot + TSOFF_LOCK, 0u32)
    rawWriteU64(slot + TSOFF_FN, fnPtr)
    rawWriteU64(slot + TSOFF_ARG, argPtr)
    rawWriteU64(slot + TSOFF_RES, 0u64)
    rawWriteU64(slot + TSOFF_PENDING, 0u64)
    atomicStoreReleaseU64(liveU64Ptr(slot + TSOFF_MAGIC), TASK_SLOT_MAGIC)
    let _ = atomicFetchAddU64(liveU64Ptr(slab + LOFF_TASK_ACTIVE), 1u64)
    futexMutexUnlock(lockPtr)
    return slot
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func taskSlotRecycle(slab: UInt64, slot: UInt64): Unit {
    let pending = rawReadU64(slot + TSOFF_PENDING)
    rawWriteU64(slot + TSOFF_PENDING, 0u64)
    atomicStoreReleaseU64(liveU64Ptr(slot + TSOFF_MAGIC), 0u64)
    if (pending != 0u64) {
        let _ = apiHook(API_HOOK_TASK_FREE_PENDING, pending, 0u64, 0u64, 0u64)
    }
    let lockPtr = liveMutexPtr(slab + LOFF_TASK_LOCK)
    futexMutexLock(lockPtr)
    let head = rawReadU64(slab + LOFF_TASK_FREE_HEAD)
    rawWriteU64(slot + TSOFF_NEXT_FREE, head)
    rawWriteU64(slab + LOFF_TASK_FREE_HEAD, slot)
    let actPtr = liveU64Ptr(slab + LOFF_TASK_ACTIVE)
    let curAct = atomicLoadAcquireU64(actPtr)
    if (curAct > 0u64) {
        atomicStoreReleaseU64(actPtr, curAct - 1u64)
    }
    futexMutexUnlock(lockPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTaskSlotGetFn(slot: UInt64): UInt64 {
    if (slot == 0u64) { return 0u64 }
    return rawReadU64(slot + TSOFF_FN)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTaskSlotGetArg(slot: UInt64): UInt64 {
    if (slot == 0u64) { return 0u64 }
    return rawReadU64(slot + TSOFF_ARG)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTaskSlotGetPending(slot: UInt64): UInt64 {
    if (slot == 0u64) { return 0u64 }
    return rawReadU64(slot + TSOFF_PENDING)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTaskSlotSetPending(slot: UInt64, pendingObj: UInt64): UInt64 {
    if (slot != 0u64) {
        rawWriteU64(slot + TSOFF_PENDING, pendingObj)
    }
    return 0u64
}

// Called by `UserFuncExecutor` when a task finishes. Publishes `res`, wakes any
// `GetTaskRet` waiters via `FUTEX_WAKE_PRIVATE`, or recycles immediately if already released.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiTaskSlotComplete(slot: UInt64, resPtr: UInt64): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64 || slot == 0u64) {
        return 0u64
    }
    let slotLock = liveMutexPtr(slot + TSOFF_LOCK)
    let statePtr = liveU32Ptr(slot + TSOFF_STATE)
    futexMutexLock(slotLock)
    rawWriteU64(slot + TSOFF_RES, resPtr)
    let curState = atomicLoadAcquireU32(statePtr)
    var needRecycle = false
    if (curState == TASK_STATE_RELEASED) {
        needRecycle = true
    } else {
        atomicStoreReleaseU32(statePtr, TASK_STATE_DONE)
    }
    let _ = osAddrWakeAll32(statePtr)
    futexMutexUnlock(slotLock)
    if (needRecycle) {
        taskSlotRecycle(slab, slot)
    }
    return 0u64
}

// =============================================================================
// 3. Live Runtime Lifecycle State Machine (`InitCJRuntime` / `FiniCJRuntime` / Flags)
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func isLiveInited(slab: UInt64): Bool {
    return atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_INITED)) == 1u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func isLiveFinished(slab: UInt64): Bool {
    return atomicLoadAcquireU32(liveU32Ptr(slab + LOFF_FINISHED)) != 0u32
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSetRuntimeInitFlag(): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RT_E_FAILED
    }
    if (isLiveFinished(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ALREADY_FINISHED_INIT, 0u64, 0u64, 0u64)
        return RT_E_FAILED
    }
    if (atomicCasValU32(liveU32Ptr(slab + LOFF_INITED), 0u32, 1u32) != 0u32) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ALREADY_INITED, 0u64, 0u64, 0u64)
        return RT_E_FAILED
    }
    let _ = osAddrWakeAll32(liveU32Ptr(slab + LOFF_INITED))
    return RT_E_OK
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSetRuntimeFiniFlag(): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RT_E_FAILED
    }
    if (!isLiveInited(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_NOT_INITED_FINI, 0u64, 0u64, 0u64)
        return RT_E_FAILED
    }
    if (atomicCasValU32(liveU32Ptr(slab + LOFF_FINISHED), 0u32, 1u32) != 0u32) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ALREADY_FINISHED_FINI, 0u64, 0u64, 0u64)
        return RT_E_FAILED
    }
    return RT_E_OK
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveIsRuntimeFinished(): Bool {
    let slab = apiLiveSlab()
    return slab != 0u64 && isLiveFinished(slab)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveNotifySchedulerReady(scheduler: UInt64): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    if (apiHook(API_HOOK_IS_CURR_SCHED, scheduler, 0u64, 0u64, 0u64) == 0u64) {
        return 0u64
    }
    let initedPtr = liveU32Ptr(slab + LOFF_INITED)
    atomicStoreReleaseU32(initedPtr, 1u32)
    let _ = osAddrWakeAll32(initedPtr)
    let readyPtr = liveU32Ptr(slab + LOFF_SCHED_READY)
    atomicStoreReleaseU32(readyPtr, 1u32)
    let _ = osAddrWakeAll32(readyPtr)
    return 0u64
}

// Pure-Cangjie `CheckInitConfig` (`CangjieRuntimeApi.cpp:92-110`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiCheckInitConfig(paramPtr: UInt64): Bool {
    if (paramPtr == 0u64) {
        return false
    }
    let coStackSize = rawReadU64(paramPtr + RP_OFF_CO_STACK_SIZE)
    if (coStackSize != 0u64 && (coStackSize < MIN_CO_STACK_KB || coStackSize > MAX_CO_STACK_KB)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_BAD_CO_STACK_SIZE, 0u64, 0u64, 0u64)
        return false
    }
    let regionSize = rawReadU64(paramPtr + RP_OFF_REGION_SIZE)
    if (regionSize != 0u64 && (regionSize < MIN_REGION_KB || regionSize > MAX_REGION_KB)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_BAD_REGION_SIZE, MIN_REGION_KB, 0u64, 0u64)
        return false
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveInitCJRuntime(paramPtr: UInt64): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RT_E_FAILED
    }
    if (isLiveFinished(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ALREADY_FINISHED_INIT, 0u64, 0u64, 0u64)
        return RT_E_FAILED
    }
    if (isLiveInited(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ALREADY_INITED, 0u64, 0u64, 0u64)
        return RT_E_OK
    }
    if (paramPtr == 0u64) {
        return RT_E_ARGS
    }
    // 1. Refresh the PAL-backed system RAM estimate.
    let _ = rtApiOsGetTotalRamBytes()
    // 2. Validate `RuntimeParam` bounds in pure Cangjie.
    if (!rtApiCheckInitConfig(paramPtr)) {
        return RT_E_ARGS
    }
    // 3. Query the PAL-backed initial processor count.
    let defaultProcs = rtApiOsInitProcessorCount()

    // 4. Materialize normalized `RuntimeParam` (168B) in an off-heap scratch page.
    let cfgBuf = vmemCommitAnon(4096u64)
    if (cfgBuf == 0u64) {
        return RT_E_FAILED
    }
    rawMemZero(cfgBuf, RP_SIZE_BYTES)
    rawMemCopy(cfgBuf, paramPtr, RP_SIZE_BYTES)

    // HeapParam defaults
    let inRegion = rawReadU64(paramPtr + RP_OFF_REGION_SIZE)
    let inHeap = rawReadU64(paramPtr + RP_OFF_HEAP_SIZE)
    let inHeapSet = rawReadU8(paramPtr + RP_OFF_HEAP_SIZE_SET)
    let inSoft = rawReadU64(paramPtr + RP_OFF_SOFT_HEAP_SIZE)
    let inSoftSet = rawReadU8(paramPtr + RP_OFF_SOFT_HEAP_SIZE_SET)
    rawWriteU64(cfgBuf + RP_OFF_REGION_SIZE, if (inRegion == 0u64) { 64u64 } else { inRegion })
    rawWriteU64(cfgBuf + RP_OFF_HEAP_SIZE, if (inHeap == 0u64) { 64u64 * 1024u64 } else { inHeap })
    rawWriteU8(cfgBuf + RP_OFF_HEAP_SIZE_SET, if (inHeapSet != 0u8 || inHeap != 0u64) { 1u8 } else { 0u8 })
    rawWriteU64(cfgBuf + RP_OFF_SOFT_HEAP_SIZE, inSoft)
    rawWriteU8(cfgBuf + RP_OFF_SOFT_HEAP_SIZE_SET, if (inSoftSet != 0u8 || inSoft != 0u64) { 1u8 } else { 0u8 })

    // GCParam backupGCInterval: seconds -> nanoseconds (`CangjieRuntimeApi.cpp:218`)
    let inBackupSec = rawReadU64(paramPtr + RP_OFF_BACKUP_GC_INTERVAL)
    let backupNs = if (inBackupSec > RT_API_U64_MAX / ONE_SECOND_NS) {
        RT_API_U64_MAX
    } else {
        inBackupSec * ONE_SECOND_NS
    }
    rawWriteU64(cfgBuf + RP_OFF_BACKUP_GC_INTERVAL, backupNs)

    // ConcurrencyParam defaults (Linux: thStack=1024KB, coStack=128KB, procs=defaultProcs)
    let inThStack = rawReadU64(paramPtr + RP_OFF_TH_STACK_SIZE)
    let inCoStack = rawReadU64(paramPtr + RP_OFF_CO_STACK_SIZE)
    let inProcs = rawReadU32(paramPtr + RP_OFF_PROCESSOR_NUM)
    rawWriteU64(cfgBuf + RP_OFF_TH_STACK_SIZE, if (inThStack == 0u64) { 1024u64 } else { inThStack })
    rawWriteU64(cfgBuf + RP_OFF_CO_STACK_SIZE, if (inCoStack == 0u64) { 128u64 } else { inCoStack })
    rawWriteU32(cfgBuf + RP_OFF_PROCESSOR_NUM, if (inProcs == 0u32) { defaultProcs } else { inProcs })

    // 5. Claim initialization atomically (0 -> 2) so concurrent callers cannot
    //    double-invoke API_HOOK_INIT_START.
    let initedPtr = liveU32Ptr(slab + LOFF_INITED)
    let prev = atomicCasValU32(initedPtr, 0u32, 2u32)
    if (prev != 0u32) {
        let _ = vmemRelease(cfgBuf, 4096u64)
        if (prev == 1u32) {
            let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ALREADY_INITED, 0u64, 0u64, 0u64)
            return RT_E_OK
        }
        while (atomicLoadAcquireU32(initedPtr) == 2u32) {
            let tok = syncEnterSaferegion()
            let _ = osAddrWait32(initedPtr, 2u32, 0u64)
            syncLeaveSaferegion(tok)
        }
        if (atomicLoadAcquireU32(initedPtr) == 1u32) {
            let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ALREADY_INITED, 0u64, 0u64, 0u64)
            return RT_E_OK
        }
        return RT_E_FAILED
    }
    let readyPtr = liveU32Ptr(slab + LOFF_SCHED_READY)
    atomicStoreReleaseU32(readyPtr, 0u32)
    let startRc = Int32(apiHook(API_HOOK_INIT_START, cfgBuf, 0u64, 0u64, 0u64))
    if (startRc != RT_E_OK) {
        atomicStoreReleaseU32(initedPtr, 0u32)
        let _ = osAddrWakeAll32(initedPtr)
        let _ = vmemRelease(cfgBuf, 4096u64)
        return startRc
    }
    while (atomicLoadAcquireU32(readyPtr) == 0u32) {
        let tok = syncEnterSaferegion()
        let _ = osAddrWait32(readyPtr, 0u32, 0u64)
        syncLeaveSaferegion(tok)
    }
    atomicStoreReleaseU32(initedPtr, 1u32)
    let _ = osAddrWakeAll32(initedPtr)
    let _ = apiHook(API_HOOK_INIT_FINISH, 0u64, 0u64, 0u64, 0u64)
    let _ = vmemRelease(cfgBuf, 4096u64)
    return RT_E_OK
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveInitCJInterpreter(paramPtr: UInt64): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RT_E_FAILED
    }
    if (isLiveFinished(slab)) {
        return RT_E_STATE
    }
    if (paramPtr == 0u64) {
        return RT_E_ARGS
    }
    return Int32(apiHook(API_HOOK_INIT_INTERPRETER, paramPtr, 0u64, 0u64, 0u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveFiniCJRuntime(): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return RT_E_FAILED
    }
    if (!isLiveInited(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_NOT_INITED_FINI, 0u64, 0u64, 0u64)
        return RT_E_FAILED
    }
    let finPtr = liveU32Ptr(slab + LOFF_FINISHED)
    if (atomicExchangeU32(finPtr, 1u32) == 0u32) {
        let rc = Int32(apiHook(API_HOOK_FINI_RUN, 0u64, 0u64, 0u64, 0u64))
        if (rc == RT_E_OK) {
            let _ = rtApiCmdArgsFree()
        }
        return rc
    }
    let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ALREADY_FINISHED_FINI, 0u64, 0u64, 0u64)
    return RT_E_OK
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSetCJCommandLineArgs(argc: Int32, argv: UInt64): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64 || !isLiveInited(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_NOT_INITED_ARGS, 0u64, 0u64, 0u64)
        return RT_E_FAILED
    }
    if (argc <= 0i32 || argv == 0u64) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ARGS_NOT_SET_WARN, 0u64, 0u64, 0u64)
        return RT_E_OK
    }
    return rtApiCmdArgsSet(argc, argv)
}

// =============================================================================
// 4. Live Task Submission, Timed Future Wait & Handle Release
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func checkLiveRuntimeForTask(slab: UInt64, funcPtr: UInt64): Bool {
    if (funcPtr == 0u64) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_NULL_TASK_FUNC, 0u64, 0u64, 0u64)
        return false
    }
    if (!isLiveInited(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_NOT_INITED_TASK, 0u64, 0u64, 0u64)
        return false
    }
    if (isLiveFinished(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_FINISHED_TASK, 0u64, 0u64, 0u64)
        return false
    }
    return true
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func runCJTaskCore(funcPtr: UInt64, argsPtr: UInt64, num: Int32, dataPtr: UInt64, schedPtr: UInt64): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64 || !checkLiveRuntimeForTask(slab, funcPtr)) {
        return 0u64
    }
    let scheduler = if (schedPtr != 0u64) {
        schedPtr
    } else {
        apiHook(API_HOOK_GET_SCHEDULER, 0u64, 0u64, 0u64, 0u64)
    }
    if (scheduler == 0u64) {
        return 0u64
    }
    let slot = rtApiTaskSlotAlloc(funcPtr, argsPtr)
    if (slot == 0u64) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_TASK_ALLOC_FAIL, 0u64, 0u64, 0u64)
        return 0u64
    }
    let ok = apiHook(API_HOOK_SUBMIT_TASK, slot, scheduler, dataPtr, UInt64(Int64(num)))
    if (ok == 0u64) {
        taskSlotRecycle(slab, slot)
        return 0u64
    }
    return slot
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveRunCJTask(funcPtr: UInt64, argsPtr: UInt64): UInt64 {
    return runCJTaskCore(funcPtr, argsPtr, 0i32, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveRunCJTaskToSchedule(funcPtr: UInt64, argsPtr: UInt64, schedPtr: UInt64): UInt64 {
    if (schedPtr == 0u64) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_NULL_SCHEDULE, 0u64, 0u64, 0u64)
        return 0u64
    }
    return runCJTaskCore(funcPtr, argsPtr, 0i32, 0u64, schedPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveRunCJTaskWithLocal(funcPtr: UInt64, argsPtr: UInt64, dataPtr: UInt64, num: Int32): UInt64 {
    return runCJTaskCore(funcPtr, argsPtr, num, dataPtr, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveGetTaskRetWithTimeout(handle: UInt64, retOutPtr: UInt64, timeoutNs: Int64): Int32 {
    if (handle == 0u64 || retOutPtr == 0u64) {
        return RT_E_ARGS
    }
    let slab = apiLiveSlab()
    if (slab == 0u64 || !taskSlotInPool(slab, handle)) {
        return RT_E_ARGS
    }
    let statePtr = liveU32Ptr(handle + TSOFF_STATE)
    let slotLock = liveMutexPtr(handle + TSOFF_LOCK)

    // Resolve released or completed slots under the lock before entering the wait hooks.
    futexMutexLock(slotLock)
    let st0 = atomicLoadAcquireU32(statePtr)
    if (st0 == TASK_STATE_RELEASED) {
        futexMutexUnlock(slotLock)
        return RT_E_ARGS
    }
    if (st0 == TASK_STATE_DONE) {
        rawWriteU64(retOutPtr, rawReadU64(handle + TSOFF_RES))
        futexMutexUnlock(slotLock)
        return RT_E_OK
    }
    futexMutexUnlock(slotLock)

    // Task hooks are optional. Park around each kernel wait even when no
    // hooks are installed, and resume before accessing the caller's output.
    let waitTok = apiHook(API_HOOK_TASK_WAIT_ENTER, 0u64, 0u64, 0u64, 0u64)
    var rc: Int32 = RT_E_TIMEOUT
    if (timeoutNs <= 0) {
        while (true) {
            let cur = atomicLoadAcquireU32(statePtr)
            if (cur == TASK_STATE_DONE) {
                rawWriteU64(retOutPtr, rawReadU64(handle + TSOFF_RES))
                rc = RT_E_OK
                break
            }
            if (cur == TASK_STATE_RELEASED) {
                rc = RT_E_ARGS
                break
            }
            let tok = syncEnterSaferegion()
            let _ = osAddrWait32(statePtr, TASK_STATE_WAITING, 0u64)
            syncLeaveSaferegion(tok)
        }
    } else {
        let startNs = rtApiTimeMonoNanos()
        let deadline = rtApiSaturatingDeadline(startNs, timeoutNs)
        let tsBuf = apiScratchAcquire(slab)
        while (true) {
            let cur = atomicLoadAcquireU32(statePtr)
            if (cur == TASK_STATE_DONE) {
                rawWriteU64(retOutPtr, rawReadU64(handle + TSOFF_RES))
                rc = RT_E_OK
                break
            }
            if (cur == TASK_STATE_RELEASED) {
                rc = RT_E_ARGS
                break
            }
            let nowNs = rtApiTimeMonoNanos()
            if (nowNs >= deadline) {
                rc = RT_E_TIMEOUT
                break
            }
            let remNs = deadline - nowNs
            if (tsBuf != 0u64) {
                rawWriteU64(tsBuf, remNs / ONE_SECOND_NS)
                rawWriteU64(tsBuf + 8u64, remNs % ONE_SECOND_NS)
                let tok = syncEnterSaferegion()
                let w = osAddrWaitTimed32(statePtr, TASK_STATE_WAITING, liveTsPtr(tsBuf))
                syncLeaveSaferegion(tok)
                if (w == -SYS_ETIMEDOUT) {
                    let after = atomicLoadAcquireU32(statePtr)
                    if (after == TASK_STATE_DONE) {
                        rawWriteU64(retOutPtr, rawReadU64(handle + TSOFF_RES))
                        rc = RT_E_OK
                    } else if (after == TASK_STATE_RELEASED) {
                        rc = RT_E_ARGS
                    } else {
                        rc = RT_E_TIMEOUT
                    }
                    break
                }
            } else {
                let _ = rtApiTimeSleepNano(100000u64)
            }
        }
        if (tsBuf != 0u64) {
            apiScratchRelease(slab, tsBuf)
        }
    }
    let _ = apiHook(API_HOOK_TASK_WAIT_EXIT, waitTok, 0u64, 0u64, 0u64)
    return rc
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
@Frozen
func rtApiSaturatingDeadline(startNs: UInt64, timeoutNs: Int64): UInt64 {
    let delta = UInt64(timeoutNs)
    return if (delta >= !0u64 - startNs) { !0u64 } else { startNs + delta }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveGetTaskRet(handle: UInt64, retOutPtr: UInt64): Int32 {
    return rtApiLiveGetTaskRetWithTimeout(handle, retOutPtr, 0)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveReleaseHandle(handle: UInt64): UInt64 {
    if (handle == 0u64) {
        return 0u64
    }
    let slab = apiLiveSlab()
    if (slab == 0u64 || !taskSlotInPool(slab, handle)) {
        return 0u64
    }
    let slotLock = liveMutexPtr(handle + TSOFF_LOCK)
    let statePtr = liveU32Ptr(handle + TSOFF_STATE)
    futexMutexLock(slotLock)
    let st = atomicLoadAcquireU32(statePtr)
    if (st != TASK_STATE_DONE && st != TASK_STATE_WAITING) {
        futexMutexUnlock(slotLock)
        return 0u64
    }
    let needRecycle = (st != TASK_STATE_WAITING)
    atomicStoreReleaseU32(statePtr, TASK_STATE_RELEASED)
    futexMutexUnlock(slotLock)
    if (needRecycle) {
        taskSlotRecycle(slab, handle)
    }
    return 0u64
}

// =============================================================================
// 5. UI Scheduler, Semi-CJThread, Scheduler Control, NetPoll, TSD & Loader APIs
// =============================================================================

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveInitUIScheduler(): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64 || !isLiveInited(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_NOT_INITED_UI_INIT, 0u64, 0u64, 0u64)
        return 0u64
    }
    let sched = apiHook(API_HOOK_INIT_UI_SCHED, 0u64, 0u64, 0u64, 0u64)
    if (sched == 0u64) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_FAIL_UI_SCHED, 0u64, 0u64, 0u64)
    }
    return sched
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveRunUIScheduler(timeout: UInt64): Int32 {
    let slab = apiLiveSlab()
    if (slab == 0u64 || !isLiveInited(slab)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_NOT_INITED_UI_RUN, 0u64, 0u64, 0u64)
        return RT_E_FAILED
    }
    let res = apiHook(API_HOOK_RUN_UI_SCHED, timeout, 0u64, 0u64, 0u64)
    return if (res == 0u64) { RT_E_OK } else { RT_E_FAILED }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveCreateCJThread(funcPtr: UInt64, argPtr: UInt64, dataPtr: UInt64, num: Int32): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64 || !checkLiveRuntimeForTask(slab, funcPtr)) {
        return 0u64
    }
    return apiHook(API_HOOK_CREATE_CJTHREAD, funcPtr, argPtr, dataPtr, UInt64(Int64(num)))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSuspendCJThread(): Int32 {
    return Int32(apiHook(API_HOOK_CJTHREAD_OP, 0u64, 0u64, 0u64, 0u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveResumeCJThread(co: UInt64): Int32 {
    return Int32(apiHook(API_HOOK_CJTHREAD_OP, 1u64, co, 0u64, 0u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveGetCJThreadState(co: UInt64): Int32 {
    return Int32(apiHook(API_HOOK_CJTHREAD_OP, 2u64, co, 0u64, 0u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveGetCJThreadResult(co: UInt64): UInt64 {
    return apiHook(API_HOOK_CJTHREAD_OP, 3u64, co, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveDestoryCJThread(co: UInt64): Int32 {
    return Int32(apiHook(API_HOOK_CJTHREAD_OP, 4u64, co, 0u64, 0u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSuspendSchedule(): Int32 {
    let r = apiHook(API_HOOK_SCHED_CTRL, 0u64, 0u64, 0u64, 0u64)
    return if (r == 0u64) { RT_E_OK } else { RT_E_STATE }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveResumeSchedule(): Int32 {
    let r = apiHook(API_HOOK_SCHED_CTRL, 1u64, 0u64, 0u64, 0u64)
    return if (r == 0u64) { RT_E_OK } else { RT_E_STATE }
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveAnyTask(): Bool {
    return apiHook(API_HOOK_SCHED_CTRL, 2u64, 0u64, 0u64, 0u64) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveNetPollNotifyAdd(fd: Int32, events: Int32, funcPtr: UInt64, argPtr: UInt64): UInt64 {
    return apiHook(API_HOOK_NETPOLL_ADD, UInt64(Int64(fd)), UInt64(Int64(events)), funcPtr, argPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveNetPollNotifyDel(fd: Int32, pd: UInt64): Int32 {
    return Int32(apiHook(API_HOOK_NETPOLL_DEL, UInt64(Int64(fd)), pd, 0u64, 0u64))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveLoadCJLibrary(libName: UInt64): Int32 {
    return loaderLoadCJLibrary(libName)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveInitCJLibrary(libName: UInt64): Int32 {
    return rtInitializeLibrary(libName, false)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveLoadCJLibraryWithInit(libName: UInt64): Int32 {
    return rtInitializeLibrary(libName, true)
}

// Attach before the loader records the owner so a recursive call sees the
// same CJThread, including when a native embedder starts on a new pthread.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func rtInitializeLibrary(libName: UInt64, load: Bool): Int32 {
    if (libName == 0u64 || !rtRetainRuntime()) { return RT_E_ARGS }
    let attached = unsafe { rtAttachForeign() }
    let result = if (load) { loaderLoadCJLibraryWithInit(libName) } else { loaderInitCJLibrary(libName) }
    if (attached != 0u64) { let _ = unsafe { rtDetachForeign() } }
    rtReleaseRuntime()
    return result
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveFindCJSymbol(libName: UInt64, symName: UInt64): UInt64 {
    return loaderFindCJSymbol(libName, symName)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveUnloadCJLibrary(libName: UInt64): Int32 {
    return loaderUnloadCJLibrary(libName)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveRegisterStackInfoCallbacks(uFunc: UInt64): UInt64 {
    return apiHook(API_HOOK_REG_STACK_CB, uFunc, 0u64, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveRegisterArkVMInRuntime(vm: UInt64): UInt64 {
    return apiHook(API_HOOK_REG_ARKVM, vm, 0u64, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveCJThreadKeyCreate(keyPtr: UInt64, dtorPtr: UInt64): Int32 {
    if (!rtRetainRuntime()) {
        return RT_E_STATE
    }
    let rc = schedLiveKeyCreate(keyPtr, dtorPtr)
    rtReleaseRuntime()
    return rc
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveCJThreadSetspecific(key: UInt32, value: UInt64): Int32 {
    if (!rtRetainRuntime()) {
        return RT_E_STATE
    }
    let rc = schedLiveSetSpecific(key, value)
    rtReleaseRuntime()
    return rc
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveCJThreadGetspecific(key: UInt32): UInt64 {
    if (!rtRetainRuntime()) {
        return 0u64
    }
    let val = schedLiveGetSpecific(key)
    rtReleaseRuntime()
    return val
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveAddHandlerToSignalStack(sig: Int32, saPtr: UInt64): UInt64 {
    return schedLiveSignalAddHandler(sig, saPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveRemoveHandlerFromSignalStack(sig: Int32, fnPtr: UInt64): UInt64 {
    return schedLiveSignalRemoveHandler(sig, fnPtr)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveReleaseFreeHeap(keepBytes: UInt64): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64 || isLiveFinished(slab)) {
        return 0u64
    }
    return apiHook(API_HOOK_RELEASE_FREE_HEAP, keepBytes, 0u64, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveDemangleHandle(funcName: UInt64): UInt64 {
    return apiHook(API_HOOK_DEMANGLE, funcName, 0u64, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveDumpHeapSnapshot(fd: Int32): UInt64 {
    return apiHook(API_HOOK_DUMP_HEAP, UInt64(Int64(fd)), 0u64, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveForceFullGC(): UInt64 {
    return apiHook(API_HOOK_FORCE_GC, 0u64, 0u64, 0u64, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveEnterBlockingSyscall(): Bool {
    return apiHook(API_HOOK_BLOCKING_SYSCALL, 1u64, 0u64, 0u64, 0u64) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveExitBlockingSyscall(): UInt64 {
    return apiHook(API_HOOK_BLOCKING_SYSCALL, 0u64, 0u64, 0u64, 0u64)
}

// =============================================================================
// 6. Leaf `CompilerCalls.cpp` + `Base/LogFile.cpp` (`MRT_DumpLog`) Pure-Cangjie Exports
// =============================================================================

// Bound to `MRT_DumpLog` (`Base/LogFile.cpp:229`). Fast-exits in pure Cangjie when disabled!
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveDumpLog(message: UInt64): UInt64 {
    if (message == 0u64 || !rtApiLogFileIsEnabled(LOG_TYPE_CJTHREAD_IDX)) {
        return 0u64
    }
    return apiHook(API_HOOK_DUMP_LOG, message, 0u64, 0u64, 0u64)
}

// Bound to `MCC_SetGCThreshold` & `CJ_MCC_SetGCThreshold` (`CompilerCalls.cpp:773`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSetGCThreshold(thresholdKB: UInt64): UInt64 {
    if (thresholdKB == 0u64 || thresholdKB >= (1u64 << 54u64)) {
        let _ = apiHook(API_HOOK_LOG_ERROR, ERR_ZERO_GC_THRESHOLD, 0u64, 0u64, 0u64)
        return 0u64
    }
    let slab = apiLiveSlab()
    if (slab != 0u64) {
        atomicStoreReleaseU64(liveU64Ptr(slab + LOFF_GC_THRESHOLD_BYTES), thresholdKB * 1024u64)
    }
    zRuntimeSetGCThreshold(thresholdKB << 10u64)
    let _ = apiHook(API_HOOK_SET_GC_THRESHOLD, thresholdKB, 0u64, 0u64, 0u64)
    return 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveGetGCThresholdBytes(): UInt64 {
    let slab = apiLiveSlab()
    if (slab == 0u64) {
        return 0u64
    }
    return atomicLoadAcquireU64(liveU64Ptr(slab + LOFF_GC_THRESHOLD_BYTES))
}

// Bound to `MCC_StartCpuProfiling` / `MCC_StopCpuProfiling` (`CompilerCalls.cpp:763-771`).
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveStartCpuProfiling(): Bool {
    return apiHook(API_HOOK_CPU_PROF, 0u64, 0u64, 0u64, 0u64) != 0u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveStopCpuProfiling(fd: Int32): Bool {
    return apiHook(API_HOOK_CPU_PROF, 1u64, UInt64(Int64(fd)), 0u64, 0u64) != 0u64
}

@When[os != "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiSignalKillPal(pid: Int32, sig: Int32): UInt64 {
    let r = sysKill(pid, sig)
    return if (r.isOk()) { 0u64 } else { 1u64 }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiSignalKillPal(pid: Int32, sig: Int32): UInt64 {
    let _ = pid
    let _ = sig
    return 1u64
}

@When[os != "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiSignalRaisePal(sig: Int32): UInt64 {
    let r = sysRaise(sig)
    return if (r.isOk()) { 0u64 } else { 1u64 }
}

@When[os == "Windows"]
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
func rtApiSignalRaisePal(sig: Int32): UInt64 {
    let _ = sig
    return 1u64
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSignalKill(pid: Int32, sig: Int32): UInt64 {
    return rtApiSignalKillPal(pid, sig)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSignalRaise(sig: Int32): UInt64 {
    return rtApiSignalRaisePal(sig)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSignalRegister(sig: Int32, handler: UInt64): UInt64 {
    return apiHook(API_HOOK_SIGNAL_C_OP, 0u64, UInt64(Int64(sig)), handler, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveSignalProcMask(how: Int32, newSet: UInt64, oldSet: UInt64): Int32 {
    return Int32(apiHook(API_HOOK_SIGNAL_C_OP, 1u64, UInt64(Int64(how)), newSet, oldSet))
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveAddSignalHandler(sig: Int32, saPtr: UInt64): UInt64 {
    return apiHook(API_HOOK_SIGNAL_C_OP, 2u64, UInt64(Int64(sig)), saPtr, 0u64)
}

@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func rtApiLiveRemoveSignalHandler(sig: Int32, fnPtr: UInt64): UInt64 {
    return apiHook(API_HOOK_SIGNAL_C_OP, 3u64, UInt64(Int64(sig)), fnPtr, 0u64)
}
