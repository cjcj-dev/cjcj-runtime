// Live Pure-Cangjie M:N CJThread Scheduler Engine (`rt_sched/sched_live.cj`).
//
// Replaces C++ `CJThread/src/runtime/schedule/src/{schedule,processor,cjthread,
// thread,schmon,cjthread_key}.cpp`, `waitqueue.cpp`, `sema.cpp`, `syscall_impl.cpp`,
// `syscall_common.cpp`, `syscall_linux.cpp`, `log.cpp`, and `CjTimer.cpp`.
//
// Design invariants:
// - Every runtime-internal function carries `@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec`.
// - Zero heap objects, zero GC write barriers, zero C2NStubs (`@FastNative` asm/syscalls only).
// - Exact LLVM & assembly binary offsets:
//   * `CJThread.thread`  @ +0x10 (16)
//   * `CJThread.context` @ +0x18 (24; 72B x86_64, 192B aarch64)
//   * `CJThread.id`      @ +0x150 (336 x86_64) / +0x1c8 (456 aarch64)
//   * `Thread.cjthread`  @ +0x10 (16), `Thread.cjthread0` @ +0x18 (24)
//   * `CJ_GScheduleManager`: 704B global with `defaultSchedule` @ +8, `schdfdManager` @ +416.

package rt_sched

@When[os != "macOS" && os != "iOS"]
import rt_asm.asmSchedHookCall as schedPlatformHook
@When[os == "macOS" || os == "iOS"]
import rt_asm.asmSchedHookCall
import rt_asm.{
    cjTrap,
    asmCallFn3,
    asmCpuPause,
    asmCpuTicks,
    asmReadSp,
    asmReadFp
}
import rt_sys.{
    VMEM_PROT_NONE,
    VMEM_PROT_RW,
    VMEM_MAP_PRIVATE,
    VMEM_MAP_ANONYMOUS,
    VMEM_MADV_NOHUGEPAGE,
    vmemCommitAnon,
    vmemRelease,
    sysMmap,
    sysMunmap,
    sysMprotect,
    sysMadvise,
    sysGetTid,
    sysCarrierTls,
    sysCarrierTid,
    sysSchedYield,
    sysFutexWaitRelNanos,
    sysFutexWakeAddr
}
@When[os != "macOS" && os != "iOS"]
import rt_sys.{VMEM_MAP_NORESERVE, VMEM_MADV_DONTNEED as STACK_DISCARD}
@When[os == "macOS" || os == "iOS"]
import rt_sys.{
    VMEM_MADV_FREE as STACK_DISCARD, sysThreadSelf, sysThreadJoin,
    DarwinSigaction, sysSigaction, sysSigprocmask
}
@When[os == "Windows"]
import rt_asm.asmTlsBase
import rt_mem.{
    rawReadU8,
    rawWriteU8,
    rawReadU32,
    rawWriteU32,
    rawReadU64,
    rawWriteU64,
    rawMemZero,
    rawMemSet,
    rawMemCopy,
    atomicLoadU32 as memLdU32,
    atomicStoreU32 as memStU32,
    atomicCasValU32 as memCasU32,
    atomicFetchOrU32, atomicFetchAndU32,
    atomicFetchAddU32 as memAddU32,
    atomicFetchSubU32 as memSubU32,
    atomicLoadU64 as memLdU64,
    atomicStoreU64 as memStU64,
    atomicCasValU64 as memCasU64,
    atomicExchangeU64 as memXchgU64,
    atomicFetchAddU64 as memAddU64,
    atomicFetchSubU64 as memSubU64
}

// =============================================================================
// 1. Standard C Allocator Bindings (allowed in cjcj_selfhost_merged.o)
// =============================================================================

@FastNative
foreign func calloc(nmemb: UIntNative, size: UIntNative): CPointer<UInt8>

@FastNative
foreign func free(ptr: CPointer<UInt8>): Unit

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCalloc(bytes: UInt64): UInt64 {
    let p = unsafe { calloc(UIntNative(1u64), UIntNative(bytes)) }
    return UInt64(p.toUIntNative())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCallocAligned(bytes: UInt64, alignment: UInt64): (UInt64, UInt64) {
    if (bytes == 0u64 || alignment == 0u64 || bytes > !0u64 - (alignment - 1u64)) { return (0u64, 0u64) }
    let base = schedCalloc(bytes + alignment - 1u64)
    if (base == 0u64) { return (0u64, 0u64) }
    let aligned = (base + alignment - 1u64) & !(alignment - 1u64)
    return (aligned, base)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedFree(addr: UInt64): Unit {
    if (addr != 0u64) {
        let zero = CPointer<UInt8>()
        unsafe { free(zero + Int64(addr)) }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func u64ToU32Ptr(addr: UInt64): CPointer<UInt32> {
    let zero = CPointer<UInt8>()
    return CPointer<UInt32>(unsafe { zero + Int64(addr) })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func u64ToU64Ptr(addr: UInt64): CPointer<UInt64> {
    let zero = CPointer<UInt8>()
    return CPointer<UInt64>(unsafe { zero + Int64(addr) })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func u64ToU8Ptr(addr: UInt64): CPointer<UInt8> {
    let zero = CPointer<UInt8>()
    return unsafe { zero + Int64(addr) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func u64ToUnitPtr(addr: UInt64): CPointer<Unit> {
    let zero = CPointer<UInt8>()
    return CPointer<Unit>(unsafe { zero + Int64(addr) })
}

// =============================================================================
// 2. Runtime Hook Indices (`g_schedHooks` installed by C++ bridge at startup)
// =============================================================================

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
public const SCHED_HOOK_PTHREAD_MUTEX_INIT: UInt64 = 27u64
public const SCHED_HOOK_PTHREAD_MUTEX_DESTROY: UInt64 = 28u64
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

// =============================================================================
// 3. ABI-Exact Exported Global Storage (`.bss` / `.data`, zero init hooks)
// =============================================================================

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
// Literal initializers keep every non-zero global in `.data` under `--freestanding`
// (non-literal `const` refs or expressions are lowered to pruned package init funcs and zeroed in `.bss`).
@When[(os == "macOS" || os == "iOS") && arch == "aarch64"]
public var g_pageSize: UInt64 = 16384u64
@When[(os != "macOS" && os != "iOS") || arch != "aarch64"]
public var g_pageSize: UInt64 = 4096u64
public var g_cjthreadStackReservedSize: UInt64 = 4096u64
public var g_cjthreadStackReservedState: UInt64 = 8192u64
public var g_cjthreadKeysAbi: CJThreadKeysAbiBuf = CJThreadKeysAbiBuf()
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

// =============================================================================
// 4. Constants & Error Codes (matching schedule.h, waitqueue.h, sema.h)
// =============================================================================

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

// =============================================================================
// 5. Internal Raw Spinlock & Counting Futex Semaphore (Zero libc)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func spinLockAddr(lockAddr: UInt64): Unit {
    let p = u64ToU32Ptr(lockAddr)
    if (memLdU32(p, MEMORY_ORDER_RELAXED) == 0u32 && memCasU32(p, 0u32, 1u32) == 0u32) {
        return
    }
    var spins: UInt32 = 0u32
    while (true) {
        if (memLdU32(p, MEMORY_ORDER_RELAXED) == 0u32 && memCasU32(p, 0u32, 1u32) == 0u32) {
            return
        }
        if (spins < 1024u32) {
            asmCpuPause()
            spins = spins + 1u32
        } else {
            sysSchedYield()
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func spinTryLockAddr(lockAddr: UInt64): Bool {
    let p = u64ToU32Ptr(lockAddr)
    if (memLdU32(p, MEMORY_ORDER_RELAXED) != 0u32) {
        return false
    }
    return memCasU32(p, 0u32, 1u32) == 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func spinUnlockAddr(lockAddr: UInt64): Unit {
    memStU32(u64ToU32Ptr(lockAddr), 0u32, MEMORY_ORDER_RELEASE)
}

// Each carrier has one waiter. Only an empty semaphore can be marked
// sleeping. The first post replaces that marker with a durable permit.
const SEM_SLEEPING: UInt32 = 0x8000_0000u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func futexSemPost(semAddr: UInt64): Unit {
    let p = u64ToU32Ptr(semAddr)
    while (true) {
        let cur = memLdU32(p, MEMORY_ORDER_ACQUIRE)
        let next = if (cur == SEM_SLEEPING) { 1u32 } else { cur + 1u32 }
        if (memCasU32(p, cur, next) == cur) {
            if (cur == SEM_SLEEPING) { let _ = sysFutexWakeAddr(semAddr, 1i32) }
            return
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func futexSemWait(semAddr: UInt64): Unit {
    let p = u64ToU32Ptr(semAddr)
    while (true) {
        let cur = memLdU32(p, MEMORY_ORDER_ACQUIRE)
        if (cur == 0u32) {
            if (memCasU32(p, 0u32, SEM_SLEEPING) != 0u32) { continue }
        } else if (cur != SEM_SLEEPING) {
            if (memCasU32(p, cur, cur - 1u32) == cur) { return }
            continue
        }
        // A racing post changes the expected word before the kernel can
        // park us. On EINTR/spurious return retry against the same marker.
        let token = workerCall(MN_ENTER_SAFE, 0u64, 0u64)
        let _ = sysFutexWaitRelNanos(semAddr, SEM_SLEEPING, 0u64)
        let _ = workerCall(MN_LEAVE_SAFE, token, 0u64)
    }
}

// =============================================================================
// 6. Exact Layout Offsets for CJThread, Thread, Processor, Schedule, Manager
// =============================================================================

// GlobalAsm.cmake binds the marked byte offsets to assembler constants.
// The x64 scheduler record stops before CjContextX64.reserved.
@When[arch == "x86_64" && os != "Windows"]
public const CJT_CTX_SIZE: UInt64 = 72u64 // asm: X64_CTX_SIZE
@When[arch == "x86_64" && os == "Windows"]
public const CJT_CTX_SIZE: UInt64 = 272u64 // asm: WIN64_CTX_SIZE
@When[arch == "aarch64"]
public const CJT_CTX_SIZE: UInt64 = 192u64 // asm: A64_CTX_SIZE

// CJThread control block offsets (total allocated = CJT_STRUCT_SIZE + COARGS_SIZE_MAX):
const CJT_OFF_SCHD_PREV: UInt64 = 0u64
const CJT_OFF_SCHD_NEXT: UInt64 = 8u64
const CJT_OFF_THREAD: UInt64 = 16u64 // asm: CJT_OFF_THREAD
public const CJT_OFF_CONTEXT: UInt64 = 24u64 // asm: CJT_OFF_CONTEXT
@When[arch == "x86_64"]
const CJT_CTX_PC_OFF: UInt64 = CJT_OFF_CONTEXT + 0x18u64 // asm: X64_CTX_RIP
@When[arch == "x86_64"]
public const CJT_CTX_FP_OFF: UInt64 = CJT_OFF_CONTEXT + 0x08u64 // asm: X64_CTX_RBP

@When[arch == "aarch64"]
const CJT_CTX_PC_OFF: UInt64 = CJT_OFF_CONTEXT + 0x68u64 // asm: A64_CTX_PC
@When[arch == "aarch64"]
public const CJT_CTX_FP_OFF: UInt64 = CJT_OFF_CONTEXT + 0x58u64 // asm: A64_CTX_X29_FP

const CJT_BASE: UInt64 = CJT_OFF_CONTEXT + CJT_CTX_SIZE     // 96 on x86_64, 216 on aarch64
public const CJT_OFF_STATE: UInt64 = CJT_BASE + 0u64     // UInt32 atomic
public const CJT_OFF_ARG_SIZE: UInt64 = CJT_BASE + 4u64  // UInt32
const CJT_OFF_MUTATOR: UInt64 = CJT_BASE + 8u64
const CJT_OFF_SCHEDULE: UInt64 = CJT_BASE + 16u64
public const CJT_OFF_ALL_PREV: UInt64 = CJT_BASE + 24u64
const CJT_OFF_ALL_NEXT: UInt64 = CJT_BASE + 32u64
// Stack fields (embedded CJThreadStack, 96 bytes):
const CJT_OFF_STACK: UInt64 = CJT_BASE + 40u64
const CJT_OFF_STK_PROTECT: UInt64 = CJT_OFF_STACK + 0u64
const CJT_OFF_STK_TOTAL: UInt64 = CJT_OFF_STACK + 8u64
public const CJT_OFF_STK_TOP: UInt64 = CJT_OFF_STACK + 16u64
const CJT_OFF_STK_GUARD: UInt64 = CJT_OFF_STACK + 24u64
public const CJT_OFF_STK_BASE: UInt64 = CJT_OFF_STACK + 32u64
const CJT_OFF_STK_SIZE: UInt64 = CJT_OFF_STACK + 40u64
const CJT_OFF_STK_CJBASE: UInt64 = CJT_OFF_STACK + 48u64
const CJT_OFF_STK_RESV: UInt64 = CJT_OFF_STACK + 56u64
const CJT_OFF_STK_RESV_SZ: UInt64 = CJT_OFF_STACK + 64u64
const CJT_OFF_STK_INIT_SZ: UInt64 = CJT_OFF_STACK + 72u64
const CJT_OFF_STK_SLAB: UInt64 = CJT_OFF_STACK + 80u64
const CJT_OFF_STK_GROW_CNT: UInt64 = CJT_OFF_STACK + 88u64
const CJT_OFF_STK_EXPANDED: UInt64 = CJT_OFF_STACK + 92u64
// Fields after stack (CJT_BASE + 136..239 -> 104 bytes before id @ CJT_BASE + 240):
const CJT_OFF_FUNC: UInt64 = CJT_BASE + 136u64
public const CJT_OFF_ARG_START: UInt64 = CJT_BASE + 144u64
const CJT_OFF_BOUND_THR: UInt64 = CJT_BASE + 152u64
const CJT_OFF_PARKED_MUT: UInt64 = CJT_BASE + 160u64
const CJT_OFF_POLL_OWNER: UInt64 = CJT_BASE + 168u64
const CJT_OFF_ROOT_COLOR: UInt64 = CJT_BASE + 176u64 // atomic UInt64
public const CJT_OFF_ROOT_LOCK: UInt64 = CJT_BASE + 184u64  // UInt32 spinlock
const CJT_OFF_PREEMPT_OFF: UInt64 = CJT_BASE + 188u64
const CJT_OFF_RESULT: UInt64 = CJT_BASE + 192u64     // Int32
const CJT_OFF_FLAGS: UInt64 = CJT_BASE + 196u64      // bit0=isThread0, bit1=awaitingFirstDispatch, bit2=isLua
const CJT_OFF_CREATOR_LN: UInt64 = CJT_BASE + 200u64
const CJT_OFF_CREATOR_PC: UInt64 = CJT_BASE + 208u64
const CJT_OFF_CREATOR_FD: UInt64 = CJT_BASE + 216u64
// ABI-fixed: the socket code linked into programs stores its error code through
// the C++ `CJThread::coErrno` (cjthread.h asserts the offset). Keep it unshared.
const CJT_OFF_CO_ERRNO: UInt64 = CJT_BASE + 228u64   // Int32
const CJT_OFF_CREATOR_FLG: UInt64 = CJT_BASE + 232u64
// ABI-FIXED `id`: CJT_BASE + 240 == 336 (0x150) on x86_64, 456 (0x1c8) on aarch64!
const CJT_OFF_ID: UInt64 = CJT_BASE + 240u64
// Tail fields after `id` (CJT_BASE + 248..):
const CJT_OFF_NAME: UInt64 = CJT_BASE + 248u64       // 32 bytes
const CJT_OFF_LOCAL_DATA: UInt64 = CJT_BASE + 280u64 // 9 * 8 = 72 bytes
const CJT_OFF_SINGLE_PREV: UInt64 = CJT_BASE + 352u64
const CJT_OFF_SINGLE_NEXT: UInt64 = CJT_BASE + 360u64
const CJT_OFF_ARG_BUF: UInt64 = CJT_BASE + 368u64    // COARGS_SIZE_MAX = 40 bytes
const CJT_TOTAL_ALLOC: UInt64 = CJT_OFF_ARG_BUF + COARGS_SIZE_MAX

const CJT_FLAG_THREAD0: UInt32 = 1u32
const CJT_FLAG_AWAITING_FIRST: UInt32 = 2u32
const CJT_FLAG_IS_LUA: UInt32 = 4u32

// OS Carrier `Thread` offsets (matching `THREAD_CJTHREAD_OFFSET = 0x10`,
// `THREAD_CJTHREAD0_OFFSET = 0x18`, `THREAD_PROCESSOR_OFFSET = 0x38` in ExclusiveScope.S):
const THR_OFF_LINK_PREV: UInt64 = 0u64
const THR_OFF_LINK_NEXT: UInt64 = 8u64
const THR_OFF_CJTHREAD: UInt64 = 16u64 // asm: THR_OFF_CJTHREAD
const THR_OFF_CJTHREAD0: UInt64 = 24u64 // asm: THR_OFF_CJTHREAD0
const THR_OFF_OLD_PROC: UInt64 = 32u64            // 0x20
const THR_OFF_NEXT_PROC: UInt64 = 40u64           // 0x28
const THR_OFF_BOUND_CJT: UInt64 = 48u64           // 0x30
public const THR_OFF_PROCESSOR: UInt64 = 56u64 // asm: THR_OFF_PROCESSOR
const THR_OFF_ALL_PREV: UInt64 = 64u64
const THR_OFF_ALL_NEXT: UInt64 = 72u64
const THR_OFF_OS_THREAD: UInt64 = 80u64           // pthread_t
const THR_OFF_TID: UInt64 = 88u64                 // Linux tid
const THR_OFF_PREEMPT_FLAG: UInt64 = 96u64        // UInt64* (&tlData->preemptFlag)
const THR_OFF_PREEMPT_REQ: UInt64 = 104u64        // UInt64* (&tlData->protectAddr or polling)
const THR_OFF_STATE: UInt64 = 112u64              // UInt32 atomic
const THR_OFF_SEM: UInt64 = 116u64                // UInt32 futex semaphore
const THR_OFF_SEARCHING: UInt64 = 120u64          // UInt32
const THR_OFF_EXIT_BLOCKED: UInt64 = 124u64       // UInt32
public const THR_OFF_CONTEXT: UInt64 = 128u64     // CJT_CTX_SIZE (72 SysV x64, 272 Win64, 192 AArch64)
// Only the owning OS thread accesses these slots. A Processor can migrate.
const THR_IO_FN = THR_OFF_CONTEXT + CJT_CTX_SIZE + 16u64
const THR_IO_STATE = THR_IO_FN + 8u64
// Keep the ready batch on its issuer until publication. Clearing 4 KiB on
// every nextRunnable call is expensive even on the no-I/O fast path.
const THR_POLL_READY = THR_IO_STATE + 8u64
const THR_RAND = THR_POLL_READY + 512u64 * 8u64
const THR_TOTAL_ALLOC: UInt64 = THR_RAND + 8u64

// Private Processor layout padded to 128-byte cache lines (Apple Silicon 128B lines
// & x86 2x64B spatial prefetchers). Read-mostly identity, hot runnext, P-local state,
// cross-P handoff/idle links, cross-P slab reclaim, and Chase-Lev deque head/tail each
// occupy distinct 128-byte cache lines.
const PROC_OFF_ID: UInt64 = 0u64                  // UInt32 (line 0: read-mostly)
const PROC_OFF_INDEX: UInt64 = 4u64               // schedule-relative, unlike global processor id
const PROC_OFF_SCHEDULE: UInt64 = 8u64

const PROC_OFF_RUNNEXT: UInt64 = 128u64           // UInt64 atomic (line 1: own 128B line)
const PROC_OFF_CJT_NEXT: UInt64 = PROC_OFF_RUNNEXT // legacy source alias

const PROC_OFF_STATE: UInt64 = 256u64             // UInt32 atomic (line 2: own 128B line)
const PROC_OFF_THREAD: UInt64 = 264u64
const PROC_OFF_PARRAY0: UInt64 = 272u64           // KEY_TIMER = 0
const PROC_OFF_PARRAY1: UInt64 = 280u64
const PROC_OFF_PARRAY2: UInt64 = 288u64
const PROC_OFF_PARRAY3: UInt64 = 296u64
const PROC_OFF_LAST_SCHED_CNT: UInt64 = 304u64
const PROC_OFF_LAST_TIME: UInt64 = 312u64

const PROC_OFF_FNUM: UInt64 = 384u64              // UInt32 (line 3: P-local freelist & counters)
const PROC_OFF_STEAL_CUR: UInt64 = 388u64         // UInt32
const PROC_OFF_FHEAD_PREV: UInt64 = 392u64
const PROC_OFF_FHEAD_NEXT: UInt64 = 400u64
const PROC_OFF_NEXT_TID: UInt64 = 408u64
const PROC_OFF_END_TID: UInt64 = 416u64
const PROC_OFF_SCHED_CNT: UInt64 = 424u64
const PROC_DIRECT = 432u64

const PROC_OFF_HANDOFFS: UInt64 = 512u64          // UInt64 atomic (line 4: cross-P handoff/idle)
const PROC_OFF_IDLE_NEXT = 520u64

const PROC_OFF_SLAB_LOCK = 640u64                 // line 5: own 128B line for cross-P slab reclaim
const PROC_OFF_SLAB_LIST = 648u64
const PROC_OFF_SPARES = 664u64
const PROC_OFF_CACHE_SLABS = 668u64

const PROC_OFF_DEQUE: UInt64 = 768u64             // 384B: WorkStealDeque (3 x 128B aligned blocks)
const PROC_RUNQ_CAP = 512u64

const PROC_OFF_DEQUE_BUF: UInt64 = 1152u64        // holds a full two-direction epoll batch (4096B = 32 x 128B)
const PROC_TOTAL_SIZE = PROC_OFF_DEQUE_BUF + PROC_RUNQ_CAP * 8u64

// `Schedule` offsets (read-mostly config, hot atomics, locks, and idle/timer bitmaps
// isolated on distinct 128-byte cache lines):
const SCH_OFF_STATE: UInt64 = 0u64                // UInt32 atomic (line 0: read-mostly config & ptrs)
const SCH_OFF_TYPE: UInt64 = 4u64                 // Int32
const SCH_OFF_ALL_PREV: UInt64 = 8u64
const SCH_OFF_ALL_NEXT: UInt64 = 16u64
const SCH_OFF_THREAD0: UInt64 = 24u64
const SCH_OFF_STK_SIZE: UInt64 = 32u64
const SCH_OFF_STK_PROTECT: UInt64 = 40u64         // UInt32
const SCH_OFF_STK_GROW: UInt64 = 44u64            // UInt32
const SCH_OFF_THR_STK_SIZE: UInt64 = 48u64
const SCH_OFF_PROC_NUM: UInt64 = 56u64            // UInt32
const SCH_OFF_PROC_GROUP: UInt64 = 64u64          // Processor* array
const SCH_OFF_PROC_GROUP_BASE: UInt64 = 72u64     // original aligned allocation base
const SCH_ALLOC_BASE = 80u64

const SCH_OFF_LAST_CJT: UInt64 = 128u64           // UInt64 atomic (line 1: task & preempt counters)
const SCH_OFF_CJT_NUM: UInt64 = 136u64            // UInt64 atomic
const SCH_OFF_PREEMPT_CNT: UInt64 = 144u64
const SCH_OFF_PREEMPT_SYS_CNT: UInt64 = 152u64

const SCH_OFF_THR_LOCK: UInt64 = 256u64           // UInt32 spinlock (line 2: thread pool locks)
const SCH_OFF_THR_FREE_NUM: UInt64 = 260u64       // UInt32 atomic
const SCH_OFF_THR_HEAD_PREV: UInt64 = 264u64
const SCH_OFF_THR_HEAD_NEXT: UInt64 = 272u64
const SCH_OFF_ALLTHR_LOCK: UInt64 = 280u64        // UInt32 spinlock
const SCH_OFF_ALLTHR_PREV: UInt64 = 288u64
const SCH_OFF_ALLTHR_NEXT: UInt64 = 296u64

const SCH_OFF_NP_LOCK: UInt64 = 384u64            // UInt32 spinlock (line 3: netpoll locks)
const SCH_OFF_NP_CLOSING_LOCK: UInt64 = 388u64    // UInt32 spinlock
const SCH_OFF_NP_FD: UInt64 = 392u64              // NetpollMetaData*
const SCH_OFF_NP_CLOSING_PD: UInt64 = 400u64      // SchdpollDesc*
const SCH_OFF_NOWAIT_FLAG: UInt64 = 408u64        // UInt32
const SCH_OFF_NOWAIT_NPINIT: UInt64 = 412u64      // UInt32
const SCH_OFF_NOWAIT_TIMEOUT: UInt64 = 416u64
const SCH_OFF_NOWAIT_START: UInt64 = 424u64

const SCH_IDLE_LOCK = 512u64                      // UInt32 spinlock (line 4: idle P stack)
const SCH_OFF_UNBOUND_WORKERS = 516u64
const SCH_IDLE_HEAD = 520u64
const SCH_DIRECT = 528u64
const SCH_STARTING = 532u64

const SCH_OFF_THR_SEARCH_NUM: UInt64 = 640u64     // UInt32 atomic (line 5: own 128B line)
const SCH_NEED_SPINNING = 644u64

const SCH_OFF_PROC_FREE_NUM: UInt64 = 768u64      // UInt32 atomic (line 6: own 128B line)

const SCH_WAITERS = 896u64                        // UInt32 atomic (line 7: own 128B line)

const SCH_OFF_RUNQ_LOCK: UInt64 = 1024u64         // UInt32 spinlock (line 8: own 128B line)
const SCH_OFF_RUNQ_PREV: UInt64 = 1032u64
const SCH_OFF_RUNQ_NEXT: UInt64 = 1040u64

const SCH_OFF_RUNQ_NUM: UInt64 = 1152u64          // UInt64 atomic (line 9: own 128B line)

const SCH_OFF_GFREE_LOCK: UInt64 = 1280u64        // UInt32 spinlock (line 10: own 128B line)
const SCH_OFF_GFREE_NUM: UInt64 = 1284u64         // UInt32 atomic
const SCH_OFF_GFREE_PREV: UInt64 = 1288u64
const SCH_OFF_GFREE_NEXT: UInt64 = 1296u64

const SCH_MON_WAIT = 1408u64                      // UInt32 atomic (line 11: own 128B line)
const SCH_RETRY = 1412u64

const SCH_WIDTH_LIMIT: UInt64 = 1536u64           // UInt32 atomic (line 12: own 128B line)
const SCH_WIDTH_RECOMMENDED: UInt64 = 1540u64     // UInt32 atomic
const SCH_WIDTH_PEFF: UInt64 = 1544u64            // UInt32 atomic
const SCH_WIDTH_REASON: UInt64 = 1548u64          // UInt32 atomic
const SCH_WIDTH_PHASE: UInt64 = 1552u64           // UInt32 atomic
const SCH_WIDTH_STEPS: UInt64 = 1560u64           // UInt64 atomic

// Each 32-processor group gets two dedicated 128-byte cache lines (`SCH_MASK_STRIDE = 256`):
// `IDLE_MASK` at +0 and `TIMER_MASK` at +128 so timer arm/clear never false-shares with idle P flips.
const SCH_MASKS = 1664u64
const SCH_MASK_STRIDE = 256u64
const IDLE_MASK = 0u64
const TIMER_MASK = 128u64

// Internal `SchedManagerState` (128B aligned via `schedCallocAligned`, referenced via `g_schedMgrPtr`):
const MGR_OFF_INIT: UInt64 = 0u64                 // UInt32 (line 0: cold/read-mostly state & hooks)
const MGR_OFF_SCH_LOCK: UInt64 = 4u64             // UInt32
const MGR_OFF_SINGLE_LOCK: UInt64 = 12u64         // UInt32
const MGR_OFF_DEFAULT_SCH: UInt64 = 16u64
const MGR_OFF_ALL_SCH_PREV: UInt64 = 24u64
const MGR_OFF_ALL_SCH_NEXT: UInt64 = 32u64
const MGR_OFF_SINGLE_PREV: UInt64 = 40u64
const MGR_OFF_SINGLE_NEXT: UInt64 = 48u64
const MGR_OFF_SCHDFD_MGR: UInt64 = 56u64
const MGR_OFF_HOOK_BASE: UInt64 = 64u64           // 4 * 8 = 32B (SCHD_HOOK_*)
const MGR_OFF_ALLOC_BASE: UInt64 = 96u64

const MGR_OFF_CJT_ID_GEN: UInt64 = 128u64         // UInt64 atomic (line 1: hot ID generators)
const MGR_OFF_PROC_ID_GEN: UInt64 = 136u64        // UInt32 atomic

const MGR_OFF_DESTRUCTOR_FN: UInt64 = 256u64      // line 2: runtime callbacks
const MGR_OFF_MUT_STATUS_FN: UInt64 = 264u64
const MGR_OFF_POST_TASK_FN: UInt64 = 272u64
const MGR_OFF_HIGHER_PRIO_FN: UInt64 = 280u64
const MGR_OFF_UPDATE_STK_FN: UInt64 = 288u64
const MGR_OFF_ARK_VM: UInt64 = 296u64
// Private, 128-byte cache-line spaced inventory shards. No change to CJ_GScheduleManager.
public const CJT_SHARDS = 64u64
public const SHARD_LIST = 8u64
const SHARD_COUNT = 24u64
public const MGR_SHARDS_BASE = 384u64
public const MGR_SHARD_STRIDE = 128u64
const MGR_TOTAL_ALLOC: UInt64 = MGR_SHARDS_BASE + CJT_SHARDS * MGR_SHARD_STRIDE

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func inventoryShard(mgr: UInt64, index: UInt64): UInt64 {
    return mgr + MGR_SHARDS_BASE + index * MGR_SHARD_STRIDE
}

// =============================================================================
// 7. Intrusive Doubly-Linked List Helpers (`Dulink` at `headPrev/+0, headNext/+8`)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlInit(head: UInt64): Unit {
    rawWriteU64(head, head)
    rawWriteU64(head + 8u64, head)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlIsEmpty(head: UInt64): Bool {
    return rawReadU64(head + 8u64) == head
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlPushTail(head: UInt64, node: UInt64): Unit {
    let tail = rawReadU64(head)
    rawWriteU64(node, tail)
    rawWriteU64(node + 8u64, head)
    rawWriteU64(tail + 8u64, node)
    rawWriteU64(head, node)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlPushHead(head: UInt64, node: UInt64): Unit {
    let first = rawReadU64(head + 8u64)
    rawWriteU64(node, head)
    rawWriteU64(node + 8u64, first)
    rawWriteU64(first, node)
    rawWriteU64(head + 8u64, node)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func dlRemove(node: UInt64): Unit {
    let prev = rawReadU64(node)
    let next = rawReadU64(node + 8u64)
    if (prev != 0u64 && next != 0u64) {
        rawWriteU64(prev + 8u64, next)
        rawWriteU64(next, prev)
    }
    rawWriteU64(node, node)
    rawWriteU64(node + 8u64, node)
}

// =============================================================================
// 8. Thread-Local Data (`ThreadLocalData*`) Accessors
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func schedGetTls(): UInt64 {
    let fnPtr = g_getTlsFunc
    if (fnPtr != 0u64) {
        return asmCallFn3(fnPtr, 0u64, 0u64, 0u64)
    }
    return rtHook(SCHED_HOOK_GET_TLS, 0u64, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsGetCJThread(): UInt64 {
    let tls = schedGetTls()
    if (tls == 0u64) { return 0u64 }
    return rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsSetCJThread(cjt: UInt64): Unit {
    let tls = schedGetTls()
    if (tls != 0u64) {
        rawWriteU64(tls + UInt64(TLD_CJTHREAD_OFFSET), cjt)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsCJThreadSlotAddr(): UInt64 {
    let tls = schedGetTls()
    return tls + UInt64(TLD_CJTHREAD_OFFSET)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsGetSchedule(): UInt64 {
    let tls = schedGetTls()
    if (tls == 0u64) { return 0u64 }
    let schedule = rawReadU64(tls + UInt64(TLD_SCHEDULE_OFFSET))
    // A standalone carrier publishes only the native Schedule prefix. It
    // does not own a cooperative scheduler or any of its internal queues.
    return if (schedule == tls + CARRIER_SCHEDULE) { 0u64 } else { schedule }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsSetSchedule(sch: UInt64): Unit {
    let tls = schedGetTls()
    if (tls != 0u64) {
        rawWriteU64(tls + UInt64(TLD_SCHEDULE_OFFSET), sch)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsSetProtectAddr(addr: UInt64): Unit {
    let tls = schedGetTls()
    if (tls != 0u64) {
        rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), addr)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsGetPreemptFlag(): UInt64 {
    let tls = schedGetTls()
    if (tls == 0u64) { return 0u64 }
    return memLdU64(u64ToU64Ptr(tls + UInt64(TLD_PREEMPT_FLAG_OFFSET)), MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func tlsSetPreemptFlag(v: UInt64): Unit {
    let tls = schedGetTls()
    if (tls != 0u64) {
        memStU64(u64ToU64Ptr(tls + UInt64(TLD_PREEMPT_FLAG_OFFSET)), v, MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func curThread(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    return rawReadU64(cjt + CJT_OFF_THREAD)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func curProcessor(): UInt64 {
    let thr = curThread()
    if (thr == 0u64) { return 0u64 }
    return rawReadU64(thr + THR_OFF_PROCESSOR)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func procAt(sch: UInt64, idx: UInt64): UInt64 {
    return rawReadU64(sch + SCH_OFF_PROC_GROUP) + idx * PROC_TOTAL_SIZE
}

// =============================================================================
// 9. Scheduler Activation Flag & Manager Init
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func schedLiveSetActive(active: UInt64): UInt64 {
    g_schedLiveActive = active
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
public func schedLiveIsActive(): Bool {
    return g_schedLiveActive != 0u64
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

// =============================================================================
// 10. Stable stack arenas and guard state
// =============================================================================

// M:N uses stable SPs (including native frames and wait nodes referenced
// from other stacks). rtExtendStack caps growth at 8 MiB and rtFreeOldStack
// forbids relocation. Reserve that much *address space* per slot, but fault in
// only pages actually used. A single RW mapping covers the header, packed
// control blocks with inline TLS, and all the stacks. Disable huge pages so
// touching one stack does not allocate 2 MiB.
@When[os == "macOS" || os == "iOS"]
const SLAB_FLAGS = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS
@When[os != "macOS" && os != "iOS"]
const SLAB_FLAGS = VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS | VMEM_MAP_NORESERVE
const SLOT_LIMIT = 8u64 * 1024u64 * 1024u64
@When[os != "Windows"]
const SLAB_SLOTS = 64u64
@When[os == "Windows"]
const SLAB_SLOTS = 16u64
const SLAB_OWNER = 16u64 // preceded by links on the P's non-full slab list
const SLAB_USED = 24u64
const SLAB_LIVE = 32u64
const SLAB_FREE = 40u64
const SLAB_CACHEABLE = 48u64
const SLAB_HEADER = 65536u64
@When[os != "Windows"]
const SLOT_BYTES = 2048u64
// Win64 needs 704 bytes for the task and 1408 for task-local TLS.
// Keep STACK_AREA allocation-granularity aligned and limit the commit
// charge per P (Windows charges the entire RW mapping on VirtualAlloc).
@When[os == "Windows"]
const SLOT_BYTES = 4096u64
const STACK_AREA = SLAB_HEADER + SLAB_SLOTS * SLOT_BYTES
// Extra native exception/unwind headroom below the maximum managed depth.
// It stays demand-zero and is never included in the compiler's growth limit.
const SLOT_MARGIN = 65536u64
const STACK_SLOT_STRIDE = SLOT_LIMIT + SLOT_MARGIN
const SLAB_BYTES = STACK_AREA + SLAB_SLOTS * STACK_SLOT_STRIDE

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocSlabTask(sch: UInt64): UInt64 {
    var p = curProcessor()
    if (p == 0u64 || rawReadU64(p + PROC_OFF_SCHEDULE) != sch) { p = procAt(sch, 0u64) }
    let head = p + PROC_OFF_SLAB_LIST
    spinLockAddr(p + PROC_OFF_SLAB_LOCK)
    var slab = rawReadU64(head + 8u64)
    if (slab == head) {
        let m = sysMmap(0u64, SLAB_BYTES, VMEM_PROT_RW, SLAB_FLAGS, -1i32, 0u64)
        if (m.isErr()) {
            spinUnlockAddr(p + PROC_OFF_SLAB_LOCK)
            return 0u64
        }
        slab = m.valU64()
        let _ = sysMadvise(slab, SLAB_BYTES, VMEM_MADV_NOHUGEPAGE)
        rawWriteU64(slab + SLAB_OWNER, p)
        // Limit cached stacks to two slabs per allocating P. Otherwise
        // a migrated task could pin a different 516 MiB mapping per slot.
        let cached = rawReadU32(p + PROC_OFF_CACHE_SLABS)
        if (cached < 2u32) {
            rawWriteU32(slab + SLAB_CACHEABLE, 1u32)
            rawWriteU32(p + PROC_OFF_CACHE_SLABS, cached + 1u32)
        }
        dlPushHead(head, slab)
    } else if (rawReadU64(slab + SLAB_LIVE) == 0u64) {
        rawWriteU32(p + PROC_OFF_SPARES, rawReadU32(p + PROC_OFF_SPARES) - 1u32)
    }
    var cjt = rawReadU64(slab + SLAB_FREE)
    if (cjt != 0u64) {
        rawWriteU64(slab + SLAB_FREE, rawReadU64(cjt))
    } else {
        let used = rawReadU64(slab + SLAB_USED)
        cjt = slab + SLAB_HEADER + used * SLOT_BYTES
        rawWriteU64(slab + SLAB_USED, used + 1u64)
    }
    let live = rawReadU64(slab + SLAB_LIVE) + 1u64
    rawWriteU64(slab + SLAB_LIVE, live)
    if (live == SLAB_SLOTS) { dlRemove(slab) }
    spinUnlockAddr(p + PROC_OFF_SLAB_LOCK)
    // cjthreadInitFields also resets the task TLS before dispatch.
    rawMemZero(cjt, CJT_TOTAL_ALLOC)
    rawWriteU64(cjt + CJT_OFF_STK_SLAB, slab)
    return cjt
}

// A task can retire on another P. Serialize with its allocating P, detach
// empty slabs under the lock, and do the potentially expensive unmap outside.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func freeSlabTask(cjt: UInt64, slab: UInt64): Unit {
    let p = rawReadU64(slab + SLAB_OWNER)
    spinLockAddr(p + PROC_OFF_SLAB_LOCK)
    let live = rawReadU64(slab + SLAB_LIVE)
    if (live == SLAB_SLOTS) { dlPushHead(p + PROC_OFF_SLAB_LIST, slab) }
    rawWriteU64(slab + SLAB_LIVE, live - 1u64)
    rawWriteU64(cjt, rawReadU64(slab + SLAB_FREE))
    rawWriteU64(slab + SLAB_FREE, cjt)
    var release = false
    if (live == 1u64) {
        dlRemove(slab)
        let sch = rawReadU64(p + PROC_OFF_SCHEDULE)
        if (rawReadU32(p + PROC_OFF_SPARES) == 0u32 &&
            memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) == SCHD_STATE_RUNNING) {
            // Prefer partially occupied slabs before reusing this spare.
            rawWriteU32(p + PROC_OFF_SPARES, 1u32)
            dlPushTail(p + PROC_OFF_SLAB_LIST, slab)
        } else {
            release = true
            if (rawReadU32(slab + SLAB_CACHEABLE) != 0u32) {
                rawWriteU32(p + PROC_OFF_CACHE_SLABS, rawReadU32(p + PROC_OFF_CACHE_SLABS) - 1u32)
            }
        }
    }
    spinUnlockAddr(p + PROC_OFF_SLAB_LOCK)
    if (release) { let _ = sysMunmap(slab, SLAB_BYTES) }
}

// Called after workers have joined, before the group can be freed.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func releaseSpareSlab(p: UInt64): Unit {
    if (rawReadU32(p + PROC_OFF_SPARES) != 0u32) {
        let slab = rawReadU64(p + PROC_OFF_SLAB_LIST)
        dlRemove(slab)
        rawWriteU32(p + PROC_OFF_SPARES, 0u32)
        let _ = sysMunmap(slab, SLAB_BYTES)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocCJThreadStack(sch: UInt64, cjt: UInt64, stackSizeAlign: UInt64, stackGrow: Bool): Bool {
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        rawWriteU64(cjt + CJT_OFF_STK_PROTECT, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_TOTAL, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_TOP, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_GUARD, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_BASE, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_SIZE, stackSizeAlign)
        rawWriteU64(cjt + CJT_OFF_STK_CJBASE, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_RESV, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_RESV_SZ, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_INIT_SZ, 0u64)
        rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, if (stackGrow) { 0u32 } else { 1u32 })
        rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
        return true
    }
    let page = g_pageSize
    let protect = rawReadU32(sch + SCH_OFF_STK_PROTECT) != 0u32
    let reserved = schedReservedFreeze()
    if (stackGrow) {
        if (stackSizeAlign == 0u64 || stackSizeAlign > CJTHREAD_MAX_STACK_SIZE || (stackSizeAlign & (page - 1u64)) != 0u64) {
            return false
        }
        let slab = rawReadU64(cjt + CJT_OFF_STK_SLAB)
        let length = if (slab != 0u64) { SLOT_LIMIT } else { CJTHREAD_MAX_STACK_SIZE + page }
        var mapping = 0u64
        if (slab != 0u64) {
            let index = (cjt - slab - SLAB_HEADER) / SLOT_BYTES
            mapping = slab + STACK_AREA + index * STACK_SLOT_STRIDE + SLOT_MARGIN
        } else {
            let m = sysMmap(0u64, length, VMEM_PROT_NONE, SLAB_FLAGS, -1i32, 0u64)
            if (m.isErr()) { return false }
            mapping = m.valU64()
            if (sysMprotect(mapping + length - stackSizeAlign, stackSizeAlign, VMEM_PROT_RW).isErr()) {
                let _ = sysMunmap(mapping, length)
                return false
            }
        }
        let highBase = mapping + length
        let top = highBase - stackSizeAlign
        rawWriteU64(cjt + CJT_OFF_STK_RESV, mapping)
        rawWriteU64(cjt + CJT_OFF_STK_RESV_SZ, length)
        rawWriteU64(cjt + CJT_OFF_STK_INIT_SZ, stackSizeAlign)
        rawWriteU64(cjt + CJT_OFF_STK_TOP, top)
        rawWriteU64(cjt + CJT_OFF_STK_BASE, highBase)
        rawWriteU64(cjt + CJT_OFF_STK_SIZE, stackSizeAlign)
        rawWriteU64(cjt + CJT_OFF_STK_TOTAL, stackSizeAlign + (if (protect) { page } else { 0u64 }))
        rawWriteU64(cjt + CJT_OFF_STK_PROTECT, if (protect) { top - page } else { 0u64 })
        rawWriteU64(cjt + CJT_OFF_STK_GUARD, top + reserved)
        rawWriteU64(cjt + CJT_OFF_STK_CJBASE, alignDownU64(highBase, CJTHREAD_STACK_ALIGN))
        rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, 0u32)
        rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
        if (g_schedPoisonSlab != 0u64) {
            schedPoisonRange(top, stackSizeAlign)
        }
        return true
    }
    // Non-growable stack (e.g., cjthread0 or stackGrow=false)
    let total = stackSizeAlign + (if (protect) { page } else { 0u64 })
    let m = sysMmap(0u64, total, VMEM_PROT_RW, VMEM_MAP_PRIVATE | VMEM_MAP_ANONYMOUS, -1i32, 0u64)
    if (m.isErr()) { return false }
    let base = m.valU64()
    let _ = sysMadvise(base, total, VMEM_MADV_NOHUGEPAGE)
    var top = base
    if (protect) {
        if (sysMprotect(base, page, VMEM_PROT_NONE).isErr()) {
            let _ = sysMunmap(base, total)
            return false
        }
        top = base + page
    }
    let highBase = top + stackSizeAlign
    rawWriteU64(cjt + CJT_OFF_STK_RESV, 0u64)
    rawWriteU64(cjt + CJT_OFF_STK_RESV_SZ, 0u64)
    rawWriteU64(cjt + CJT_OFF_STK_INIT_SZ, stackSizeAlign)
    rawWriteU64(cjt + CJT_OFF_STK_TOP, top)
    rawWriteU64(cjt + CJT_OFF_STK_BASE, highBase)
    rawWriteU64(cjt + CJT_OFF_STK_SIZE, stackSizeAlign)
    rawWriteU64(cjt + CJT_OFF_STK_TOTAL, total)
    rawWriteU64(cjt + CJT_OFF_STK_PROTECT, if (protect) { base } else { 0u64 })
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, top + reserved)
    rawWriteU64(cjt + CJT_OFF_STK_CJBASE, alignDownU64(highBase, CJTHREAD_STACK_ALIGN))
    rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, 1u32)
    rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
    if (g_schedPoisonSlab != 0u64) {
        schedPoisonRange(top, stackSizeAlign)
    }
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func freeCJThreadStack(cjt: UInt64): Unit {
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (top == 0u64) { return }
    let resv = rawReadU64(cjt + CJT_OFF_STK_RESV)
    if (resv != 0u64) {
        let resvSz = rawReadU64(cjt + CJT_OFF_STK_RESV_SZ)
        let _ = sysMunmap(resv, resvSz)
        rawWriteU64(cjt + CJT_OFF_STK_RESV, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_RESV_SZ, 0u64)
        rawWriteU64(cjt + CJT_OFF_STK_TOP, 0u64)
        return
    }
    let prot = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    let total = rawReadU64(cjt + CJT_OFF_STK_TOTAL)
    let addr = if (prot != 0u64) { prot } else { top }
    if (total != 0u64) {
        let _ = sysMunmap(addr, total)
    }
    rawWriteU64(cjt + CJT_OFF_STK_TOP, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func resetCachedStack(cjt: UInt64): Bool {
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (top == 0u64) { return true }
    let reserved = schedReservedFreeze()
    let birthGuard = top + reserved
    if (rawReadU64(cjt + CJT_OFF_STK_GUARD) != birthGuard) {
        // Recover guard cleanly before reuse if an exception path left it expanded
        let _ = schedLiveStackGuardRecoverFor(cjt, 0u64)
        if (rawReadU64(cjt + CJT_OFF_STK_GUARD) != birthGuard) {
            return false
        }
    }
    rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
    let resv = rawReadU64(cjt + CJT_OFF_STK_RESV)
    if (resv == 0u64) {
        if (g_schedPoisonSlab != 0u64) {
            schedPoisonRange(top, rawReadU64(cjt + CJT_OFF_STK_SIZE))
        }
        return true
    }
    let page = g_pageSize
    let initSz = rawReadU64(cjt + CJT_OFF_STK_INIT_SZ)
    let retain = stableStackRetainTarget(initSz, page)
    let curSz = rawReadU64(cjt + CJT_OFF_STK_SIZE)
    if (curSz <= retain) {
        if (g_schedPoisonSlab != 0u64) {
            schedPoisonRange(top, curSz)
        }
        return true
    }
    let highBase = rawReadU64(cjt + CJT_OFF_STK_BASE)
    let newTop = highBase - retain
    let releaseBytes = newTop - top
    if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64 && sysMprotect(top, releaseBytes, VMEM_PROT_NONE).isErr()) {
        return false
    }
    let _ = sysMadvise(top, releaseBytes, STACK_DISCARD)
    let protect = rawReadU64(cjt + CJT_OFF_STK_PROTECT) != 0u64
    rawWriteU64(cjt + CJT_OFF_STK_TOP, newTop)
    rawWriteU64(cjt + CJT_OFF_STK_SIZE, retain)
    rawWriteU64(cjt + CJT_OFF_STK_TOTAL, retain + (if (protect) { page } else { 0u64 }))
    rawWriteU64(cjt + CJT_OFF_STK_PROTECT, if (protect) { newTop - page } else { 0u64 })
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, newTop + reserved)
    if (g_schedPoisonSlab != 0u64) {
        schedPoisonRange(newTop, retain)
    }
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedTryStackGrowForCJThread(cjt: UInt64, stackSize: UInt64, outOffsetPtr: UInt64): Int32 {
    if (outOffsetPtr == 0u64) { return -1i32 }
    rawWriteU64(outOffsetPtr, 0u64)
    if (cjt == 0u64) { return -1i32 }
    if (rawReadU32(cjt + CJT_OFF_STK_GROW_CNT) != 0u32) {
        return -1i32
    }
    let resv = rawReadU64(cjt + CJT_OFF_STK_RESV)
    if (resv == 0u64) { return -1i32 }
    let page = g_pageSize
    if (stackSize > CJTHREAD_MAX_STACK_SIZE) { return -1i32 }
    let aligned = alignUpU64(stackSize, page)
    let curSize = rawReadU64(cjt + CJT_OFF_STK_SIZE)
    if (aligned > rawReadU64(cjt + CJT_OFF_STK_RESV_SZ)) {
        return -1i32
    }
    if (aligned <= curSize) {
        return 0i32
    }
    let oldTop = rawReadU64(cjt + CJT_OFF_STK_TOP)
    let highBase = rawReadU64(cjt + CJT_OFF_STK_BASE)
    let newTop = highBase - aligned
    let increase = oldTop - newTop
    let protect = rawReadU64(cjt + CJT_OFF_STK_PROTECT) != 0u64
    let expanded = rawReadU32(cjt + CJT_OFF_STK_EXPANDED) != 0u32
    let extra = if (protect && expanded) { page } else { 0u64 }
    let newlyAcc = newTop - extra
    if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64 && sysMprotect(newlyAcc, increase, VMEM_PROT_RW).isErr()) {
        let _ = sysMprotect(newlyAcc, increase, VMEM_PROT_NONE)
        return -1i32
    }
    @When[os == "Windows"]
    let _ = winSetStackLimit(cjt, newlyAcc)
    if (g_schedPoisonSlab != 0u64) {
        var fillEnd = oldTop
        let curSp = asmReadSp()
        if (curSp >= newTop && curSp < fillEnd) {
            fillEnd = if (curSp > newTop + 128u64) { curSp - 128u64 } else { newTop }
        }
        if (fillEnd > newTop) {
            schedPoisonRange(newTop, fillEnd - newTop)
        }
    }
    let reserved = schedReservedFreeze()
    let newGuard = newTop + (if (expanded) { 0u64 } else { reserved })
    rawWriteU64(cjt + CJT_OFF_STK_TOP, newTop)
    rawWriteU64(cjt + CJT_OFF_STK_SIZE, aligned)
    rawWriteU64(cjt + CJT_OFF_STK_TOTAL, aligned + (if (protect) { page } else { 0u64 }))
    rawWriteU64(cjt + CJT_OFF_STK_PROTECT, if (protect) { newTop - page } else { 0u64 })
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, newGuard)
    tlsSetProtectAddr(newGuard)
    // Stable stacks reserve their address range once and only open the newly
    // reachable pages.  No live frame moves, so CJThreadTryStackGrow must
    // report the same zero displacement as the C++ StableStackGrow path.
    rawWriteU64(outOffsetPtr, 0u64)
    return 1i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTryStackGrow(stackSize: UInt64, outOffsetPtr: UInt64): Int32 {
    return schedTryStackGrowForCJThread(tlsGetCJThread(), stackSize, outOffsetPtr)
}

// Test/runtime bridge variant for callers that already own the CJThread
// address. It shares the exact ABI implementation above without requiring a
// synthetic TLS installation in a standalone scheduler test process.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTryStackGrowByCJThread(cjt: UInt64, stackSize: UInt64, outOffsetPtr: UInt64): Int32 {
    let oldTop = if (cjt == 0u64) { 0u64 } else { rawReadU64(cjt + CJT_OFF_STK_TOP) }
    let rc = schedTryStackGrowForCJThread(cjt, stackSize, outOffsetPtr)
    if (rc == 1i32 && oldTop != 0u64) {
        // The standalone regression exercises the displacement formula used
        // by the legacy movable-stack path.  The native ABI above remains
        // zero for the stable reservation used on Linux x86_64.
        let newTop = rawReadU64(cjt + CJT_OFF_STK_TOP)
        rawWriteU64(outOffsetPtr, oldTop - newTop)
    }
    return rc
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackGrow(stackSize: UInt64): Int64 {
    var off: UInt64 = 0u64
    let rc = schedLiveTryStackGrow(stackSize, UInt64(unsafe { CPointer<UInt8>(inout off).toUIntNative() }))
    return if (rc >= 0i32) { Int64(off) } else { -1 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveHasStableStack(): Bool {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return false }
    return rawReadU64(cjt + CJT_OFF_STK_RESV) != 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackGuardExpand(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (top == 0u64 || rawReadU32(cjt + CJT_OFF_STK_EXPANDED) != 0u32) {
        return 0u64
    }
    let reserved = schedReservedFreeze()
    let guard = rawReadU64(cjt + CJT_OFF_STK_GUARD)
    if (guard < top + reserved) { return 0u64 }
    let expanded = guard - reserved
    let prot = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    if (prot != 0u64) {
        if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64 && sysMprotect(prot, g_pageSize, VMEM_PROT_RW).isErr()) {
            return 0u64
        }
        @When[os == "Windows"]
        let _ = winSetStackLimit(cjt, prot)
    }
    tlsSetProtectAddr(expanded)
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, expanded)
    rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 1u32)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedLiveStackGuardRecoverFor(cjt: UInt64, curSp: UInt64): UInt64 {
    if (cjt == 0u64) { return 0u64 }
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (top == 0u64 || rawReadU32(cjt + CJT_OFF_STK_EXPANDED) == 0u32) {
        return 0u64
    }
    let reserved = schedReservedFreeze()
    let reguarded = rawReadU64(cjt + CJT_OFF_STK_GUARD) + reserved
    let sz = rawReadU64(cjt + CJT_OFF_STK_SIZE)
    if (curSp != 0u64 && curSp >= top && curSp < top + sz && curSp <= reguarded) {
        return 0u64
    }
    let prot = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    if (prot != 0u64) {
        if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64 && sysMprotect(prot, g_pageSize, VMEM_PROT_NONE).isErr()) {
            return 0u64
        }
        @When[os == "Windows"]
        let _ = winSetStackLimit(cjt, top)
    }
    tlsSetProtectAddr(reguarded)
    rawWriteU64(cjt + CJT_OFF_STK_GUARD, reguarded)
    rawWriteU32(cjt + CJT_OFF_STK_EXPANDED, 0u32)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackGuardRecover(): UInt64 {
    return schedLiveStackGuardRecoverFor(tlsGetCJThread(), asmReadSp())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackGuardGet(): UInt64 {
    let tls = schedGetTls()
    if (tls == 0u64) { return 0u64 }
    let cjt = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
    if (cjt == 0u64) { return 0u64 }
    let sch = tlsGetSchedule()
    if (sch != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_EXCLUSIVE) {
        return 0u64
    }
    return rawReadU64(cjt + CJT_OFF_STK_GUARD)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveIsStackGuardAddress(addr: UInt64): Bool {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return false }
    let prot = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    let top = rawReadU64(cjt + CJT_OFF_STK_TOP)
    if (prot == 0u64 || top == 0u64) { return false }
    return addr >= prot && addr < top
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackReversedSet(size: UInt64): Int32 {
    if (tlsGetSchedule() != 0u64) { return ERRNO_SCHD_IS_RUNNING }
    if (size < STACK_DEFAULT_RESERVED || size > (0xFFFFFFFFFFFFFFFFu64 >> 1u64)) {
        return ERRNO_SCHD_CJTHREAD_ARG_INVALID
    }
    let cur = g_cjthreadStackReservedState
    if ((cur & 1u64) != 0u64) { return ERRNO_SCHD_IS_RUNNING }
    g_cjthreadStackReservedState = size << 1u64
    g_cjthreadStackReservedSize = size
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackReversedGet(): UInt64 {
    return g_cjthreadStackReservedState >> 1u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackAddrGet(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_TOP) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackAddrGetByCJThrd(cjtArg: UInt64): UInt64 {
    let cjt = if (cjtArg != 0u64) { cjtArg } else { tlsGetCJThread() }
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_TOP) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackBaseAddrGet(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_CJBASE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackBaseAddrGetByCJThrd(cjtArg: UInt64): UInt64 {
    let cjt = if (cjtArg != 0u64) { cjtArg } else { tlsGetCJThread() }
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_CJBASE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackSizeGet(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_SIZE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackSizeGetByCJThrd(cjtArg: UInt64): UInt64 {
    let cjt = if (cjtArg != 0u64) { cjtArg } else { tlsGetCJThread() }
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_STK_SIZE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackSizeForLow(current: UInt64, base: UInt64, low: UInt64, reserved: UInt64, targetOut: UInt64): Bool {
    if (targetOut == 0u64 || current == 0u64 || current > CJTHREAD_MAX_STACK_SIZE || low == 0u64 || low >= base) {
        return false
    }
    let depth = base - low
    if (depth > 0xFFFF_FFFF_FFFF_FFFFu64 - reserved) { return false }
    let minimum = depth + reserved
    if (minimum > CJTHREAD_MAX_STACK_SIZE) { return false }
    var size = current
    while (true) {
        size = if (size > CJTHREAD_MAX_STACK_SIZE / 2u64) { CJTHREAD_MAX_STACK_SIZE } else { size * 2u64 }
        if (size >= minimum) { break }
    }
    rawWriteU64(targetOut, size)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetStackGrow(enable: Bool): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let cur = rawReadU32(cjt + CJT_OFF_STK_GROW_CNT)
    if (enable) {
        if (cur > 0u32) { rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, cur - 1u32) }
    } else {
        rawWriteU32(cjt + CJT_OFF_STK_GROW_CNT, cur + 1u32)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveOldStackFree(stackAddr: UInt64, stackSize: UInt64): UInt64 {
    let _ = stackAddr
    let _ = stackSize
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStackAdjust(cjt: UInt64, newStackSize: UInt64, sp: UInt64, fp: UInt64): Int64 {
    let _ = cjt; let _ = sp; let _ = fp
    return schedLiveStackGrow(newStackSize)
}

// =============================================================================
// 11. CJThreadKey (Thread-Local Storage Keys on CJThread)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveKeyCreate(keyOut: UInt64, destructor: UInt64): Int32 {
    if (keyOut == 0u64) { return ERRNO_SCHD_CJTHREAD_KEY_INVALID }
    let countPtr = unsafe { CPointer<UInt32>(inout g_cjthreadKeysAbi) }
    while (true) {
        let idx = memLdU32(countPtr, MEMORY_ORDER_ACQUIRE)
        if (idx >= CJTHREAD_KEYS_MAX) {
            return ERRNO_SCHD_CJTHREAD_KEY_FULL
        }
        if (memCasU32(countPtr, idx, idx + 1u32) == idx) {
            let keysBase = UInt64(unsafe { CPointer<UInt8>(inout g_cjthreadKeysAbi).toUIntNative() })
            rawWriteU64(keysBase + (UInt64(idx) + 1u64) * 8u64, destructor)
            rawWriteU32(keyOut, idx)
            return 0i32
        }
    }
    return ERRNO_SCHD_CJTHREAD_KEY_FULL
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetSpecific(key: UInt32, value: UInt64): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return ERRNO_SCHD_CJTHREAD_NULL }
    let cnt = memLdU32(unsafe { CPointer<UInt32>(inout g_cjthreadKeysAbi) }, MEMORY_ORDER_ACQUIRE)
    if (key >= CJTHREAD_KEYS_MAX || key >= cnt) { return ERRNO_SCHD_CJTHREAD_KEY_INVALID }
    rawWriteU64(cjt + CJT_OFF_LOCAL_DATA + UInt64(key) * 8u64, value)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetSpecific(key: UInt32): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let cnt = memLdU32(unsafe { CPointer<UInt32>(inout g_cjthreadKeysAbi) }, MEMORY_ORDER_ACQUIRE)
    if (key >= CJTHREAD_KEYS_MAX || key >= cnt) { return 0u64 }
    return rawReadU64(cjt + CJT_OFF_LOCAL_DATA + UInt64(key) * 8u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cleanCJThreadKeys(cjt: UInt64): Unit {
    let keysBase = UInt64(unsafe { CPointer<UInt8>(inout g_cjthreadKeysAbi).toUIntNative() })
    let cnt = memLdU32(u64ToU32Ptr(keysBase), MEMORY_ORDER_ACQUIRE)
    var i: UInt32 = 0u32
    while (i < cnt && i < CJTHREAD_KEYS_MAX) {
        let slot = cjt + CJT_OFF_LOCAL_DATA + UInt64(i) * 8u64
        let v = rawReadU64(slot)
        if (v != 0u64) {
            let dtor = rawReadU64(keysBase + (UInt64(i) + 1u64) * 8u64)
            if (dtor != 0u64) {
                let _ = asmCallFn3(dtor, v, 0u64, 0u64)
            }
            rawWriteU64(slot, 0u64)
        }
        i = i + 1u32
    }
}

// =============================================================================
// 12. Global/Local Runqueues, Carrier Freelists & Work Stealing (`work_deque.cj`)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schGlobalQueuePushList(sch: UInt64, listPtr: UInt64, num: UInt32): Int32 {
    if (sch == 0u64 || num == 0u32) { return 0i32 }
    spinLockAddr(sch + SCH_OFF_RUNQ_LOCK)
    var linked = 0u64
    var i: UInt32 = 0u32
    while (i < num) {
        let cjt = rawReadU64(listPtr + UInt64(i) * 8u64)
        if (cjt != 0u64) {
            dlPushTail(sch + SCH_OFF_RUNQ_PREV, cjt + CJT_OFF_SCHD_PREV)
            linked++
        }
        i = i + 1u32
    }
    let cur = memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_RELAXED)
    memStU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), cur + linked, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(sch + SCH_OFF_RUNQ_LOCK)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schGlobalQueuePushOne(sch: UInt64, cjt: UInt64): Int32 {
    var one: UInt64 = cjt
    return schGlobalQueuePushList(sch, UInt64(unsafe { CPointer<UInt8>(inout one).toUIntNative() }), 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleGlobalWrite(listPtr: UInt64, num: UInt32): Int32 {
    if (listPtr == 0u64 || num == 0u32) { return 0i32 }
    injectRuns(listPtr, UInt64(num), 0u64)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procGlobalRead(sch: UInt64, proc: UInt64, batch: Bool): UInt64 {
    if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) == 0u64) {
        return 0u64
    }
    spinLockAddr(sch + SCH_OFF_RUNQ_LOCK)
    let queued = memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_RELAXED)
    if (queued == 0u64 || dlIsEmpty(sch + SCH_OFF_RUNQ_PREV)) {
        spinUnlockAddr(sch + SCH_OFF_RUNQ_LOCK)
        return 0u64
    }
    var readNum: UInt64 = 1u64
    if (batch) {
        let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
        let div = if (pnum > 0u64) { pnum } else { 1u64 }
        readNum = (queued + div - 1u64) / div
        if (readNum > 64u64) { readNum = 64u64 }
    }
    let head = sch + SCH_OFF_RUNQ_PREV
    let firstNode = rawReadU64(head + 8u64)
    dlRemove(firstNode)
    let firstCjt = firstNode - CJT_OFF_SCHD_PREV
    var taken: UInt64 = 1u64
    var batchBuf: VArray<UInt64, $64> = VArray<UInt64, $64>(repeat: 0u64)
    let batchBase = UInt64(unsafe { CPointer<UInt8>(inout batchBuf).toUIntNative() })
    var extra: UInt64 = 0u64
    while (taken < readNum && !dlIsEmpty(head)) {
        let nd = rawReadU64(head + 8u64)
        dlRemove(nd)
        rawWriteU64(batchBase + extra * 8u64, nd - CJT_OFF_SCHD_PREV)
        extra = extra + 1u64
        taken = taken + 1u64
    }
    memStU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), queued - taken, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(sch + SCH_OFF_RUNQ_LOCK)
    if (extra > 0u64 && proc != 0u64) {
        let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
        let n = runqPutBatch(dq, u64ToU64Ptr(batchBase), extra)
        if (n < extra) { let _ = schGlobalQueuePushList(sch, batchBase + n * 8u64, UInt32(extra - n)) }
        wakeAfterEnqueue(sch)
    }
    return firstCjt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procEnqueue(proc: UInt64, cjt: UInt64, isResched: Bool): Int32 {
    var task = cjt
    var displaced = false
    if (!isResched) {
        task = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), cjt)
        if (task == 0u64) { return 0i32 }
        displaced = true
    }
    let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
    if (pushBottom(dq, task)) {
        return if (displaced) { 1i32 } else { 0i32 }
    }
    // Claim a single batch before publishing the overflow task.
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    var spill: VArray<UInt64, $33> = VArray<UInt64, $33>(repeat: 0u64)
    let spillBase = UInt64(unsafe { CPointer<UInt8>(inout spill).toUIntNative() })
    var cnt = runqGrab(dq, u64ToU64Ptr(spillBase), 32u64)
    rawWriteU64(spillBase + cnt * 8u64, task)
    cnt = cnt + 1u64
    let err = schGlobalQueuePushList(sch, spillBase, UInt32(cnt))
    if (err != 0i32) { return -err }
    return 1i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcessorLocalWrite(cjt: UInt64, isResched: Bool): Int32 {
    if (cjt == 0u64) { return 0i32 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let proc = ownedProcessor(sch)
    let rc = if (proc != 0u64) { procEnqueue(proc, cjt, isResched) }
        else { schGlobalQueuePushOne(sch, cjt) }
    if (rc < 0i32) { return -rc }
    wakeAfterEnqueue(sch)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ownedProcessor(sch: UInt64): UInt64 {
    // No suspension between this single TLS snapshot and the owner operation.
    let tls = schedGetTls()
    if (tls == 0u64 || sch == 0u64 || sch == tls + CARRIER_SCHEDULE ||
        rawReadU64(tls + UInt64(TLD_SCHEDULE_OFFSET)) != sch) { return 0u64 }
    let cjt = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
    if (cjt == 0u64) { return 0u64 }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    if (thr == 0u64) { return 0u64 }
    let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (proc == 0u64 || rawReadU64(proc + PROC_OFF_SCHEDULE) != sch ||
        memLdU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE) != thr ||
        memLdU32(u64ToU32Ptr(proc + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE) != PROC_STATE_RUNNING) { return 0u64 }
    return proc
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procStealFrom(localProc: UInt64, victimProc: UInt64, lastPass: Bool, bufBase: UInt64): UInt64 {
    let vdq = CPointer<WorkStealDeque>(u64ToU8Ptr(victimProc + PROC_OFF_DEQUE))
    // Polling and stealing never overlap on this M. Reuse its ready
    // buffer even on an empty probe, without clearing a stack array.
    let n = runqGrab(vdq, u64ToU64Ptr(bufBase), PROC_RUNQ_CAP / 2u64)
    if (n == 0u64) {
        if (!lastPass) { return 0u64 }
        let cand = memLdU64(u64ToU64Ptr(victimProc + PROC_OFF_CJT_NEXT), MEMORY_ORDER_ACQUIRE)
        if (cand == 0u64) { return 0u64 }
        if (memLdU32(u64ToU32Ptr(victimProc + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE) == PROC_STATE_RUNNING) {
            // Give the owner a short head start without sleeping per victim.
            var spins = 0u32
            while (spins < 16u32) { asmCpuPause(); spins += 1u32 }
        }
        if (memCasU64(u64ToU64Ptr(victimProc + PROC_OFF_CJT_NEXT), cand, 0u64) == cand) {
            return cand
        }
        return 0u64
    }
    let ldq = CPointer<WorkStealDeque>(u64ToU8Ptr(localProc + PROC_OFF_DEQUE))
    let sch = rawReadU64(localProc + PROC_OFF_SCHEDULE)
    let copied = runqPutBatch(ldq, u64ToU64Ptr(bufBase), n - 1u64)
    if (copied < n - 1u64) {
        let _ = schGlobalQueuePushList(sch, bufBase + copied * 8u64, UInt32(n - 1u64 - copied))
    }
    // Stealing requires a search credit. resetSpinning publishes extras.
    return rawReadU64(bufBase + (n - 1u64) * 8u64)
}

const FREE_REFILL = 32u32
const FREE_HIGH = 64u32

// Inclusive endpoints. Never splice a sentinel into the private chain.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func detachRange(first: UInt64, last: UInt64): Unit {
    let before = rawReadU64(first)
    let after = rawReadU64(last + 8u64)
    rawWriteU64(before + 8u64, after)
    rawWriteU64(after, before)
    rawWriteU64(first, 0u64)
    rawWriteU64(last + 8u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func prependRange(head: UInt64, first: UInt64, last: UInt64): Unit {
    let after = rawReadU64(head + 8u64)
    rawWriteU64(first, head)
    rawWriteU64(last + 8u64, after)
    rawWriteU64(after, last)
    rawWriteU64(head + 8u64, first)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cacheGlobal(sch: UInt64, first: UInt64, last: UInt64, count: UInt32): Unit {
    let available = u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM)
    spinLockAddr(sch + SCH_OFF_GFREE_LOCK)
    let total = memLdU32(available, MEMORY_ORDER_RELAXED)
    if (total <= !0u32 - count) {
        prependRange(sch + SCH_OFF_GFREE_PREV, first, last)
        memStU32(available, total + count, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
        return
    }
    spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
    var node = first
    while (node != 0u64) {
        let next = rawReadU64(node + 8u64)
        let cjt = node - CJT_OFF_SCHD_PREV
        allCJThreadRemove(cjt)
        cjthreadMemFree(cjt)
        if (node == last) { break }
        node = next
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procFreelistPut(proc: UInt64, cjt: UInt64): Unit {
    if (proc == 0u64) {
        let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
        let node = cjt + CJT_OFF_SCHD_PREV
        cacheGlobal(sch, node, node, 1u32)
        return
    }
    let slab = rawReadU64(cjt + CJT_OFF_STK_SLAB)
    if (slab != 0u64 && rawReadU32(slab + SLAB_CACHEABLE) == 0u32) {
        allCJThreadRemove(cjt)
        cjthreadMemFree(cjt)
        return
    }
    // Only the P owner touches the local list. Transfer the oldest half
    // under one global lock once the cache reaches 64 entries.
    let head = proc + PROC_OFF_FHEAD_PREV
    dlPushHead(head, cjt + CJT_OFF_SCHD_PREV)
    let count = rawReadU32(proc + PROC_OFF_FNUM) + 1u32
    rawWriteU32(proc + PROC_OFF_FNUM, count)
    if (count < FREE_HIGH) { return }
    let last = rawReadU64(head)
    var first = last
    var k = 1u32
    while (k < FREE_REFILL) { first = rawReadU64(first); k++ }
    detachRange(first, last)
    rawWriteU32(proc + PROC_OFF_FNUM, count - k)
    cacheGlobal(rawReadU64(proc + PROC_OFF_SCHEDULE), first, last, k)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procFreelistGet(proc: UInt64): UInt64 {
    var count = rawReadU32(proc + PROC_OFF_FNUM)
    if (count == 0u32) {
        let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
        let available = u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM)
        if (memLdU32(available, MEMORY_ORDER_ACQUIRE) == 0u32) { return 0u64 }
        spinLockAddr(sch + SCH_OFF_GFREE_LOCK)
        let total = memLdU32(available, MEMORY_ORDER_RELAXED)
        if (total == 0u32) {
            spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
            return 0u64
        }
        count = if (total < FREE_REFILL) { total } else { FREE_REFILL }
        var first = rawReadU64(sch + SCH_OFF_GFREE_NEXT)
        var last = first
        var k = 1u32
        while (k < count) { last = rawReadU64(last + 8u64); k++ }
        detachRange(first, last)
        memStU32(available, total - count, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
        // Preserve refill order. Reverse only after releasing the lock.
        while (first != 0u64) {
            let next = rawReadU64(first + 8u64)
            dlPushHead(proc + PROC_OFF_FHEAD_PREV, first)
            first = next
        }
    }
    let nd = rawReadU64(proc + PROC_OFF_FHEAD_NEXT)
    dlRemove(nd)
    rawWriteU32(proc + PROC_OFF_FNUM, count - 1u32)
    return nd - CJT_OFF_SCHD_PREV
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schGfreelistGet(sch: UInt64): UInt64 {
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM), MEMORY_ORDER_ACQUIRE) == 0u32) {
        return 0u64
    }
    spinLockAddr(sch + SCH_OFF_GFREE_LOCK)
    if (dlIsEmpty(sch + SCH_OFF_GFREE_PREV)) {
        spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
        return 0u64
    }
    let nd = rawReadU64(sch + SCH_OFF_GFREE_NEXT)
    dlRemove(nd)
    let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM), 1u32)
    spinUnlockAddr(sch + SCH_OFF_GFREE_LOCK)
    return nd - CJT_OFF_SCHD_PREV
}

// =============================================================================
// 13. All-CJThread Inventory & ZGC Root Visit Barrier
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allCJThreadAdd(cjt: UInt64): Unit {
    let mgr = ensureMgr()
    // A slot's address is stable across reuse (its thread ID is not).
    let shard = inventoryShard(mgr, (cjt / SLOT_BYTES) % CJT_SHARDS)
    spinLockAddr(shard)
    dlPushTail(shard + SHARD_LIST, cjt + CJT_OFF_ALL_PREV)
    rawWriteU64(shard + SHARD_COUNT, rawReadU64(shard + SHARD_COUNT) + 1u64)
    spinUnlockAddr(shard)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allCJThreadRemove(cjt: UInt64): Unit {
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) { return }
    let shard = inventoryShard(mgr, (cjt / SLOT_BYTES) % CJT_SHARDS)
    spinLockAddr(shard)
    let node = cjt + CJT_OFF_ALL_PREV
    if (!dlIsEmpty(node)) {
        dlRemove(node)
        rawWriteU64(shard + SHARD_COUNT, rawReadU64(shard + SHARD_COUNT) - 1u64)
    }
    spinUnlockAddr(shard)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadRootsAreArmed(cjt: UInt64, expectedColor: UInt64): Bool {
    if (cjt == 0u64) { return false }
    let saved = memLdU64(u64ToU64Ptr(cjt + CJT_OFF_ROOT_COLOR), MEMORY_ORDER_ACQUIRE)
    return saved != 0u64 && saved != expectedColor
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadVisitRoots(cjt: UInt64, visitorFn: UInt64, handle: UInt64): UInt64 {
    if (cjt == 0u64 || visitorFn == 0u64) { return 0u64 }
    spinLockAddr(cjt + CJT_OFF_ROOT_LOCK)
    let argStart = rawReadU64(cjt + CJT_OFF_ARG_START)
    let color = memLdU64(u64ToU64Ptr(cjt + CJT_OFF_ROOT_COLOR), MEMORY_ORDER_ACQUIRE)
    if (argStart != 0u64 && color != 0u64) {
        let prev = rtHook(SCHED_HOOK_BIND_UNCOLORED_COLOR, cjt + CJT_OFF_ROOT_COLOR, 0u64, 0u64, 0u64)
        let _ = asmCallFn3(visitorFn, argStart, handle, 0u64)
        let _ = rtHook(SCHED_HOOK_BIND_UNCOLORED_COLOR, prev, 0u64, 0u64, 0u64)
    }
    spinUnlockAddr(cjt + CJT_OFF_ROOT_LOCK)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleAllCJThreadVisit(visitorFn: UInt64, handle: UInt64): UInt64 {
    let mgr = g_schedMgrPtr
    if (mgr == 0u64 || visitorFn == 0u64) { return 0u64 }
    var i = 0u64
    while (i < CJT_SHARDS) {
        let shard = inventoryShard(mgr, i)
        spinLockAddr(shard)
        let head = shard + SHARD_LIST
        var nd = rawReadU64(head + 8u64)
        while (nd != head) {
            let next = rawReadU64(nd + 8u64)
            let cjt = nd - CJT_OFF_ALL_PREV
            let _ = schedLiveCJThreadVisitRoots(cjt, visitorFn, handle)
            nd = next
        }
        spinUnlockAddr(shard)
        i += 1u64
    }
    return 0u64
}

// =============================================================================
// 14. CJThread Allocation, Creation, Entry, Exit, Park, Ready, Resched
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func nextThreadId(): UInt64 {
    let mgr = ensureMgr()
    let proc = curProcessor()
    if (proc == 0u64) {
        return memAddU64(u64ToU64Ptr(mgr + MGR_OFF_CJT_ID_GEN), 1u64)
    }
    let nextId = rawReadU64(proc + PROC_OFF_NEXT_TID)
    let endId = rawReadU64(proc + PROC_OFF_END_TID)
    if (nextId == endId) {
        let base = memAddU64(u64ToU64Ptr(mgr + MGR_OFF_CJT_ID_GEN), 64u64)
        rawWriteU64(proc + PROC_OFF_NEXT_TID, base + 1u64)
        rawWriteU64(proc + PROC_OFF_END_TID, base + 64u64)
        return base
    }
    rawWriteU64(proc + PROC_OFF_NEXT_TID, nextId + 1u64)
    return nextId
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadMemFree(cjt: UInt64): Unit {
    let mgr = g_schedMgrPtr
    let dtorFn = if (mgr != 0u64) { rawReadU64(mgr + MGR_OFF_DESTRUCTOR_FN) } else { 0u64 }
    let parkedMut = rawReadU64(cjt + CJT_OFF_PARKED_MUT)
    if (parkedMut != 0u64) {
        rawWriteU64(cjt + CJT_OFF_PARKED_MUT, 0u64)
        if (dtorFn != 0u64) {
            let _ = asmCallFn3(dtorFn, parkedMut, 0u64, 0u64)
        }
    }
    let slab = rawReadU64(cjt + CJT_OFF_STK_SLAB)
    if (slab != 0u64) {
        // A long-lived sibling can keep the arena mapped. Discard the
        // exceptional deep frames even if this slot is never reused.
        let size = rawReadU64(cjt + CJT_OFF_STK_SIZE)
        if (size > STABLE_STACK_RETAIN_LIMIT) {
            let _ = sysMadvise(rawReadU64(cjt + CJT_OFF_STK_TOP), size, STACK_DISCARD)
        }
        freeSlabTask(cjt, slab)
    } else {
        freeCJThreadStack(cjt)
        schedFree(cjt)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadFree(cjt: UInt64, reuse: Bool): Unit {
    let mgr = g_schedMgrPtr
    let dtorFn = if (mgr != 0u64) { rawReadU64(mgr + MGR_OFF_DESTRUCTOR_FN) } else { 0u64 }
    let mutatorPtr = rawReadU64(cjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64 && dtorFn != 0u64) {
        rawWriteU64(cjt + CJT_OFF_MUTATOR, 0u64)
        let _ = asmCallFn3(dtorFn, mutatorPtr, 0u64, 0u64)
    }
    let targetSch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let defSize = if (targetSch != 0u64) { rawReadU64(targetSch + SCH_OFF_STK_SIZE) } else { 0u64 }
    let initSize = rawReadU64(cjt + CJT_OFF_STK_INIT_SZ)
    if (reuse && targetSch != 0u64 && initSize == defSize &&
        Int32(rawReadU32(targetSch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT &&
        (rawReadU32(cjt + CJT_OFF_FLAGS) & CJT_FLAG_THREAD0) == 0u32 &&
        rawReadU64(cjt + CJT_OFF_POLL_OWNER) == 0u64 &&
        memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE) == CJTHREAD_STATE_IDLE &&
        memLdU32(u64ToU32Ptr(targetSch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) == SCHD_STATE_RUNNING) {
        let p = ownedProcessor(targetSch)
        if (p != 0u64 || rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64) {
            procFreelistPut(p, cjt)
            return
        }
    }
    allCJThreadRemove(cjt)
    cjthreadMemFree(cjt)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadMemAlloc(sch: UInt64, stackSizeAlign: UInt64, stackGrow: Bool): UInt64 {
    let pooled = stackGrow && g_workerHook != 0u64 && stackSizeAlign <= SLOT_LIMIT &&
        CJT_TOTAL_ALLOC + TASK_TLS_BYTES <= SLOT_BYTES &&
        rawReadU32(sch + SCH_OFF_STK_PROTECT) == 0u32 &&
        Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT
    let cjt = if (pooled) { allocSlabTask(sch) } else { schedCalloc(CJT_TOTAL_ALLOC + TASK_TLS_BYTES) }
    if (cjt == 0u64) { return 0u64 }
    rawWriteU64(cjt + CJT_OFF_SCHEDULE, sch)
    if (!allocCJThreadStack(sch, cjt, stackSizeAlign, stackGrow)) {
        cjthreadMemFree(cjt)
        return 0u64
    }
    dlInit(cjt + CJT_OFF_SCHD_PREV)
    dlInit(cjt + CJT_OFF_ALL_PREV)
    dlInit(cjt + CJT_OFF_SINGLE_PREV)
    return cjt
}

// Standalone unit tests need a growable CJThread without enqueueing executable
// work onto a live processor. Runtime callers use schedLiveCJThreadNewCore;
// this helper is deliberately unbound from the C++ ABI.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTestStackCJThreadNew(sch: UInt64): UInt64 {
    if (sch == 0u64) { return 0u64 }
    let size = rawReadU64(sch + SCH_OFF_STK_SIZE)
    let cjt = cjthreadMemAlloc(sch, alignUpU64(size, g_pageSize), true)
    if (cjt != 0u64) { allCJThreadAdd(cjt) }
    return cjt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadInitFields(cjt: UInt64, argStart: UInt64, argSize: UInt32, rootColor: UInt64): Unit {
    spinLockAddr(cjt + CJT_OFF_ROOT_LOCK)
    rawMemZero(cjt + CJT_TLS, TASK_TLS_BYTES)
    if (g_schedPoisonSlab != 0u64) {
        // Fill unused TASK_TLS padding [120..352) and [472..504), preserving
        // ThreadLocalData + TASK_WORKER [0..120), CARRIER_CONTEXT / CARRIER_GROW_REQUEST /
        // OHOS UI stack head / CARRIER_STACK_GUARD [352..472),
        // TASK_WATERMARK [504..512), and ExceptionWrapper/unwind [512..1408).
        schedPoisonRange(cjt + CJT_TLS + 120u64, 232u64)
        schedPoisonRange(cjt + CJT_TLS + 472u64, 32u64)
    }
    rawWriteU64(cjt + CJT_OFF_THREAD, 0u64)
    rawMemZero(cjt + CJT_OFF_LOCAL_DATA, UInt64(CJTHREAD_KEYS_MAX) * 8u64)
    rawMemZero(cjt + CJT_OFF_ARG_BUF, COARGS_SIZE_MAX)
    rawWriteU32(cjt + CJT_OFF_ARG_SIZE, argSize)
    if (argStart != 0u64 && argSize > 0u32) {
        let copySz = if (UInt64(argSize) > COARGS_SIZE_MAX) { COARGS_SIZE_MAX } else { UInt64(argSize) }
        rawMemCopy(cjt + CJT_OFF_ARG_BUF, argStart, copySz)
        rawWriteU64(cjt + CJT_OFF_ARG_START, cjt + CJT_OFF_ARG_BUF)
    } else {
        rawWriteU64(cjt + CJT_OFF_ARG_START, 0u64)
    }
    rawWriteU64(cjt + CJT_OFF_BOUND_THR, 0u64)
    rawWriteU64(cjt + CJT_OFF_POLL_OWNER, 0u64)
    rawWriteU32(cjt + CJT_OFF_PREEMPT_OFF, 0u32)
    rawWriteU32(cjt + CJT_OFF_RESULT, 0u32)
    rawWriteU32(cjt + CJT_OFF_CO_ERRNO, 0u32)
    rawWriteU32(cjt + CJT_OFF_FLAGS, CJT_FLAG_AWAITING_FIRST)
    rawWriteU8(cjt + CJT_OFF_NAME, 0u8)
    dlInit(cjt + CJT_OFF_SCHD_PREV)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_IDLE, MEMORY_ORDER_RELAXED)
    memStU64(u64ToU64Ptr(cjt + CJT_OFF_ROOT_COLOR), rootColor, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(cjt + CJT_OFF_ROOT_LOCK)
}

// Trampoline `@C` functions for CJThreadMcall / CJThreadMcallNosave / CJThreadContextInit:

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampMexit(delCjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(delCjt)
    returnFromTask(delCjt)
    let sch = rawReadU64(delCjt + CJT_OFF_SCHEDULE)
    spinLockAddr(delCjt + CJT_OFF_ROOT_LOCK)
    rawWriteU64(delCjt + CJT_OFF_ARG_START, 0u64)
    memStU64(u64ToU64Ptr(delCjt + CJT_OFF_ROOT_COLOR), 0u64, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(delCjt + CJT_OFF_ROOT_LOCK)
    memStU32(u64ToU32Ptr(delCjt + CJT_OFF_STATE), CJTHREAD_STATE_IDLE, MEMORY_ORDER_RELAXED)
    if (rawReadU64(delCjt + CJT_OFF_BOUND_THR) != 0u64) { unbindWorker(delCjt) }
    cleanCJThreadKeys(delCjt)
    cjthreadFree(delCjt, true)
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) != SCHD_TYPE_DEFAULT) {
        let _ = memSubU64(u64ToU64Ptr(sch + SCH_OFF_CJT_NUM), 1u64)
    }
    processorScheduleLoop()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampEntry(cjt: UInt64): UInt64 {
    let fnPtr = rawReadU64(cjt + CJT_OFF_FUNC)
    let arg = rawReadU64(cjt + CJT_OFF_ARG_START)
    let argSz = UInt64(rawReadU32(cjt + CJT_OFF_ARG_SIZE))
    if (fnPtr != 0u64) {
        let _ = asmCallFn3(fnPtr, arg, argSz, 0u64)
    }
    let mexitFn: CFunc<(UInt64) -> UInt64> = schedTrampMexit
    unsafe {
        CJThreadMcallNosave(CPointer<Unit>(mexitFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampEntryInitMutator(cjt: UInt64): UInt64 {
    let mgr = g_schedMgrPtr
    if (mgr != 0u64) {
        let createMut = rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_CREATE_MUTATOR) * 8u64)
        if (createMut != 0u64) {
            let _ = asmCallFn3(createMut, 0u64, 0u64, 0u64)
        }
    }
    let fnPtr = rawReadU64(cjt + CJT_OFF_FUNC)
    let arg = rawReadU64(cjt + CJT_OFF_ARG_START)
    let argSz = UInt64(rawReadU32(cjt + CJT_OFF_ARG_SIZE))
    if (fnPtr != 0u64) {
        let _ = asmCallFn3(fnPtr, arg, argSz, 0u64)
    }
    if (mgr != 0u64) {
        let destroyMut = rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_DESTROY_MUTATOR) * 8u64)
        if (destroyMut != 0u64) {
            let _ = asmCallFn3(destroyMut, 0u64, 0u64, 0u64)
        }
    }
    let mexitFn: CFunc<(UInt64) -> UInt64> = schedTrampMexit
    unsafe {
        CJThreadMcallNosave(CPointer<Unit>(mexitFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampMpark(parkCjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(parkCjt)
    returnFromTask(parkCjt)
    let sch = rawReadU64(parkCjt + CJT_OFF_SCHEDULE)
    let mutatorPtr = rawReadU64(parkCjt + CJT_OFF_MUTATOR)
    let tls = schedGetTls()
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_UI) {
        let _ = rtHook(SCHED_HOOK_SET_MUTATOR, tls, 0u64, 0u64, 0u64)
    }
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(parkCjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(parkCjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    memStU32(u64ToU32Ptr(parkCjt + CJT_OFF_STATE), CJTHREAD_STATE_PENDING, MEMORY_ORDER_RELEASE)
    let cjt0 = tlsGetCJThread()
    let cbFn = rawReadU64(cjt0 + CJT_OFF_FUNC)
    let cbArg = rawReadU64(cjt0 + CJT_OFF_ARG_START)
    if (cbFn != 0u64) {
        let err = Int32(asmCallFn3(cbFn, cbArg, parkCjt, 0u64))
        if (err != 0i32) {
            // Rollback park: resume parkCjt immediately
            if (g_workerHook == 0u64) { memStU32(u64ToU32Ptr(parkCjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED) }
            rawWriteU32(parkCjt + CJT_OFF_RESULT, UInt32(err))
            if (mutatorPtr != 0u64) {
                let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
                let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
            }
            unsafe {
                CJThreadExecute(u64ToUnitPtr(parkCjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, parkCjt))))
            }
            return 0u64
        }
    }
    processorScheduleLoop()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampMresched(reCjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(reCjt)
    returnFromTask(reCjt)
    let sch = rawReadU64(reCjt + CJT_OFF_SCHEDULE)
    let mutatorPtr = rawReadU64(reCjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(reCjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(reCjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    memStU32(u64ToU32Ptr(reCjt + CJT_OFF_STATE), CJTHREAD_STATE_READY, MEMORY_ORDER_RELEASE)
    let _ = schGlobalQueuePushOne(sch, reCjt)
    wakeAfterEnqueue(sch)
    processorScheduleLoop()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampMraw(parkCjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(parkCjt)
    returnFromTask(parkCjt)
    let mutatorPtr = rawReadU64(parkCjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(parkCjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(parkCjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    memStU32(u64ToU32Ptr(parkCjt + CJT_OFF_STATE), CJTHREAD_STATE_PENDING, MEMORY_ORDER_RELEASE)
    let cjt0 = tlsGetCJThread()
    let nextCjt = rawReadU64(cjt0 + CJT_OFF_ARG_START)
    let thr = curThread()
    let nextBoundThr = rawReadU64(nextCjt + CJT_OFF_BOUND_THR)
    let curBoundCjt = if (thr != 0u64) { rawReadU64(thr + THR_OFF_BOUND_CJT) } else { 0u64 }
    if ((nextBoundThr != 0u64 && nextBoundThr != thr) ||
        (curBoundCjt != 0u64 && curBoundCjt != nextCjt)) {
        // Respect OS-thread binding: hand off `nextCjt` via the normal scheduler path.
        let sch = rawReadU64(nextCjt + CJT_OFF_SCHEDULE)
        memStU32(u64ToU32Ptr(nextCjt + CJT_OFF_STATE), CJTHREAD_STATE_READY, MEMORY_ORDER_RELEASE)
        let _ = schGlobalQueuePushOne(sch, nextCjt)
        wakeAfterEnqueue(sch)
        processorScheduleLoop()
        return 0u64
    }
    let flg = rawReadU32(nextCjt + CJT_OFF_FLAGS)
    rawWriteU32(nextCjt + CJT_OFF_FLAGS, flg & (!CJT_FLAG_AWAITING_FIRST))
    memStU32(u64ToU32Ptr(nextCjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED)
    let tls = schedGetTls()
    rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(nextCjt))
    let nextMut = rawReadU64(nextCjt + CJT_OFF_MUTATOR)
    if (nextMut != 0u64) {
        let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, nextMut, 0u64, 0u64)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, nextMut, tls, 0u64, 0u64)
    }
    unsafe {
        CJThreadExecute(u64ToUnitPtr(nextCjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, nextCjt))))
    }
    return 0u64
}

// WinCjCtxResume loads these three fields even on first dispatch.
// StackLimit describes accessible memory, independent of the compiler guard.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winInitBounds(cjt: UInt64): Unit {
    let ctx = cjt + CJT_OFF_CONTEXT
    let res = rawReadU64(cjt + CJT_OFF_STK_RESV)
    let pooled = rawReadU64(cjt + CJT_OFF_STK_SLAB) != 0u64
    let low = if (pooled) { res - SLOT_MARGIN } else { rawReadU64(cjt + CJT_OFF_STK_TOP) }
    rawWriteU64(ctx + 0xf8u64, low)
    rawWriteU64(ctx + 0x100u64, rawReadU64(cjt + CJT_OFF_STK_BASE))
    let guard = rawReadU64(cjt + CJT_OFF_STK_PROTECT)
    let allocation = if (pooled) { low } else if (res != 0u64) { res } else if (guard != 0u64) { guard } else { low }
    rawWriteU64(ctx + 0x108u64, allocation)
}

// Guarded stacks open pages explicitly. Slab bounds remain constant.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winSetStackLimit(cjt: UInt64, low: UInt64): Unit {
    if (rawReadU64(cjt + CJT_OFF_STK_SLAB) == 0u64) {
        rawWriteU64(cjt + CJT_OFF_CONTEXT + 0xf8u64, low)
        if (tlsGetCJThread() == cjt) { rawWriteU64(asmTlsBase() + 16u64, low) }
    }
}

// Mcall and McallNosave reset SP without going through WinCjCtxResume.
// Rebind the TEB on entry, before calling any worker or managed hooks.
@When[os == "Windows"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func winEnterScheduler(task: UInt64): Unit {
    // Mcall just rebound the task's TLS slot to cjthread0. Read it
    // directly so even TlsGetValue runs with the correct stack bounds.
    let cjt0 = if (g_workerHook != 0u64) {
        rawReadU64(task + CJT_TLS + UInt64(TLD_CJTHREAD_OFFSET))
    } else { tlsGetCJThread() }
    let ctx = cjt0 + CJT_OFF_CONTEXT
    let teb = asmTlsBase()
    rawWriteU64(teb + 8u64, rawReadU64(ctx + 0x100u64))
    rawWriteU64(teb + 16u64, rawReadU64(ctx + 0xf8u64))
    rawWriteU64(teb + 0x1478u64, rawReadU64(ctx + 0x108u64))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthreadMake(cjt: UInt64, fnPtr: UInt64, cjFromC: Bool): Unit {
    let _ = rtHook(SCHED_HOOK_CONSTRUCT_MUTATOR, cjt, 0u64, 0u64, 0u64)
    rawWriteU64(cjt + CJT_OFF_FUNC, fnPtr)
    rawMemZero(cjt + CJT_OFF_CONTEXT, CJT_CTX_SIZE)
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        return
    }
    @When[os == "Windows"]
    let _ = winInitBounds(cjt)
    let stackBase = rawReadU64(cjt + CJT_OFF_STK_CJBASE)
    if (cjFromC) {
        let eFn: CFunc<(UInt64) -> UInt64> = schedTrampEntryInitMutator
        unsafe { CJThreadContextInit(u64ToUnitPtr(cjt + CJT_OFF_CONTEXT), CPointer<Unit>(eFn), u64ToU8Ptr(stackBase)) }
    } else {
        let eFn: CFunc<(UInt64) -> UInt64> = schedTrampEntry
        unsafe { CJThreadContextInit(u64ToUnitPtr(cjt + CJT_OFF_CONTEXT), CPointer<Unit>(eFn), u64ToU8Ptr(stackBase)) }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func cjthread0Make(cjt0: UInt64): Unit {
    let sch = rawReadU64(cjt0 + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    rawWriteU64(cjt0 + CJT_OFF_ID, 0u64)
    rawWriteU32(cjt0 + CJT_OFF_FLAGS, CJT_FLAG_THREAD0)
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        return
    }
    @When[os == "Windows"]
    let _ = winInitBounds(cjt0)
    let stackBase = rawReadU64(cjt0 + CJT_OFF_STK_CJBASE)
    unsafe { CJThreadContextInit(u64ToUnitPtr(cjt0 + CJT_OFF_CONTEXT), CPointer<Unit>(), u64ToU8Ptr(stackBase)) }
}

// `CJThreadAttrInner` layout (120B, matching `cjthread.h:126-133`):
// stackSize@0 (8B), cjFromC@8 (1B), named@9 (1B), name@10 (32B), hasSpecificData@42 (1B), pad, specificData@48 (72B)
const ATTR_OFF_STK_SIZE: UInt64 = 0u64
const ATTR_OFF_CJ_FROM_C: UInt64 = 8u64
const ATTR_OFF_NAMED: UInt64 = 9u64
const ATTR_OFF_NAME: UInt64 = 10u64
const ATTR_OFF_HAS_SPEC: UInt64 = 42u64
const ATTR_OFF_SPEC_DATA: UInt64 = 48u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrInit(attr: UInt64): UInt64 {
    if (attr != 0u64) {
        rawMemZero(attr, 120u64)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrNameSet(attr: UInt64, namePtr: UInt64): Int32 {
    if (attr == 0u64 || namePtr == 0u64) { return ERRNO_SCHD_CJTHREAD_ARG_INVALID }
    var i: UInt64 = 0u64
    while (i < CJTHREAD_NAME_SIZE - 1u64) {
        let ch = rawReadU8(namePtr + i)
        rawWriteU8(attr + ATTR_OFF_NAME + i, ch)
        if (ch == 0u8) { break }
        i = i + 1u64
    }
    rawWriteU8(attr + ATTR_OFF_NAME + i, 0u8)
    rawWriteU8(attr + ATTR_OFF_NAMED, 1u8)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrStackSizeSet(attr: UInt64, sz: UInt32): UInt64 {
    if (attr != 0u64) { rawWriteU64(attr + ATTR_OFF_STK_SIZE, UInt64(sz)) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrCjFromCSet(attr: UInt64, flag: Bool): UInt64 {
    if (attr != 0u64) { rawWriteU8(attr + ATTR_OFF_CJ_FROM_C, if (flag) { 1u8 } else { 0u8 }) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAttrSpecificSet(attr: UInt64, num: UInt32, dataPtr: UInt64): Int32 {
    if (num > CJTHREAD_KEYS_MAX) { return ERRNO_SCHD_CJTHREAD_ARG_INVALID }
    if (num == 0u32) { return 0i32 }
    if (attr == 0u64 || dataPtr == 0u64) { return ERRNO_SCHD_CJTHREAD_ARG_INVALID }
    rawMemZero(attr + ATTR_OFF_SPEC_DATA, UInt64(CJTHREAD_KEYS_MAX) * 8u64)
    // Each CJThreadSpecificDataInner is { key: u32 (0), pad (4), value: void* (8) } = 16 bytes
    var i: UInt32 = 0u32
    while (i < num) {
        let key = rawReadU32(dataPtr + UInt64(i) * 16u64)
        let val = rawReadU64(dataPtr + UInt64(i) * 16u64 + 8u64)
        if (key < CJTHREAD_KEYS_MAX) {
            rawWriteU64(attr + ATTR_OFF_SPEC_DATA + UInt64(key) * 8u64, val)
        }
        i = i + 1u32
    }
    rawWriteU8(attr + ATTR_OFF_HAS_SPEC, 1u8)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeAfterEnqueue(sch: UInt64): Unit {
    let _ = schedLiveProcessorWake(sch, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadNewCore(
    sch: UInt64,
    attr: UInt64,
    fnPtr: UInt64,
    argStart: UInt64,
    argSize: UInt32,
    rootColor: UInt64,
    creatorPc: UInt64,
    creatorFd: UInt64,
    creatorLn: UInt64,
    creatorFlg: UInt64
): UInt64 {
    if (sch == 0u64 || fnPtr == 0u64) { return 0u64 }
    let defStkSize = rawReadU64(sch + SCH_OFF_STK_SIZE)
    let reqStk = if (attr != 0u64) { rawReadU64(attr + ATTR_OFF_STK_SIZE) } else { 0u64 }
    var stkAlign = if (reqStk == 0u64) { defStkSize } else { alignUpU64(reqStk, g_pageSize) }
    let stkGrow = rawReadU32(sch + SCH_OFF_STK_GROW) != 0u32
    if (stkGrow && stkAlign < 8192u64) { stkAlign = alignUpU64(8192u64, g_pageSize) }
    let cjFromC = attr != 0u64 && rawReadU8(attr + ATTR_OFF_CJ_FROM_C) != 0u8
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))

    let cid = nextThreadId()
    var cjt = 0u64
    if (stkAlign == defStkSize && schType == SCHD_TYPE_DEFAULT) {
        let p = ownedProcessor(sch)
        cjt = if (p != 0u64) { procFreelistGet(p) } else { schGfreelistGet(sch) }
        if (cjt != 0u64 && !resetCachedStack(cjt)) {
            allCJThreadRemove(cjt)
            cjthreadMemFree(cjt)
            cjt = 0u64
        }
    }
    var newlyCreated = false
    if (cjt == 0u64) {
        cjt = cjthreadMemAlloc(sch, stkAlign, stkGrow)
        if (cjt == 0u64) { return 0u64 }
        newlyCreated = true
    }
    rawWriteU64(cjt + CJT_OFF_SCHEDULE, sch)
    cjthreadInitFields(cjt, argStart, argSize, rootColor)
    if (attr != 0u64) {
        if (rawReadU8(attr + ATTR_OFF_NAMED) != 0u8) {
            rawMemCopy(cjt + CJT_OFF_NAME, attr + ATTR_OFF_NAME, CJTHREAD_NAME_SIZE)
        }
        if (rawReadU8(attr + ATTR_OFF_HAS_SPEC) != 0u8) {
            rawMemCopy(cjt + CJT_OFF_LOCAL_DATA, attr + ATTR_OFF_SPEC_DATA, UInt64(CJTHREAD_KEYS_MAX) * 8u64)
        }
    }
    rawWriteU64(cjt + CJT_OFF_ID, cid)
    rawWriteU64(cjt + CJT_OFF_CREATOR_PC, creatorPc)
    rawWriteU64(cjt + CJT_OFF_CREATOR_FD, creatorFd)
    rawWriteU64(cjt + CJT_OFF_CREATOR_LN, creatorLn)
    rawWriteU64(cjt + CJT_OFF_CREATOR_FLG, creatorFlg)
    if (newlyCreated) {
        allCJThreadAdd(cjt)
    }
    cjthreadMake(cjt, fnPtr, cjFromC)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_READY, MEMORY_ORDER_RELEASE)
    if (schType != SCHD_TYPE_DEFAULT) {
        let _ = memAddU64(u64ToU64Ptr(sch + SCH_OFF_CJT_NUM), 1u64)
    }
    if (schType == SCHD_TYPE_EXCLUSIVE) {
        return cjt
    }
    // Enqueue onto local processor if on same schedule, else global queue
    let localProc = ownedProcessor(sch)
    if (localProc != 0u64) {
        let _ = procEnqueue(localProc, cjt, false)
    } else {
        let _ = schGlobalQueuePushOne(sch, cjt)
    }
    // Match C++ CJThreadNew: every publication reaches WakeAfterEnqueue.  The
    // helper suppresses only when a real searcher is already reserved.
    wakeAfterEnqueue(sch)
    return cjt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadNew(
    sch: UInt64,
    attr: UInt64,
    fnPtr: UInt64,
    argStart: UInt64,
    argSize: UInt32,
    createSource: UInt32,
    rootColor: UInt64
): UInt64 {
    let _ = createSource
    return schedLiveCJThreadNewCore(sch, attr, fnPtr, argStart, argSize, rootColor, 0u64, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadNewWithCreator(
    sch: UInt64,
    attr: UInt64,
    fnPtr: UInt64,
    argStart: UInt64,
    argSize: UInt32,
    createSource: UInt32,
    rootColor: UInt64,
    creatorPtr: UInt64
): UInt64 {
    let _ = createSource
    var ip = 0u64
    var funcStart = 0u64
    var funcDesc = 0u64
    if (creatorPtr != 0u64) {
        ip = rawReadU64(creatorPtr + 0u64)
        funcStart = rawReadU64(creatorPtr + 8u64)
        funcDesc = rawReadU64(creatorPtr + 16u64)
    }
    return schedLiveCJThreadNewCore(sch, attr, fnPtr, argStart, argSize, rootColor, ip, funcStart, funcDesc, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadNewToDefault(attr: UInt64, fnPtr: UInt64, argStart: UInt64, argSize: UInt32): UInt64 {
    let defSch = g_schedManagerAbi.words[1]
    return schedLiveCJThreadNewCore(defSch, attr, fnPtr, argStart, argSize, 0u64, 0u64, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadParkInForeign(cjt: UInt64, cbFn: UInt64, arg: UInt64): Int32 {
    unsafe { CJThreadContextGet(u64ToUnitPtr(cjt + CJT_OFF_CONTEXT)) }
    let mutatorPtr = rawReadU64(cjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(cjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(cjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_PRE_SLEEP, MEMORY_ORDER_SEQ_CST)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_PENDING, MEMORY_ORDER_RELEASE)
    if (cbFn != 0u64) {
        let err = Int32(asmCallFn3(cbFn, arg, cjt, 0u64))
        if (err != 0i32) {
            memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED)
            rawWriteU32(cjt + CJT_OFF_RESULT, UInt32(err))
            memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
            let tls = schedGetTls()
            if (mutatorPtr != 0u64) {
                let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
                let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
            }
            return err
        }
    }
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_SLEEP, MEMORY_ORDER_SEQ_CST)
    futexSemWait(thr + THR_OFF_SEM)
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED)
    let tls = schedGetTls()
    if (mutatorPtr != 0u64) {
        let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadPark(cbFn: UInt64, traceEv: UInt32, arg: UInt64): Int32 {
    let _ = traceEv
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return ERRNO_SCHD_CJTHREAD_NULL }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        return schedLiveCJThreadParkInForeign(cjt, cbFn, arg)
    }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    let cjt0 = rawReadU64(thr + THR_OFF_CJTHREAD0)
    rawWriteU64(cjt0 + CJT_OFF_FUNC, cbFn)
    rawWriteU64(cjt0 + CJT_OFF_ARG_START, arg)
    rawWriteU32(cjt + CJT_OFF_RESULT, 0u32)
    rawWriteU64(cjt + CJT_OFF_POLL_OWNER, rawReadU64(thr + THR_OFF_PROCESSOR))
    let mparkFn: CFunc<(UInt64) -> UInt64> = schedTrampMpark
    let depth = workerCall(MN_SUSPEND_SAFE, 0u64, 0u64)
    unsafe {
        CJThreadMcall(CPointer<Unit>(mparkFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    let _ = workerCall(MN_RESTORE_SAFE, depth, 0u64)
    rawWriteU64(cjt + CJT_OFF_POLL_OWNER, 0u64)
    return Int32(rawReadU32(cjt + CJT_OFF_RESULT))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadReadyForBroadcast(cjt: UInt64, deferWakeSch: UInt64): Bool {
    if (cjt == 0u64) { return false }
    let stPtr = u64ToU32Ptr(cjt + CJT_OFF_STATE)
    if (memCasU32(stPtr, CJTHREAD_STATE_PENDING, CJTHREAD_STATE_READY) != CJTHREAD_STATE_PENDING) {
        return false
    }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        let _ = schedLiveProcessorWake(sch, 0u64)
        return false
    }
    let local = ownedProcessor(sch)
    if (local != 0u64) {
        let enq = procEnqueue(local, cjt, false)
        if (enq < 0i32) { return false }
        // Only a P owner can dispatch a single completion itself. A detached
        // ring issuer still has scheduler TLS but must wake a dispatcher.
        if (sch == deferWakeSch) { return true }
    } else {
        let _ = schGlobalQueuePushOne(sch, cjt)
    }
    wakeAfterEnqueue(sch)
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadReady(cjt: UInt64): UInt64 {
    let _ = schedLiveCJThreadReadyForBroadcast(cjt, 0u64)
    return 0u64
}

// One speculative wake. A failed locked idle lookup records need without
// advertising a searcher. At lock boundaries need implies S == F == 0.
const ELECT_STOP = 0u32
const ELECT_NEED = 1u32
const ELECT_RETRY = 2u32
const ELECT_COVERED = 3u32
const ELECT_STARTED = 4u32
const ELECT_OWNED = 5u32

const BATCH_WAKE_LIMIT: UInt32 = 4u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAddBatch(listPtr: UInt64, num: UInt32): Int32 {
    if (listPtr != 0u64 && num != 0u32) { injectRuns(listPtr, UInt64(num), curProcessor()) }
    return 0i32
}

// Identify each homogeneous run before publishing any pointer in it.
// Poll readiness already owns the PENDING -> READY transition.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func injectRuns(base: UInt64, count: UInt64, owner: UInt64): Unit {
    var i = 0u64
    while (i < count) {
        let start = i
        let first = rawReadU64(base + i * 8u64)
        i++
        if (first == 0u64) { continue }
        let sch = rawReadU64(first + CJT_OFF_SCHEDULE)
        while (i < count) {
            let task = rawReadU64(base + i * 8u64)
            if (task == 0u64 || rawReadU64(task + CJT_OFF_SCHEDULE) != sch) { break }
            i++
        }
        inject(sch, owner, base + start * 8u64, i - start)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func inject(sch: UInt64, owner: UInt64, base: UInt64, n: UInt64): Unit {
    let kind = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (kind == SCHD_TYPE_FOREIGN) { wakeAfterEnqueue(sch); return }
    let idle = UInt64(memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE))
    var prefix = n
    if (owner != 0u64 && owner == ownedProcessor(sch)) {
        var half = if (kind == SCHD_TYPE_DEFAULT) { (n + 1u64) / 2u64 } else { 0u64 }
        if (half > PROC_RUNQ_CAP / 2u64) { half = PROC_RUNQ_CAP / 2u64 }
        prefix = if (n - half < idle) { n - half } else { idle }
    }
    if (prefix != 0u64) { let _ = schGlobalQueuePushList(sch, base, UInt32(prefix)) }
    var copied = 0u64
    if (prefix < n) {
        let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(owner + PROC_OFF_DEQUE))
        copied = runqPutBatch(dq, u64ToU64Ptr(base + prefix * 8u64), n - prefix)
        if (prefix + copied < n) {
            let _ = schGlobalQueuePushList(sch, base + (prefix + copied) * 8u64, UInt32(n - prefix - copied))
        }
    }
    atomicFence(MEMORY_ORDER_SEQ_CST)
    let burst = n - copied >= 4u64 && 3u64 * idle > 2u64 * UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let _ = wakeProcessors(sch, owner, if (burst) { BATCH_WAKE_LIMIT } else { 1u32 })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveResched(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0i32 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_FOREIGN || schType == SCHD_TYPE_EXCLUSIVE) {
        return 0i32
    }
    if (rawReadU64(cjt + CJT_OFF_BOUND_THR) != 0u64) {
        return 0i32
    }
    let mreschedFn: CFunc<(UInt64) -> UInt64> = schedTrampMresched
    let depth = workerCall(MN_SUSPEND_SAFE, 0u64, 0u64)
    unsafe {
        CJThreadMcall(CPointer<Unit>(mreschedFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    let _ = workerCall(MN_RESTORE_SAFE, depth, 0u64)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveTryResched(): Int32 {
    let p = curProcessor()
    if (p == 0u64) { return 0i32 }
    let overload = memLdU64(u64ToU64Ptr(p + PROC_OFF_SCHED_CNT), MEMORY_ORDER_RELAXED) - memLdU64(u64ToU64Ptr(p + PROC_OFF_LAST_SCHED_CNT), MEMORY_ORDER_RELAXED)
    if (overload > 100u64 && (overload % 100u64) != 0u64) {
        return 1i32
    }
    return schedLiveResched()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLivePreemptResched(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64 || (rawReadU32(cjt + CJT_OFF_FLAGS) & CJT_FLAG_THREAD0) != 0u32) { return 0u64 }
    if (tlsGetPreemptFlag() != PREEMPT_DO_FLAG) { return 0u64 }
    tlsSetPreemptFlag(0u64)
    if (rawReadU32(cjt + CJT_OFF_PREEMPT_OFF) != 0u32) { return 0u64 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let _ = memAddU64(u64ToU64Ptr(sch + SCH_OFF_PREEMPT_CNT), 1u64)
    let _ = schedLiveResched()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadWait(): UInt64 {
    let _ = schedLiveCJThreadPark(0u64, 0u32, 0u64)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadResumeAndWait(readyCjt: UInt64): UInt64 {
    let thr = curThread()
    if (thr == 0u64) { return 0u64 }
    let cjt0 = rawReadU64(thr + THR_OFF_CJTHREAD0)
    rawWriteU64(cjt0 + CJT_OFF_ARG_START, readyCjt)
    let mrawFn: CFunc<(UInt64) -> UInt64> = schedTrampMraw
    let depth = workerCall(MN_SUSPEND_SAFE, 0u64, 0u64)
    unsafe {
        CJThreadMcall(CPointer<Unit>(mrawFn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    let _ = workerCall(MN_RESTORE_SAFE, depth, 0u64)
    return 0u64
}

// =============================================================================
// 15. Processor & Carrier OS Thread Scheduling Engine
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procRelease(proc: UInt64): Unit {
    if (proc == 0u64) { return }
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    ackDirect(proc)
    let thr = memLdU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE)
    memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
    if (thr != 0u64) {
        rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
    }
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
        memStU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_EXITING, MEMORY_ORDER_RELEASE)
        notifyExitWaiters()
    } else {
        spinLockAddr(sch + SCH_IDLE_LOCK)
        procFreeBack(sch, proc)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func maskWord(sch: UInt64, index: UInt64, kind: UInt64): CPointer<UInt32> {
    return u64ToU32Ptr(sch + SCH_MASKS + (index >> 5u64) * SCH_MASK_STRIDE + kind)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func maskHas(sch: UInt64, index: UInt64, kind: UInt64): Bool {
    let word = memLdU32(maskWord(sch, index, kind), MEMORY_ORDER_ACQUIRE)
    return (word & (1u32 << UInt32(index & 31u64))) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func maskSet(sch: UInt64, proc: UInt64, kind: UInt64, value: Bool): Unit {
    let index = UInt64(rawReadU32(proc + PROC_OFF_INDEX))
    let bit = 1u32 << UInt32(index & 31u64)
    let word = maskWord(sch, index, kind)
    if (value) { let _ = atomicFetchOrU32(word, bit) }
    else { let _ = atomicFetchAndU32(word, !bit) }
}

// Caller holds SCH_IDLE_LOCK or is initializing the group.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func idlePush(sch: UInt64, proc: UInt64): Unit {
    rawWriteU64(proc + PROC_OFF_IDLE_NEXT, rawReadU64(sch + SCH_IDLE_HEAD))
    rawWriteU64(sch + SCH_IDLE_HEAD, proc)
    maskSet(sch, proc, IDLE_MASK, true)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleLive(sch: UInt64): Bool {
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    return st == SCHD_STATE_RUNNING || st == SCHD_STATE_SUSPENDING
}

// SCH_IDLE_LOCK serializes list membership, all increases of the search
// count, and the decision to release a P. Never post or create under it.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func popLocked(sch: UInt64): UInt64 {
    let p = rawReadU64(sch + SCH_IDLE_HEAD)
    if (p == 0u64) { return 0u64 }
    if (memCasU32(u64ToU32Ptr(p + PROC_OFF_STATE), PROC_STATE_IDLE, PROC_STATE_RUNNING) != PROC_STATE_IDLE) {
        cjTrap()
    }
    rawWriteU64(sch + SCH_IDLE_HEAD, rawReadU64(p + PROC_OFF_IDLE_NEXT))
    rawWriteU64(p + PROC_OFF_IDLE_NEXT, 0u64)
    maskSet(sch, p, IDLE_MASK, false)
    let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), 1u32)
    return p
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procAlloc(sch: UInt64, _: UInt64): UInt64 {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    let p = if (scheduleLive(sch)) { popLocked(sch) } else { 0u64 }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    if (p != 0u64) { wakeSchmon(sch) }
    return p
}

// Caller holds SCH_IDLE_LOCK and has discharged any outstanding need.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procFreeBack(sch: UInt64, proc: UInt64): Unit {
    idlePush(sch, proc)
    memStU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_IDLE, MEMORY_ORDER_RELEASE)
    let _ = memAddU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func installProcessor(thr: UInt64, proc: UInt64): Unit {
    rawWriteU64(thr + THR_OFF_PROCESSOR, proc)
    memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), thr, MEMORY_ORDER_RELEASE)
}

// Only consume after acquiring the post. A detached I/O issuer may still
// be running completion callbacks between assignment and that acquire.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func consumeAssignment(thr: UInt64): Unit {
    let p = rawReadU64(thr + THR_OFF_NEXT_PROC)
    if (p == 0u64) { return }
    rawWriteU64(thr + THR_OFF_NEXT_PROC, 0u64)
    installProcessor(thr, p)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dropSearch(sch: UInt64, thr: UInt64): Unit {
    rawWriteU32(thr + THR_OFF_SEARCHING, 0u32)
    let _ = dropSearch(sch)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dropSearch(sch: UInt64): Bool {
    let old = memSubU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), 1u32)
    if (old == 0u32) { cjTrap() }
    atomicFence(MEMORY_ORDER_SEQ_CST)
    return old == 1u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func resetSpinning(sch: UInt64, thr: UInt64): Unit {
    dropSearch(sch, thr)
    let _ = elect(sch, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procThreadExit(): Unit {
    let thr = curThread()
    if (thr == 0u64) { return }
    let sch = tlsGetSchedule()
    let _ = workerIO(thr, WORKER_IO_EXIT)
    // ScheduleStop runs on a cjthread that still has to finalize the runtime. If
    // the bootstrap carrier returned here, `main` would call exit() and destroy
    // static state underneath it, so carriers of the default schedule park.
    let park = sch != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT &&
        memLdU32(unsafe { CPointer<UInt32>(inout g_schedThreadExit) }, MEMORY_ORDER_ACQUIRE) == 0u32
    if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) {
        dropSearch(sch, thr)
    }
    // Releasing the processor lets the stopper continue: no schedule access after it.
    let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (proc != 0u64) {
        procRelease(proc)
    }
    while (park && memLdU32(unsafe { CPointer<UInt32>(inout g_schedThreadExit) }, MEMORY_ORDER_ACQUIRE) == 0u32) {
        let _ = sysFutexWaitRelNanos(UInt64(unsafe { CPointer<UInt8>(inout g_schedThreadExit).toUIntNative() }), 0u32, 10_000_000_000u64)
    }
    unsafe { CJThreadContextSet(u64ToUnitPtr(thr + THR_OFF_CONTEXT)) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampThreadEntry(thr: UInt64): UInt64 {
    let _ = rtHook(SCHED_HOOK_SET_CJ_PROC_FLAG, 1u64, 0u64, 0u64, 0u64)
    let _ = rtHook(SCHED_HOOK_INSTALL_ALT_STACK, 0u64, 0u64, 0u64, 0u64)
    futexSemWait(thr + THR_OFF_SEM)
    consumeAssignment(thr)
    let cjt0 = rawReadU64(thr + THR_OFF_CJTHREAD0)
    if (cjt0 == 0u64) { return 0u64 }
    let sch = rawReadU64(cjt0 + CJT_OFF_SCHEDULE)
    tlsSetSchedule(sch)
    if (rawReadU64(thr + THR_OFF_PROCESSOR) == 0u64) { return 0u64 }
    rawWriteU64(cjt0 + CJT_OFF_THREAD, thr)
    rawWriteU64(thr + THR_OFF_CJTHREAD, cjt0)
    rawWriteU64(thr + THR_OFF_TID, UInt64(sysGetTid()))
    tlsSetCJThread(cjt0)
    let tls = schedGetTls()
    tlsSetPreemptFlag(0u64)
    rawWriteU64(thr + THR_OFF_PREEMPT_FLAG, tls + UInt64(TLD_PREEMPT_FLAG_OFFSET))
    rawWriteU64(thr + THR_OFF_PREEMPT_REQ, tls + 48u64) // offsetof(ThreadLocalData, pollingWord)
    unsafe { CJThreadContextGet(u64ToUnitPtr(thr + THR_OFF_CONTEXT)) }
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (st == SCHD_STATE_RUNNING || st == SCHD_STATE_SUSPENDING) {
        processorScheduleLoop()
    }
    if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) {
        dropSearch(sch, thr)
    }
    procRelease(rawReadU64(thr + THR_OFF_PROCESSOR))
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocSchedulerStack(sch: UInt64): UInt64 {
    // Scheduler frames never grow and run timer, netpoll and worker hooks.
    let size = rawReadU64(sch + SCH_OFF_STK_SIZE)
    return cjthreadMemAlloc(sch, if (size < 131072u64) { 131072u64 } else { size }, false)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadCreate(sch: UInt64): UInt64 {
    let thr = schedCalloc(THR_TOTAL_ALLOC)
    if (thr == 0u64) { return 0u64 }
    let cjt0 = allocSchedulerStack(sch)
    if (cjt0 == 0u64) {
        schedFree(thr)
        return 0u64
    }
    cjthread0Make(cjt0)
    dlInit(thr + THR_OFF_LINK_PREV)
    dlInit(thr + THR_OFF_ALL_PREV)
    rawWriteU32(thr + THR_OFF_STATE, THR_STATE_INIT)
    rawWriteU64(thr + THR_OFF_CJTHREAD0, cjt0)
    rawWriteU32(thr + THR_OFF_SEM, 0u32)
    let thrStk = rawReadU64(sch + SCH_OFF_THR_STK_SIZE)
    let entryFn: CFunc<(UInt64) -> UInt64> = schedTrampThreadEntry
    let err = rtHook(SCHED_HOOK_PTHREAD_CREATE, thr + THR_OFF_OS_THREAD, thrStk, UInt64(CPointer<Unit>(entryFn).toUIntNative()), thr)
    if (err != 0u64) {
        cjthreadMemFree(cjt0)
        schedFree(thr)
        return 0u64
    }
    spinLockAddr(sch + SCH_OFF_ALLTHR_LOCK)
    dlPushTail(sch + SCH_OFF_ALLTHR_PREV, thr + THR_OFF_ALL_PREV)
    spinUnlockAddr(sch + SCH_OFF_ALLTHR_LOCK)
    return thr
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func takeIdleThreadLocked(sch: UInt64): UInt64 {
    if (dlIsEmpty(sch + SCH_OFF_THR_HEAD_PREV)) { return 0u64 }
    let nd = rawReadU64(sch + SCH_OFF_THR_HEAD_NEXT)
    dlRemove(nd)
    let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_THR_FREE_NUM), 1u32)
    return nd - THR_OFF_LINK_PREV
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadAlloc(sch: UInt64): UInt64 {
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_THR_FREE_NUM), MEMORY_ORDER_ACQUIRE) > 0u32) {
        spinLockAddr(sch + SCH_OFF_THR_LOCK)
        let idle = takeIdleThreadLocked(sch)
        spinUnlockAddr(sch + SCH_OFF_THR_LOCK)
        if (idle != 0u64) { return idle }
    }
    if (g_workerHook == 0u64) { return threadCreate(sch) }
    // procRelease can precede publication to the idle list. Reserve a
    // worker separately so this gap cannot grow the pool. Bound workers
    // cannot dispatch other tasks and are excluded until they unbind.
    let count = u64ToU32Ptr(sch + SCH_OFF_UNBOUND_WORKERS)
    // One additional M can be blocked in epoll without a P.
    let limit = rawReadU32(sch + SCH_OFF_PROC_NUM) + 1u32
    if (memAddU32(count, 1u32) >= limit) {
        let _ = memSubU32(count, 1u32)
        return 0u64
    }
    let created = threadCreate(sch)
    if (created == 0u64) { let _ = memSubU32(count, 1u32) }
    return created
}

// A bound carrier or syscall retake can give up a P with local work.
// Publish that work before the idle mask hides it from thieves.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func publishLocalWork(sch: UInt64, proc: UInt64): Unit {
    let next = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), 0u64)
    if (next != 0u64) { let _ = schGlobalQueuePushOne(sch, next) }
    let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
    var buf = VArray<UInt64, $32>(repeat: 0u64)
    let ptr = unsafe { CPointer<UInt64>(inout buf) }
    while (true) {
        let n = runqGrab(dq, ptr, 32u64)
        if (n == 0u64) { return }
        let _ = schGlobalQueuePushList(sch, UInt64(ptr.toUIntNative()), UInt32(n))
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func notifyExitWaiters(): Unit {
    let _ = memAddU32(unsafe { CPointer<UInt32>(inout g_schedExitEpoch) }, 1u32)
    let _ = sysFutexWakeAddr(UInt64(unsafe { CPointer<UInt8>(inout g_schedExitEpoch).toUIntNative() }), 0x7FFF_FFFFi32)
}

const BIND_SEARCH = 1u32
const BIND_BURST = 2u32
const BIND_DONATE = 3u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func startLocked(sch: UInt64): Unit {
    rawWriteU32(sch + SCH_STARTING, rawReadU32(sch + SCH_STARTING) + 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func admitDonation(sch: UInt64): Bool {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    let live = scheduleLive(sch)
    if (live) { startLocked(sch) }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    return live
}

// Last schedule access for the binder. The receiver may already have
// dispatched, retired or transferred this P to yet another M.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func finishStart(sch: UInt64): Unit {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    let left = rawReadU32(sch + SCH_STARTING) - 1u32
    rawWriteU32(sch + SCH_STARTING, left)
    let notify = left == 0u32 && !scheduleLive(sch)
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    if (notify) { notifyExitWaiters() }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func closeAdmission(sch: UInt64): Unit {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_EXITING, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_NEED_SPINNING), 0u32, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_RETRY), 0u32, MEMORY_ORDER_RELEASE)
    while (rawReadU32(sch + SCH_STARTING) != 0u32) {
        let epoch = memLdU32(unsafe { CPointer<UInt32>(inout g_schedExitEpoch) }, MEMORY_ORDER_ACQUIRE)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        let _ = sysFutexWaitRelNanos(UInt64(unsafe { CPointer<UInt8>(inout g_schedExitEpoch).toUIntNative() }), epoch, 1_000_000u64)
        spinLockAddr(sch + SCH_IDLE_LOCK)
    }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    atomicFence(MEMORY_ORDER_SEQ_CST)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ackDirectLocked(sch: UInt64, proc: UInt64): Unit {
    rawWriteU32(proc + PROC_DIRECT, 0u32)
    rawWriteU32(sch + SCH_DIRECT, rawReadU32(sch + SCH_DIRECT) - 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ackDirect(proc: UInt64): Unit {
    if (rawReadU32(proc + PROC_DIRECT) == 0u32) { return }
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    spinLockAddr(sch + SCH_IDLE_LOCK)
    ackDirectLocked(sch, proc)
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
}

// T -> L is the sole nested acquisition. A registering carrier either
// appears in our second probe or observes the durable retry after T.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func bindReserved(sch: UInt64, proc: UInt64, reason: UInt32): Bool {
    var thr = threadAlloc(sch)
    let drained = thr == 0u64 && reason == BIND_DONATE
    if (thr == 0u64) {
        if (drained) { publishLocalWork(sch, proc) }
        spinLockAddr(sch + SCH_OFF_THR_LOCK)
        thr = takeIdleThreadLocked(sch)
        if (thr == 0u64) {
            spinLockAddr(sch + SCH_IDLE_LOCK)
            let live = scheduleLive(sch)
            let retry = u64ToU32Ptr(sch + SCH_RETRY)
            let notify = live && memLdU32(retry, MEMORY_ORDER_ACQUIRE) == 0u32
            if (live) {
                memStU32(retry, 1u32, MEMORY_ORDER_RELEASE)
                memStU32(u64ToU32Ptr(sch + SCH_NEED_SPINNING), 0u32, MEMORY_ORDER_RELEASE)
            }
            if (reason == BIND_SEARCH) { let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), 1u32) }
            if (reason == BIND_BURST) { ackDirectLocked(sch, proc) }
            if (live) { procFreeBack(sch, proc) }
            else { memStU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_EXITING, MEMORY_ORDER_RELEASE) }
            spinUnlockAddr(sch + SCH_IDLE_LOCK)
            spinUnlockAddr(sch + SCH_OFF_THR_LOCK)
            atomicFence(MEMORY_ORDER_SEQ_CST)
            if (live) { schedLiveNetpollBreak(sch) }
            if (notify) { signalSchmon() }
            finishStart(sch)
            return false
        }
        spinUnlockAddr(sch + SCH_OFF_THR_LOCK)
    }
    rawWriteU64(thr + THR_OFF_NEXT_PROC, proc)
    rawWriteU32(thr + THR_OFF_SEARCHING, if (reason == BIND_SEARCH) { 1u32 } else { 0u32 })
    futexSemPost(thr + THR_OFF_SEM)
    if (drained) { wakeAfterEnqueue(sch) }
    finishStart(sch)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadSleepLoop(thr: UInt64): Unit {
    let sch = tlsGetSchedule()
    while (true) {
        // A bound task or syscall retake can detach this thread from its
        // processor while it still owns completions for other tasks.
        if (memLdU32(u64ToU32Ptr(thr + THR_OFF_SEM), MEMORY_ORDER_ACQUIRE) == 0u32 &&
            workerIO(thr, WORKER_IO_IDLE)) { continue }
        futexSemWait(thr + THR_OFF_SEM)
        consumeAssignment(thr)
        let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
            procThreadExit()
        }
        if (rawReadU64(thr + THR_OFF_PROCESSOR) != 0u64) {
            return
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadStop(sch: UInt64): Unit {
    let thr = curThread()
    if (thr == 0u64) { return }
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_INIT, MEMORY_ORDER_RELAXED)
    spinLockAddr(sch + SCH_OFF_THR_LOCK)
    dlPushHead(sch + SCH_OFF_THR_HEAD_PREV, thr + THR_OFF_LINK_PREV)
    let _ = memAddU32(u64ToU32Ptr(sch + SCH_OFF_THR_FREE_NUM), 1u32)
    spinUnlockAddr(sch + SCH_OFF_THR_LOCK)
    atomicFence(MEMORY_ORDER_SEQ_CST)
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT && probeDemand(sch)) {
        let _ = elect(sch, 0u64)
    }
    threadSleepLoop(thr)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleHasAnyWork(sch: UInt64): Bool {
    if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_SEQ_CST) != 0u64) {
        return true
    }
    if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_SEQ_CST) != 0u64) {
        return true
    }
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        if (localWork(procAt(sch, i))) { return true }
        i = i + 1u64
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcessorWake(sch: UInt64, hintProc: UInt64): UInt64 {
    if (sch == 0u64) { return 0u64 }
    // StoreLoad after ALL destinations (including runnext and FIFO).
    // Pairs with dropSearch, tryRetire and idle carrier registration.
    atomicFence(MEMORY_ORDER_SEQ_CST)
    return wakeProcessors(sch, hintProc, 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeProcessors(sch: UInt64, _: UInt64, limit: UInt32): UInt64 {
    if (sch == 0u64) { return 0u64 }
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (st == SCHD_STATE_INIT || st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
        return 0u64
    }
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType != SCHD_TYPE_DEFAULT) {
        let thr0 = rawReadU64(sch + SCH_OFF_THREAD0)
        if (thr0 == 0u64 || thr0 == curThread()) { return 0u64 }
        while (memLdU32(u64ToU32Ptr(thr0 + THR_OFF_STATE), MEMORY_ORDER_ACQUIRE) == THR_STATE_PRE_SLEEP) {
            asmCpuPause()
        }
        if (memLdU32(u64ToU32Ptr(thr0 + THR_OFF_STATE), MEMORY_ORDER_ACQUIRE) == THR_STATE_SLEEP) {
            futexSemPost(thr0 + THR_OFF_SEM)
        }
        return 0u64
    }
    let result = elect(sch, 0u64)
    if (limit == BATCH_WAKE_LIMIT && (result == ELECT_STARTED || result == ELECT_COVERED)) { startBurst(sch) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func acceptSearchLocked(sch: UInt64): Unit {
    memStU32(u64ToU32Ptr(sch + SCH_NEED_SPINNING), 0u32, MEMORY_ORDER_RELEASE)
    let retry = u64ToU32Ptr(sch + SCH_RETRY)
    if (memLdU32(retry, MEMORY_ORDER_RELAXED) != 0u32) { memStU32(retry, 0u32, MEMORY_ORDER_RELEASE) }
}

// Single-searcher election backbone (0 -> 1 searcher).
// Intentionally does NOT gate on `effectiveWidth` (likewise `popLocked`/`procAlloc`):
// 1. Preserves zero single-wake latency regression and single-searcher liveness
//    (`NoLostWakeup` / `WorkServed` / `TimerServed`).
// 2. `schedLiveSyscallEnter` moves a P into `PROC_STATE_SYSCALL` without changing
//    `PROC_FREE_NUM`, and `schmonCheckProcPreempt` only retakes syscall-blocked Ps
//    when `PROC_FREE_NUM == 0`; refusing idle Ps in `elect`/`popLocked`/`procAlloc`
//    while `PROC_FREE_NUM > 0` could deadlock if `effectiveWidth` Ps enter syscalls.
// `SCH_WIDTH_LIMIT` (`effectiveWidth`) is enforced at concurrency fan-out and
// work-stealing amplification gates (`startBurst` and `searchCapacity`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func elect(sch: UInt64, receiver: UInt64): UInt32 {
    if (!scheduleLive(sch)) { return ELECT_STOP }
    let count = u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM)
    let need = u64ToU32Ptr(sch + SCH_NEED_SPINNING)
    if (memLdU32(count, MEMORY_ORDER_ACQUIRE) != 0u32 || memLdU32(need, MEMORY_ORDER_ACQUIRE) != 0u32) {
        return ELECT_COVERED
    }
    spinLockAddr(sch + SCH_IDLE_LOCK)
    if (!scheduleLive(sch)) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return ELECT_STOP
    }
    if (memLdU32(count, MEMORY_ORDER_ACQUIRE) != 0u32) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return ELECT_COVERED
    }
    let p = popLocked(sch)
    if (p == 0u64) {
        memStU32(need, 1u32, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return ELECT_NEED
    }
    if (memCasU32(count, 0u32, 1u32) != 0u32) { cjTrap() }
    acceptSearchLocked(sch)
    if (receiver == 0u64) { startLocked(sch) }
    else {
        installProcessor(receiver, p)
        rawWriteU32(receiver + THR_OFF_SEARCHING, 1u32)
    }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    wakeSchmon(sch)
    if (receiver != 0u64) { return ELECT_OWNED }
    return if (finishSearchWake(sch, p)) { ELECT_STARTED } else { ELECT_RETRY }
}

// Existing native entry points. Admission now covers both the P and
// the start, so a null P carries no credit to roll back.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func finishSearchWake(sch: UInt64, proc: UInt64): Bool {
    if (proc == 0u64) { return elect(sch, 0u64) == ELECT_STARTED }
    return threadAllocBindProcessor(proc, true)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func threadAllocBindProcessor(proc: UInt64, searching: Bool): Bool {
    return bindReserved(rawReadU64(proc + PROC_OFF_SCHEDULE), proc, if (searching) { BIND_SEARCH } else { BIND_DONATE })
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec @Frozen
func effectiveWidth(sch: UInt64): UInt64 {
    let total = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let lim = UInt64(memLdU32(u64ToU32Ptr(sch + SCH_WIDTH_LIMIT), MEMORY_ORDER_ACQUIRE))
    if (lim == 0u64 || lim > total) { return total }
    return lim
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWidthTarget(sch: UInt64): UInt32 {
    if (sch == 0u64) { return 0u32 }
    return UInt32(effectiveWidth(sch))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWidthRecommended(sch: UInt64): UInt32 {
    if (sch == 0u64) { return 0u32 }
    let rec = memLdU32(u64ToU32Ptr(sch + SCH_WIDTH_RECOMMENDED), MEMORY_ORDER_ACQUIRE)
    return if (rec == 0u32) { rawReadU32(sch + SCH_OFF_PROC_NUM) } else { rec }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func startBurst(sch: UInt64): Unit {
    let total = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let width = effectiveWidth(sch)
    var budget = BATCH_WAKE_LIMIT - 1u32
    while (budget != 0u32) {
        spinLockAddr(sch + SCH_IDLE_LOCK)
        let direct = rawReadU32(sch + SCH_DIRECT)
        let searching = memLdU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), MEMORY_ORDER_ACQUIRE)
        let free = memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE)
        let active = if (total > UInt64(free)) { total - UInt64(free) } else { 0u64 }
        if (!scheduleLive(sch) || memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32 ||
            searching == 0u32 || direct >= BATCH_WAKE_LIMIT - 1u32 || searching + direct >= BATCH_WAKE_LIMIT ||
            active >= width || 3u64 * UInt64(free) <= 2u64 * total ||
            memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) <= UInt64(direct) + 1u64) {
            spinUnlockAddr(sch + SCH_IDLE_LOCK)
            return
        }
        let proc = popLocked(sch)
        if (proc == 0u64) {
            spinUnlockAddr(sch + SCH_IDLE_LOCK)
            return
        }
        rawWriteU32(proc + PROC_DIRECT, 1u32)
        rawWriteU32(sch + SCH_DIRECT, direct + 1u32)
        startLocked(sch)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        wakeSchmon(sch)
        if (!bindReserved(sch, proc, BIND_BURST)) { return }
        budget--
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func searchCapacity(sch: UInt64): Bool {
    let total = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    let width = effectiveWidth(sch)
    let spinning = memLdU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), MEMORY_ORDER_ACQUIRE)
    let free = memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE)
    let active = if (total > UInt64(free)) { total - UInt64(free) } else { 0u64 }
    let cap = if (active < width) { active } else { width }
    return width >= 2u64 && 2u64 * UInt64(spinning) < cap
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func takeSearchLocked(sch: UInt64, thr: UInt64): Unit {
    let _ = memAddU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), 1u32)
    rawWriteU32(thr + THR_OFF_SEARCHING, 1u32)
    acceptSearchLocked(sch)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func beginSearch(sch: UInt64, thr: UInt64): Bool {
    if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) { return true }
    if (!searchCapacity(sch)) { return false }
    spinLockAddr(sch + SCH_IDLE_LOCK)
    let ok = scheduleLive(sch) && searchCapacity(sch)
    if (ok) { takeSearchLocked(sch, thr) }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    return ok
}

// The retiring non-searcher consumes a missed election even for N=1.
// Otherwise publish idle capacity and drop our credit in one transaction.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func tryRetire(sch: UInt64, proc: UInt64, thr: UInt64): Bool {
    spinLockAddr(sch + SCH_IDLE_LOCK)
    if (!scheduleLive(sch)) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return false
    }
    let spinning = rawReadU32(thr + THR_OFF_SEARCHING) != 0u32
    if (!spinning && memLdU32(u64ToU32Ptr(sch + SCH_NEED_SPINNING), MEMORY_ORDER_ACQUIRE) != 0u32) {
        takeSearchLocked(sch, thr)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return false
    }
    if (localWork(proc) || memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) != 0u64 ||
        memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_ACQUIRE) != 0u64) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return false
    }
    memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
    rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
    procFreeBack(sch, proc)
    if (spinning) {
        rawWriteU32(thr + THR_OFF_SEARCHING, 0u32)
        let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), 1u32)
    }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    atomicFence(MEMORY_ORDER_SEQ_CST)
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func probeDemand(sch: UInt64): Bool {
    return scheduleHasAnyWork(sch) || timerAnyReadyInSchedule(sch) ||
        memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func procStopWithLastCheck(oldProc: UInt64, thr: UInt64, buf: UInt64): UInt64 {
    let sch = rawReadU64(oldProc + PROC_OFF_SCHEDULE)
    if (!tryRetire(sch, oldProc, thr)) { return 0u64 }
    if (!scheduleLive(sch)) { procThreadExit() }
    if (probeDemand(sch)) {
        if (elect(sch, thr) == ELECT_OWNED) { return 0u64 }
    } else if (g_workerHook != 0u64) {
        let n = pollIdle(sch, buf)
        if (n >= 0i32) {
            let p = procAlloc(sch, 0u64)
            if (p != 0u64) {
                installProcessor(thr, p)
                if (n > 0i32) { return dispatchPollBatch(p, buf, n) }
                return 0u64
            }
            if (!scheduleLive(sch)) { procThreadExit() }
            if (n > 0i32) { injectRuns(buf, UInt64(n), 0u64) }
            else if (probeDemand(sch) && elect(sch, thr) == ELECT_OWNED) { return 0u64 }
        }
    }
    if (!scheduleLive(sch)) { procThreadExit() }
    threadStop(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func dispatchPollBatch(proc: UInt64, buf: UInt64, n: Int32): UInt64 {
    let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    let tick = memLdU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), MEMORY_ORDER_RELAXED)
    let first = rawReadU64(buf)
    if (first == 0u64 || rawReadU64(first + CJT_OFF_SCHEDULE) != sch) {
        injectRuns(buf, UInt64(n), proc)
        return 0u64
    }
    if (tick % 61u64 == 0u64) {
        let global = procGlobalRead(sch, proc, false)
        if (global != 0u64) {
            injectRuns(buf, UInt64(n), proc)
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), tick + 1u64, MEMORY_ORDER_RELAXED)
            return global
        }
    }
    if (n > 1i32) { injectRuns(buf + 8u64, UInt64(n - 1i32), proc) }
    memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), tick + 1u64, MEMORY_ORDER_RELAXED)
    return first
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func workerRandom(thr: UInt64): UInt64 {
    var seed = rawReadU64(thr + THR_RAND)
    if (seed == 0u64) { seed = thr ^ asmCpuTicks() }
    seed = seed * 6364136223846793005u64 + 1442695040888963407u64
    rawWriteU64(thr + THR_RAND, seed)
    return seed >> 16u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func stealStride(seed: UInt64, n: UInt64): UInt64 {
    var stride = 1u64 + seed % (n - 1u64)
    while (stride > 1u64) {
        var x = n
        var y = stride
        while (y != 0u64) {
            let rem = x % y
            x = y
            y = rem
        }
        if (x == 1u64) { break }
        stride -= 1u64
    }
    return stride
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func nonDefaultWaitWithLastCheck(sch: UInt64): Unit {
    let thr = curThread()
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_PRE_SLEEP, MEMORY_ORDER_SEQ_CST)
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (scheduleHasAnyWork(sch) || st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
        memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
        return
    }
    if (rawReadU32(sch + SCH_OFF_NOWAIT_FLAG) != 0u32) {
        memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
        unsafe { CJThreadContextSet(u64ToUnitPtr(thr + THR_OFF_CONTEXT)) }
    }
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_SLEEP, MEMORY_ORDER_SEQ_CST)
    futexSemWait(thr + THR_OFF_SEM)
    memStU32(u64ToU32Ptr(thr + THR_OFF_STATE), THR_STATE_RUNNING, MEMORY_ORDER_RELEASE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func nextRunnable(procArg: UInt64): UInt64 {
    var proc = procArg
    var sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
    while (true) {
        let thr = curThread()
        let buf = thr + THR_POLL_READY
        proc = rawReadU64(thr + THR_OFF_PROCESSOR)
        sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
        let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
            procThreadExit()
        }
        let _ = workerIO(thr, WORKER_IO_POLL)
        // Check local timers
        var now: UInt64 = 0u64
        timerTriggerProc(proc, UInt64(unsafe { CPointer<UInt8>(inout now).toUIntNative() }))

        let schedCnt = memLdU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), MEMORY_ORDER_RELAXED)
        // Drain readiness even when local handoffs keep this P busy.
        if ((schedCnt & 15u64) == 7u64 && netpollAnyWaiters(sch)) {
            let n = schedLiveSchdpollAcquire(sch, buf, POLL_READY_MAX, 0i32)
            if (n > 0i32) { let _ = schedLiveCJThreadAddBatch(buf, UInt32(n)) }
        }
        // A prime interval avoids synchronizing with short local cycles.
        if (schedCnt % 61u64 == 0u64) {
            let g = procGlobalRead(sch, proc, false)
            if (g != 0u64) {
                memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
                return g
            }
        }
        // A self-replenishing runnext chain must also yield to the FIFO.
        var local = 0u64
        let dq = CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE))
        if (schedCnt % 61u64 == 31u64 && runqGrab(dq, unsafe { CPointer<UInt64>(inout local) }, 1u64) != 0u64) {
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return local
        }
        let next = u64ToU64Ptr(proc + PROC_OFF_RUNNEXT)
        let hit = memLdU64(next, MEMORY_ORDER_ACQUIRE)
        if (hit != 0u64 && memCasU64(next, hit, 0u64) == hit) {
            let h = memLdU64(u64ToU64Ptr(proc + PROC_OFF_HANDOFFS), MEMORY_ORDER_RELAXED)
            memStU64(u64ToU64Ptr(proc + PROC_OFF_HANDOFFS), h + 1u64, MEMORY_ORDER_RELAXED)
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return hit
        }
        if (runqGrab(dq, unsafe { CPointer<UInt64>(inout local) }, 1u64) != 0u64) {
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return local
        }
        // Scheduler `lastCJThread` slot
        let last = memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_ACQUIRE)
        if (last != 0u64 && memCasU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), last, 0u64) == last) {
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return last
        }
        // Global runqueue (batch read)
        let gb = procGlobalRead(sch, proc, true)
        if (gb != 0u64) {
            memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
            return gb
        }
        if (netpollAnyWaiters(sch)) {
            let n = schedLiveSchdpollAcquire(sch, buf, POLL_READY_MAX, 0i32)
            if (n > 0i32) {
                let ready = dispatchPollBatch(proc, buf, n)
                if (ready != 0u64) { return ready }
                continue
            }
        }
        let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
        if (schType == SCHD_TYPE_DEFAULT) {
            let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
            ackDirect(proc)
            if (pnum > 1u64 && beginSearch(sch, thr)) {
                var round = 0u32
                while (round < 4u32) {
                    let seed = workerRandom(thr)
                    var index = seed % pnum
                    let stride = stealStride(seed >> 24u64, pnum)
                    var k = 0u64
                    while (k < pnum) {
                        let victim = procAt(sch, index)
                        if (victim != proc) {
                            if (round == 3u32 && maskHas(sch, index, TIMER_MASK)) {
                                timerTriggerProc(victim, UInt64(unsafe { CPointer<UInt8>(inout now).toUIntNative() }))
                            }
                            if (!maskHas(sch, index, IDLE_MASK)) {
                                let stolen = procStealFrom(proc, victim, round == 3u32, buf)
                                if (stolen != 0u64) {
                                    memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
                                    return stolen
                                }
                            }
                        }
                        index += stride
                        if (index >= pnum) { index -= pnum }
                        k += 1u64
                    }
                    round += 1u32
                }
            }
            // Check again after timer stealing may have woken a task
            let g2 = procGlobalRead(sch, proc, false)
            if (g2 != 0u64) {
                memStU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), schedCnt + 1u64, MEMORY_ORDER_RELAXED)
                return g2
            }
            if (g_workerHook != 0u64) {
                let _ = workerCall(MN_POLL, 0u64, 0u64)
                // Never park this issuer on a futex or the shared epoll fd
                // with pending operations. Other workers cannot pump it.
                if (rawReadU64(thr + THR_IO_FN) != 0u64) {
                    if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) { dropSearch(sch, thr) }
                    else { atomicFence(MEMORY_ORDER_SEQ_CST) }
                    if (probeDemand(sch)) {
                        let _ = elect(sch, 0u64)
                        continue
                    }
                    if (workerIO(thr, WORKER_IO_IDLE)) { continue }
                }
            }
            // A timer or worker callback may have enqueued locally. An idle
            // P must never carry runnable tasks hidden by its mask bit.
            if (!dequeIsEmpty(dq) || memLdU64(next, MEMORY_ORDER_ACQUIRE) != 0u64) { continue }
            let ready = procStopWithLastCheck(proc, thr, buf)
            if (ready != 0u64) { return ready }
        } else {
            nonDefaultWaitWithLastCheck(sch)
        }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func processorScheduleLoop(): Unit {
    let tls = schedGetTls()
    let _ = workerCall(MN_POLL, 0u64, 0u64)
    let _ = rtHook(SCHED_HOOK_REGISTER_MARK_FLUSH, 0u64, 0u64, 0u64, 0u64)
    while (true) {
        let cjt0 = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
        let thr = rawReadU64(cjt0 + CJT_OFF_THREAD)
        let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
        let sch = rawReadU64(proc + PROC_OFF_SCHEDULE)
        let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT && st == SCHD_STATE_EXITING) {
            procThreadExit()
        }
        let boundCjt = rawReadU64(thr + THR_OFF_BOUND_CJT)
        if (boundCjt != 0u64) {
            if (!admitDonation(sch)) { procThreadExit() }
            memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
            rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
            let _ = threadAllocBindProcessor(proc, false)
            threadSleepLoop(thr)
            rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(boundCjt))
            let bmut = rawReadU64(boundCjt + CJT_OFF_MUTATOR)
            if (bmut != 0u64) {
                let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, bmut, 0u64, 0u64)
                let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, bmut, tls, 0u64, 0u64)
            }
            unsafe {
                CJThreadExecute(u64ToUnitPtr(boundCjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, boundCjt))))
            }
            continue
        }
        let nextCjt = nextRunnable(proc)
        ackDirect(rawReadU64(thr + THR_OFF_PROCESSOR))
        if (rawReadU32(thr + THR_OFF_SEARCHING) != 0u32) {
            resetSpinning(sch, thr)
        } else if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) != 0u64) {
            wakeAfterEnqueue(sch)
        }
        let flg = rawReadU32(nextCjt + CJT_OFF_FLAGS)
        rawWriteU32(nextCjt + CJT_OFF_FLAGS, flg & (!CJT_FLAG_AWAITING_FIRST))
        if (g_workerHook == 0u64) { memStU32(u64ToU32Ptr(nextCjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED) }
        rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(nextCjt))
        let boundThr = rawReadU64(nextCjt + CJT_OFF_BOUND_THR)
        if (boundThr != 0u64) {
            let curP = rawReadU64(thr + THR_OFF_PROCESSOR)
            if (!admitDonation(sch)) { procThreadExit() }
            var useP = procAlloc(sch, 0u64)
            if (useP == 0u64) {
                useP = curP
                rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
                memStU64(u64ToU64Ptr(curP + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
                rawWriteU64(thr + THR_OFF_CJTHREAD, cjt0)
            }
            rawWriteU64(boundThr + THR_OFF_NEXT_PROC, useP)
            futexSemPost(boundThr + THR_OFF_SEM)
            finishStart(sch)
            if (useP == curP) {
                threadStop(sch)
            }
            continue
        }
        let mutatorPtr = rawReadU64(nextCjt + CJT_OFF_MUTATOR)
        if (mutatorPtr != 0u64) {
            let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
            let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
        }
        unsafe {
            CJThreadExecute(u64ToUnitPtr(nextCjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, nextCjt))))
        }
        return
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcessorSchedule(): UInt64 {
    processorScheduleLoop()
    return 0u64
}

// =============================================================================
// 16. Schmon Monitor Thread (10ms Netpoll + Timer + Syscall Retake + Preempt)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wakeSchmon(sch: UInt64): Unit {
    let waiting = u64ToU32Ptr(sch + SCH_MON_WAIT)
    if (memLdU32(waiting, MEMORY_ORDER_SEQ_CST) != 0u32 &&
        memCasU32(waiting, 1u32, 0u32) == 1u32) {
        signalSchmon()
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func signalSchmon(): Unit {
    let _ = memAddU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, 1u32)
    let _ = sysFutexWakeAddr(UInt64(unsafe { CPointer<UInt8>(inout g_schmonSleepWord).toUIntNative() }), 1i32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonDelay(sch: UInt64, delay: UInt64): UInt64 {
    let st0 = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (st0 == SCHD_STATE_EXITING || st0 == SCHD_STATE_EXITED) { return 1u64 }
    let idle = u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM)
    let count = rawReadU32(sch + SCH_OFF_PROC_NUM)
    if (memLdU32(idle, MEMORY_ORDER_ACQUIRE) != count) {
        return if (memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32) { 1_000_000u64 } else { delay }
    }
    // Dekker arm/park: publish SCH_MON_WAIT=1 with SEQ_CST before rechecking all
    // activity, queued work, netpoll waiters, extra schedules, and timer deadlines.
    // Returning 0u64 disarms schmon cleanly on futex (0% idle CPU) until woken.
    let monWait = u64ToU32Ptr(sch + SCH_MON_WAIT)
    memStU32(monWait, 1u32, MEMORY_ORDER_SEQ_CST)
    atomicFence(MEMORY_ORDER_SEQ_CST)
    let st1 = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_SEQ_CST)
    if (st1 == SCHD_STATE_EXITING || st1 == SCHD_STATE_EXITED) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return 1u64
    }
    if (memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return 1_000_000u64
    }
    if (memLdU32(idle, MEMORY_ORDER_SEQ_CST) != count) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return delay
    }
    if (memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_SEQ_CST) != 0u64 ||
        memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_SEQ_CST) != 0u64) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return delay
    }
    if (netpollAnyWaiters(sch)) {
        let np = memLdU64(u64ToU64Ptr(sch + SCH_OFF_NP_FD), MEMORY_ORDER_ACQUIRE)
        if (np == 0u64 || memLdU32(u64ToU32Ptr(np + NP_CONSUMER), MEMORY_ORDER_ACQUIRE) != NP_BLOCKING) {
            memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
            return delay
        }
    }
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return delay
    }
    spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
    let head = mgr + MGR_OFF_ALL_SCH_PREV
    let single = rawReadU64(head + 8u64) == sch + SCH_OFF_ALL_PREV && rawReadU64(head) == sch + SCH_OFF_ALL_PREV
    spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
    if (!single) {
        memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
        return delay
    }
    let until = timerEarliest(sch)
    if (until != 0u64) {
        let now = UInt64(schedMonotonicNanos())
        if (until <= now) {
            memStU32(monWait, 0u32, MEMORY_ORDER_RELEASE)
            return delay
        }
        return until - now
    }
    // All workers idle, zero queued work, zero pending timers: disarm indefinitely.
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonPublishWidthDecision(
    sch: UInt64,
    ctl: CPointer<WidthController>,
    dec: WidthCtlDecision,
    pnum: UInt32,
    now: UInt64
): UInt64 {
    let applied = if (dec.appliedTarget == 0u32) { 1u32 } else if (dec.appliedTarget > pnum) { pnum } else { dec.appliedTarget }
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_LIMIT), applied, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_RECOMMENDED), dec.recommendedTarget, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_PEFF), dec.pEffInt, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_REASON), dec.reason, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_PHASE), dec.phase, MEMORY_ORDER_RELEASE)
    memStU64(u64ToU64Ptr(sch + SCH_WIDTH_STEPS), unsafe { ctl.read().steps }, MEMORY_ORDER_RELEASE)
    return if (dec.nextEpochNs > !0u64 - now) { !0u64 } else { now + dec.nextEpochNs }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonReadWidthObs(sch: UInt64, pnum: UInt32): WidthCtlObs {
    let free = memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE)
    var obs = WidthCtlObs()
    obs.hasBacklog = memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) != 0u64 ||
        memLdU64(u64ToU64Ptr(sch + SCH_OFF_LAST_CJT), MEMORY_ORDER_ACQUIRE) != 0u64
    obs.busySlots = if (pnum > free) { pnum - free } else { 0u32 }
    obs.totalSlots = pnum
    return obs
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonStepWidthController(
    sch: UInt64,
    ctl: CPointer<WidthController>,
    now: UInt64
): UInt64 {
    let pnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    let snap = widthSampleHost(now, pnum)
    let obs = schmonReadWidthObs(sch, pnum)
    let dec = widthCtlStep(ctl, snap, obs)
    return schmonPublishWidthDecision(sch, ctl, dec, pnum, now)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonStepWidthControllerOnIdleWake(
    sch: UInt64,
    ctl: CPointer<WidthController>,
    now: UInt64,
    idleDurationNs: UInt64
): UInt64 {
    let pnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    let snap = widthSampleHost(now, pnum)
    let obs = schmonReadWidthObs(sch, pnum)
    let dec = widthCtlOnIdleWake(ctl, snap, obs, idleDurationNs)
    return schmonPublishWidthDecision(sch, ctl, dec, pnum, now)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSchmonEntry(sch: UInt64): UInt64 {
    var pollBuf = VArray<UInt64, $512>(repeat: 0u64)
    var delay = 20_000u64
    var idle = 0u32
    var lastPoll = 0u64
    let initPnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    let bootNow = UInt64(schedMonotonicNanos())
    var widthCtl = widthCtlInit(widthCtlDefaultConfig(initPnum), bootNow ^ sch)
    var nextCtlNs = 0u64
    while (true) {
        let curW = memLdU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, MEMORY_ORDER_ACQUIRE)
        let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
            break
        }
        if (idle == 0u32) { delay = 20_000u64 }
        else if (idle > 50u32 && delay < 10_000_000u64) {
            delay = if (delay > 5_000_000u64) { 10_000_000u64 } else { delay * 2u64 }
        }
        let sleep = schmonDelay(sch, delay)
        let stPre = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (stPre == SCHD_STATE_EXITING || stPre == SCHD_STATE_EXITED) {
            memStU32(u64ToU32Ptr(sch + SCH_MON_WAIT), 0u32, MEMORY_ORDER_RELEASE)
            break
        }
        let disarmed = sleep == 0u64 || sleep > 10_000_000u64
        let disarmStartNs = if (disarmed) { UInt64(schedMonotonicNanos()) } else { 0u64 }
        let token = workerCall(MN_ENTER_SAFE, 0u64, 0u64)
        let _ = sysFutexWaitRelNanos(UInt64(unsafe { CPointer<UInt8>(inout g_schmonSleepWord).toUIntNative() }), curW, sleep)
        memStU32(u64ToU32Ptr(sch + SCH_MON_WAIT), 0u32, MEMORY_ORDER_RELEASE)
        idle += 1u32
        if (memLdU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, MEMORY_ORDER_ACQUIRE) != curW) {
            idle = 0u32
        }
        let _ = workerCall(MN_LEAVE_SAFE, token, 0u64)
        let st2 = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
        if (st2 == SCHD_STATE_EXITING || st2 == SCHD_STATE_EXITED) {
            break
        }
        let now = UInt64(schedMonotonicNanos())
        let idleDuration = if (disarmed && now > disarmStartNs) { now - disarmStartNs } else { 0u64 }
        let warmRestoreThreshold = widthCtlWarmRestoreThresholdNs(unsafe { CPointer<WidthController>(inout widthCtl) })
        // Adaptive cgroup v2 / PSI width control on jittered 230ms +- 10% epochs.
        // Only runs when schmon is active (never wakes an idle-disarmed monitor),
        // and reconciles idle-elapsed cooldown / warm-floor width restore upon
        // waking from a disarmed idle period (`idleDuration >= warmRestoreThreshold`).
        if (idleDuration >= warmRestoreThreshold) {
            nextCtlNs = schmonStepWidthControllerOnIdleWake(
                sch, unsafe { CPointer<WidthController>(inout widthCtl) }, now, idleDuration
            )
        } else if (nextCtlNs == 0u64 || now >= nextCtlNs) {
            nextCtlNs = schmonStepWidthController(sch, unsafe { CPointer<WidthController>(inout widthCtl) }, now)
        }
        schmonRescueWork(sch)
        // 1. Poll netpoll (non-blocking) and dispatch ready cjthreads
        if (netpollAnyWaiters(sch) && now >= lastPoll + 10_000_000u64) {
            lastPoll = now
            let nReady = schedLiveSchdpollAcquire(sch, UInt64(unsafe { CPointer<UInt8>(inout pollBuf).toUIntNative() }), POLL_READY_MAX, 0i32)
            if (nReady > 0i32) {
                idle = 0u32
                let _ = schedLiveCJThreadAddBatch(UInt64(unsafe { CPointer<UInt8>(inout pollBuf).toUIntNative() }), UInt32(nReady))
            }
        }
        // 2. Check all schedules' processors for timers, syscall retake, and cooperative preemption
        let mgr = g_schedMgrPtr
        if (mgr != 0u64) {
            spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
            let head = mgr + MGR_OFF_ALL_SCH_PREV
            var nd = rawReadU64(head + 8u64)
            while (nd != head) {
                let s = nd - SCH_OFF_ALL_PREV
                let sType = Int32(rawReadU32(s + SCH_OFF_TYPE))
                let pnum = UInt64(rawReadU32(s + SCH_OFF_PROC_NUM))
                var i: UInt64 = 0u64
                while (i < pnum) {
                    let p = procAt(s, i)
                    if (maskHas(s, i, TIMER_MASK)) { timerSchmonCheckProc(p, now) }
                    if (sType == SCHD_TYPE_DEFAULT) {
                        if (schmonCheckProcPreempt(p, now, s)) { idle = 0u32 }
                    }
                    i = i + 1u64
                }
                nd = rawReadU64(nd + 8u64)
            }
            spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
        }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonRescueWork(sch: UInt64): Unit {
    if (memLdU32(u64ToU32Ptr(sch + SCH_RETRY), MEMORY_ORDER_ACQUIRE) != 0u32 ||
        memLdU64(u64ToU64Ptr(sch + SCH_OFF_RUNQ_NUM), MEMORY_ORDER_ACQUIRE) != 0u64) {
        wakeAfterEnqueue(sch)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonCheckProcPreempt(proc: UInt64, now: UInt64, sch: UInt64): Bool {
    let pState = memLdU32(u64ToU32Ptr(proc + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (pState == PROC_STATE_IDLE || pState == PROC_STATE_EXITING) { return false }
    let sc = memLdU64(u64ToU64Ptr(proc + PROC_OFF_SCHED_CNT), MEMORY_ORDER_RELAXED)
    let lastSc = memLdU64(u64ToU64Ptr(proc + PROC_OFF_LAST_SCHED_CNT), MEMORY_ORDER_RELAXED)
    if (sc != lastSc) {
        memStU64(u64ToU64Ptr(proc + PROC_OFF_LAST_SCHED_CNT), sc, MEMORY_ORDER_RELAXED)
        rawWriteU64(proc + PROC_OFF_LAST_TIME, now)
        return false
    }
    let lastT = rawReadU64(proc + PROC_OFF_LAST_TIME)
    if (now < lastT + 10_000_000u64) { return false }
    if (pState == PROC_STATE_SYSCALL) {
        if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE) == 0u32) {
            if (scheduleHasAnyWork(sch) ||
                (maskHas(sch, UInt64(rawReadU32(proc + PROC_OFF_INDEX)), TIMER_MASK) && timerCheckReadyProc(proc, now))) {
                if (!admitDonation(sch)) { return false }
                if (memCasU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_SYSCALL, PROC_STATE_RUNNING) == PROC_STATE_SYSCALL) {
                    if (!threadAllocBindProcessor(proc, false)) { return false }
                    let _ = memAddU64(u64ToU64Ptr(sch + SCH_OFF_PREEMPT_SYS_CNT), 1u64)
                    return true
                }
                finishStart(sch)
            }
        }
        return false
    }
    if (pState == PROC_STATE_RUNNING) {
        let thr = memLdU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE)
        if (thr == 0u64) { return false }
        let pFlagAddr = memLdU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_FLAG), MEMORY_ORDER_ACQUIRE)
        if (pFlagAddr != 0u64) {
            memStU64(u64ToU64Ptr(pFlagAddr), PREEMPT_DO_FLAG, MEMORY_ORDER_RELEASE)
        }
        let mgr = g_schedMgrPtr
        let pReqAddr = memLdU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_REQ), MEMORY_ORDER_ACQUIRE)
        if (pReqAddr != 0u64) {
            let preFn = if (mgr != 0u64) {
                rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_PREEMPT_REQ) * 8u64)
            } else { 0u64 }
            if (preFn != 0u64) {
                let req = asmCallFn3(preFn, 0u64, 0u64, 0u64)
                memStU64(u64ToU64Ptr(pReqAddr), req, MEMORY_ORDER_RELEASE)
            } else if (g_workerHook != 0u64) {
                memStU64(u64ToU64Ptr(pReqAddr), 1u64, MEMORY_ORDER_RELEASE)
            }
        }
    }
    return false
}

// =============================================================================
// 17. Schedule Lifecycle (`ScheduleNew`, `ScheduleStart`, `ScheduleStop`, etc.)
// =============================================================================

// `ScheduleAttrInner` layout (24B): thstackSize@0, costackSize@8, stackProtect@16, stackGrow@17, processorNum@20
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleAttrInit(attr: UInt64): Int32 {
    if (attr == 0u64) { return ERRNO_SCHD_ATTR_INVALID }
    rawWriteU64(attr + 0u64, 128u64 * 1024u64)
    rawWriteU64(attr + 8u64, if (g_workerHook == 0u64) { COSTACK_SIZE_DEFAULT_LINUX_X64 } else { 16384u64 })
    rawWriteU8(attr + 16u64, 0u8)
    rawWriteU8(attr + 17u64, 1u8)
    let nprocs = rtHook(SCHED_HOOK_GET_NPROCS, 0u64, 0u64, 0u64, 0u64)
    rawWriteU32(attr + 20u64, if (nprocs > 0u64) { UInt32(nprocs) } else { 8u32 })
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleAttrInitWithParams(
    attr: UInt64,
    thStackKB: UInt64,
    coStackKB: UInt64,
    procNum: UInt32,
    stackProtect: Bool,
    stackGrow: Bool
): Int32 {
    if (attr == 0u64) { return ERRNO_SCHD_ATTR_INVALID }
    rawWriteU64(attr + 0u64, thStackKB * 1024u64)
    rawWriteU64(attr + 8u64, coStackKB * 1024u64)
    rawWriteU8(attr + 16u64, if (stackProtect) { 1u8 } else { 0u8 })
    rawWriteU8(attr + 17u64, if (stackGrow) { 1u8 } else { 0u8 })
    rawWriteU32(attr + 20u64, procNum)
    return 0i32
}

// The mask tail gives each 32-processor group two 128-byte cache lines
// (`IDLE_MASK` @ +0, `TIMER_MASK` @ +128). Both the tail and group sizes
// fit UInt64 for any admitted UInt32 count.
// Align to 128 bytes so all 128-byte-padded hot Schedule fields land on
// distinct cache lines on Apple Silicon and x86 spatial prefetchers.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func allocScheduleStorage(n: UInt32): UInt64 {
    if (n == 0u32 || n == !0u32) { return 0u64 }
    let bytes = SCH_MASKS + ((UInt64(n) + 31u64) / 32u64) * SCH_MASK_STRIDE
    let (sch, base) = schedCallocAligned(bytes, 128u64)
    if (sch != 0u64) { rawWriteU64(sch + SCH_ALLOC_BASE, base) }
    return sch
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func freeScheduleStorage(sch: UInt64): Unit {
    if (sch != 0u64) { schedFree(rawReadU64(sch + SCH_ALLOC_BASE)) }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleNew(schType: Int32, attr: UInt64): UInt64 {
    let mgr = ensureMgr()
    if (mgr == 0u64) { return 0u64 }
    if (schType != SCHD_TYPE_FOREIGN && schType != SCHD_TYPE_EXCLUSIVE && tlsGetCJThread() != 0u64) {
        return 0u64
    }
    var thStk: UInt64 = 1024u64 * 1024u64
    var coStk = if (g_workerHook == 0u64) { COSTACK_SIZE_DEFAULT_LINUX_X64 } else { 16384u64 }
    var stkProt: Bool = false
    var stkGrow: Bool = true
    var pnum: UInt32 = 0u32
    if (attr != 0u64) {
        thStk = rawReadU64(attr + 0u64)
        coStk = rawReadU64(attr + 8u64)
        stkProt = rawReadU8(attr + 16u64) != 0u8
        stkGrow = rawReadU8(attr + 17u64) != 0u8
        pnum = rawReadU32(attr + 20u64)
    }
    if (thStk < 128u64 * 1024u64) { thStk = 128u64 * 1024u64 }
    if (!stkGrow) { stkProt = true }
    if (stkGrow && !stkProt) {
        if (coStk == 0u64) { coStk = 16u64 * 1024u64 }
        if (coStk < 8192u64) { coStk = 8192u64 }
    } else if (coStk < 64u64 * 1024u64) {
        coStk = COSTACK_SIZE_DEFAULT_LINUX_X64
    }
    if (pnum == 0u32) {
        let np = rtHook(SCHED_HOOK_GET_NPROCS, 0u64, 0u64, 0u64, 0u64)
        pnum = if (np > 0u64) { UInt32(np) } else { 8u32 }
    }
    if (schType != SCHD_TYPE_DEFAULT) { pnum = 1u32 }

    let sch = allocScheduleStorage(pnum)
    if (sch == 0u64) { return 0u64 }
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_INIT, MEMORY_ORDER_RELAXED)
    rawWriteU32(sch + SCH_OFF_TYPE, UInt32(schType))
    dlInit(sch + SCH_OFF_ALL_PREV)
    dlInit(sch + SCH_OFF_RUNQ_PREV)
    dlInit(sch + SCH_OFF_GFREE_PREV)
    dlInit(sch + SCH_OFF_THR_HEAD_PREV)
    dlInit(sch + SCH_OFF_ALLTHR_PREV)
    rawWriteU64(sch + SCH_OFF_STK_SIZE, alignUpU64(coStk, g_pageSize))
    rawWriteU32(sch + SCH_OFF_STK_PROTECT, if (stkProt) { 1u32 } else { 0u32 })
    rawWriteU32(sch + SCH_OFF_STK_GROW, if (stkGrow) { 1u32 } else { 0u32 })
    rawWriteU64(sch + SCH_OFF_THR_STK_SIZE, thStk)

    // Init thread0 & cjthread0 (except exclusive schedule)
    if (schType != SCHD_TYPE_EXCLUSIVE) {
        let cjt0 = allocSchedulerStack(sch)
        if (cjt0 == 0u64) {
            freeScheduleStorage(sch)
            return 0u64
        }
        cjthread0Make(cjt0)
        let thr0 = schedCalloc(THR_TOTAL_ALLOC)
        if (thr0 == 0u64) {
            cjthreadMemFree(cjt0)
            freeScheduleStorage(sch)
            return 0u64
        }
        dlInit(thr0 + THR_OFF_LINK_PREV)
        dlInit(thr0 + THR_OFF_ALL_PREV)
        rawWriteU32(thr0 + THR_OFF_STATE, THR_STATE_INIT)
        rawWriteU64(thr0 + THR_OFF_CJTHREAD0, cjt0)
        rawWriteU64(thr0 + THR_OFF_CJTHREAD, cjt0)
        rawWriteU64(cjt0 + CJT_OFF_THREAD, thr0)
        rawWriteU64(thr0 + THR_OFF_OS_THREAD, rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64))
        rawWriteU64(thr0 + THR_OFF_TID, UInt64(sysGetTid()))
        rawWriteU64(sch + SCH_OFF_THREAD0, thr0)
        dlPushTail(sch + SCH_OFF_ALLTHR_PREV, thr0 + THR_OFF_ALL_PREV)
    }

    // Init processor group
    let (pGroup, pGroupBase) = schedCallocAligned(UInt64(pnum) * PROC_TOTAL_SIZE, 128u64)
    if (pGroup == 0u64) {
        let bootstrap = rawReadU64(sch + SCH_OFF_THREAD0)
        if (bootstrap != 0u64) {
            cjthreadMemFree(rawReadU64(bootstrap + THR_OFF_CJTHREAD0))
            schedFree(bootstrap)
        }
        freeScheduleStorage(sch)
        return 0u64
    }
    rawWriteU32(sch + SCH_OFF_UNBOUND_WORKERS, 1u32)
    rawWriteU32(sch + SCH_OFF_PROC_NUM, pnum)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_LIMIT), pnum, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_RECOMMENDED), pnum, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_WIDTH_PEFF), pnum, MEMORY_ORDER_RELEASE)
    rawWriteU64(sch + SCH_OFF_PROC_GROUP, pGroup)
    rawWriteU64(sch + SCH_OFF_PROC_GROUP_BASE, pGroupBase)
    var i: UInt32 = 0u32
    while (i < pnum) {
        let p = pGroup + UInt64(i) * PROC_TOTAL_SIZE
        let pid = memAddU32(u64ToU32Ptr(mgr + MGR_OFF_PROC_ID_GEN), 1u32)
        rawWriteU32(p + PROC_OFF_ID, pid)
        rawWriteU32(p + PROC_OFF_INDEX, i)
        if (i != 0u32) { idlePush(sch, p) }
        memStU32(u64ToU32Ptr(p + PROC_OFF_STATE), PROC_STATE_IDLE, MEMORY_ORDER_RELAXED)
        rawWriteU64(p + PROC_OFF_SCHEDULE, sch)
        dlInit(p + PROC_OFF_FHEAD_PREV)
        dlInit(p + PROC_OFF_SLAB_LIST)
        let _ = dequeInit(
            CPointer<WorkStealDeque>(u64ToU8Ptr(p + PROC_OFF_DEQUE)),
            u64ToU64Ptr(p + PROC_OFF_DEQUE_BUF),
            PROC_RUNQ_CAP
        )
        i = i + 1u32
    }
    let thr0 = if (schType == SCHD_TYPE_EXCLUSIVE) { curThread() } else { rawReadU64(sch + SCH_OFF_THREAD0) }
    if (schType == SCHD_TYPE_EXCLUSIVE) {
        rawWriteU64(sch + SCH_OFF_THREAD0, thr0)
    } else if (thr0 != 0u64) {
        rawWriteU64(thr0 + THR_OFF_PROCESSOR, pGroup)
        tlsSetCJThread(rawReadU64(thr0 + THR_OFF_CJTHREAD0))
        let tls = schedGetTls()
        tlsSetPreemptFlag(0u64)
        rawWriteU64(thr0 + THR_OFF_PREEMPT_FLAG, tls + UInt64(TLD_PREEMPT_FLAG_OFFSET))
        rawWriteU64(thr0 + THR_OFF_PREEMPT_REQ, tls + 48u64)
    }
    memStU64(u64ToU64Ptr(pGroup + PROC_OFF_THREAD), thr0, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(pGroup + PROC_OFF_STATE), PROC_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    memStU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), pnum - 1u32, MEMORY_ORDER_RELEASE)

    if (schType == SCHD_TYPE_DEFAULT) {
        rawWriteU64(mgr + MGR_OFF_DEFAULT_SCH, sch)
        rawWriteU32(mgr + MGR_OFF_INIT, 1u32)
        // Mirror into ABI-exact CJ_GScheduleManager (defaultSchedule @ +8, schdfdManager @ +416)
        g_schedManagerAbi.words[0] = 1u64
        g_schedManagerAbi.words[1] = sch
        if (rawReadU64(mgr + MGR_OFF_SCHDFD_MGR) == 0u64) {
            let sfdMgr = schedLiveSchdfdManagerInit()
            rawWriteU64(mgr + MGR_OFF_SCHDFD_MGR, sfdMgr)
            g_schedManagerAbi.words[52] = sfdMgr
        }
    }
    tlsSetSchedule(sch)

    spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
    dlPushTail(mgr + MGR_OFF_ALL_SCH_PREV, sch + SCH_OFF_ALL_PREV)
    let defSch = rawReadU64(mgr + MGR_OFF_DEFAULT_SCH)
    if (defSch != 0u64 && sch != defSch) { wakeSchmon(defSch) }
    spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
    return sch
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func probeStartup(sch: UInt64): Unit {
    atomicFence(MEMORY_ORDER_SEQ_CST)
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) != SCHD_TYPE_DEFAULT) { return }
    if (netpollAnyWaiters(sch) || timerAnyExistenceInSchedule(sch) || scheduleHasAnyWork(sch)) {
        let _ = elect(sch, 0u64)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStart(): Int32 {
    let sch = tlsGetSchedule()
    if (sch == 0u64) { return ERRNO_SCHD_UNINITED }
    if (memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) != SCHD_STATE_INIT) {
        return ERRNO_SCHD_IS_RUNNING
    }
    // Win INIT -> RUNNING before creating the monitor, so a losing starter creates
    // nothing. closeAdmission needs this lock to publish EXITING, so a concurrent
    // stop always sees the monitor's thread id and joins it.
    spinLockAddr(sch + SCH_IDLE_LOCK)
    if (memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_INIT, SCHD_STATE_RUNNING) != SCHD_STATE_INIT) {
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        return ERRNO_SCHD_IS_RUNNING
    }
    if (Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT) {
        let smFn: CFunc<(UInt64) -> UInt64> = schedTrampSchmonEntry
        let err = rtHook(
            SCHED_HOOK_PTHREAD_CREATE,
            UInt64(unsafe { CPointer<UInt8>(inout g_schmonThreadId).toUIntNative() }),
            128u64 * 1024u64,
            UInt64(CPointer<Unit>(smFn).toUIntNative()),
            sch
        )
        if (err != 0u64) {
            let _ = memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_RUNNING, SCHD_STATE_INIT)
            spinUnlockAddr(sch + SCH_IDLE_LOCK)
            return ERRNO_SCHD_INIT_FAILED
        }
    }
    spinUnlockAddr(sch + SCH_IDLE_LOCK)
    let _ = rtHook(SCHED_HOOK_NOTIFY_READY, sch, 0u64, 0u64, 0u64)
    g_tryExitFlag = 0u64
    probeStartup(sch)
    let thr0 = curThread()
    unsafe { CJThreadContextGet(u64ToUnitPtr(thr0 + THR_OFF_CONTEXT)) }
    let st = memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE)
    if (g_tryExitFlag != 0u64 || st == SCHD_STATE_EXITING || st == SCHD_STATE_EXITED) {
        if (g_tryExitFlag == 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT) {
            procRelease(rawReadU64(thr0 + THR_OFF_PROCESSOR))
        }
        return 0i32
    }
    processorScheduleLoop()
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStartNoWait(timeoutMs: UInt64): Int32 {
    let sch = tlsGetSchedule()
    if (sch == 0u64 || Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT ||
        memLdU32(u64ToU32Ptr(sch + SCH_OFF_STATE), MEMORY_ORDER_ACQUIRE) != SCHD_STATE_INIT) {
        return ERRNO_SCHD_ATTR_INVALID
    }
    if (!scheduleHasAnyWork(sch) && !timerAnyReadyInSchedule(sch)) {
        return 0i32
    }
    if (memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_INIT, SCHD_STATE_RUNNING) != SCHD_STATE_INIT) {
        return ERRNO_SCHD_IS_RUNNING
    }
    let thr0 = curThread()
    unsafe { CJThreadContextGet(u64ToUnitPtr(thr0 + THR_OFF_CONTEXT)) }
    if (rawReadU32(sch + SCH_OFF_NOWAIT_FLAG) != 0u32) {
        let _ = memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_RUNNING, SCHD_STATE_INIT)
        rawWriteU32(sch + SCH_OFF_NOWAIT_FLAG, 0u32)
        return 0i32
    }
    rawWriteU32(sch + SCH_OFF_NOWAIT_FLAG, 1u32)
    rawWriteU64(sch + SCH_OFF_NOWAIT_TIMEOUT, timeoutMs * 1_000_000u64)
    rawWriteU64(sch + SCH_OFF_NOWAIT_START, UInt64(schedMonotonicNanos()))
    processorScheduleLoop()
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schmonPreemptProcessor(proc: UInt64): Unit {
    let thr = memLdU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE)
    if (thr == 0u64) { return }
    let pFlagAddr = memLdU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_FLAG), MEMORY_ORDER_ACQUIRE)
    if (pFlagAddr != 0u64) {
        memStU64(u64ToU64Ptr(pFlagAddr), PREEMPT_DO_FLAG, MEMORY_ORDER_RELEASE)
    }
    let mgr = g_schedMgrPtr
    let pReqAddr = memLdU64(u64ToU64Ptr(thr + THR_OFF_PREEMPT_REQ), MEMORY_ORDER_ACQUIRE)
    if (pReqAddr != 0u64) {
        let preFn = if (mgr != 0u64) {
            rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_PREEMPT_REQ) * 8u64)
        } else { 0u64 }
        if (preFn != 0u64) {
            let req = asmCallFn3(preFn, 0u64, 0u64, 0u64)
            memStU64(u64ToU64Ptr(pReqAddr), req, MEMORY_ORDER_RELEASE)
        } else if (g_workerHook != 0u64) {
            memStU64(u64ToU64Ptr(pReqAddr), 1u64, MEMORY_ORDER_RELEASE)
        }
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleProcessorsExitFrom(sch: UInt64, curP: UInt64): Unit {
    // Admission is closed and all binders have finished. No further
    // live list operations are possible.
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        let p = procAt(sch, i)
        if (p != curP) {
            let ps = memLdU32(u64ToU32Ptr(p + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE)
            if (ps == PROC_STATE_IDLE || ps == PROC_STATE_SYSCALL) {
                let _ = memCasU32(u64ToU32Ptr(p + PROC_OFF_STATE), ps, PROC_STATE_EXITING)
            } else if (ps == PROC_STATE_RUNNING) {
                schmonPreemptProcessor(p)
            }
        }
        i = i + 1u64
    }
    // Wait briefly for running processors to park cleanly before FiniAndDelete.
    var spins: UInt32 = 0u32
    while (spins < 2000u32) {
        var allParked = true
        var j: UInt64 = 0u64
        while (j < pnum) {
            let p = procAt(sch, j)
            if (p != curP) {
                let ps = memLdU32(u64ToU32Ptr(p + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE)
                if (ps == PROC_STATE_IDLE || ps == PROC_STATE_SYSCALL) {
                    let _ = memCasU32(u64ToU32Ptr(p + PROC_OFF_STATE), ps, PROC_STATE_EXITING)
                } else if (ps == PROC_STATE_RUNNING) {
                    schmonPreemptProcessor(p)
                    allParked = false
                } else if (ps != PROC_STATE_EXITING || memLdU64(u64ToU64Ptr(p + PROC_OFF_THREAD), MEMORY_ORDER_ACQUIRE) != 0u64) {
                    allParked = false
                }
            }
            j = j + 1u64
        }
        if (allParked) { break }
        let ep = memLdU32(unsafe { CPointer<UInt32>(inout g_schedExitEpoch) }, MEMORY_ORDER_ACQUIRE)
        let _ = sysFutexWaitRelNanos(UInt64(unsafe { CPointer<UInt8>(inout g_schedExitEpoch).toUIntNative() }), ep, 1_000_000u64)
        spins = spins + 1u32
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleProcessorsExit(sch: UInt64): Unit {
    var curP = if (tlsGetCJThread() != 0u64) { curProcessor() } else { 0u64 }
    if (curP == 0u64) {
        let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
        let bootstrapThr = rawReadU64(sch + SCH_OFF_THREAD0)
        if (bootstrapThr != 0u64 && rawReadU64(bootstrapThr + THR_OFF_OS_THREAD) == selfTid) {
            curP = rawReadU64(bootstrapThr + THR_OFF_PROCESSOR)
        }
    }
    scheduleProcessorsExitFrom(sch, curP)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleStopMode(sch: UInt64, threadExit: UInt32): Int32 {
    if (sch == 0u64) { return ERRNO_SCHD_INVALID }
    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (schType == SCHD_TYPE_DEFAULT) {
        memStU32(unsafe { CPointer<UInt32>(inout g_schedThreadExit) }, threadExit, MEMORY_ORDER_RELEASE)
        // Stop the GC threads before EXITING is visible (C++ ScheduleExitMode):
        // carriers leave as soon as they see it, and a finalizer may still wait
        // on a lock held by a parked cjthread.
        let mgr = g_schedMgrPtr
        if (mgr != 0u64) {
            let stopGcFn = rawReadU64(mgr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_STOP) * 8u64)
            if (stopGcFn != 0u64) {
                let _ = asmCallFn3(stopGcFn, 0u64, 0u64, 0u64)
            }
        }
        closeAdmission(sch)
        if (tlsGetSchedule() == sch && curThread() != 0u64) {
            let _ = workerIO(curThread(), WORKER_IO_EXIT)
        }
        schedLiveNetpollBreak(sch)
        // Wake and join schmon
        let _ = memAddU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, 1u32)
        let _ = sysFutexWakeAddr(UInt64(unsafe { CPointer<UInt8>(inout g_schmonSleepWord).toUIntNative() }), 0x7FFF_FFFFi32)
        if (g_schmonThreadId != 0u64) {
            let _ = rtHook(SCHED_HOOK_PTHREAD_JOIN, g_schmonThreadId, 0u64, 0u64, 0u64)
            g_schmonThreadId = 0u64
        }
        scheduleWakeThreads(sch, curThread())
        scheduleProcessorsExit(sch)
    } else {
        memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_EXITING, MEMORY_ORDER_RELEASE)
        let thr0 = rawReadU64(sch + SCH_OFF_THREAD0)
        if (thr0 != 0u64) {
            futexSemPost(thr0 + THR_OFF_SEM)
            let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
            let osTid = rawReadU64(thr0 + THR_OFF_OS_THREAD)
            if (osTid != 0u64 && osTid != selfTid) {
                let _ = rtHook(SCHED_HOOK_PTHREAD_JOIN, osTid, 0u64, 0u64, 0u64)
                rawWriteU64(thr0 + THR_OFF_OS_THREAD, 0u64)
            }
        }
    }
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_EXITED, MEMORY_ORDER_RELEASE)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStop(sch: UInt64): Int32 {
    return scheduleStopMode(sch, 0u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleStopOutside(sch: UInt64): Int32 {
    return scheduleStopMode(sch, 1u32)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleSuspend(): Int32 {
    let sch = g_schedManagerAbi.words[1]
    if (sch == 0u64) { return ERRNO_SCHD_UNINITED }
    if (memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_RUNNING, SCHD_STATE_SUSPENDING) != SCHD_STATE_RUNNING) {
        return ERRNO_SCHD_INVALID
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleResume(): Int32 {
    let sch = g_schedManagerAbi.words[1]
    if (sch == 0u64) { return ERRNO_SCHD_UNINITED }
    if (memCasU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_SUSPENDING, SCHD_STATE_RUNNING) != SCHD_STATE_SUSPENDING) {
        return ERRNO_SCHD_INVALID
    }
    let _ = schedLiveProcessorWake(sch, 0u64)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleNonDefaultFree(sch: UInt64): UInt64 {
    if (sch == 0u64) { return 0u64 }
    let mgr = g_schedMgrPtr
    if (mgr != 0u64) {
        spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
        dlRemove(sch + SCH_OFF_ALL_PREV)
        spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
    }
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        releaseSpareSlab(procAt(sch, i))
        scheduleTimerExitProc(procAt(sch, i))
        i = i + 1u64
    }
    let pGroupBase = rawReadU64(sch + SCH_OFF_PROC_GROUP_BASE)
    let pGroup = rawReadU64(sch + SCH_OFF_PROC_GROUP)
    if (pGroupBase != 0u64) { schedFree(pGroupBase) }
    else if (pGroup != 0u64) { schedFree(pGroup) }
    let thr0 = rawReadU64(sch + SCH_OFF_THREAD0)
    if (thr0 != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) != SCHD_TYPE_EXCLUSIVE) {
        let cjt0 = rawReadU64(thr0 + THR_OFF_CJTHREAD0)
        if (cjt0 != 0u64) { cjthreadMemFree(cjt0) }
        schedFree(thr0)
    }
    freeScheduleStorage(sch)
    return 0u64
}

// =============================================================================
// 18. SyscallEnter / SyscallExit / Blocking Syscalls
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSyscallEnter(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    if (thr == 0u64) { return 0u64 }
    let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (proc == 0u64) { return 0u64 }
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_SYSCALL, MEMORY_ORDER_RELEASE)
    memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), 0u64, MEMORY_ORDER_RELEASE)
    rawWriteU64(thr + THR_OFF_OLD_PROC, proc)
    rawWriteU64(thr + THR_OFF_PROCESSOR, 0u64)
    memStU32(u64ToU32Ptr(proc + PROC_OFF_STATE), PROC_STATE_SYSCALL, MEMORY_ORDER_RELEASE)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSyscallExit0(cjt: UInt64): UInt64 {
    @When[os == "Windows"]
    let _ = winEnterScheduler(cjt)
    returnFromTask(cjt)
    let thr = curThread()
    let mutatorPtr = rawReadU64(cjt + CJT_OFF_MUTATOR)
    if (mutatorPtr != 0u64) {
        let pc = rawReadU64(cjt + CJT_CTX_PC_OFF)
        let fp = rawReadU64(cjt + CJT_CTX_FP_OFF)
        let _ = rtHook(SCHED_HOOK_PREPARED_TO_PARK, mutatorPtr, pc, fp, 0u64)
    }
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_READY, MEMORY_ORDER_RELEASE)
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let boundThr = rawReadU64(cjt + CJT_OFF_BOUND_THR)
    let proc = procAlloc(sch, 0u64)
    if (boundThr != 0u64) {
        let tls = schedGetTls()
        if (proc != 0u64) {
            rawWriteU64(thr + THR_OFF_PROCESSOR, proc)
            memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), thr, MEMORY_ORDER_RELEASE)
        } else {
            rawWriteU64(thr + THR_OFF_CJTHREAD, rawReadU64(thr + THR_OFF_CJTHREAD0))
            rawWriteU64(cjt + CJT_OFF_THREAD, 0u64)
            let _ = schGlobalQueuePushOne(sch, cjt)
            let _ = schedLiveProcessorWake(sch, 0u64)
            // Never push a bound carrier onto the unbound idle list via threadStop(sch).
            threadSleepLoop(thr)
        }
        let flg = rawReadU32(cjt + CJT_OFF_FLAGS)
        rawWriteU32(cjt + CJT_OFF_FLAGS, flg & (!CJT_FLAG_AWAITING_FIRST))
        if (g_workerHook == 0u64) { memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELAXED) }
        rawWriteU64(tls + UInt64(TLD_PROTECT_ADDR_OFFSET), cjtEffectiveGuard(cjt))
        if (mutatorPtr != 0u64) {
            let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
            let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
        }
        unsafe {
            CJThreadExecute(u64ToUnitPtr(cjt), CPointer<CPointer<Unit>>(u64ToU8Ptr(dispatchSlot(tls, cjt))))
        }
        return 0u64
    }
    if (proc == 0u64) {
        rawWriteU64(thr + THR_OFF_CJTHREAD, rawReadU64(thr + THR_OFF_CJTHREAD0))
        rawWriteU64(cjt + CJT_OFF_THREAD, 0u64)
        let _ = schGlobalQueuePushOne(sch, cjt)
        let _ = schedLiveProcessorWake(sch, 0u64)
        threadStop(sch)
    } else {
        rawWriteU64(thr + THR_OFF_PROCESSOR, proc)
        memStU64(u64ToU64Ptr(proc + PROC_OFF_THREAD), thr, MEMORY_ORDER_RELEASE)
        let enq = procEnqueue(proc, cjt, false)
        if (enq >= 0i32) { wakeAfterEnqueue(sch) }
    }
    processorScheduleLoop()
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSyscallExit(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let savedErrno = rtHook(SCHED_HOOK_READ_ERRNO, 0u64, 0u64, 0u64, 0u64)
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    let oldP = rawReadU64(thr + THR_OFF_OLD_PROC)
    rawWriteU64(thr + THR_OFF_OLD_PROC, 0u64)
    if (oldP != 0u64 && memCasU32(u64ToU32Ptr(oldP + PROC_OFF_STATE), PROC_STATE_SYSCALL, PROC_STATE_RUNNING) == PROC_STATE_SYSCALL) {
        rawWriteU64(thr + THR_OFF_PROCESSOR, oldP)
        memStU64(u64ToU64Ptr(oldP + PROC_OFF_THREAD), thr, MEMORY_ORDER_RELEASE)
        memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
        let _ = rtHook(SCHED_HOOK_WRITE_ERRNO, savedErrno, 0u64, 0u64, 0u64)
        return 0u64
    }
    let exit0Fn: CFunc<(UInt64) -> UInt64> = schedTrampSyscallExit0
    let depth = workerCall(MN_SUSPEND_SAFE, 0u64, 0u64)
    unsafe {
        CJThreadMcall(CPointer<Unit>(exit0Fn), CPointer<CPointer<Unit>>(u64ToU8Ptr(tlsCJThreadSlotAddr())))
    }
    let _ = workerCall(MN_RESTORE_SAFE, depth, 0u64)
    let _ = rtHook(SCHED_HOOK_WRITE_ERRNO, savedErrno, 0u64, 0u64, 0u64)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWakeIdleBeforeBlock(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    if (sch == 0u64 || rawReadU64(cjt + CJT_OFF_THREAD) == 0u64) { return 0u64 }
    wakeAfterEnqueue(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveEnterTaskResultWait(): Bool {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return false }
    if (memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE) != CJTHREAD_STATE_RUNNING) {
        return false
    }
    let thr = rawReadU64(cjt + CJT_OFF_THREAD)
    if (thr == 0u64 || rawReadU64(thr + THR_OFF_PROCESSOR) == 0u64) {
        return false
    }
    let _ = schedLiveWakeIdleBeforeBlock()
    let _ = schedLiveSyscallEnter()
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExitTaskResultWait(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    if (memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE) != CJTHREAD_STATE_SYSCALL) {
        return 0u64
    }
    return schedLiveSyscallExit()
}

// =============================================================================
// 19. Pure-Cangjie Waitqueue & Sema (Fits Inside Caller 72B/88B ABI Structs)
// =============================================================================

// Waitqueue layout (32B <= 72B caller buffer):
const WQ_OFF_LOCK: UInt64 = 0u64         // UInt32 spinlock
const WQ_OFF_NWAIT: UInt64 = 4u64        // UInt32 atomic
const WQ_OFF_TIMER_NWAIT: UInt64 = 8u64  // UInt32 atomic
const WQ_OFF_HEAD_NEXT: UInt64 = 16u64   // WaitqueueNode*
const WQ_OFF_TAIL: UInt64 = 24u64        // WaitqueueNode*

// WaitqueueNode layout (48B):
const WQN_OFF_PREV: UInt64 = 0u64
const WQN_OFF_NEXT: UInt64 = 8u64
const WQN_OFF_QUEUE: UInt64 = 16u64
const WQN_OFF_CJT: UInt64 = 24u64
const WQN_OFF_TIMEOUT_PTR: UInt64 = 32u64
const WQN_OFF_TIMER: UInt64 = 40u64
const WQN_SIZE: UInt64 = 48u64

// Sema layout (80B <= 88B caller buffer; semaVal @ +72 matches C++ SemaInner!):
const SEMA_OFF_WQ: UInt64 = 0u64
const SEMA_OFF_VAL: UInt64 = 72u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueNew(wq: UInt64): Int32 {
    if (wq == 0u64) { return ERRNO_SCHD_ATTR_INVALID }
    rawMemZero(wq, 32u64)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueDelete(wq: UInt64): Int32 {
    if (wq == 0u64) { return ERRNO_WQ_DOESNT_EXIST }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueGetWaitNum(wq: UInt64): UInt32 {
    if (wq == 0u64) { return 0u32 }
    return memLdU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func wqUnlinkNode(wq: UInt64, node: UInt64): Unit {
    let prev = rawReadU64(node + WQN_OFF_PREV)
    let next = rawReadU64(node + WQN_OFF_NEXT)
    if (prev != 0u64) {
        rawWriteU64(prev + WQN_OFF_NEXT, next)
    } else {
        rawWriteU64(wq + WQ_OFF_HEAD_NEXT, next)
    }
    if (next != 0u64) {
        rawWriteU64(next + WQN_OFF_PREV, prev)
    } else {
        rawWriteU64(wq + WQ_OFF_TAIL, prev)
    }
    rawWriteU64(node + WQN_OFF_PREV, 0u64)
    rawWriteU64(node + WQN_OFF_NEXT, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampWqParkUnlock(wq: UInt64, handle: UInt64): UInt64 {
    let _ = handle
    spinUnlockAddr(wq + WQ_OFF_LOCK)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampWqTimerCb(node: UInt64): UInt64 {
    let wq = rawReadU64(node + WQN_OFF_QUEUE)
    spinLockAddr(wq + WQ_OFF_LOCK)
    let timer = rawReadU64(node + WQN_OFF_TIMER)
    if (timer == 0u64) {
        schedFree(node)
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return 0u64
    }
    wqUnlinkNode(wq, node)
    let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
    let _ = schedLiveTimerRelease(timer)
    rawWriteU64(node + WQN_OFF_TIMER, 0u64)
    let tOutPtr = rawReadU64(node + WQN_OFF_TIMEOUT_PTR)
    if (tOutPtr != 0u64) {
        rawWriteU32(tOutPtr, 1u32)
    }
    let cjt = rawReadU64(node + WQN_OFF_CJT)
    schedFree(node)
    let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
    spinUnlockAddr(wq + WQ_OFF_LOCK)
    let _ = schedLiveCJThreadReady(cjt)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueuePark(wq: UInt64, ns: Int64, cbFn: UInt64, arg: UInt64, toHead: Bool): Int32 {
    if (wq == 0u64) { return ERRNO_WQ_DOESNT_EXIST }
    if (ns <= 0) { return ERRNO_WQ_DURATION_INVALID }
    let curCjt = tlsGetCJThread()
    if (curCjt == 0u64) { return ERRNO_SCHD_CJTHREAD_NULL }
    var localNode: VArray<UInt64, $6> = VArray<UInt64, $6>(repeat: 0u64)
    var isTimeout: UInt32 = 0u32
    let untimed = ns == LLONG_MAX_I64
    var node: UInt64 = 0u64

    spinLockAddr(wq + WQ_OFF_LOCK)
    let prevWait = memAddU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
    if (prevWait == 0xFFFF_FFFFu32) {
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return ERRNO_WQ_MAX_NUM
    }
    if (cbFn != 0u64) {
        if ((asmCallFn3(cbFn, arg, 0u64, 0u64) & 0xFFu64) != 0u64) {
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            spinUnlockAddr(wq + WQ_OFF_LOCK)
            return ERRNO_WQ_CALLBACK_TRUE
        }
    }
    if (untimed) {
        node = UInt64(unsafe { CPointer<UInt8>(inout localNode).toUIntNative() })
    } else {
        node = schedCalloc(WQN_SIZE)
        if (node == 0u64) {
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            spinUnlockAddr(wq + WQ_OFF_LOCK)
            return ERRNO_WQ_MALLOC_FAILED
        }
    }
    rawWriteU64(node + WQN_OFF_QUEUE, wq)
    rawWriteU64(node + WQN_OFF_CJT, curCjt)
    rawWriteU64(node + WQN_OFF_PREV, 0u64)
    rawWriteU64(node + WQN_OFF_NEXT, 0u64)
    rawWriteU64(node + WQN_OFF_TIMER, 0u64)
    rawWriteU64(node + WQN_OFF_TIMEOUT_PTR, 0u64)

    let oldHead = rawReadU64(wq + WQ_OFF_HEAD_NEXT)
    if (oldHead == 0u64) {
        rawWriteU64(wq + WQ_OFF_HEAD_NEXT, node)
        rawWriteU64(wq + WQ_OFF_TAIL, node)
    } else if (toHead) {
        rawWriteU64(node + WQN_OFF_NEXT, oldHead)
        rawWriteU64(oldHead + WQN_OFF_PREV, node)
        rawWriteU64(wq + WQ_OFF_HEAD_NEXT, node)
    } else {
        let oldTail = rawReadU64(wq + WQ_OFF_TAIL)
        rawWriteU64(oldTail + WQN_OFF_NEXT, node)
        rawWriteU64(node + WQN_OFF_PREV, oldTail)
        rawWriteU64(wq + WQ_OFF_TAIL, node)
    }

    let unlockFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampWqParkUnlock
    let unlockAddr = UInt64(CPointer<Unit>(unlockFn).toUIntNative())
    if (untimed) {
        let parkErr = schedLiveCJThreadPark(unlockAddr, 0u32, wq)
        if (parkErr != 0i32) {
            wqUnlinkNode(wq, node)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            spinUnlockAddr(wq + WQ_OFF_LOCK)
            return parkErr
        }
        return 0i32
    }
    let _ = memAddU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
    rawWriteU64(node + WQN_OFF_TIMEOUT_PTR, UInt64(unsafe { CPointer<UInt8>(inout isTimeout).toUIntNative() }))
    let tcbFn: CFunc<(UInt64) -> UInt64> = schedTrampWqTimerCb
    let t = schedLiveTimerNew(UInt64(ns), 0u64, UInt64(CPointer<Unit>(tcbFn).toUIntNative()), node)
    if (t == 0u64) {
        wqUnlinkNode(wq, node)
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
        schedFree(node)
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return ERRNO_WQ_MALLOC_FAILED
    }
    rawWriteU64(node + WQN_OFF_TIMER, t)
    let parkErr = schedLiveCJThreadPark(unlockAddr, 0u32, wq)
    if (parkErr != 0i32) {
        if (schedLiveTimerTryStop(t) == 0i32) {
            wqUnlinkNode(wq, node)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            let _ = schedLiveTimerRelease(t)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
            schedFree(node)
        } else {
            wqUnlinkNode(wq, node)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
            rawWriteU64(node + WQN_OFF_TIMER, 0u64)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
            let _ = schedLiveTimerRelease(t)
        }
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return parkErr
    }
    if (isTimeout != 0u32) {
        return WAIT_QUEUE_TIMEOUT_ERR
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueWakeOne(wq: UInt64, cbFn: UInt64, arg: UInt64): Int32 {
    if (wq == 0u64) { return ERRNO_WQ_DOESNT_EXIST }
    spinLockAddr(wq + WQ_OFF_LOCK)
    if (cbFn != 0u64 && (asmCallFn3(cbFn, arg, 0u64, 0u64) & 0xFFu64) != 0u64) {
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return ERRNO_WQ_CALLBACK_TRUE
    }
    var nd = rawReadU64(wq + WQ_OFF_HEAD_NEXT)
    while (nd != 0u64) {
        let timer = rawReadU64(nd + WQN_OFF_TIMER)
        if (timer != 0u64 && schedLiveTimerTryStop(timer) != 0i32) {
            nd = rawReadU64(nd + WQN_OFF_NEXT)
            continue
        }
        wqUnlinkNode(wq, nd)
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
        let cjt = rawReadU64(nd + WQN_OFF_CJT)
        if (timer != 0u64) {
            let _ = schedLiveTimerRelease(timer)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
            schedFree(nd)
        }
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        let _ = schedLiveCJThreadReady(cjt)
        return 0i32
    }
    spinUnlockAddr(wq + WQ_OFF_LOCK)
    return ERRNO_WQ_IS_EMPTY
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveWaitqueueWakeAll(wq: UInt64, cbFn: UInt64, arg: UInt64): Int32 {
    if (wq == 0u64) { return ERRNO_WQ_DOESNT_EXIST }
    spinLockAddr(wq + WQ_OFF_LOCK)
    if (cbFn != 0u64 && (asmCallFn3(cbFn, arg, 0u64, 0u64) & 0xFFu64) != 0u64) {
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        return ERRNO_WQ_CALLBACK_TRUE
    }
    var local = tlsGetSchedule()
    if (local != 0u64 && (Int32(rawReadU32(local + SCH_OFF_TYPE)) != SCHD_TYPE_DEFAULT || tlsGetCJThread() == 0u64)) {
        local = 0u64
    }
    var wakeLocal = false
    if (memLdU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), MEMORY_ORDER_RELAXED) == 0u32) {
        var nd = rawReadU64(wq + WQ_OFF_HEAD_NEXT)
        rawWriteU64(wq + WQ_OFF_HEAD_NEXT, 0u64)
        rawWriteU64(wq + WQ_OFF_TAIL, 0u64)
        memStU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 0u32, MEMORY_ORDER_RELEASE)
        spinUnlockAddr(wq + WQ_OFF_LOCK)
        while (nd != 0u64) {
            let next = rawReadU64(nd + WQN_OFF_NEXT)
            let cjt = rawReadU64(nd + WQN_OFF_CJT)
            if (schedLiveCJThreadReadyForBroadcast(cjt, local)) {
                wakeLocal = true
            }
            nd = next
        }
        if (wakeLocal) {
            let _ = schedLiveProcessorWake(local, 0u64)
        }
        return 0i32
    }
    var nd = rawReadU64(wq + WQ_OFF_HEAD_NEXT)
    while (nd != 0u64) {
        let next = rawReadU64(nd + WQN_OFF_NEXT)
        let timer = rawReadU64(nd + WQN_OFF_TIMER)
        if (timer != 0u64 && schedLiveTimerTryStop(timer) != 0i32) {
            nd = next
            continue
        }
        wqUnlinkNode(wq, nd)
        let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_NWAIT), 1u32)
        let cjt = rawReadU64(nd + WQN_OFF_CJT)
        if (timer != 0u64) {
            let _ = schedLiveTimerRelease(timer)
            let _ = memSubU32(u64ToU32Ptr(wq + WQ_OFF_TIMER_NWAIT), 1u32)
            schedFree(nd)
        }
        if (schedLiveCJThreadReadyForBroadcast(cjt, local)) {
            wakeLocal = true
        }
        nd = next
    }
    spinUnlockAddr(wq + WQ_OFF_LOCK)
    if (wakeLocal) {
        let _ = schedLiveProcessorWake(local, 0u64)
    }
    return 0i32
}

// Sema:
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaNew(sema: UInt64, initVal: UInt32): Int32 {
    if (sema == 0u64) { return ERRNO_SCHD_ATTR_INVALID }
    memStU32(u64ToU32Ptr(sema + SEMA_OFF_VAL), initVal, MEMORY_ORDER_RELEASE)
    return schedLiveWaitqueueNew(sema + SEMA_OFF_WQ)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaTryAcquire(sema: UInt64): Bool {
    if (sema == 0u64) { return false }
    let p = u64ToU32Ptr(sema + SEMA_OFF_VAL)
    while (true) {
        let cur = memLdU32(p, MEMORY_ORDER_ACQUIRE)
        if (cur == 0u32) { return false }
        if (memCasU32(p, cur, cur - 1u32) == cur) { return true }
    }
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampSemaTryAcq(sema: UInt64): UInt64 {
    return if (schedLiveSemaTryAcquire(sema)) { 1u64 } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaAcquire(sema: UInt64, toHead: Bool): Int32 {
    if (sema == 0u64) { return ERRNO_SEMA_DOESNT_EXIST }
    if (schedLiveSemaTryAcquire(sema)) { return 0i32 }
    let tryFn: CFunc<(UInt64) -> UInt64> = schedTrampSemaTryAcq
    let tryAddr = UInt64(CPointer<Unit>(tryFn).toUIntNative())
    while (true) {
        let ret = schedLiveWaitqueuePark(sema + SEMA_OFF_WQ, LLONG_MAX_I64, tryAddr, sema, toHead)
        if (ret == ERRNO_WQ_CALLBACK_TRUE) { return 0i32 }
        if (ret != 0i32) { return ret }
        if (schedLiveSemaTryAcquire(sema)) { return 0i32 }
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaRelease(sema: UInt64): Int32 {
    if (sema == 0u64) { return ERRNO_SEMA_DOESNT_EXIST }
    let p = u64ToU32Ptr(sema + SEMA_OFF_VAL)
    while (true) {
        let old = memLdU32(p, MEMORY_ORDER_ACQUIRE)
        if (old == 0xFFFF_FFFFu32) { return ERRNO_SEMA_OVERFLOW }
        if (memCasU32(p, old, old + 1u32) == old) { break }
    }
    if (schedLiveWaitqueueGetWaitNum(sema + SEMA_OFF_WQ) == 0u32) {
        return 0i32
    }
    let ret = schedLiveWaitqueueWakeOne(sema + SEMA_OFF_WQ, 0u64, 0u64)
    if (ret != 0i32 && ret != ERRNO_WQ_IS_EMPTY) { return ret }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaDelete(sema: UInt64): Int32 {
    if (sema == 0u64) { return ERRNO_SEMA_DOESNT_EXIST }
    return schedLiveWaitqueueDelete(sema + SEMA_OFF_WQ)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSemaGetValue(sema: UInt64, outPtr: UInt64): Int32 {
    if (sema == 0u64) { return ERRNO_SEMA_DOESNT_EXIST }
    if (outPtr == 0u64) { return ERRNO_SEMA_ARG_INVALID }
    let v = Int32(memLdU32(u64ToU32Ptr(sema + SEMA_OFF_VAL), MEMORY_ORDER_ACQUIRE)) -
        Int32(schedLiveWaitqueueGetWaitNum(sema + SEMA_OFF_WQ))
    rawWriteU32(outPtr, UInt32(v))
    return 0i32
}

// =============================================================================
// 20. Query / Accessor / Hook Registration / Foreign / Exclusive / Lua APIs
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveThreadId(): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return 0u64 }
    var id = rawReadU64(cjt + CJT_OFF_ID)
    if (id == CJTHREAD_UNASSIGNED_ID) {
        id = nextThreadId()
        rawWriteU64(cjt + CJT_OFF_ID, id)
    }
    return id
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetId(cjt: UInt64): UInt64 {
    if (cjt == 0u64) { return 0u64 }
    var id = rawReadU64(cjt + CJT_OFF_ID)
    if (id == CJTHREAD_UNASSIGNED_ID) {
        id = nextThreadId()
        rawWriteU64(cjt + CJT_OFF_ID, id)
    }
    return id
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetId(cjt: UInt64, id: UInt64): UInt64 {
    if (cjt != 0u64 && rawReadU64(cjt + CJT_OFF_ID) == CJTHREAD_UNASSIGNED_ID) {
        rawWriteU64(cjt + CJT_OFF_ID, id)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetHandle(): UInt64 { return tlsGetCJThread() }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetArg(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_ARG_START) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetMutator(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_MUTATOR) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetMutator(mutatorPtr: UInt64): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt != 0u64) { rawWriteU64(cjt + CJT_OFF_MUTATOR, mutatorPtr) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetMutatorOf(cjt: UInt64): UInt64 {
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_MUTATOR) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetMutatorOf(cjt: UInt64, mutatorPtr: UInt64): UInt64 {
    if (cjt != 0u64) { rawWriteU64(cjt + CJT_OFF_MUTATOR, mutatorPtr) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetParkedMutator(cjt: UInt64): UInt64 {
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_PARKED_MUT) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetParkedMutator(cjt: UInt64, mutatorPtr: UInt64): UInt64 {
    if (cjt != 0u64) { rawWriteU64(cjt + CJT_OFF_PARKED_MUT, mutatorPtr) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadIsDefaultSchedule(cjt: UInt64): Bool {
    if (cjt == 0u64) { return false }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    return sch != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_DEFAULT
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetCreatorFrame(outPtr: UInt64): UInt64 {
    if (outPtr == 0u64) { return 0u64 }
    let cjt = tlsGetCJThread()
    if (cjt == 0u64 || (rawReadU32(cjt + CJT_OFF_FLAGS) & CJT_FLAG_THREAD0) != 0u32) {
        rawWriteU64(outPtr + 0u64, 0u64)
        rawWriteU64(outPtr + 8u64, 0u64)
        rawWriteU64(outPtr + 16u64, 0u64)
        return 0u64
    }
    rawWriteU64(outPtr + 0u64, rawReadU64(cjt + CJT_OFF_CREATOR_PC))
    rawWriteU64(outPtr + 8u64, rawReadU64(cjt + CJT_OFF_CREATOR_FD))
    rawWriteU64(outPtr + 16u64, rawReadU64(cjt + CJT_OFF_CREATOR_LN))
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCarrierWakeIfNotSearching(cjt: UInt64): UInt64 {
    if (cjt == 0u64) { return 0u64 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    wakeAfterEnqueue(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcClaimNextForTail(donorCjt: UInt64, outProcPtr: UInt64): UInt64 {
    if (donorCjt == 0u64) { return 0u64 }
    let thr = rawReadU64(donorCjt + CJT_OFF_THREAD)
    if (thr == 0u64) { return 0u64 }
    let proc = rawReadU64(thr + THR_OFF_PROCESSOR)
    if (proc == 0u64) { return 0u64 }
    let next = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), 0u64)
    if (next == 0u64) { return 0u64 }
    if (outProcPtr != 0u64) { rawWriteU64(outProcPtr, proc) }
    return next
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadAwaitingFirst(cjt: UInt64): Bool {
    if (cjt == 0u64) { return false }
    return (rawReadU32(cjt + CJT_OFF_FLAGS) & CJT_FLAG_AWAITING_FIRST) != 0u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveProcRestoreNextAfterTail(proc: UInt64, nextCjt: UInt64): UInt64 {
    if (proc == 0u64 || nextCjt == 0u64) { return 0u64 }
    let sch = rawReadU64(nextCjt + CJT_OFF_SCHEDULE)
    if (proc != ownedProcessor(sch) || memCasU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), 0u64, nextCjt) != 0u64) {
        let _ = schGlobalQueuePushOne(sch, nextCjt)
    }
    wakeAfterEnqueue(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRunResolveCycle(fnPtr: UInt64): UInt64 {
    let mgr = ensureMgr()
    let postTask = rawReadU64(mgr + MGR_OFF_POST_TASK_FN)
    if (postTask == 0u64 || fnPtr == 0u64) { return 0u64 }
    while (asmCallFn3(postTask, fnPtr, 0u64, 0u64) == 0u64) {}
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetName(cjt: UInt64): UInt64 {
    return if (cjt != 0u64) { cjt + CJT_OFF_NAME } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetName(cjt: UInt64, namePtr: UInt64, len: UInt64): UInt64 {
    if (cjt == 0u64 || namePtr == 0u64) { return 0u64 }
    let n = if (len > CJTHREAD_NAME_SIZE - 1u64) { CJTHREAD_NAME_SIZE - 1u64 } else { len }
    rawMemCopy(cjt + CJT_OFF_NAME, namePtr, n)
    rawWriteU8(cjt + CJT_OFF_NAME + n, 0u8)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadGetState(cjt: UInt64): Int32 {
    if (cjt == 0u64) { return -1i32 }
    return Int32(memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadSetState(cjt: UInt64, state: Int32): UInt64 {
    if (cjt != 0u64 && state >= 0i32 && state <= 4i32) {
        memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), UInt32(state), MEMORY_ORDER_RELEASE)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadHasLiveMutator(): Bool {
    let cjt = tlsGetCJThread()
    return cjt != 0u64 && rawReadU64(cjt + CJT_OFF_MUTATOR) != 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLivePreemptOffAdd(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return ERRNO_SCHD_PREEMPT_CNT_INVALID }
    let c = rawReadU32(cjt + CJT_OFF_PREEMPT_OFF)
    if (c == 0xFFFF_FFFFu32) { return ERRNO_SCHD_PREEMPT_CNT_INVALID }
    rawWriteU32(cjt + CJT_OFF_PREEMPT_OFF, c + 1u32)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLivePreemptOffSub(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return ERRNO_SCHD_PREEMPT_CNT_INVALID }
    let c = rawReadU32(cjt + CJT_OFF_PREEMPT_OFF)
    if (c == 0u32) { return ERRNO_SCHD_PREEMPT_CNT_INVALID }
    rawWriteU32(cjt + CJT_OFF_PREEMPT_OFF, c - 1u32)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCanSpin(): Bool {
    let sch = tlsGetSchedule()
    if (sch == 0u64) { return false }
    let pnum = rawReadU32(sch + SCH_OFF_PROC_NUM)
    if (pnum <= 1u32) { return false }
    // Match the C++ ProcessorCanSpin policy: spinning is useful only when
    // another processor is actually running.  A free/searching processor can
    // run the owner or the handoff, while spinning on an oversubscribed
    // schedule only delays the scheduler and amplifies contention.
    let freeNum = UInt64(memLdU32(u64ToU32Ptr(sch + SCH_OFF_PROC_FREE_NUM), MEMORY_ORDER_ACQUIRE))
    let searchingNum = UInt64(memLdU32(u64ToU32Ptr(sch + SCH_OFF_THR_SEARCH_NUM), MEMORY_ORDER_ACQUIRE))
    if (UInt64(pnum - 1u32) <= freeNum + searchingNum) { return false }
    let proc = curProcessor()
    if (proc == 0u64) { return false }
    if (memLdU64(u64ToU64Ptr(proc + PROC_OFF_CJT_NEXT), MEMORY_ORDER_RELAXED) != 0u64) { return false }
    if (!dequeIsEmpty(CPointer<WorkStealDeque>(u64ToU8Ptr(proc + PROC_OFF_DEQUE)))) { return false }
    return true
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMicros(): UInt64 {
    return UInt64(schedMonotonicNanos()) / 1000u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetTlsHookRegister(fnPtr: UInt64): Int32 {
    if (fnPtr != 0u64 && g_getTlsFunc != 0u64) { return ERRNO_SCHD_HOOK_REGISTED }
    g_getTlsFunc = fnPtr
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSchdHookRegister(fnPtr: UInt64, hookType: UInt32): Int32 {
    if (hookType >= SCHD_HOOK_COUNT) { return ERRNO_SCHD_HOOK_INVALID }
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_HOOK_BASE + UInt64(hookType) * 8u64, fnPtr)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveDestructorHookRegister(fnPtr: UInt64): Int32 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_DESTRUCTOR_FN, fnPtr)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMutatorStatusHookRegister(fnPtr: UInt64): Int32 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_MUT_STATUS_FN, fnPtr)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetCJThreadScheduler(): UInt64 {
    let cjt = tlsGetCJThread()
    return if (cjt != 0u64) { rawReadU64(cjt + CJT_OFF_SCHEDULE) } else { 0u64 }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetSchedulerState(state: Int32): UInt64 {
    let sch = tlsGetSchedule()
    if (sch != 0u64) {
        spinLockAddr(sch + SCH_IDLE_LOCK)
        memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), UInt32(state), MEMORY_ORDER_RELEASE)
        spinUnlockAddr(sch + SCH_IDLE_LOCK)
        if (UInt32(state) == SCHD_STATE_RUNNING) { probeStartup(sch) }
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleSetToCurrentThread(sch: UInt64): UInt64 {
    tlsSetSchedule(sch)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleGetType(sch: UInt64): Int32 {
    if (sch == 0u64) { return SCHD_TYPE_DEFAULT }
    return Int32(rawReadU32(sch + SCH_OFF_TYPE))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleGetProcessorNum(): UInt32 {
    let sch = tlsGetSchedule()
    if (sch != 0u64) { return rawReadU32(sch + SCH_OFF_PROC_NUM) }
    let defSch = g_schedManagerAbi.words[1]
    if (defSch != 0u64) { return rawReadU32(defSch + SCH_OFF_PROC_NUM) }
    return 1u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleAnyCJThreadOrTimer(): Bool {
    let sch = g_schedManagerAbi.words[1]
    if (sch == 0u64) { return false }
    if (scheduleHasAnyWork(sch)) { return true }
    return timerAnyExistenceInSchedule(sch)
}

// `CJTHREAD_PSTATE_*` (`schedule.h`)
public const CJTHREAD_PSTATE_ALL: Int32 = 0i32
public const CJTHREAD_PSTATE_BLOCKING: Int32 = 1i32

// Each native carrier owns one managed thread and one OS thread outside
// the M:N lists. A GC saferegion alone does not imply a blocking wait.
var g_liveCarriers = 0u64
var g_blockedCarriers = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCarrierCount(): UInt64 {
    return memLdU64(unsafe { CPointer<UInt64>(inout g_liveCarriers) }, MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedCarrierWait(blocked: Bool): Unit {
    let tls = schedGetTls()
    if (tls == 0u64 || rawReadU64(tls + UInt64(TLD_SCHEDULE_OFFSET)) != tls + CARRIER_SCHEDULE) { return }
    let cjt = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
    let state = u64ToU32Ptr(cjt + CJT_OFF_STATE)
    let count = unsafe { CPointer<UInt64>(inout g_blockedCarriers) }
    if (blocked) {
        memStU32(state, CJTHREAD_STATE_PENDING, MEMORY_ORDER_RELEASE)
        let _ = memAddU64(count, 1u64)
    } else {
        let _ = memSubU64(count, 1u64)
        memStU32(state, CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedDetachCarrier(): Unit {
    let _ = memSubU64(unsafe { CPointer<UInt64>(inout g_liveCarriers) }, 1u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleCJThreadCountPublic(countType: Int32): UInt64 {
    let mgr = g_schedMgrPtr
    var count = if (countType == CJTHREAD_PSTATE_BLOCKING) {
        memLdU64(unsafe { CPointer<UInt64>(inout g_blockedCarriers) }, MEMORY_ORDER_ACQUIRE)
    } else { schedCarrierCount() }
    if (mgr == 0u64) { return count }
    var i = 0u64
    while (i < CJT_SHARDS) {
        let shard = inventoryShard(mgr, i)
        spinLockAddr(shard)
        let head = shard + SHARD_LIST
        var nd = rawReadU64(head + 8u64)
        while (nd != head) {
            let cjt = nd - CJT_OFF_ALL_PREV
            let st = memLdU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), MEMORY_ORDER_ACQUIRE)
            if (st != CJTHREAD_STATE_IDLE && (countType != CJTHREAD_PSTATE_BLOCKING || st == CJTHREAD_STATE_PENDING)) {
                count += 1u64
            }
            nd = rawReadU64(nd + 8u64)
        }
        spinUnlockAddr(shard)
        i += 1u64
    }
    return count
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleRunningOSThreadCount(): UInt64 {
    let mgr = g_schedMgrPtr
    var total = schedCarrierCount()
    if (mgr == 0u64) { return total }
    spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
    let head = mgr + MGR_OFF_ALL_SCH_PREV
    var nd = rawReadU64(head + 8u64)
    while (nd != head) {
        let s = nd - SCH_OFF_ALL_PREV
        let n = UInt64(rawReadU32(s + SCH_OFF_PROC_NUM))
        var i = 0u64
        while (i < n) {
            if (memLdU32(u64ToU32Ptr(procAt(s, i) + PROC_OFF_STATE), MEMORY_ORDER_ACQUIRE) == PROC_STATE_RUNNING) {
                total += 1u64
            }
            i += 1u64
        }
        nd = rawReadU64(nd + 8u64)
    }
    spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
    return total
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRebindCJThread(cjt: UInt64): UInt64 {
    if (cjt == 0u64) { return 0u64 }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    let thr0 = rawReadU64(sch + SCH_OFF_THREAD0)
    if (thr0 == 0u64) { return 0u64 }
    rawWriteU64(cjt + CJT_OFF_THREAD, thr0)
    rawWriteU64(thr0 + THR_OFF_CJTHREAD, cjt)
    tlsSetCJThread(cjt)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJForeignThreadExit(foreignCjt: UInt64): UInt64 {
    if (foreignCjt == 0u64) { return 0u64 }
    let sch = rawReadU64(foreignCjt + CJT_OFF_SCHEDULE)
    allCJThreadRemove(foreignCjt)
    cjthreadMemFree(foreignCjt)
    if (sch != 0u64) {
        let _ = schedLiveScheduleNonDefaultFree(sch)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleTimerExitProc(proc: UInt64): Unit {
    let heap = memXchgU64(u64ToU64Ptr(proc + PROC_OFF_PARRAY0), 0u64)
    if (heap == 0u64) { return }
    let buf = rawReadU64(heap + TH_OFF_BUF)
    let num = rawReadU64(heap + TH_OFF_NUM)
    var i = 0u64
    while (i < num) {
        let node = rawReadU64(buf + i * TW_SIZE)
        if (rawReadU32(node + TN_OFF_AUTO_REL) == TN_EMBEDDED) {
            rawMemZero(node, TN_SIZE)
        } else {
            schedFree(node)
            let _ = memSubU64(unsafe { CPointer<UInt64>(inout g_timerActiveCount) }, 1u64)
        }
        i += 1u64
    }
    timerBufferFree(buf)
    timerHeapFree(heap)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleWakeThreads(sch: UInt64, currentThr: UInt64): Unit {
    let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
    spinLockAddr(sch + SCH_OFF_ALLTHR_LOCK)
    let head = sch + SCH_OFF_ALLTHR_PREV
    var nd = rawReadU64(head + 8u64)
    while (nd != head) {
        let thr = nd - THR_OFF_ALL_PREV
        if (thr != currentThr && rawReadU64(thr + THR_OFF_OS_THREAD) != selfTid) {
            futexSemPost(thr + THR_OFF_SEM)
        }
        nd = rawReadU64(nd + 8u64)
    }
    spinUnlockAddr(sch + SCH_OFF_ALLTHR_LOCK)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleJoinAndFreeThreads(sch: UInt64, currentThr: UInt64): Unit {
    let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
    let head = sch + SCH_OFF_ALLTHR_PREV
    while (true) {
        spinLockAddr(sch + SCH_OFF_ALLTHR_LOCK)
        var nd = rawReadU64(head + 8u64)
        var thr = 0u64
        while (nd != head) {
            let candidate = nd - THR_OFF_ALL_PREV
            if (candidate != currentThr) {
                thr = candidate
                dlRemove(nd)
                break
            }
            nd = rawReadU64(nd + 8u64)
        }
        spinUnlockAddr(sch + SCH_OFF_ALLTHR_LOCK)
        if (thr == 0u64) { break }

        let osTid = rawReadU64(thr + THR_OFF_OS_THREAD)
        if (osTid != 0u64 && osTid != selfTid) {
            let _ = rtHook(SCHED_HOOK_PTHREAD_JOIN, osTid, 0u64, 0u64, 0u64)
        }
        let cjt0 = rawReadU64(thr + THR_OFF_CJTHREAD0)
        if (cjt0 != 0u64) {
            allCJThreadRemove(cjt0)
            cjthreadMemFree(cjt0)
        }
        schedFree(thr)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func scheduleDrainCJThreads(sch: UInt64, currentCjt: UInt64): Unit {
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) { return }
    var i = 0u64
    while (i < CJT_SHARDS) {
        let shard = inventoryShard(mgr, i)
        let head = shard + SHARD_LIST
        var retired = 0u64
        spinLockAddr(shard)
        var nd = rawReadU64(head + 8u64)
        while (nd != head) {
            let cjt = nd - CJT_OFF_ALL_PREV
            nd = rawReadU64(nd + 8u64)
            if (cjt != currentCjt && rawReadU64(cjt + CJT_OFF_SCHEDULE) == sch) {
                dlRemove(cjt + CJT_OFF_ALL_PREV)
                rawWriteU64(shard + SHARD_COUNT, rawReadU64(shard + SHARD_COUNT) - 1u64)
                rawWriteU64(cjt + CJT_OFF_ALL_NEXT, retired)
                retired = cjt
            }
        }
        spinUnlockAddr(shard)
        // Run destructors outside the lock without rescanning unrelated tasks.
        while (retired != 0u64) {
            let cjt = retired
            retired = rawReadU64(cjt + CJT_OFF_ALL_NEXT)
            cjthreadMemFree(cjt)
        }
        i += 1u64
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleExitMode(sch: UInt64): UInt64 {
    if (sch == 0u64) { return 0u64 }

    let schType = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    let currentCjt = tlsGetCJThread()
    let selfTid = rtHook(SCHED_HOOK_PTHREAD_SELF, 0u64, 0u64, 0u64, 0u64)
    let bootstrapThr = rawReadU64(sch + SCH_OFF_THREAD0)
    let tlsThr = curThread()
    let currentThr = if (tlsThr != 0u64) {
        tlsThr
    } else if (bootstrapThr != 0u64 && rawReadU64(bootstrapThr + THR_OFF_OS_THREAD) == selfTid) {
        // ScheduleNew can be called from a standalone/native thread before a
        // CJThread TLS slot is installed. Treat its bootstrap carrier as the
        // current processor so shutdown does not try to preempt itself.
        bootstrapThr
    } else {
        0u64
    }
    let currentBelongs = currentCjt != 0u64 && rawReadU64(currentCjt + CJT_OFF_SCHEDULE) == sch
    let currentProc = if (currentBelongs) { curProcessor() } else { 0u64 }
    let currentProcFallback = if (!currentBelongs && currentThr != 0u64) {
        rawReadU64(currentThr + THR_OFF_PROCESSOR)
    } else {
        0u64
    }
    let exitProc = if (currentProc != 0u64) { currentProc } else { currentProcFallback }
    let retainedCjt = if (currentBelongs) {
        currentCjt
    } else if (currentThr == bootstrapThr && currentThr != 0u64) {
        rawReadU64(currentThr + THR_OFF_CJTHREAD0)
    } else {
        0u64
    }

    // Match the legacy ordering: stop GC before publishing EXITING, otherwise
    // a GC worker can self-terminate while parked scheduler work still owns a
    // runtime lock needed by the finalizer.
    if (schType == SCHD_TYPE_DEFAULT && g_schedMgrPtr != 0u64) {
        let stopGcFn = rawReadU64(g_schedMgrPtr + MGR_OFF_HOOK_BASE + UInt64(SCHD_HOOK_STOP) * 8u64)
        if (stopGcFn != 0u64) {
            let _ = asmCallFn3(stopGcFn, 0u64, 0u64, 0u64)
        }
    }

    if (schType == SCHD_TYPE_DEFAULT) {
        memStU32(unsafe { CPointer<UInt32>(inout g_schedThreadExit) }, 1u32, MEMORY_ORDER_RELEASE)
        let _ = sysFutexWakeAddr(UInt64(unsafe { CPointer<UInt8>(inout g_schedThreadExit).toUIntNative() }), 0x7FFF_FFFFi32)
    }
    closeAdmission(sch)

    if (schType == SCHD_TYPE_DEFAULT) {
        schedLiveNetpollBreak(sch)
        let _ = memAddU32(unsafe { CPointer<UInt32>(inout g_schmonSleepWord) }, 1u32)
        let _ = sysFutexWakeAddr(
            UInt64(unsafe { CPointer<UInt8>(inout g_schmonSleepWord).toUIntNative() }),
            0x7FFF_FFFFi32
        )
        if (g_schmonThreadId != 0u64) {
            let _ = rtHook(SCHED_HOOK_PTHREAD_JOIN, g_schmonThreadId, 0u64, 0u64, 0u64)
            g_schmonThreadId = 0u64
        }
    }

    scheduleWakeThreads(sch, currentThr)
    scheduleProcessorsExitFrom(sch, exitProc)
    if (exitProc != 0u64) {
        memStU32(u64ToU32Ptr(exitProc + PROC_OFF_STATE), PROC_STATE_EXITING, MEMORY_ORDER_RELEASE)
    }
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_EXITED, MEMORY_ORDER_RELEASE)

    // All non-current carrier threads have returned after processor exit. Join
    // them before touching their CJThread0 stacks or scheduler-owned storage.
    scheduleJoinAndFreeThreads(sch, currentThr)

    // No worker can touch netpoll after the processor barrier. Free closing
    // descriptors before closing the epoll instance itself.
    schdpollFreeClosingPds(sch)
    let npfd = rawReadU64(sch + SCH_OFF_NP_FD)
    if (npfd != 0u64) {
        let _ = schedLiveNetpollExit(npfd)
        rawWriteU64(sch + SCH_OFF_NP_FD, 0u64)
    }

    // Drain timer nodes as well as their per-processor heaps. The old helper
    // only released the heap backing store and leaked queued timer objects.
    let pnum = UInt64(rawReadU32(sch + SCH_OFF_PROC_NUM))
    var i: UInt64 = 0u64
    while (i < pnum) {
        releaseSpareSlab(procAt(sch, i))
        scheduleTimerExitProc(procAt(sch, i))
        i = i + 1u64
    }

    // Descriptor disposal belongs exclusively to the inventory walk.
    dlInit(sch + SCH_OFF_GFREE_PREV)
    memStU32(u64ToU32Ptr(sch + SCH_OFF_GFREE_NUM), 0u32, MEMORY_ORDER_RELEASE)
    i = 0u64
    while (i < pnum) {
        let p = procAt(sch, i)
        dlInit(p + PROC_OFF_FHEAD_PREV)
        rawWriteU32(p + PROC_OFF_FNUM, 0u32)
        i++
    }
    scheduleDrainCJThreads(sch, retainedCjt)

    let mgr = g_schedMgrPtr
    if (mgr != 0u64) {
        spinLockAddr(mgr + MGR_OFF_SCH_LOCK)
        dlRemove(sch + SCH_OFF_ALL_PREV)
        spinUnlockAddr(mgr + MGR_OFF_SCH_LOCK)
        if (rawReadU64(mgr + MGR_OFF_DEFAULT_SCH) == sch) {
            rawWriteU64(mgr + MGR_OFF_DEFAULT_SCH, 0u64)
            g_schedManagerAbi.words[0] = 0u64
            g_schedManagerAbi.words[1] = 0u64
        }
    }

    // ScheduleTryExit returns through the current CJThread context after this
    // call, so retaining the current schedule/thread/CJThread is mandatory.
    // External teardown has no current CJThread and can release the complete
    // processor group and bootstrap objects here.
    if (!currentBelongs) {
        let pGroupBase = rawReadU64(sch + SCH_OFF_PROC_GROUP_BASE)
        let pGroup = rawReadU64(sch + SCH_OFF_PROC_GROUP)
        if (pGroupBase != 0u64) { schedFree(pGroupBase) }
        else if (pGroup != 0u64) { schedFree(pGroup) }
        if (currentThr != 0u64 && currentThr == bootstrapThr) {
            let cjt0 = rawReadU64(currentThr + THR_OFF_CJTHREAD0)
            if (cjt0 != 0u64) {
                allCJThreadRemove(cjt0)
                cjthreadMemFree(cjt0)
            }
            schedFree(currentThr)
        }
        if (tlsGetSchedule() == sch) { tlsSetSchedule(0u64) }
        freeScheduleStorage(sch)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveBindOSThread(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64) { return -1i32 }
    let thr = curThread()
    if (thr == 0u64 || rawReadU64(cjt + CJT_OFF_BOUND_THR) != 0u64) { return -1i32 }
    rawWriteU64(cjt + CJT_OFF_BOUND_THR, thr)
    rawWriteU64(thr + THR_OFF_BOUND_CJT, cjt)
    if (g_workerHook != 0u64) {
        let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
        let _ = memSubU32(u64ToU32Ptr(sch + SCH_OFF_UNBOUND_WORKERS), 1u32)
    }
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func unbindWorker(cjt: UInt64): Unit {
    let thr = rawReadU64(cjt + CJT_OFF_BOUND_THR)
    rawWriteU64(cjt + CJT_OFF_BOUND_THR, 0u64)
    rawWriteU64(thr + THR_OFF_BOUND_CJT, 0u64)
    if (g_workerHook != 0u64) {
        let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
        let _ = memAddU32(u64ToU32Ptr(sch + SCH_OFF_UNBOUND_WORKERS), 1u32)
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveUnbindOSThread(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt == 0u64 || rawReadU64(cjt + CJT_OFF_BOUND_THR) == 0u64) { return -1i32 }
    unbindWorker(cjt)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExclusiveCJThreadNew(fnPtr: UInt64, argStart: UInt64, argSize: UInt32, rootColor: UInt64): UInt64 {
    var sch = rtHook(SCHED_HOOK_CREATE_SUB_SCHED, UInt64(SCHD_TYPE_EXCLUSIVE), 0u64, 0u64, 0u64)
    if (sch == 0u64) {
        var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
        let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
        let _ = schedLiveScheduleAttrInitWithParams(attrAddr, 1024u64, 1024u64, 1u32, false, true)
        sch = schedLiveScheduleNew(SCHD_TYPE_EXCLUSIVE, attrAddr)
    }
    if (sch == 0u64) { return 0u64 }
    memStU32(u64ToU32Ptr(sch + SCH_OFF_STATE), SCHD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    return schedLiveCJThreadNewCore(sch, 0u64, fnPtr, argStart, argSize, rootColor, 0u64, 0u64, 0u64, 0u64)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveIsExclusiveCJThread(cjt: UInt64): Bool {
    if (cjt == 0u64) { return false }
    let sch = rawReadU64(cjt + CJT_OFF_SCHEDULE)
    return sch != 0u64 && Int32(rawReadU32(sch + SCH_OFF_TYPE)) == SCHD_TYPE_EXCLUSIVE
}

// Canonical `ExclusiveGetThreadContext(struct Thread* thread) -> &thread->context`
// (`CJThread/src/runtime/schedule/src/cjthread.cpp:1376`, `ExclusiveScope.S:141`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExclusiveGetThreadContext(thread: UInt64): UInt64 {
    if (thread == 0u64) { return 0u64 }
    return thread + THR_OFF_CONTEXT
}

// Canonical `ExclusiveExecutor(struct Thread* thread, struct CJThread* newCJThread)`
// (`CJThread/src/runtime/schedule/src/cjthread.cpp:1347`, `ExclusiveScope.S:163`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExclusiveExecutor(thread: UInt64, newCjt: UInt64): UInt64 {
    if (thread == 0u64 || newCjt == 0u64) { return 0u64 }
    let newSch = rawReadU64(newCjt + CJT_OFF_SCHEDULE)
    let flg = rawReadU32(newCjt + CJT_OFF_FLAGS)
    rawWriteU32(newCjt + CJT_OFF_FLAGS, flg & (!CJT_FLAG_AWAITING_FIRST))
    memStU32(u64ToU32Ptr(newCjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    rawWriteU64(thread + THR_OFF_CJTHREAD, newCjt)
    rawWriteU64(newCjt + CJT_OFF_THREAD, thread)
    if (newSch != 0u64) {
        let newProc = procAt(newSch, 0u64)
        rawWriteU64(thread + THR_OFF_PROCESSOR, newProc)
        if (newProc != 0u64) { memStU64(u64ToU64Ptr(newProc + PROC_OFF_THREAD), thread, MEMORY_ORDER_RELEASE) }
        tlsSetSchedule(newSch)
    }
    tlsSetCJThread(newCjt)
    tlsSetProtectAddr(0u64)
    let tls = schedGetTls()
    if (tls != 0u64) {
        let mutatorPtr = rawReadU64(newCjt + CJT_OFF_MUTATOR)
        if (mutatorPtr != 0u64) {
            let _ = rtHook(SCHED_HOOK_SET_MUTATOR_DISPATCH, tls, mutatorPtr, 0u64, 0u64)
            let _ = rtHook(SCHED_HOOK_PREPARED_TO_RUN, mutatorPtr, tls, 0u64, 0u64)
        }
    }
    let fnPtr = rawReadU64(newCjt + CJT_OFF_FUNC)
    let arg = rawReadU64(newCjt + CJT_OFF_ARG_START)
    let argSz = UInt64(rawReadU32(newCjt + CJT_OFF_ARG_SIZE))
    if (fnPtr != 0u64) {
        let _ = asmCallFn3(fnPtr, arg, argSz, 0u64)
    }
    return 0u64
}

// Canonical `ExclusiveRestore(oldCJThread, thread, newCJThread, oldProcessor)`
// (`CJThread/src/runtime/schedule/src/cjthread.cpp:1394`, `ExclusiveScope.S:187`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveExclusiveRestore(
    oldCjt: UInt64,
    thread: UInt64,
    newCjt: UInt64,
    oldProc: UInt64
): UInt64 {
    if (oldCjt == 0u64 || thread == 0u64 || newCjt == 0u64 || oldProc == 0u64) { return 0u64 }
    let oldSch = rawReadU64(oldCjt + CJT_OFF_SCHEDULE)
    let newSch = rawReadU64(newCjt + CJT_OFF_SCHEDULE)
    if (oldSch == 0u64 || newSch == 0u64) { return 0u64 }
    rawWriteU64(thread + THR_OFF_PROCESSOR, oldProc)
    memStU64(u64ToU64Ptr(oldProc + PROC_OFF_THREAD), thread, MEMORY_ORDER_RELEASE)
    tlsSetSchedule(oldSch)
    tlsSetCJThread(oldCjt)
    rawWriteU64(thread + THR_OFF_CJTHREAD, oldCjt)
    let tls = schedGetTls()
    if (tls != 0u64) {
        let _ = rtHook(SCHED_HOOK_SET_MUTATOR, tls, rawReadU64(oldCjt + CJT_OFF_MUTATOR), 0u64, 0u64)
    }
    tlsSetProtectAddr(rawReadU64(oldCjt + CJT_OFF_STK_GUARD))
    allCJThreadRemove(newCjt)
    schedFree(newCjt)
    let _ = schedLiveScheduleNonDefaultFree(newSch)
    return 0u64
}

// =============================================================================
// 21. Lua/External Coroutine APIs (`CreateCJThread` / `Suspend` / `Resume` / `Destroy`)
// =============================================================================

// LuaCJThread layout (160B): cjt@0, func@8, arg@16, result@24, sem@32 (u32), state@36 (i32)
const LUA_OFF_CJT: UInt64 = 0u64
const LUA_OFF_FUNC: UInt64 = 8u64
const LUA_OFF_ARG: UInt64 = 16u64
const LUA_OFF_RES: UInt64 = 24u64
const LUA_OFF_SEM: UInt64 = 32u64
const LUA_OFF_STATE: UInt64 = 36u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
@C
func schedTrampLuaWrap(argPtr: UInt64, argSz: UInt64): UInt64 {
    let _ = argSz
    let lua = rawReadU64(argPtr)
    let fnPtr = rawReadU64(lua + LUA_OFF_FUNC)
    let uarg = rawReadU64(lua + LUA_OFF_ARG)
    let res = asmCallFn3(fnPtr, uarg, 0u64, 0u64)
    rawWriteU64(lua + LUA_OFF_RES, res)
    memStU32(u64ToU32Ptr(lua + LUA_OFF_STATE), 2u32, MEMORY_ORDER_RELEASE) // finished
    futexSemPost(lua + LUA_OFF_SEM)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaCreate(fnPtr: UInt64, arg: UInt64, stackSize: UInt64): UInt64 {
    if (fnPtr == 0u64) { return 0u64 }
    let lua = schedCalloc(64u64)
    if (lua == 0u64) { return 0u64 }
    rawWriteU64(lua + LUA_OFF_FUNC, fnPtr)
    rawWriteU64(lua + LUA_OFF_ARG, arg)
    rawWriteU32(lua + LUA_OFF_SEM, 0u32)
    rawWriteU32(lua + LUA_OFF_STATE, 0u32) // suspended/created
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveCJThreadAttrInit(attrAddr)
    if (stackSize > 0u64) {
        let _ = schedLiveCJThreadAttrStackSizeSet(attrAddr, UInt32(stackSize))
    }
    let _ = schedLiveCJThreadAttrCjFromCSet(attrAddr, true)
    var luaPtr: UInt64 = lua
    let wrapFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampLuaWrap
    let defSch = g_schedManagerAbi.words[1]
    let cjt = schedLiveCJThreadNewCore(
        defSch, attrAddr,
        UInt64(CPointer<Unit>(wrapFn).toUIntNative()),
        UInt64(unsafe { CPointer<UInt8>(inout luaPtr).toUIntNative() }),
        8u32, 0u64, 0u64, 0u64, 0u64, 0u64
    )
    if (cjt == 0u64) {
        schedFree(lua)
        return 0u64
    }
    rawWriteU64(lua + LUA_OFF_CJT, cjt)
    return lua
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaResume(lua: UInt64): Int32 {
    if (lua == 0u64) { return -1i32 }
    futexSemWait(lua + LUA_OFF_SEM)
    return 0i32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaYield(): Int32 {
    return schedLiveResched()
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaStateGet(lua: UInt64): Int32 {
    if (lua == 0u64) { return -1i32 }
    return Int32(memLdU32(u64ToU32Ptr(lua + LUA_OFF_STATE), MEMORY_ORDER_ACQUIRE))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaResultGet(lua: UInt64): UInt64 {
    if (lua == 0u64) { return 0u64 }
    return rawReadU64(lua + LUA_OFF_RES)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLuaDestroy(lua: UInt64): Int32 {
    if (lua == 0u64) { return -1i32 }
    schedFree(lua)
    return 0i32
}

// =============================================================================
// 22. Logging & Trace Stubs + EventHandler Registration
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLogRegister(logFn: UInt64, enable: Bool, level: Int32): UInt64 {
    g_logFunc = logFn
    g_logEnable = if (enable) { 1u64 } else { 0u64 }
    g_logLevel = UInt64(level)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLogInfoWritable(): Bool {
    return g_logLevel >= 1u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveLogWrite(level: Int32, errCode: UInt32, fileName: UInt64, line: UInt16, fmt: UInt64): UInt64 {
    let _ = errCode; let _ = fileName; let _ = line; let _ = fmt
    if (level == 4i32) {
        let _ = rtHook(SCHED_HOOK_ABORT, 0u64, 0u64, 0u64, 0u64)
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRegisterEventHandler(postTask: UInt64, higherPrio: UInt64): UInt64 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_POST_TASK_FN, postTask)
    rawWriteU64(mgr + MGR_OFF_HIGHER_PRIO_FN, higherPrio)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRegisterStackInfo(updateFn: UInt64): UInt64 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_UPDATE_STK_FN, updateFn)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRegisterArkVM(vm: UInt64): UInt64 {
    let mgr = ensureMgr()
    rawWriteU64(mgr + MGR_OFF_ARK_VM, vm)
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStartTrace(traceType: UInt16): Bool {
    let _ = traceType
    return false
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStopTrace(): Bool { return false }

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveDumpTrace(lenOut: UInt64): UInt64 {
    if (lenOut != 0u64) { rawWriteU32(lenOut, 0u32) }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleTraceEvent(ev: UInt32, skip: Int32, cjt: UInt64, argNum: Int32): UInt64 {
    let _ = ev
    let _ = skip
    let _ = cjt
    let _ = argNum
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveScheduleRecursiveLockCreate(mutexPtr: UInt64): Int32 {
    if (mutexPtr == 0u64) { return -1i32 }
    return Int32(rtHook(SCHED_HOOK_PTHREAD_MUTEX_INIT, mutexPtr, 1u64, 0u64, 0u64))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCurrentNanotimeGet(): UInt64 {
    return UInt64(schedMonotonicNanos())
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCurrentCPUTicks(): UInt64 {
    return asmCpuTicks()
}


// =============================================================================
// 19. Pure-Cangjie Runtime Lifecycle, CLI Args, ThreadLocalData ABI Check,
//     CJThread Spawn/Object/Stats/Snapshot, coErrno & ReferenceNanoTime
// =============================================================================
// 1. Constants & ABI Layouts
// =============================================================================

public const SCHED_RT_E_OK: Int32 = 0i32
public const SCHED_RT_E_ARGS: Int32 = -1i32
public const SCHED_RT_E_TIMEOUT: Int32 = -2i32
public const SCHED_RT_E_STATE: Int32 = -3i32
public const SCHED_RT_E_FAILED: Int32 = -4i32

// `struct RuntimeConfigEntryV1` (16 bytes: key @ +0, value @ +8)
public const RT_CFG_V1_ENTRY_BYTES: UInt64 = 16u64
public const RT_CFG_V1_OFF_KEY: UInt64 = 0u64
public const RT_CFG_V1_OFF_VALUE: UInt64 = 8u64

// `struct RuntimeParam` (168 bytes on LP64, `Cangjie.h`)
const SCHED_RP_OFF_REGION_SIZE: UInt64 = 0u64
const SCHED_RP_OFF_HEAP_SIZE: UInt64 = 8u64
const SCHED_RP_OFF_TH_STACK_KB: UInt64 = 144u64
const SCHED_RP_OFF_CO_STACK_KB: UInt64 = 152u64
const SCHED_RP_OFF_PROC_NUM: UInt64 = 160u64

// `struct LWTData` (40 bytes == COARGS_SIZE_MAX, `CjScheduler.cpp`)
public const LWT_DATA_OFF_EXECUTE: UInt64 = 0u64
public const LWT_DATA_OFF_FN: UInt64 = 8u64
public const LWT_DATA_OFF_OBJ: UInt64 = 16u64
public const LWT_DATA_OFF_THREAD_OBJ: UInt64 = 24u64
public const LWT_DATA_OFF_FUTURE_TI: UInt64 = 32u64
public const LWT_DATA_BYTES: UInt64 = 40u64

// Bounded CLI argv copy limits
const SCHED_CMD_ARGS_MAX: UInt64 = 65536u64
const SCHED_CMD_ARG_MAX_BYTES: UInt64 = 1024u64 * 1024u64
const SCHED_CMD_TOTAL_MAX_BYTES: UInt64 = 16u64 * 1024u64 * 1024u64
const SCHED_U64_MAX: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

// Exact 14-word (112-byte) LP64 `ThreadLocalData` layout (`Mutator/ThreadLocal.cpp:320-369`).
@C
public struct ThreadLocalDataAbi {
    public var buffer: UInt64 = 0u64                 // +0  (0 * 8)
    public var mutator: UInt64 = 0u64                // +8  (1 * 8)
    public var cjthread: UInt64 = 0u64               // +16 (2 * 8)
    public var schedule: UInt64 = 0u64               // +24 (3 * 8)
    public var preemptFlag: UInt64 = 0u64            // +32 (4 * 8)
    public var protectAddr: UInt64 = 0u64            // +40 (5 * 8)
    public var pollingWord: UInt64 = 0u64            // +48 (6 * 8)
    public var tid: UInt64 = 0u64                    // +56 (7 * 8)
    public var foreignCJThread: UInt64 = 0u64        // +64 (8 * 8)
    public var interpreterCJThreadData: UInt64 = 0u64 // +72 (9 * 8)
    public var reserved0: UInt64 = 0u64              // +80 (10 * 8)
    public var reserved1: UInt64 = 0u64              // +88 (11 * 8)
    public var gcData: UInt64 = 0u64                 // +96 (12 * 8)
    public var reserved2: UInt64 = 0u64              // +104 (13 * 8) -> total 112 bytes
}

public const TLD_OFF_BUFFER: UInt64 = 0u64
public const TLD_OFF_MUTATOR: UInt64 = 8u64
public const TLD_OFF_CJTHREAD: UInt64 = 16u64
public const TLD_OFF_SCHEDULE: UInt64 = 24u64
public const TLD_OFF_PREEMPT_FLAG: UInt64 = 32u64
public const TLD_OFF_PROTECT_ADDR: UInt64 = 40u64
public const TLD_OFF_POLLING_WORD: UInt64 = 48u64
public const TLD_OFF_TID: UInt64 = 56u64
public const TLD_OFF_FOREIGN_CJT: UInt64 = 64u64
public const TLD_OFF_INTERP_DATA: UInt64 = 72u64
public const TLD_OFF_GC_DATA: UInt64 = 96u64
public const TLD_TOTAL_BYTES: UInt64 = 112u64

// Off-heap `ThreadSnapshotRecord` layout (48 bytes):
//   namePtr@0, id@8, state@16, frameCount@24, pcsAddr@32, cjtHandle@40
public const TSNAP_OFF_NAME_PTR: UInt64 = 0u64
public const TSNAP_OFF_ID: UInt64 = 8u64
public const TSNAP_OFF_STATE: UInt64 = 16u64
public const TSNAP_OFF_FRAME_COUNT: UInt64 = 24u64
public const TSNAP_OFF_PCS_ADDR: UInt64 = 32u64
public const TSNAP_OFF_CJT_HANDLE: UInt64 = 40u64
public const TSNAP_BYTES: UInt64 = 48u64

// =============================================================================
// 2. Global Zero-Initialized Lifecycle, Config, CLI Args & Fallback Thread State
// =============================================================================

// Lifecycle state: 0 = uninitialized, 1 = initialized, 2 = finished
public var g_rtLifecycleState: UInt32 = 0u32
public var g_rtLifecycleLock: UInt32 = 0u32
public var g_rtMainThreadHandle: UInt64 = 0u64
public var g_rtConfigEntries: UInt64 = 0u64
public var g_rtConfigCount: UInt64 = 0u64
public var g_rtCoStackKB: UInt64 = 1024u64
public var g_rtThStackKB: UInt64 = 1024u64
public var g_rtProcNum: UInt32 = 1u32
public var g_rtStartExecCount: UInt64 = 0u64

// CLI args deep-copy storage
// Each command-line slab begins with a 16-byte header (`nextRetired@0`, `allocBytes@8`)
// followed by the `argv` pointer table returned to lock-free readers. Retired slabs remain
// mapped on `g_rtCmdRetiredHead` until runtime teardown (`schedLiveFreeCommandLineArgs`) so
// concurrent `schedLiveGetCommandLineArgs` readers never dereference an unmapped region.
const SCHED_CMD_SLAB_HDR_BYTES: UInt64 = 16u64
public var g_rtCmdLock: UInt32 = 0u32
public var g_rtCmdArgc: UInt32 = 0u32
public var g_rtCmdArgvPtr: UInt64 = 0u64
public var g_rtCmdSlabAddr: UInt64 = 0u64
public var g_rtCmdSlabBytes: UInt64 = 0u64
public var g_rtCmdRetiredHead: UInt64 = 0u64

// Per-OS-thread fallback table for `threadObject` & `coErrno` when running outside a CJThread
// (2048 slots * 24 bytes = 49152 bytes anon slab: tid@0, threadObj@8, coErrno@16)
public const FALLBACK_TLS_MAX: UInt64 = 2048u64
public const FALLBACK_TLS_SLOT_BYTES: UInt64 = 24u64
const FALLBACK_TLS_SLAB_BYTES: UInt64 = (FALLBACK_TLS_MAX * FALLBACK_TLS_SLOT_BYTES + 4095u64) & (!4095u64)
public const FALLBACK_TLS_OFF_TID: UInt64 = 0u64
public const FALLBACK_TLS_OFF_OBJ: UInt64 = 8u64
public const FALLBACK_TLS_OFF_ERRNO: UInt64 = 16u64

public var g_fallbackTlsSlab: UInt64 = 0u64
public var g_fallbackTlsLock: UInt32 = 0u32

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func ensureFallbackTlsSlot(): UInt64 {
    var slab = memLdU64(unsafe { CPointer<UInt64>(inout g_fallbackTlsSlab) }, MEMORY_ORDER_ACQUIRE)
    if (slab == 0u64) {
        let candidate = vmemCommitAnon(FALLBACK_TLS_SLAB_BYTES)
        if (candidate == 0u64) { return 0u64 }
        rawMemZero(candidate, FALLBACK_TLS_SLAB_BYTES)
        let prev = memCasU64(unsafe { CPointer<UInt64>(inout g_fallbackTlsSlab) }, 0u64, candidate)
        if (prev == 0u64) {
            slab = candidate
        } else {
            let _ = vmemRelease(candidate, FALLBACK_TLS_SLAB_BYTES)
            slab = prev
        }
    }
    let tid = UInt64(Int64(sysGetTid()))
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_fallbackTlsLock).toUIntNative() })
    spinLockAddr(lockAddr)
    var freeSlot: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (i < FALLBACK_TLS_MAX) {
        let slot = slab + i * FALLBACK_TLS_SLOT_BYTES
        let slotTid = rawReadU64(slot + FALLBACK_TLS_OFF_TID)
        if (slotTid == tid) {
            spinUnlockAddr(lockAddr)
            return slot
        }
        if (slotTid == 0u64 && freeSlot == 0u64) {
            freeSlot = slot
        }
        i = i + 1u64
    }
    if (freeSlot != 0u64) {
        memStU64(u64ToU64Ptr(freeSlot + FALLBACK_TLS_OFF_OBJ), 0u64, MEMORY_ORDER_RELEASE)
        rawWriteU64(freeSlot + FALLBACK_TLS_OFF_ERRNO, 0u64)
        memStU64(u64ToU64Ptr(freeSlot + FALLBACK_TLS_OFF_TID), tid, MEMORY_ORDER_RELEASE)
    }
    spinUnlockAddr(lockAddr)
    return freeSlot
}

// Reclaims the calling OS thread's fallback TLS slot on thread detach/exit.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveReleaseFallbackTlsSlot(): Unit {
    let slab = memLdU64(unsafe { CPointer<UInt64>(inout g_fallbackTlsSlab) }, MEMORY_ORDER_ACQUIRE)
    if (slab == 0u64) { return }
    let tid = UInt64(Int64(sysGetTid()))
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_fallbackTlsLock).toUIntNative() })
    spinLockAddr(lockAddr)
    var i: UInt64 = 0u64
    while (i < FALLBACK_TLS_MAX) {
        let slot = slab + i * FALLBACK_TLS_SLOT_BYTES
        if (rawReadU64(slot + FALLBACK_TLS_OFF_TID) == tid) {
            memStU64(u64ToU64Ptr(slot + FALLBACK_TLS_OFF_OBJ), 0u64, MEMORY_ORDER_RELEASE)
            rawWriteU64(slot + FALLBACK_TLS_OFF_ERRNO, 0u64)
            memStU64(u64ToU64Ptr(slot + FALLBACK_TLS_OFF_TID), 0u64, MEMORY_ORDER_RELEASE)
            break
        }
        i = i + 1u64
    }
    spinUnlockAddr(lockAddr)
}

// =============================================================================
// 3. Per-CJThread `coErrno` Accessors (for `rt_net` / `CJ_SockErrnoGet`/`Set`)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadErrnoSet(err: Int32): UInt64 {
    let cjt = tlsGetCJThread()
    if (cjt != 0u64) {
        rawWriteU32(cjt + CJT_OFF_CO_ERRNO, UInt32(err))
        return 0u64
    }
    let slot = ensureFallbackTlsSlot()
    if (slot != 0u64) {
        rawWriteU32(slot + FALLBACK_TLS_OFF_ERRNO, UInt32(err))
    }
    return 0u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCJThreadErrnoGet(): Int32 {
    let cjt = tlsGetCJThread()
    if (cjt != 0u64) {
        return Int32(rawReadU32(cjt + CJT_OFF_CO_ERRNO))
    }
    let slot = ensureFallbackTlsSlot()
    if (slot != 0u64) {
        return Int32(rawReadU32(slot + FALLBACK_TLS_OFF_ERRNO))
    }
    return 0i32
}

// =============================================================================
// 4. `ThreadLocalData` ABI Offset Check (`CJ_MCC_CheckThreadLocalDataOffset`)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveVerifyThreadLocalDataLayout(): Bool {
    var probe = ThreadLocalDataAbi()
    let base = UInt64(unsafe { CPointer<UInt8>(inout probe).toUIntNative() })
    let offBuf = UInt64(unsafe { CPointer<UInt8>(inout probe.buffer).toUIntNative() }) - base
    let offMut = UInt64(unsafe { CPointer<UInt8>(inout probe.mutator).toUIntNative() }) - base
    let offCjt = UInt64(unsafe { CPointer<UInt8>(inout probe.cjthread).toUIntNative() }) - base
    let offSch = UInt64(unsafe { CPointer<UInt8>(inout probe.schedule).toUIntNative() }) - base
    let offPre = UInt64(unsafe { CPointer<UInt8>(inout probe.preemptFlag).toUIntNative() }) - base
    let offPro = UInt64(unsafe { CPointer<UInt8>(inout probe.protectAddr).toUIntNative() }) - base
    let offPol = UInt64(unsafe { CPointer<UInt8>(inout probe.pollingWord).toUIntNative() }) - base
    let offTid = UInt64(unsafe { CPointer<UInt8>(inout probe.tid).toUIntNative() }) - base
    let offFor = UInt64(unsafe { CPointer<UInt8>(inout probe.foreignCJThread).toUIntNative() }) - base
    let offInt = UInt64(unsafe { CPointer<UInt8>(inout probe.interpreterCJThreadData).toUIntNative() }) - base
    let offGc = UInt64(unsafe { CPointer<UInt8>(inout probe.gcData).toUIntNative() }) - base
    return offBuf == TLD_OFF_BUFFER &&
        offMut == TLD_OFF_MUTATOR &&
        offCjt == TLD_OFF_CJTHREAD &&
        offSch == TLD_OFF_SCHEDULE &&
        offPre == TLD_OFF_PREEMPT_FLAG &&
        offPro == TLD_OFF_PROTECT_ADDR &&
        offPol == TLD_OFF_POLLING_WORD &&
        offTid == TLD_OFF_TID &&
        offFor == TLD_OFF_FOREIGN_CJT &&
        offInt == TLD_OFF_INTERP_DATA &&
        offGc == TLD_OFF_GC_DATA
}

// `CJ_MCC_CheckThreadLocalDataOffset` / `MRT_CheckThreadLocalDataOffset` (`ThreadLocal.cpp:320-379`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCheckThreadLocalDataOffset(): UInt64 {
    if (!schedLiveVerifyThreadLocalDataLayout()) {
        return 1u64
    }
    return 0u64
}

// =============================================================================
// 5. Standalone Pure-Cangjie Command-Line Args Storage
//    (`CJ_MRT_SetCommandLineArgs`, `CJ_MRT_GetCommandLineArgs`, `SetCJCommandLineArgs`)
// =============================================================================

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCStrLenBounded(cstr: UInt64, maxLen: UInt64): UInt64 {
    if (cstr == 0u64) { return 0u64 }
    if (maxLen >= SCHED_U64_MAX || cstr > SCHED_U64_MAX - maxLen) {
        return SCHED_U64_MAX
    }
    var n: UInt64 = 0u64
    while (n < maxLen) {
        if (rawReadU8(cstr + n) == 0u8) { return n }
        n = n + 1u64
    }
    if (rawReadU8(cstr + n) == 0u8) { return n }
    return maxLen + 1u64
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetCJCommandLineArgs(argc: Int32, argv: UInt64): Int32 {
    if (argc <= 0i32 || argv == 0u64) {
        let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtCmdLock).toUIntNative() })
        spinLockAddr(lockAddr)
        let oldAddr = g_rtCmdSlabAddr
        g_rtCmdArgc = 0u32
        g_rtCmdSlabAddr = 0u64
        g_rtCmdSlabBytes = 0u64
        memStU64(unsafe { CPointer<UInt64>(inout g_rtCmdArgvPtr) }, 0u64, MEMORY_ORDER_RELEASE)
        if (oldAddr != 0u64) {
            rawWriteU64(oldAddr, g_rtCmdRetiredHead)
            g_rtCmdRetiredHead = oldAddr
        }
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_OK
    }
    let n = UInt64(argc)
    if (n > SCHED_CMD_ARGS_MAX) { return SCHED_RT_E_ARGS }
    let ptrTableBytes = (n + 1u64) * 8u64
    var strTotal: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (i < n) {
        let sPtr = rawReadU64(argv + i * 8u64)
        let sLen = schedCStrLenBounded(sPtr, SCHED_CMD_ARG_MAX_BYTES)
        if (sLen > SCHED_CMD_ARG_MAX_BYTES || sLen >= SCHED_U64_MAX) {
            return SCHED_RT_E_ARGS
        }
        let sBytes = sLen + 1u64
        if (strTotal > SCHED_CMD_TOTAL_MAX_BYTES - sBytes) { return SCHED_RT_E_ARGS }
        strTotal = strTotal + sBytes
        i = i + 1u64
    }
    if (SCHED_CMD_SLAB_HDR_BYTES > SCHED_CMD_TOTAL_MAX_BYTES - strTotal) { return SCHED_RT_E_ARGS }
    if (ptrTableBytes > SCHED_CMD_TOTAL_MAX_BYTES - SCHED_CMD_SLAB_HDR_BYTES - strTotal) { return SCHED_RT_E_ARGS }
    let rawTotal = SCHED_CMD_SLAB_HDR_BYTES + ptrTableBytes + strTotal
    let allocBytes = (rawTotal + 4095u64) & (!4095u64)
    if (allocBytes == 0u64 || allocBytes > SCHED_CMD_TOTAL_MAX_BYTES) { return SCHED_RT_E_ARGS }
    let slab = vmemCommitAnon(allocBytes)
    if (slab == 0u64) { return SCHED_RT_E_FAILED }
    rawWriteU64(slab, 0u64)
    rawWriteU64(slab + 8u64, allocBytes)
    let buf = slab + SCHED_CMD_SLAB_HDR_BYTES
    rawMemZero(buf, ptrTableBytes)
    var cursor = buf + ptrTableBytes
    let slabEnd = slab + allocBytes
    i = 0u64
    while (i < n) {
        let sPtr = rawReadU64(argv + i * 8u64)
        let sLen = schedCStrLenBounded(sPtr, SCHED_CMD_ARG_MAX_BYTES)
        if (sLen > SCHED_CMD_ARG_MAX_BYTES || sLen >= SCHED_U64_MAX || sLen + 1u64 > slabEnd - cursor) {
            let _ = vmemRelease(slab, allocBytes)
            return SCHED_RT_E_ARGS
        }
        rawWriteU64(buf + i * 8u64, cursor)
        if (sLen > 0u64) {
            rawMemCopy(cursor, sPtr, sLen)
        }
        rawWriteU8(cursor + sLen, 0u8)
        cursor = cursor + sLen + 1u64
        i = i + 1u64
    }
    rawWriteU64(buf + n * 8u64, 0u64)

    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtCmdLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let oldAddr = g_rtCmdSlabAddr
    g_rtCmdArgc = UInt32(argc)
    g_rtCmdSlabAddr = slab
    g_rtCmdSlabBytes = allocBytes
    memStU64(unsafe { CPointer<UInt64>(inout g_rtCmdArgvPtr) }, buf, MEMORY_ORDER_RELEASE)
    if (oldAddr != 0u64) {
        rawWriteU64(oldAddr, g_rtCmdRetiredHead)
        g_rtCmdRetiredHead = oldAddr
    }
    spinUnlockAddr(lockAddr)
    return SCHED_RT_E_OK
}

// `CJ_MRT_SetCommandLineArgs` (`CjScheduler.cpp:747-751`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveSetCommandLineArgs(argc: Int32, argv: UInt64): UInt64 {
    let _ = schedLiveSetCJCommandLineArgs(argc, argv)
    return 0u64
}

// `CJ_MRT_GetCommandLineArgs` (`CjScheduler.cpp:753-756`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetCommandLineArgs(): UInt64 {
    return memLdU64(unsafe { CPointer<UInt64>(inout g_rtCmdArgvPtr) }, MEMORY_ORDER_ACQUIRE)
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveGetCommandLineArgCount(): Int32 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtCmdLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let cnt = Int32(g_rtCmdArgc)
    spinUnlockAddr(lockAddr)
    return cnt
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveFreeCommandLineArgs(): UInt64 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtCmdLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let activeAddr = g_rtCmdSlabAddr
    var retired = g_rtCmdRetiredHead
    g_rtCmdArgc = 0u32
    g_rtCmdSlabAddr = 0u64
    g_rtCmdSlabBytes = 0u64
    g_rtCmdRetiredHead = 0u64
    memStU64(unsafe { CPointer<UInt64>(inout g_rtCmdArgvPtr) }, 0u64, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    if (activeAddr != 0u64) {
        let activeBytes = rawReadU64(activeAddr + 8u64)
        if (activeBytes != 0u64) {
            let _ = vmemRelease(activeAddr, activeBytes)
        }
    }
    while (retired != 0u64) {
        let next = rawReadU64(retired)
        let bytes = rawReadU64(retired + 8u64)
        if (bytes != 0u64) {
            let _ = vmemRelease(retired, bytes)
        }
        retired = next
    }
    return 0u64
}

// =============================================================================
// 6. Runtime Lifecycle (`CJ_MRT_CjRuntimeInit`, `CJ_MRT_CjRuntimeInitWithConfigV1`,
//    `CJ_MRT_CjRuntimeStart`, `InitCJRuntime`, `FiniCJRuntime`, `RunCJTask*`)
// =============================================================================

// `size` counts the terminating NUL of `lit`. Stops at the first mismatch, so a shorter
// `cstr` is never read past its own NUL.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCStrEqLit(cstr: UInt64, lit: UInt64, size: UInt64): Bool {
    if (cstr == 0u64) { return false }
    var i: UInt64 = 0u64
    while (i < size) {
        if (rawReadU8(cstr + i) != rawReadU8(lit + i)) { return false }
        i = i + 1u64
    }
    return true
}

// Returns 0, which every caller rejects, when the value does not fit in 64 bits.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedParseDecimalU64(cstr: UInt64): UInt64 {
    if (cstr == 0u64) { return 0u64 }
    var v: UInt64 = 0u64
    var i: UInt64 = 0u64
    while (true) {
        let ch = rawReadU8(cstr + i)
        if (ch < 48u8 || ch > 57u8) { break }
        let d = UInt64(ch - 48u8)
        if (v > (!0u64 - d) / 10u64) { return 0u64 }
        v = v * 10u64 + d
        i = i + 1u64
    }
    return v
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedApplyConfigV1(entries: UInt64, count: UInt64): Unit {
    g_rtConfigEntries = entries
    g_rtConfigCount = count
    if (entries == 0u64 || count == 0u64) { return }
    var i: UInt64 = 0u64
    let limit = if (count > 256u64) { 256u64 } else { count }
    var procNumKey: VArray<UInt8, $15> = [99u8, 106u8, 80u8, 114u8, 111u8, 99u8, 101u8, 115u8, 115u8, 111u8, 114u8, 78u8, 117u8, 109u8, 0u8] // "cjProcessorNum\0"
    var stackSizeKey: VArray<UInt8, $12> = [99u8, 106u8, 83u8, 116u8, 97u8, 99u8, 107u8, 83u8, 105u8, 122u8, 101u8, 0u8] // "cjStackSize\0"
    let procNumPtr = UInt64(unsafe { CPointer<UInt8>(inout procNumKey).toUIntNative() })
    let stackSizePtr = UInt64(unsafe { CPointer<UInt8>(inout stackSizeKey).toUIntNative() })
    while (i < limit) {
        let entry = entries + i * RT_CFG_V1_ENTRY_BYTES
        let key = rawReadU64(entry + RT_CFG_V1_OFF_KEY)
        let val = rawReadU64(entry + RT_CFG_V1_OFF_VALUE)
        if (key != 0u64 && val != 0u64) {
            if (schedCStrEqLit(key, procNumPtr, 15u64)) {
                let n = schedParseDecimalU64(val)
                if (n > 0u64 && n <= 1024u64) { g_rtProcNum = UInt32(n) }
            }
            // Value is in KB.
            if (schedCStrEqLit(key, stackSizePtr, 12u64)) {
                let kb = schedParseDecimalU64(val)
                if (kb >= 64u64 && kb <= 1048576u64) { g_rtCoStackKB = kb }
            }
        }
        i = i + 1u64
    }
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveIsRuntimeInited(): Bool {
    return memLdU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, MEMORY_ORDER_ACQUIRE) == 1u32
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveIsRuntimeFinished(): Bool {
    return memLdU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, MEMORY_ORDER_ACQUIRE) == 2u32
}

// Pure-Cangjie `InitCJRuntime` (`CangjieRuntimeApi.cpp:167-310`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveInitCJRuntime(paramPtr: UInt64): Int32 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtLifecycleLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let st = memLdU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, MEMORY_ORDER_ACQUIRE)
    if (st == 1u32) {
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_OK
    }
    if (st == 2u32) {
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_STATE
    }
    var thStackKB = g_rtThStackKB
    var coStackKB = g_rtCoStackKB
    var procNum = g_rtProcNum
    if (paramPtr != 0u64) {
        let regKB = rawReadU64(paramPtr + SCHED_RP_OFF_REGION_SIZE)
        if (regKB != 0u64 && (regKB < 4u64 || regKB > 2048u64)) {
            spinUnlockAddr(lockAddr)
            return SCHED_RT_E_ARGS
        }
        let co = rawReadU64(paramPtr + SCHED_RP_OFF_CO_STACK_KB)
        if (co != 0u64) {
            if (co < 64u64 || co > 1048576u64) {
                spinUnlockAddr(lockAddr)
                return SCHED_RT_E_ARGS
            }
            coStackKB = co
        }
        let th = rawReadU64(paramPtr + SCHED_RP_OFF_TH_STACK_KB)
        if (th != 0u64) { thStackKB = th }
        let pn = rawReadU32(paramPtr + SCHED_RP_OFF_PROC_NUM)
        if (pn != 0u32) { procNum = pn }
    }
    if (procNum == 0u32) { procNum = 1u32 }
    g_rtThStackKB = thStackKB
    g_rtCoStackKB = coStackKB
    g_rtProcNum = procNum
    let _ = schedLiveSetActive(1u64)
    memStU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, 1u32, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    return SCHED_RT_E_OK
}

// Pure-Cangjie `FiniCJRuntime` (`CangjieRuntimeApi.cpp:371-415`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveFiniCJRuntime(): Int32 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtLifecycleLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let st = memLdU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, MEMORY_ORDER_ACQUIRE)
    if (st == 0u32) {
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_STATE
    }
    if (st == 2u32) {
        spinUnlockAddr(lockAddr)
        return SCHED_RT_E_OK
    }
    let defSch = g_schedManagerAbi.words[1]
    if (defSch != 0u64) {
        let _ = schedLiveScheduleStopOutside(defSch)
    }
    let _ = schedLiveFreeCommandLineArgs()
    g_rtMainThreadHandle = 0u64
    memStU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, 2u32, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    return SCHED_RT_E_OK
}

// Reset helper for unit tests only (allows repeated init/fini cycles in one process).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveResetRuntimeStateForTest(): UInt64 {
    let lockAddr = UInt64(unsafe { CPointer<UInt8>(inout g_rtLifecycleLock).toUIntNative() })
    spinLockAddr(lockAddr)
    let _ = schedLiveFreeCommandLineArgs()
    g_rtMainThreadHandle = 0u64
    g_rtConfigEntries = 0u64
    g_rtConfigCount = 0u64
    g_rtCoStackKB = 1024u64
    g_rtThStackKB = 1024u64
    g_rtProcNum = 1u32
    g_rtStartExecCount = 0u64
    memStU32(unsafe { CPointer<UInt32>(inout g_rtLifecycleState) }, 0u32, MEMORY_ORDER_RELEASE)
    spinUnlockAddr(lockAddr)
    return 0u64
}

// `CJ_MRT_CjRuntimeInit` (`CjScheduler.cpp:725-734`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRuntimeInit(): UInt64 {
    g_rtConfigEntries = 0u64
    g_rtConfigCount = 0u64
    let _ = schedLiveInitCJRuntime(0u64)
    return 0u64
}

// `CJ_MRT_CjRuntimeInitWithConfigV1` (`CjScheduler.cpp:736-745`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRuntimeInitWithConfigV1(entries: UInt64, count: UInt64): UInt64 {
    schedApplyConfigV1(entries, count)
    let _ = schedLiveInitCJRuntime(0u64)
    return 0u64
}

// `CJ_MRT_CjRuntimeStart` (`CjScheduler.cpp:758-784`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRuntimeStart(execute: UInt64): UInt64 {
    if (!schedLiveIsRuntimeInited()) {
        let _ = schedLiveRuntimeInit()
    }
    let defSch = g_schedManagerAbi.words[1]
    if (defSch != 0u64 && execute != 0u64) {
        var lwt: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
        let lwtAddr = UInt64(unsafe { CPointer<UInt8>(inout lwt).toUIntNative() })
        rawWriteU64(lwtAddr + LWT_DATA_OFF_FN, execute)
        var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
        let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
        let _ = schedLiveCJThreadAttrInit(attrAddr)
        let _ = schedLiveCJThreadAttrStackSizeSet(attrAddr, UInt32(g_rtCoStackKB * 1024u64))
        let h = schedLiveCJThreadNew(defSch, attrAddr, execute, lwtAddr, UInt32(LWT_DATA_BYTES), 0u32, 0u64)
        g_rtMainThreadHandle = h
        let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_rtStartExecCount) }, 1u64)
        let _ = schedLiveScheduleStart()
        return h
    }
    // Standalone direct-invocation path (when no multi-carrier scheduler was constructed):
    // invokes the entry function cleanly and records execution.
    if (execute != 0u64) {
        let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_rtStartExecCount) }, 1u64)
        return asmCallFn3(execute, 0u64, 0u64, 0u64)
    }
    return 0u64
}

// `RunCJTaskToSchedule` (`CangjieRuntimeApi.cpp:560`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRunCJTaskToSchedule(fnPtr: UInt64, argPtr: UInt64, sch: UInt64): UInt64 {
    if (fnPtr == 0u64 || !schedLiveIsRuntimeInited()) { return 0u64 }
    let targetSch = if (sch != 0u64) { sch } else { g_schedManagerAbi.words[1] }
    if (targetSch == 0u64) { return 0u64 }
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveCJThreadAttrInit(attrAddr)
    let _ = schedLiveCJThreadAttrCjFromCSet(attrAddr, true)
    return schedLiveCJThreadNew(targetSch, attrAddr, fnPtr, argPtr, 0u32, 0u32, 0u64)
}

// `RunCJTask` (`CangjieRuntimeApi.cpp:559`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRunCJTask(fnPtr: UInt64, argPtr: UInt64): UInt64 {
    return schedLiveRunCJTaskToSchedule(fnPtr, argPtr, g_schedManagerAbi.words[1])
}

// `RunCJTaskWithLocal` (`CangjieRuntimeApi.cpp:569`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRunCJTaskWithLocal(fnPtr: UInt64, argPtr: UInt64, dataPtr: UInt64, num: Int32): UInt64 {
    if (fnPtr == 0u64 || !schedLiveIsRuntimeInited()) { return 0u64 }
    let targetSch = g_schedManagerAbi.words[1]
    if (targetSch == 0u64) { return 0u64 }
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveCJThreadAttrInit(attrAddr)
    let _ = schedLiveCJThreadAttrCjFromCSet(attrAddr, true)
    if (dataPtr != 0u64 && num > 0i32) {
        let _ = schedLiveCJThreadAttrSpecificSet(attrAddr, UInt32(num), dataPtr)
    }
    return schedLiveCJThreadNew(targetSch, attrAddr, fnPtr, argPtr, 0u32, 0u32, 0u64)
}

// `CJ_MRT_RuntimeNewSubScheduler` (`CjScheduler.cpp:924`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveRuntimeNewSubScheduler(): UInt64 {
    var attr: VArray<UInt64, $16> = VArray<UInt64, $16>(repeat: 0u64)
    let attrAddr = UInt64(unsafe { CPointer<UInt8>(inout attr).toUIntNative() })
    let _ = schedLiveScheduleAttrInitWithParams(attrAddr, g_rtThStackKB, g_rtCoStackKB, 1u32, false, true)
    return schedLiveScheduleNew(SCHD_TYPE_FOREIGN, attrAddr)
}

// `CJ_MRT_StopSubScheduler` (`CjScheduler.cpp:890`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveStopSubScheduler(sch: UInt64): Int8 {
    if (sch == 0u64) { return -1i8 }
    // The foreign owner tears down its own thread and schedule. Never
    // publish EXITING or post its semaphore from the sub-scheduler API.
    let kind = Int32(rawReadU32(sch + SCH_OFF_TYPE))
    if (kind == SCHD_TYPE_FOREIGN) { return 0i8 }
    if (kind != SCHD_TYPE_UI) { return -1i8 }
    // Claim the join once, including when stop races startup.
    let state = u64ToU32Ptr(sch + SCH_OFF_STATE)
    let before = memLdU32(state, MEMORY_ORDER_ACQUIRE)
    if (before == SCHD_STATE_EXITING || before == SCHD_STATE_EXITED ||
        memCasU32(state, before, SCHD_STATE_EXITING) != before) { return -1i8 }
    let rc = schedLiveScheduleStopOutside(sch)
    return if (rc == 0i32) { 0i8 } else { -1i8 }
}

// =============================================================================
// 7. CJThread High-Level Compiler Calls (`CJ_MCC_NewCJThread*`, Thread Object,
//    Thread Counters, Thread Snapshots, `CJ_MCC_ReferenceNanoTime`)
// =============================================================================

@C
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedTrampMccWrapperTask(argStart: UInt64, argSize: UInt64): UInt64 {
    let _ = argSize
    if (argStart == 0u64) { return 0u64 }
    if (g_workerHook != 0u64) { return workerCall(MN_RUN_TASK, argStart, 0u64) }
    let fnPtr = rawReadU64(argStart + LWT_DATA_OFF_FN)
    let objPtr = rawReadU64(argStart + LWT_DATA_OFF_OBJ)
    let futureTi = rawReadU64(argStart + LWT_DATA_OFF_FUTURE_TI)
    if (fnPtr != 0u64) {
        return asmCallFn3(fnPtr, objPtr, futureTi, 0u64)
    }
    return 0u64
}

// `CJ_MCC_NewCJThread` (`CjScheduler.cpp:372-399`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccNewCJThread(execute: UInt64, future: UInt64, scheduler: UInt64): UInt64 {
    if (execute == 0u64) { return 0u64 }
    let targetSch = if (scheduler != 0u64) { scheduler } else { g_schedManagerAbi.words[1] }
    if (targetSch == 0u64) { return 0u64 }
    var lwt: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
    let lwtAddr = UInt64(unsafe { CPointer<UInt8>(inout lwt).toUIntNative() })
    rawWriteU64(lwtAddr + LWT_DATA_OFF_EXECUTE, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FN, execute)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_OBJ, future)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_THREAD_OBJ, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FUTURE_TI, 0u64)
    let wrapFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampMccWrapperTask
    return schedLiveCJThreadNew(
        targetSch,
        0u64,
        UInt64(CPointer<Unit>(wrapFn).toUIntNative()),
        lwtAddr,
        UInt32(LWT_DATA_BYTES),
        0u32,
        0u64
    )
}

// `CJ_MCC_NewCJThreadNoReturn` (`CjScheduler.cpp:652-667`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccNewCJThreadNoReturn(
    executeClosure: UInt64,
    closurePtr: UInt64,
    scheduler: UInt64,
    futureTi: UInt64
): UInt64 {
    if (executeClosure == 0u64) { return 0u64 }
    let targetSch = if (scheduler != 0u64) { scheduler } else { g_schedManagerAbi.words[1] }
    if (targetSch == 0u64) { return 0u64 }
    var lwt: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
    let lwtAddr = UInt64(unsafe { CPointer<UInt8>(inout lwt).toUIntNative() })
    rawWriteU64(lwtAddr + LWT_DATA_OFF_EXECUTE, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FN, executeClosure)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_OBJ, closurePtr)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_THREAD_OBJ, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FUTURE_TI, futureTi)
    let wrapFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampMccWrapperTask
    return schedLiveCJThreadNew(
        targetSch,
        0u64,
        UInt64(CPointer<Unit>(wrapFn).toUIntNative()),
        lwtAddr,
        UInt32(LWT_DATA_BYTES),
        0u32,
        0u64
    )
}

// `MCC_NewExclusiveCJThread` (`CjScheduler.cpp:516`, called by `ExclusiveScope.S:91`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccNewExclusiveCJThread(
    executeClosure: UInt64,
    closurePtr: UInt64,
    futureTi: UInt64
): UInt64 {
    // The standalone stub executes this synchronous closure on the
    // current stack with its own sret ABI. It is not a Future task.
    if (g_workerHook != 0u64) { return 0u64 }
    if (executeClosure == 0u64) { return 0u64 }
    var lwt: VArray<UInt64, $5> = VArray<UInt64, $5>(repeat: 0u64)
    let lwtAddr = UInt64(unsafe { CPointer<UInt8>(inout lwt).toUIntNative() })
    rawWriteU64(lwtAddr + LWT_DATA_OFF_EXECUTE, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FN, executeClosure)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_OBJ, closurePtr)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_THREAD_OBJ, 0u64)
    rawWriteU64(lwtAddr + LWT_DATA_OFF_FUTURE_TI, futureTi)
    let wrapFn: CFunc<(UInt64, UInt64) -> UInt64> = schedTrampMccWrapperTask
    return schedLiveExclusiveCJThreadNew(
        UInt64(CPointer<Unit>(wrapFn).toUIntNative()),
        lwtAddr,
        UInt32(LWT_DATA_BYTES),
        0u64
    )
}

// `CJ_MCC_GetCurrentCJThreadObject` (`Sync/SyncGcGlue.cpp:219-232`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetCurrentCJThreadObject(): UInt64 {
    let argStart = schedLiveCJThreadGetArg()
    if (argStart != 0u64) {
        return memLdU64(u64ToU64Ptr(argStart + LWT_DATA_OFF_THREAD_OBJ), MEMORY_ORDER_ACQUIRE)
    }
    let slot = ensureFallbackTlsSlot()
    if (slot != 0u64) {
        return memLdU64(u64ToU64Ptr(slot + FALLBACK_TLS_OFF_OBJ), MEMORY_ORDER_ACQUIRE)
    }
    return 0u64
}

// `CJ_MCC_SetCurrentCJThreadObject` (`Sync/SyncGcGlue.cpp:234-241`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccSetCurrentCJThreadObject(objPtr: UInt64): UInt64 {
    let argStart = schedLiveCJThreadGetArg()
    if (argStart != 0u64) {
        memStU64(u64ToU64Ptr(argStart + LWT_DATA_OFF_THREAD_OBJ), objPtr, MEMORY_ORDER_RELEASE)
        return 0u64
    }
    let slot = ensureFallbackTlsSlot()
    if (slot != 0u64) {
        memStU64(u64ToU64Ptr(slot + FALLBACK_TLS_OFF_OBJ), objPtr, MEMORY_ORDER_RELEASE)
    }
    return 0u64
}

// `CJ_MCC_IsThreadObjectInited` (`Sync/SyncGcGlue.cpp:214-217`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccIsThreadObjectInited(): Bool {
    return schedLiveMccGetCurrentCJThreadObject() != 0u64
}

// `CJ_MCC_GetCJThreadNumber` (`CompilerCalls.cpp:741`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetCJThreadNumber(): UInt64 {
    return schedLiveScheduleCJThreadCountPublic(CJTHREAD_PSTATE_ALL)
}

// `CJ_MCC_GetBlockingCJThreadNumber` (`CompilerCalls.cpp:743`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetBlockingCJThreadNumber(): UInt64 {
    return schedLiveScheduleCJThreadCountPublic(CJTHREAD_PSTATE_BLOCKING)
}

// `CJ_MCC_GetNativeThreadNumber` (`CompilerCalls.cpp:745`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetNativeThreadNumber(): UInt64 {
    return schedLiveScheduleRunningOSThreadCount()
}

// `CJ_MCC_ReferenceNanoTime` (`Heap/z/zReferenceProcessor.cpp:786`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccReferenceNanoTime(): Int64 {
    return schedMonotonicNanos()
}

// Captures up to `maxPcs` return PCs via frame-pointer walk (`fp -> [fp+8]`).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedCaptureStackPcs(startFp: UInt64, outPcs: UInt64, maxPcs: Int64, high: UInt64): Int64 {
    if (outPcs == 0u64 || maxPcs <= 0) { return 0 }
    var fp = startFp
    var count: Int64 = 0
    while (fp != 0u64 && (fp & 7u64) == 0u64 && count < maxPcs) {
        // Native callers can lack a stack bound. M:N tasks supply the high
        // address of their stack, including for the last frame record.
        if (high != 0u64 && (fp >= high || high - fp < 16u64)) { break }
        let nextFp = rawReadU64(fp)
        let retPc = rawReadU64(fp + 8u64)
        if (retPc == 0u64) { break }
        rawWriteU64(outPcs + UInt64(count) * 8u64, retPc)
        count = count + 1
        if (nextFp <= fp || nextFp - fp > 0x0040_0000u64) { break }
        fp = nextFp
    }
    return count
}

// Normalizes CJThread state to `std.core.ThreadState` encoding (4=syscall -> 2=running).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
func schedNormalizeSnapshotState(rawState: Int32): Int64 {
    if (rawState == 4i32) { return 2 }
    return Int64(rawState)
}

// Populates a `ThreadSnapshotRecord` for a given CJThread handle (or current thread if 0).
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveCaptureThreadSnapshot(
    cjtArg: UInt64,
    outSnap: UInt64,
    pcsBuf: UInt64,
    maxPcs: Int64
): Bool {
    if (outSnap == 0u64) { return false }
    let cjt = if (cjtArg != 0u64) { cjtArg } else { tlsGetCJThread() }
    rawMemZero(outSnap, TSNAP_BYTES)
    if (cjt != 0u64) {
        rawWriteU64(outSnap + TSNAP_OFF_NAME_PTR, schedLiveCJThreadGetName(cjt))
        rawWriteU64(outSnap + TSNAP_OFF_ID, schedLiveCJThreadGetId(cjt))
        let state = schedLiveCJThreadGetState(cjt)
        rawWriteU64(outSnap + TSNAP_OFF_STATE, UInt64(schedNormalizeSnapshotState(state)))
        rawWriteU64(outSnap + TSNAP_OFF_CJT_HANDLE, cjt)
        if (pcsBuf != 0u64 && maxPcs > 0) {
            let n = if (cjt == tlsGetCJThread()) {
                schedCaptureStackPcs(asmReadFp(), pcsBuf, maxPcs, rawReadU64(cjt + CJT_OFF_STK_BASE))
            } else {
                // Running threads can have a stale saved PC. Only sample
                // a complete suspended context, never follow its stack here.
                let savedPc = rawReadU64(cjt + CJT_CTX_PC_OFF)
                if ((state == Int32(CJTHREAD_STATE_PENDING) || state == Int32(CJTHREAD_STATE_READY)) &&
                    savedPc != 0u64 && rawReadU64(cjt + CJT_CTX_FP_OFF) != 0u64) {
                    rawWriteU64(pcsBuf, savedPc)
                    1
                } else {
                    0
                }
            }
            rawWriteU64(outSnap + TSNAP_OFF_FRAME_COUNT, UInt64(n))
            rawWriteU64(outSnap + TSNAP_OFF_PCS_ADDR, pcsBuf)
        }
        return true
    }
    // Current OS thread fallback when not running inside a scheduled CJThread
    rawWriteU64(outSnap + TSNAP_OFF_ID, UInt64(Int64(sysGetTid())))
    rawWriteU64(outSnap + TSNAP_OFF_STATE, 2u64) // Running
    if (pcsBuf != 0u64 && maxPcs > 0) {
        let n = schedCaptureStackPcs(asmReadFp(), pcsBuf, maxPcs, 0u64)
        rawWriteU64(outSnap + TSNAP_OFF_FRAME_COUNT, UInt64(n))
        rawWriteU64(outSnap + TSNAP_OFF_PCS_ADDR, pcsBuf)
    }
    return true
}

// `CJ_MCC_GetCurrentThreadSnapshot` (`CompilerCalls.cpp:1191-1230`)
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetCurrentThreadSnapshot(
    outSnap: UInt64,
    pcsBuf: UInt64,
    maxPcs: Int64
): UInt64 {
    if (schedLiveCaptureThreadSnapshot(0u64, outSnap, pcsBuf, maxPcs)) {
        return outSnap
    }
    return 0u64
}

// `CJ_MCC_GetAllThreadSnapshot` (`CompilerCalls.cpp:1180-1189`):
// Enumerates all live CJThreads registered on `g_schedMgrPtr.allCJThreadList`
// (or captures current thread snapshot if no scheduler manager is active yet).
// Returns the number of `ThreadSnapshotRecord` entries written into `outBuf`.
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedLiveMccGetAllThreadSnapshot(
    outBuf: UInt64,
    maxSnaps: UInt64,
    pcsPool: UInt64,
    maxPcsPerThread: Int64
): UInt64 {
    if (outBuf == 0u64 || maxSnaps == 0u64) { return 0u64 }
    let mgr = g_schedMgrPtr
    if (mgr == 0u64) {
        if (schedLiveCaptureThreadSnapshot(0u64, outBuf, pcsPool, maxPcsPerThread)) {
            return 1u64
        }
        return 0u64
    }
    var count: UInt64 = 0u64
    var i = 0u64
    while (i < CJT_SHARDS && count < maxSnaps) {
        let shard = inventoryShard(mgr, i)
        spinLockAddr(shard)
        let head = shard + SHARD_LIST
        var node = rawReadU64(head + 8u64) // head.next
        while (node != 0u64 && node != head && count < maxSnaps) {
            let cjt = node - CJT_OFF_ALL_PREV
            node = rawReadU64(node + 8u64)
            // Completed descriptors stay in the inventory for reuse.
            if (schedLiveCJThreadGetState(cjt) == Int32(CJTHREAD_STATE_IDLE)) { continue }
            let snapDst = outBuf + count * TSNAP_BYTES
            let pcsDst = if (pcsPool != 0u64 && maxPcsPerThread > 0) {
                pcsPool + count * UInt64(maxPcsPerThread) * 8u64
            } else {
                0u64
            }
            let _ = schedLiveCaptureThreadSnapshot(cjt, snapDst, pcsDst, maxPcsPerThread)
            count = count + 1u64
        }
        spinUnlockAddr(shard)
        i += 1u64
    }
    if (count == 0u64 && schedLiveCaptureThreadSnapshot(0u64, outBuf, pcsPool, maxPcsPerThread)) {
        return 1u64
    }
    return count
}

// A reused OS thread must present a fresh CJThread identity to Future
// and the inline mutex acquire. Keep these IDs outside the OS TID range.
var g_carrierTaskId = 0u64

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedCarrierId(): UInt64 {
    let tls = sysCarrierTls()
    if (tls != 0u64 && rawReadU64(tls + UInt64(TLD_SCHEDULE_OFFSET)) == tls + CARRIER_SCHEDULE) {
        let cjt = rawReadU64(tls + UInt64(TLD_CJTHREAD_OFFSET))
        if (cjt != 0u64) { return rawReadU64(cjt + CJT_OFF_ID) }
    }
    return UInt64(Int64(sysCarrierTid()))
}

@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func schedAttachCarrier(tls: UInt64, cjt: UInt64, tid: UInt64): Unit {
    // schedule_impl.h: native socket operations consult processorNum and
    // freeNum at +24/+28. Each carrier has a single busy OS thread.
    let schedule = tls + CARRIER_SCHEDULE
    rawWriteU32(schedule, SCHD_STATE_RUNNING)
    rawWriteU32(schedule + 24u64, 1u32)
    rawWriteU32(schedule + 28u64, 0u32)
    rawWriteU32(schedule + 40u64, UInt32(SCHD_TYPE_FOREIGN))
    rawWriteU64(tls + UInt64(TLD_SCHEDULE_OFFSET), schedule)
    let id = if (tid == 0u64) {
        (1u64 << 32u64) + memAddU64(unsafe { CPointer<UInt64>(inout g_carrierTaskId) }, 1u64)
    } else { tid }
    rawWriteU64(cjt + CJT_OFF_ID, id)
    rawWriteU64(cjt + CJT_OFF_ARG_START, cjt + CJT_OFF_ARG_BUF)
    memStU32(u64ToU32Ptr(cjt + CJT_OFF_STATE), CJTHREAD_STATE_RUNNING, MEMORY_ORDER_RELEASE)
    rawWriteU64(tls + UInt64(TLD_CJTHREAD_OFFSET), cjt)
    let _ = memAddU64(unsafe { CPointer<UInt64>(inout g_liveCarriers) }, 1u64)
}
