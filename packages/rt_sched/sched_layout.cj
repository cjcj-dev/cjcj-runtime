// Scheduler ABI layouts. GlobalAsm.cmake reads the marked constants for context switches.

package rt_sched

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
