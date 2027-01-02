// Scheduler hooks, shared state, error codes and manager initialization.

package rt_sched

@When[os != "macOS" && os != "iOS"]
import rt_asm.asmSchedHookCall as schedPlatformHook
@When[os == "macOS" || os == "iOS"]
import rt_asm.asmSchedHookCall
import rt_asm.asmCallFn3
@When[os == "macOS" || os == "iOS"]
import rt_sys.{sysThreadSelf, sysThreadJoin, DarwinSigaction, sysSigaction, sysSigprocmask}
import rt_sys.sysHostPageSize
import rt_mem.{
    rawWriteU64,
    rawMemSet,
    atomicStoreU32 as memStU32,
    atomicStoreU64 as memStU64,
    atomicFetchAddU64 as memAddU64
}

// Operation numbers shared with asmSchedHookCall and the worker hooks.

public const SCHED_HOOK_GET_TLS: UInt64 = 0u64
public const SCHED_HOOK_SET_CJ_PROC_FLAG: UInt64 = 1u64
public const SCHED_HOOK_REGISTER_MARK_FLUSH: UInt64 = 2u64
public const SCHED_HOOK_CONSTRUCT_MUTATOR: UInt64 = 3u64
public const SCHED_HOOK_SET_MUTATOR_DISPATCH: UInt64 = 4u64
public const SCHED_HOOK_SET_MUTATOR: UInt64 = 5u64
public const SCHED_HOOK_PREPARED_TO_PARK: UInt64 = 6u64
public const SCHED_HOOK_PREPARED_TO_RUN: UInt64 = 7u64
public const SCHED_HOOK_BIND_UNCOLORED_COLOR: UInt64 = 8u64
public const SCHED_HOOK_NOTIFY_READY: UInt64 = 9u64
public const SCHED_HOOK_CREATE_SUB_SCHED: UInt64 = 10u64
public const SCHED_HOOK_INSTALL_ALT_STACK: UInt64 = 11u64
public const SCHED_HOOK_PTHREAD_CREATE: UInt64 = 12u64
public const SCHED_HOOK_PTHREAD_JOIN: UInt64 = 13u64
public const SCHED_HOOK_PTHREAD_SELF: UInt64 = 14u64
public const SCHED_HOOK_GET_NPROCS: UInt64 = 15u64
public const SCHED_HOOK_SIG_HANDLE_PLATFORM: UInt64 = 16u64
public const SCHED_HOOK_SIG_PRINT_STACK: UInt64 = 17u64
public const SCHED_HOOK_SIG_LIBC_ACTION: UInt64 = 18u64
public const SCHED_HOOK_SIG_LIBC_PROCMASK: UInt64 = 19u64
public const SCHED_HOOK_SIG_ENTER_SAFE: UInt64 = 20u64
public const SCHED_HOOK_SIG_LEAVE_SAFE: UInt64 = 21u64
public const SCHED_HOOK_RUN_CJ_TASK: UInt64 = 22u64
public const SCHED_HOOK_GET_TASK_RET: UInt64 = 23u64
public const SCHED_HOOK_READ_ERRNO: UInt64 = 24u64
public const SCHED_HOOK_WRITE_ERRNO: UInt64 = 25u64
public const SCHED_HOOK_ABORT: UInt64 = 26u64
public const SCHED_HOOK_SYSCALL_LIBC: UInt64 = 29u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func rtHook(op: UInt64, a0: UInt64, a1: UInt64, a2: UInt64, a3: UInt64): UInt64 {
    if (g_createWorker != 0u64 && op == SCHED_HOOK_PTHREAD_CREATE) {
        return asmCallFn3(g_createWorker, a0, a2, a3)
    }
    // The standalone watermark hook table does not join native workers.
    // Pair each create with the same carrier backend before reclamation.
    if (g_workerHook != 0u64) {
        if (op == SCHED_HOOK_PTHREAD_JOIN) { return workerCall(MN_JOIN, a0, 0u64) }
        if (op == SCHED_HOOK_PTHREAD_SELF) { return workerCall(MN_SELF, 0u64, 0u64) }
    }
    return schedPlatformHook(op, a0, a1, a2, a3)
}

@When[os == "macOS" || os == "iOS"]
@FastNative
foreign func __error(): CPointer<Int32>

// The ZGC watermark table only provides the construction hook. Keep native thread
// identity distinct from the numeric thread ID, and preserve errno even
// when SyscallExit resumes a CJThread on another pthread.
@When[os == "macOS" || os == "iOS"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedPlatformHook(op: UInt64, a: UInt64, b: UInt64, c: UInt64, d: UInt64): UInt64 {
    if (g_workerHook == 0u64) { return asmSchedHookCall(op, a, b, c, d) }
    if (op == SCHED_HOOK_PTHREAD_SELF) { return sysThreadSelf() }
    if (op == SCHED_HOOK_PTHREAD_JOIN) { return UInt64(sysThreadJoin(a, CPointer<UInt64>()).errno()) }
    if (op == SCHED_HOOK_READ_ERRNO) { return unsafe { UInt64(__error().read()) } }
    if (op == SCHED_HOOK_WRITE_ERRNO) { unsafe { __error().write(Int32(a)) }; return 0u64 }
    if (op == SCHED_HOOK_SIG_LIBC_ACTION) {
        let res = sysSigaction(Int32(a), CPointer<DarwinSigaction>(u64ToU8Ptr(b)),
            CPointer<DarwinSigaction>(u64ToU8Ptr(c)))
        return if (res.isOk()) { 0u64 } else { !0u64 }
    }
    if (op == SCHED_HOOK_SIG_LIBC_PROCMASK) {
        let res = sysSigprocmask(Int32(a), u64ToU32Ptr(b), u64ToU32Ptr(c))
        return if (res.isOk()) { 0u64 } else { !0u64 }
    }
    if (op == SCHED_HOOK_SIG_ENTER_SAFE) { return workerCall(MN_ENTER_SAFE, 0u64, 0u64) }
    if (op == SCHED_HOOK_SIG_LEAVE_SAFE) { return workerCall(MN_LEAVE_SAFE, a, 0u64) }
    return asmSchedHookCall(op, a, b, c, d)
}

// ABI-Exact Exported Global Storage (`.bss` / `.data`, zero init hooks)

@C
public struct SchedManagerAbiBuf {
    public var words: VArray<UInt64, $88> = VArray<UInt64, $88>(repeat: 0u64) // 704 bytes == sizeof(ScheduleManager)
}

@C
public struct CJThreadKeysAbiBuf {
    public var words: VArray<UInt64, $10> = VArray<UInt64, $10>(repeat: 0u64) // 80 bytes
}

// Exported via --defsym as CJ_GScheduleManager, CJ_GGetTlsFunc, CJ_GPageSize, etc.
public var g_schedManagerAbi: SchedManagerAbiBuf = SchedManagerAbiBuf()
public var g_getTlsFunc: UInt64 = 0u64
// When non-zero and equal to `g_getTlsFunc`, `schedGetTls` reads the Linux
// initial-exec carrier TLS slot directly instead of invoking `asmCallFn3`.
var g_nativeCarrierTlsFn: UInt64 = 0u64
// Literal initializers keep every non-zero global in `.data` under `--freestanding`
// (non-literal `const` refs or expressions are lowered to pruned package init funcs and zeroed in `.bss`).
// These page sizes are fallbacks. ensureMgr replaces them with the host's before any stack is allocated.
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public var g_pageSize: UInt64 = 16384u64
@When[(os != "macOS" && os != "iOS") || arch != "aarch64"]
public var g_pageSize: UInt64 = 4096u64
public var g_cjthreadStackReservedSize: UInt64 = 4096u64
public var g_cjthreadStackReservedState: UInt64 = 8192u64
public var g_cjthreadKeysAbi: CJThreadKeysAbiBuf = CJThreadKeysAbiBuf()
var g_cjthreadKeysLock: UInt32 = 0u32
public var g_logFunc: UInt64 = 0u64
public var g_logEnable: UInt64 = 0u64
public var g_logLevel: UInt64 = 3u64
public var g_tryExitFlag: UInt64 = 0u64

// Heap-less control state pointers (lazily initialized on first ScheduleNew / init)
public var g_schedLiveActive: UInt64 = 0u64
public var g_schedMgrPtr: UInt64 = 0u64
public var g_schedExitEpoch: UInt32 = 0u32
// C++ `schdThread.threadExit`: 1 = carriers return from their entry context
// (ScheduleStopOutside), 0 = carriers park until the process exits (ScheduleStop).
public var g_schedThreadExit: UInt32 = 1u32
public var g_schedParkWord: UInt32 = 0u32
public var g_schmonSleepWord: UInt32 = 0u32
public var g_schmonThreadId: UInt64 = 0u64

// Opt-in slab/stack fill harness (`CJCJ_POISON_SLAB=1`): zero overhead when 0.
public var g_schedPoisonSlab: UInt64 = 0u64
public var g_schedPoisonBytesTotal: UInt64 = 0u64
public var g_schedPoisonEvents: UInt64 = 0u64
const SCHED_POISON_BYTE: UInt8 = 0xA5u8

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetPoisonSlab(enabled: UInt64): Unit {
    g_schedPoisonSlab = enabled
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedPoisonRange(addr: UInt64, bytes: UInt64): Unit {
    if (addr == 0u64 || bytes == 0u64) { return }
    rawMemSet(addr, SCHED_POISON_BYTE, bytes)
    let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_schedPoisonBytesTotal) }, bytes)
    let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_schedPoisonEvents) }, 1u64)
}

// Constants & Error Codes (matching schedule.h, waitqueue.h, sema.h)

public const SCHD_TYPE_DEFAULT: Int32 = 0i32
public const SCHD_TYPE_FOREIGN: Int32 = 1i32
public const SCHD_TYPE_UI: Int32 = 2i32
public const SCHD_TYPE_EXCLUSIVE: Int32 = 3i32

public const SCHD_STATE_INIT: UInt32 = 0u32
const CARRIER_SCHEDULE: UInt64 = 256u64
public const SCHD_STATE_RUNNING: UInt32 = 1u32
public const SCHD_STATE_EXITING: UInt32 = 2u32
public const SCHD_STATE_SUSPENDING: UInt32 = 3u32
public const SCHD_STATE_WAITING: UInt32 = 4u32
public const SCHD_STATE_EXITED: UInt32 = 5u32

public const PROC_STATE_IDLE: UInt32 = 0u32
public const PROC_STATE_RUNNING: UInt32 = 1u32
public const PROC_STATE_EXITING: UInt32 = 2u32
public const PROC_STATE_SYSCALL: UInt32 = 3u32

public const THR_STATE_INIT: UInt32 = 0u32
public const THR_STATE_RUNNING: UInt32 = 1u32
public const THR_STATE_PRE_SLEEP: UInt32 = 2u32
public const THR_STATE_SLEEP: UInt32 = 3u32

public const SCHD_HOOK_STOP: UInt32 = 0u32
public const SCHD_HOOK_CREATE_MUTATOR: UInt32 = 1u32
public const SCHD_HOOK_DESTROY_MUTATOR: UInt32 = 2u32
public const SCHD_HOOK_PREEMPT_REQ: UInt32 = 3u32
public const SCHD_HOOK_COUNT: UInt32 = 4u32

public const PREEMPT_DO_FLAG: UInt64 = 0xFFFFFFFFFFFFFFFFu64
public const CJTHREAD_KEYS_MAX: UInt32 = 9u32
public const CJTHREAD_NAME_SIZE: UInt64 = 32u64
public const COARGS_SIZE_MAX: UInt64 = 40u64

public const ERRNO_SCHD_ATTR_INVALID: Int32 = 0x10040000i32
public const ERRNO_SCHD_INIT_FAILED: Int32 = 0x10040001i32
public const ERRNO_SCHD_MALLOC_FAILED: Int32 = 0x10040002i32
public const ERRNO_SCHD_UNINITED: Int32 = 0x10040005i32
public const ERRNO_SCHD_HOOK_REGISTED: Int32 = 0x10040006i32
public const ERRNO_SCHD_IS_RUNNING: Int32 = 0x10040007i32
public const ERRNO_SCHD_HOOK_INVALID: Int32 = 0x10040008i32
public const ERRNO_SCHD_INVALID: Int32 = 0x10040009i32
public const ERRNO_SCHD_CJTHREAD_NULL: Int32 = 0x10040205i32
public const ERRNO_SCHD_CJTHREAD_KEY_FULL: Int32 = 0x10040201i32
public const ERRNO_SCHD_CJTHREAD_KEY_INVALID: Int32 = 0x10040202i32
public const ERRNO_SCHD_CJTHREAD_ARG_INVALID: Int32 = 0x10040203i32
public const ERRNO_SCHD_PREEMPT_CNT_INVALID: Int32 = 0x10040209i32

public const ERRNO_WQ_DOESNT_EXIST: Int32 = 0x100d0001i32
public const ERRNO_WQ_IS_EMPTY: Int32 = 0x100d0003i32
public const ERRNO_WQ_CALLBACK_TRUE: Int32 = 0x100d0004i32
public const ERRNO_WQ_MALLOC_FAILED: Int32 = 0x100d0005i32
public const ERRNO_WQ_DURATION_INVALID: Int32 = 0x100d0007i32
public const ERRNO_WQ_MAX_NUM: Int32 = 0x100d0008i32
public const WAIT_QUEUE_TIMEOUT_ERR: Int32 = 0x100d1000i32

public const ERRNO_SEMA_DOESNT_EXIST: Int32 = 0x100e0001i32
public const ERRNO_SEMA_OVERFLOW: Int32 = 0x100e0002i32
public const ERRNO_SEMA_ARG_INVALID: Int32 = 0x100e0003i32

const LLONG_MAX_I64: Int64 = 0x7FFF_FFFF_FFFF_FFFFi64

// Scheduler Activation Flag & Manager Init

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func schedLiveSetActive(active: UInt64): UInt64 {
    g_schedLiveActive = active
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func schedLiveIsActive(): Bool {
    return g_schedLiveActive != 0u64
}

// Slabs are laid out on 64 KiB boundaries, so a larger page cannot be protected separately.
const PAGE_SIZE_MIN: UInt64 = 4096u64
const PAGE_SIZE_MAX: UInt64 = 65536u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func checkedPageSize(reported: UInt64, fallback: UInt64): UInt64 {
    let supported = reported >= PAGE_SIZE_MIN && reported <= PAGE_SIZE_MAX && (reported & (reported - 1u64)) == 0u64
    return if (supported) { reported } else { fallback }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ensureMgr(): UInt64 {
    var mgr = g_schedMgrPtr
    if (mgr != 0u64) {
        return mgr
    }
    let (aligned, base) = schedCallocAligned(MGR_TOTAL_ALLOC, 128u64)
    if (aligned == 0u64) {
        return 0u64
    }
    mgr = aligned
    g_pageSize = checkedPageSize(sysHostPageSize(), g_pageSize)
    rawWriteU64(mgr + MGR_OFF_ALLOC_BASE, base)
    dlInit(mgr + MGR_OFF_ALL_SCH_PREV)
    var i = 0u64
    while (i < CJT_SHARDS) {
        dlInit(inventoryShard(mgr, i) + SHARD_LIST)
        i += 1u64
    }
    dlInit(mgr + MGR_OFF_SINGLE_PREV)
    memStU64(u64ToU64Ptr(mgr + MGR_OFF_CJT_ID_GEN), 1u64, MEMORY_ORDER_RELAXED)
    memStU32(u64ToU32Ptr(mgr + MGR_OFF_PROC_ID_GEN), 1u32, MEMORY_ORDER_RELAXED)
    g_schedMgrPtr = mgr
    return mgr
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedReservedFreeze(): UInt64 {
    var cur = g_cjthreadStackReservedState
    if ((cur & 1u64) == 0u64) {
        g_cjthreadStackReservedState = cur | 1u64
        cur = cur | 1u64
    }
    return cur >> 1u64
}
