// Pure-Cangjie Wasm32 Threading, Execution Contexts, Safepoints, Mutex/Monitor/Future & Cooperative Scheduler
//
// Works in BOTH single-threaded mode (`wasm32-wasi`, `wasm32-wasip2`, `wasm32-wasip3`, `wasm32-js`)
// and multi-threaded shared-memory mode (`--wasm-threads`, real hardware Wasm atomics via
// `wasmAtomic*` intrinsics + optional futex wait/notify hooks).
package rt_wasm

public const CJW_RC_THREADS: Int32 = 138i32
public const CJW_THREAD_NAME_CAP: UInt32 = 32u32

// ---- Execution Context ABI (CjWasmSync.h:26-44) ------------------------------
@C
public struct CjwExecContext {
    public var next: UInt32 = 0u32               // CjwExecContext*
    public var rootTop: UInt32 = 0u32            // CjwRootFrame** (address of active root-top slot)
    public var parkedTop: UInt32 = 0u32          // CjwRootFrame*
    public var parkedDepth: UInt32 = 0u32
    public var inFlightException: UInt32 = 0u32
    public var currentThreadObj: UInt32 = 0u32
    public var taskRoot: UInt32 = 0u32
    public var waitingForInit: UInt32 = 0u32     // CjwInitSlot*
    public var id: UInt32 = 0u32
    public var activeDepth: UInt32 = 0u32
    public var carrier: UInt8 = 0u8
    public var pad0: UInt8 = 0u8
    public var pad1: UInt16 = 0u16
    public var name: VArray<UInt8, $32> = VArray<UInt8, $32>(repeat: 0u8)
}

// Verified byte offsets of CjwExecContext (76 bytes, align 4).
public const CJW_CTX_NEXT_OFF: UInt32 = 0u32
public const CJW_CTX_ROOT_TOP_OFF: UInt32 = 4u32
public const CJW_CTX_PARKED_TOP_OFF: UInt32 = 8u32
public const CJW_CTX_PARKED_DEPTH_OFF: UInt32 = 12u32
public const CJW_CTX_IN_FLIGHT_EXC_OFF: UInt32 = 16u32
public const CJW_CTX_THREAD_OBJ_OFF: UInt32 = 20u32
public const CJW_CTX_TASK_ROOT_OFF: UInt32 = 24u32
public const CJW_CTX_WAITING_INIT_OFF: UInt32 = 28u32
public const CJW_CTX_ID_OFF: UInt32 = 32u32
public const CJW_CTX_ACTIVE_DEPTH_OFF: UInt32 = 36u32
public const CJW_CTX_CARRIER_OFF: UInt32 = 40u32
public const CJW_CTX_NAME_OFF: UInt32 = 44u32

// std.core.ThreadSnapshotInfo returned indirectly (sret) on wasm32 (32 bytes, CjWasmSync.h:47-52)
@C
public struct CjwThreadSnapshot {
    public var name: UInt32 = 0u32
    public var pad0: UInt32 = 0u32
    public var id: Int64 = 0i64
    public var stackTrace: UInt32 = 0u32
    public var pad1: UInt32 = 0u32
    public var state: Int64 = 0i64
}

// ---- Global Context & Lock State ---------------------------------------------
// The worker block has a fixed prefix followed by its initial context.
const WORKER_ROOT: UInt32 = 0u32
const WORKER_CONTEXT: UInt32 = 4u32
const WORKER_HEAP_DEPTH: UInt32 = 8u32
const WORKER_EXCLUSIVE_DEPTH: UInt32 = 12u32
const WORKER_CATCH_DEPTH: UInt32 = 16u32
const WORKER_LOCAL: UInt32 = 20u32
const WORKER_ACTIVE_FIBER: UInt32 = 96u32
const WORKER_HOST_SUSPENSION: UInt32 = 100u32
const WORKER_SYNC_FIBER: UInt32 = 104u32
const WORKER_UNWIND_EXC: UInt32 = 108u32

@When[cjw_threads == "on"]
const WASM_THREADS: Bool = true
@When[cjw_threads != "on"]
const WASM_THREADS: Bool = false

@When[arch == "wasm32"]
@FastNative
foreign func cjw_worker_base(): UInt32

@When[arch != "wasm32"]
var g_singleWorker = VArray<UInt32, $29>(repeat: 0u32)

@When[arch != "wasm32"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func cjw_worker_base(): UInt32 {
    return unsafe { UInt32(CPointer<UInt32>(inout g_singleWorker).toUIntNative()) }
}

@NoHeapAlloc @NoStackGrow @OverflowWrapping
func workerSlot(offset: UInt32): UInt32 {
    return unsafe { cjw_worker_base() } + offset
}

@NoHeapAlloc @NoStackGrow @OverflowWrapping
func workerGet(offset: UInt32): UInt32 { return wasmReadU32(workerSlot(offset)) }

@NoHeapAlloc @NoStackGrow @OverflowWrapping
func workerSet(offset: UInt32, value: UInt32): Unit { wasmWriteU32(workerSlot(offset), value) }

var g_readyHead: UInt32 = 0u32
var g_readyTail: UInt32 = 0u32
public var g_contextsHead: UInt32 = 0u32
public var g_nextThreadId: UInt32 = 1u32

// Atomic spinlocks & STW coordination words (lower to plain ops without --wasm-threads,
// real `i32.atomic.rmw.*` with --wasm-threads).
public var g_registryLock: UInt32 = 0u32
public var g_heapLock: UInt32 = 0u32
public var g_stopping: UInt32 = 0u32

// Optional runtime mode / host atomic wait & notify hooks (for `--wasm-threads` / `wasm32-js` / `wasip3`).
public var g_wasip3Active: UInt8 = 0u8
var g_atomicWaitHook: CFunc<(UInt32, UInt32, Int64) -> Int32> =
    CFunc<(UInt32, UInt32, Int64) -> Int32>(CPointer<Unit>())
var g_atomicNotifyHook: CFunc<(UInt32, Int32) -> Int32> =
    CFunc<(UInt32, Int32) -> Int32>(CPointer<Unit>())
var g_hasAtomicWaitHook: UInt8 = 0u8
var g_jsSpawnHook: CFunc<(UInt32) -> Int32> = CFunc<(UInt32) -> Int32>(CPointer<Unit>())
var g_hasJsSpawnHook: UInt8 = 0u8

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_set_atomic_wait_hooks(
    waitFn: CFunc<(UInt32, UInt32, Int64) -> Int32>,
    notifyFn: CFunc<(UInt32, Int32) -> Int32>
): Unit {
    g_atomicWaitHook = waitFn
    g_atomicNotifyHook = notifyFn
    g_hasAtomicWaitHook = 1u8
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_set_js_thread_spawn_hook(spawnFn: CFunc<(UInt32) -> Int32>): Unit {
    g_jsSpawnHook = spawnFn
    g_hasJsSpawnHook = 1u8
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_root_top_addr(): UInt32 {
    return workerSlot(WORKER_ROOT)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_get_root_top(): UInt32 {
    return workerGet(WORKER_ROOT)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_set_root_top(top: UInt32): Unit {
    workerSet(WORKER_ROOT, top)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func localCtxAddr(): UInt32 {
    return workerSlot(WORKER_LOCAL)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ctxPtr(addr: UInt32): CPointer<CjwExecContext> {
    return CPointer<CjwExecContext>(wasmMemPtr(addr))
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwContextPtr(): CPointer<CjwExecContext> {
    let addr = unsafe { cjw_context() }
    return ctxPtr(addr)
}

// ---- Registry Spinlock & Thread ID Allocation --------------------------------
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func lockRegistry(): Unit {
    unsafe {
        let p = CPointer<UInt32>(inout g_registryLock)
        while (ptrAtomicSwap<UInt32>(p, 1u32, CJW_MEM_ACQUIRE) != 0u32) {}
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func unlockRegistry(): Unit {
    unsafe {
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_registryLock), 0u32, CJW_MEM_RELEASE)
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func allocThreadId(): UInt32 {
    let id = unsafe { ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_nextThreadId), 1u32, CJW_MEM_SEQ_CST) }
    if (id == 0u32) { cjwTrapNow() }
    return id
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func registerContext(ctxAddr: UInt32): Unit {
    wasmWriteU32(ctxAddr + CJW_CTX_ID_OFF, allocThreadId())
    wasmWriteU32(ctxAddr + CJW_CTX_NEXT_OFF, g_contextsHead)
    g_contextsHead = ctxAddr
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func unregisterContext(ctxAddr: UInt32): Unit {
    var prev: UInt32 = 0u32
    var cur = g_contextsHead
    while (cur != 0u32 && cur != ctxAddr) {
        prev = cur
        cur = wasmReadU32(cur + CJW_CTX_NEXT_OFF)
    }
    if (cur == 0u32) { return }
    let next = wasmReadU32(cur + CJW_CTX_NEXT_OFF)
    if (prev == 0u32) {
        g_contextsHead = next
    } else {
        wasmWriteU32(prev + CJW_CTX_NEXT_OFF, next)
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func attachContext(ctxAddr: UInt32, depth: UInt32): Unit {
    lockRegistry()
    if (wasmReadU32(ctxAddr + CJW_CTX_ID_OFF) == 0u32) {
        wasmWriteU32(ctxAddr + CJW_CTX_ID_OFF, allocThreadId())
        wasmWriteU32(ctxAddr + CJW_CTX_NEXT_OFF, g_contextsHead)
        g_contextsHead = ctxAddr
    }
    wasmWriteU32(ctxAddr + CJW_CTX_ACTIVE_DEPTH_OFF, depth)
    wasmWriteU32(ctxAddr + CJW_CTX_ROOT_TOP_OFF, unsafe { cjw_root_top_addr() })
    workerSet(WORKER_CONTEXT, ctxAddr)
    unlockRegistry()
    unsafe { cjw_safepoint() }
}

// The pthread dispatcher runs one task per worker. Registered tasks
// acquire their worker root slot only when the worker actually starts.
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func countWorkers(): UInt32 {
    var workers = 0u32
    lockRegistry()
    var cur = g_contextsHead
    while (cur != 0u32) {
        let cv = unsafe { ctxPtr(cur).read(0) }
        if (cv.rootTop != 0u32 && cv.carrier == 0u8) { workers += 1u32 }
        cur = cv.next
    }
    unlockRegistry()
    return if (workers == 0u32) { 1u32 } else { workers }
}

// ---- Public Context, Safepoint, Lock & World-Stop Entry Points ---------------
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_thread_counts(totalOut: UInt32, blockedOut: UInt32): Unit {
    var nTotal: UInt32 = 0u32
    var nBlocked: UInt32 = 0u32
    lockRegistry()
    var cur = g_contextsHead
    while (cur != 0u32) {
        let cv = unsafe { ctxPtr(cur).read(0) }
        if (cv.carrier == 0u8) {
            nTotal += 1u32
            if (threadStateOf(cv) == 3i64) { nBlocked += 1u32 }
        }
        cur = cv.next
    }
    unlockRegistry()
    if (totalOut != 0u32) {
        wasmWriteU32(totalOut, if (nTotal != 0u32) { nTotal } else { 1u32 })
    }
    if (blockedOut != 0u32) {
        wasmWriteU32(blockedOut, nBlocked)
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_context(): UInt32 {
    if (workerGet(WORKER_CONTEXT) == 0u32) {
        attachContext(localCtxAddr(), 1u32)
    }
    return workerGet(WORKER_CONTEXT)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_host_context(): UInt32 {
    if (workerGet(WORKER_CONTEXT) == 0u32) {
        attachContext(localCtxAddr(), 0u32)
    }
    return workerGet(WORKER_CONTEXT)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_park_activity(): UInt32 {
    let cur = unsafe { cjw_context() }
    lockRegistry()
    let depth = wasmReadU32(cur + CJW_CTX_ACTIVE_DEPTH_OFF)
    wasmWriteU32(cur + CJW_CTX_ACTIVE_DEPTH_OFF, 0u32)
    unlockRegistry()
    return depth
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_park(): Unit {
    let _ = unsafe { cjw_park_activity() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_restore_activity(depth: UInt32): Unit {
    let cur = unsafe { cjw_context() }
    while (true) {
        lockRegistry()
        if (unsafe { ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_stopping), CJW_MEM_SEQ_CST) } != 0u32) {
            wasmWriteU32(cur + CJW_CTX_ACTIVE_DEPTH_OFF, 0u32)
            unlockRegistry()
            continue
        }
        wasmWriteU32(cur + CJW_CTX_ACTIVE_DEPTH_OFF, depth)
        unlockRegistry()
        return
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_resume(): Unit {
    unsafe { cjw_restore_activity(1u32) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_switch_context(nextAddr: UInt32, finishing: Bool): UInt32 {
    let prevAddr = workerGet(WORKER_CONTEXT)
    if (finishing && prevAddr != 0u32) {
        unsafe { cjw_tlab_return(prevAddr) }
    }
    lockRegistry()
    if (prevAddr != 0u32) {
        if (finishing) {
            unregisterContext(prevAddr)
        } else {
            wasmWriteU32(prevAddr + CJW_CTX_PARKED_TOP_OFF, workerGet(WORKER_ROOT))
            wasmWriteU32(prevAddr + CJW_CTX_ROOT_TOP_OFF, prevAddr + CJW_CTX_PARKED_TOP_OFF)
            wasmWriteU32(prevAddr + CJW_CTX_PARKED_DEPTH_OFF, wasmReadU32(prevAddr + CJW_CTX_ACTIVE_DEPTH_OFF))
            wasmWriteU32(prevAddr + CJW_CTX_ACTIVE_DEPTH_OFF, 0u32)
        }
    }
    if (wasmReadU32(nextAddr + CJW_CTX_ID_OFF) == 0u32) {
        wasmWriteU32(nextAddr + CJW_CTX_ID_OFF, allocThreadId())
        wasmWriteU32(nextAddr + CJW_CTX_NEXT_OFF, g_contextsHead)
        g_contextsHead = nextAddr
        wasmWriteU32(nextAddr + CJW_CTX_PARKED_DEPTH_OFF, 1u32)
    }
    workerSet(WORKER_ROOT, wasmReadU32(nextAddr + CJW_CTX_PARKED_TOP_OFF))
    wasmWriteU32(nextAddr + CJW_CTX_PARKED_TOP_OFF, 0u32)
    wasmWriteU32(nextAddr + CJW_CTX_ROOT_TOP_OFF, unsafe { cjw_root_top_addr() })
    wasmWriteU32(nextAddr + CJW_CTX_ACTIVE_DEPTH_OFF, wasmReadU32(nextAddr + CJW_CTX_PARKED_DEPTH_OFF))
    workerSet(WORKER_CONTEXT, nextAddr)
    unlockRegistry()
    return prevAddr
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_enter_host(ownerTop: UInt32): UInt32 {
    let loc = localCtxAddr()
    if (workerGet(WORKER_CONTEXT) == loc || wasmReadU32(loc + CJW_CTX_ROOT_TOP_OFF) == 0u32) { return 0u32 }
    lockRegistry()
    let hostTop = wasmReadU32(loc + CJW_CTX_ROOT_TOP_OFF)
    wasmWriteU32(loc + CJW_CTX_ROOT_TOP_OFF, unsafe { cjw_root_top_addr() })
    let curCtx = workerGet(WORKER_CONTEXT)
    if (curCtx != 0u32) {
        wasmWriteU32(curCtx + CJW_CTX_ROOT_TOP_OFF, ownerTop)
    }
    workerSet(WORKER_CONTEXT, loc)
    unlockRegistry()
    return hostTop
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_leave_host(ownerAddr: UInt32, hostTop: UInt32): Unit {
    lockRegistry()
    wasmWriteU32(localCtxAddr() + CJW_CTX_ROOT_TOP_OFF, hostTop)
    wasmWriteU32(ownerAddr + CJW_CTX_ROOT_TOP_OFF, unsafe { cjw_root_top_addr() })
    workerSet(WORKER_CONTEXT, ownerAddr)
    unlockRegistry()
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_safepoint(): Unit {
    if (workerGet(WORKER_HEAP_DEPTH) == 0u32 &&
        unsafe { ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_stopping), CJW_MEM_ACQUIRE) } != 0u32) {
        let depth = unsafe { cjw_park_activity() }
        unsafe { cjw_restore_activity(depth) }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_HandleSafepoint(): Unit {
    unsafe { cjw_safepoint() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_heap_lock(): Unit {
    let _ = unsafe { cjw_context() }
    if (workerGet(WORKER_HEAP_DEPTH) != 0u32) {
        workerSet(WORKER_HEAP_DEPTH, workerGet(WORKER_HEAP_DEPTH) + 1u32)
        return
    }
    unsafe {
        let p = CPointer<UInt32>(inout g_heapLock)
        while (ptrAtomicSwap<UInt32>(p, 1u32, CJW_MEM_ACQUIRE) != 0u32) {
            cjw_safepoint()
        }
    }
    workerSet(WORKER_HEAP_DEPTH, 1u32)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_heap_unlock(): Unit {
    if (workerGet(WORKER_HEAP_DEPTH) == 0u32) { return }
    workerSet(WORKER_HEAP_DEPTH, workerGet(WORKER_HEAP_DEPTH) - 1u32)
    if (workerGet(WORKER_HEAP_DEPTH) == 0u32) {
        unsafe {
            ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_heapLock), 0u32, CJW_MEM_RELEASE)
        }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_heap_locked(): Bool {
    return workerGet(WORKER_HEAP_DEPTH) != 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_world_stop(): Unit {
    let _ = unsafe { cjw_context() }
    if (!WASM_THREADS) { return }
    unsafe { ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_stopping), 1u32, CJW_MEM_SEQ_CST) }
    while (true) {
        lockRegistry()
        var c = g_contextsHead
        while (c != 0u32) {
            let cv = unsafe { ctxPtr(c).read(0) }
            if (c != workerGet(WORKER_CONTEXT) && cv.activeDepth != 0u32) { break }
            c = cv.next
        }
        if (c == 0u32) { break }
        unlockRegistry()
    }
    var c = g_contextsHead
    while (c != 0u32) {
        unsafe { cjw_tlab_return(c) }
        c = unsafe { ctxPtr(c).read(0).next }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_world_resume(): Unit {
    if (!WASM_THREADS) { return }
    unsafe { ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_stopping), 0u32, CJW_MEM_SEQ_CST) }
    unlockRegistry()
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_trace_contexts(
    chain: CFunc<(UInt32) -> Unit>,
    root: CFunc<(UInt32, UInt32) -> Unit>
): Unit {
    var c = g_contextsHead
    while (c != 0u32) {
        let cv = unsafe { ctxPtr(c).read(0) }
        if (cv.rootTop != 0u32) {
            let top = wasmReadU32(cv.rootTop)
            if (top != 0u32) {
                unsafe { chain(top) }
            }
        }
        // inFlightException @ +16, currentThreadObj @ +20, taskRoot @ +24
        unsafe {
            root(cv.inFlightException, c + 16u32)
            root(cv.currentThreadObj, c + 20u32)
            root(cv.taskRoot, c + 24u32)
        }
        c = cv.next
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_thread_detach(): Unit {
    let cur = workerGet(WORKER_CONTEXT)
    if (cur == 0u32) { return }
    unsafe {
        cjw_heap_lock()
        cjw_tlab_return(cur)
    }
    lockRegistry()
    unregisterContext(cur)
    wasmZeroMem(cur, UInt32(unsafe { sizeOf<CjwExecContext>() }))
    workerSet(WORKER_CONTEXT, 0u32)
    workerSet(WORKER_ROOT, 0u32)
    workerSet(WORKER_ACTIVE_FIBER, 0u32)
    workerSet(WORKER_HOST_SUSPENSION, 0u32)
    workerSet(WORKER_SYNC_FIBER, 0u32)
    workerSet(WORKER_UNWIND_EXC, 0u32)
    unlockRegistry()
    unsafe { cjw_heap_unlock() }
}

// ---- CJThread Identity, State, Name & Snapshot ABI ---------------------------
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_SetCurrentCJThreadObject(obj: UInt32): Unit {
    let ctxAddr = unsafe { cjw_context() }
    wasmWriteU32(ctxAddr + CJW_CTX_THREAD_OBJ_OFF, obj)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_IsThreadObjectInited(): Bool {
    return unsafe { cjwContextPtr().read(0).currentThreadObj } != 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetCurrentCJThreadObject(): UInt32 {
    return unsafe { cjwContextPtr().read(0).currentThreadObj }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_GetCurrentCJThreadObject(): UInt32 {
    return unsafe { CJ_MCC_GetCurrentCJThreadObject() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_GetCurrentCJThread(): UInt32 {
    return unsafe { cjwContextPtr().read(0).id }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_GetCJThreadId(handle: UInt32): Int64 {
    return Int64(handle)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func GetCJThreadIdForMutexOpt(): Int64 {
    return Int64(unsafe { cjwContextPtr().read(0).id })
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func findThreadByHandle(handle: UInt32): UInt32 {
    var c = g_contextsHead
    while (c != 0u32) {
        let cv = unsafe { ctxPtr(c).read(0) }
        if (cv.id == handle) { return c }
        c = cv.next
    }
    return 0u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func threadStateOf(cv: CjwExecContext): Int64 {
    if (cv.rootTop == 0u32) { return 1i64 } // ready
    return if (cv.activeDepth != 0u32) { 2i64 } else { 3i64 } // running or pending
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_GetCJThreadState(handle: UInt32): Int64 {
    lockRegistry()
    let c = findThreadByHandle(handle)
    let st = if (c != 0u32) { threadStateOf(unsafe { ctxPtr(c).read(0) }) } else { -1i64 }
    unlockRegistry()
    return st
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_SetCJThreadName(handle: UInt32, nameAddr: UInt32, rawLen: UInt32): Unit {
    if (nameAddr == 0u32) { return }
    lockRegistry()
    let c = findThreadByHandle(handle)
    if (c != 0u32) {
        let len = if (rawLen >= CJW_THREAD_NAME_CAP) { CJW_THREAD_NAME_CAP - 1u32 } else { rawLen }
        // name field starts at byte offset 44 in CjwExecContext (10*4 + 1 + 1 + 2 = 44)
        let nameDst = c + 44u32
        var i: UInt32 = 0u32
        while (i < len) {
            wasmWriteU8(nameDst + i, wasmReadU8(nameAddr + i))
            i += 1u32
        }
        wasmWriteU8(nameDst + len, 0u8)
    }
    unlockRegistry()
}

@C
struct CjwThreadRecord {
    var id: UInt32 = 0u32
    var state: Int32 = 0i32
    var name: VArray<UInt8, $32> = VArray<UInt8, $32>(repeat: 0u8)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func copyThreadRecord(ctxAddr: UInt32, outAddr: UInt32): Unit {
    let cv = unsafe { ctxPtr(ctxAddr).read(0) }
    wasmWriteU32(outAddr, cv.id)
    wasmWriteU32(outAddr + 4u32, UInt32(Int32(threadStateOf(cv))))
    unsafe { let _ = memcpy(CPointer<Unit>(wasmMemPtr(outAddr + 8u32)), CPointer<Unit>(wasmMemPtr(ctxAddr + 44u32)), 32) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func makeSnapshotFromRecord(recAddr: UInt32, trace: UInt32, charArrayTi: UInt32): CjwThreadSnapshot {
    let nameSrc = wasmMemPtr(recAddr + 8u32)
    let len = UInt32(unsafe { strlen(nameSrc) })
    let nameArr = unsafe { CJ_MCC_NewArray8(charArrayTi, Int64(len), 0i64) }
    if (nameArr != 0u32 && len > 0u32) {
        unsafe {
            let _ = memcpy(
                CPointer<Unit>(wasmMemPtr(nameArr + CJW_ARRAY_HEADER_SIZE)),
                CPointer<Unit>(nameSrc),
                UIntNative(len)
            )
        }
    }
    var snap = CjwThreadSnapshot()
    snap.name = nameArr
    snap.id = Int64(wasmReadU32(recAddr))
    snap.stackTrace = trace
    snap.state = Int64(Int32(wasmReadU32(recAddr + 4u32)))
    return snap
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetCurrentThreadSnapshot(stackArray: UInt32, charArray: UInt32): CjwThreadSnapshot {
    let ctxAddr = unsafe { cjw_context() }
    var rec = CjwThreadRecord()
    let recAddr = UInt32(unsafe { CPointer<CjwThreadRecord>(inout rec).toUIntNative() })
    lockRegistry()
    copyThreadRecord(ctxAddr, recAddr)
    unlockRegistry()
    var traceSlot: UInt32 = 0u32
    let slotAddr = UInt32(unsafe { CPointer<UInt32>(inout traceSlot).toUIntNative() })
    unsafe { cjw_add_root(slotAddr) }
    traceSlot = unsafe { CJ_MCC_NewArrayGeneric(stackArray, 0i64) }
    let snap = makeSnapshotFromRecord(recAddr, traceSlot, charArray)
    unsafe { cjw_remove_root(slotAddr) }
    return snap
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetAllThreadSnapshot(snapshotArray: UInt32, stackArray: UInt32, charArray: UInt32): UInt32 {
    let _ = unsafe { cjw_context() }
    lockRegistry()
    var count: UInt32 = 0u32
    var c = g_contextsHead
    while (c != 0u32) {
        let cv = unsafe { ctxPtr(c).read(0) }
        if (cv.carrier == 0u8) { count += 1u32 }
        c = cv.next
    }
    let allocCount = if (count != 0u32) { count } else { 1u32 }
    let recsBuf = unsafe { calloc(UIntNative(allocCount), sizeOf<CjwThreadRecord>()) }
    if (recsBuf.isNull()) {
        unlockRegistry()
        cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
        return 0u32
    }
    let recsAddr = UInt32(recsBuf.toUIntNative())
    let stride = UInt32(unsafe { sizeOf<CjwThreadRecord>() })
    var idx: UInt32 = 0u32
    c = g_contextsHead
    while (c != 0u32) {
        let cv = unsafe { ctxPtr(c).read(0) }
        if (cv.carrier == 0u8) {
            copyThreadRecord(c, recsAddr + idx * stride)
            idx += 1u32
        }
        c = cv.next
    }
    unlockRegistry()

    var arrSlot: UInt32 = 0u32
    var traceSlot: UInt32 = 0u32
    let arrSlotAddr = UInt32(unsafe { CPointer<UInt32>(inout arrSlot).toUIntNative() })
    let traceSlotAddr = UInt32(unsafe { CPointer<UInt32>(inout traceSlot).toUIntNative() })
    unsafe {
        cjw_add_root(arrSlotAddr)
        cjw_add_root(traceSlotAddr)
    }
    arrSlot = unsafe { CJ_MCC_NewArrayGeneric(snapshotArray, Int64(count)) }
    traceSlot = unsafe { CJ_MCC_NewArrayGeneric(stackArray, 0i64) }
    if (arrSlot != 0u32) {
        let entries = CPointer<CjwThreadSnapshot>(wasmMemPtr(arrSlot + CJW_ARRAY_HEADER_SIZE))
        var i: UInt32 = 0u32
        while (i < count) {
            let snap = makeSnapshotFromRecord(recsAddr + i * stride, traceSlot, charArray)
            unsafe { entries.write(Int64(i), snap) }
            i += 1u32
        }
    }
    unsafe {
        free(recsBuf)
        cjw_remove_root(traceSlotAddr)
        cjw_remove_root(arrSlotAddr)
    }
    return arrSlot
}

// ---- ExclusiveScope (CjWasmThreads.c:352-383) --------------------------------
@C
struct CjwExclusiveCall {
    var parentTop: UInt32 = 0u32
    var execute: UInt32 = 0u32
    var closure: UInt32 = 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func invokeExclusiveThunk(data: CPointer<Unit>): Unit {
    let call = unsafe { CPointer<CjwExclusiveCall>(data).read(0) }
    let fnAddr = wasmReadU32(call.execute + CJW_OBJECT_HEADER_SIZE + 4u32)
    let fnPtr = CFunc<(CPointer<UInt8>, UInt32, UInt32, UInt32) -> Unit>(wasmMemPtr(fnAddr))
    var unitSlot: UInt64 = 0u64
    unsafe { fnPtr(CPointer<UInt8>(inout unitSlot), call.execute, call.closure, CJ_MCC_GetTypeForAny(call.execute)) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func leaveExclusiveThunk(data: CPointer<Unit>, unwinding: Bool): Unit {
    if (unwinding) {
        workerSet(WORKER_ROOT, unsafe { CPointer<CjwExclusiveCall>(data).read(0).parentTop })
    }
    if (workerGet(WORKER_EXCLUSIVE_DEPTH) > 0u32) { workerSet(WORKER_EXCLUSIVE_DEPTH, workerGet(WORKER_EXCLUSIVE_DEPTH) - 1u32) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_in_exclusive_scope(): Bool {
    return workerGet(WORKER_EXCLUSIVE_DEPTH) != 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_ExclusiveScope(execute: UInt32, closure: UInt32): Unit {
    var call = CjwExclusiveCall()
    call.parentTop = workerGet(WORKER_ROOT)
    call.execute = execute
    call.closure = closure
    let _ = unsafe { cjw_context() }
    workerSet(WORKER_EXCLUSIVE_DEPTH, workerGet(WORKER_EXCLUSIVE_DEPTH) + 1u32)
    unsafe { cjw_call_with_cleanup(invokeExclusiveThunk, CPointer<Unit>(inout call), leaveExclusiveThunk) }
}

// ---- Futex Word Wait / Notify & JS Thread Spawn Hook -------------------------
@When[cjw_threads == "on"]
@FastNative
foreign func cjw_default_atomic_wait32(wordAddr: UInt32, expected: UInt32, ns: Int64): Int32

@When[cjw_threads == "on"]
@FastNative
foreign func cjw_default_atomic_notify(wordAddr: UInt32, count: Int32): Int32

// memory.atomic.wait32 and its hooks wait forever on any negative timeout. Int64.Max means forever here.
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func atomicWaitTimeout(ns: Int64): Int64 {
    return if (ns < 0i64 || ns == 0x7FFFFFFFFFFFFFFFi64) { -1i64 } else { ns }
}

@When[cjw_threads == "on"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func defaultAtomicWait32(wordAddr: UInt32, expected: UInt32, ns: Int64): Int32 {
    return unsafe { cjw_default_atomic_wait32(wordAddr, expected, atomicWaitTimeout(ns)) }
}

@When[cjw_threads != "on"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func defaultAtomicWait32(_: UInt32, _: UInt32, _: Int64): Int32 {
    return 2i32
}

@When[cjw_threads == "on"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func defaultAtomicNotify(wordAddr: UInt32, count: Int32): Int32 {
    return unsafe { cjw_default_atomic_notify(wordAddr, count) }
}

@When[cjw_threads != "on"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func defaultAtomicNotify(_: UInt32, _: Int32): Int32 {
    return 0i32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_notify_word(wordAddr: UInt32, count: Int32): Unit {
    if (g_hasAtomicWaitHook != 0u8) {
        unsafe { let _ = g_atomicNotifyHook(wordAddr, count) }
    } else if (WASM_THREADS) {
        let _ = defaultAtomicNotify(wordAddr, count)
    }
}

@When[cjw_threads == "on"]
@FastNative
foreign func cjw_default_spawn(startArgs: UInt32): Int32

@When[cjw_threads == "on"]
@FastNative
foreign func pthread_create(id: CPointer<UInt32>, attr: UInt32, entry: CFunc<(UInt32) -> UInt32>, task: UInt32): Int32

@When[cjw_threads == "on"]
@FastNative
foreign func pthread_detach(id: UInt32): Int32

@When[cjw_threads == "on"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __imported_wasi_thread_spawn(startArgs: UInt32): Int32 {
    if (g_hasJsSpawnHook != 0u8) {
        unsafe { return g_jsSpawnHook(startArgs) }
    }
    return unsafe { cjw_default_spawn(startArgs) }
}

@When[cjw_threads == "on"]
@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func runWorker(task: UInt32): UInt32 {
    runTask(task)
    return 0u32
}

@When[cjw_threads == "on"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func dispatchTask(task: UInt32): Bool {
    var id = 0u32
    let status = unsafe { pthread_create(CPointer<UInt32>(inout id), 0u32, runWorker, task) }
    if (status != 0i32) { return false }
    let _ = unsafe { pthread_detach(id) }
    return true
}

@When[cjw_threads != "on"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func dispatchTask(task: UInt32): Bool {
    if (g_readyTail != 0u32) {
        wasmWriteU32(g_readyTail, task)
    } else {
        g_readyHead = task
    }
    g_readyTail = task
    return true
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_wait_word(wordAddr: UInt32, expected: UInt32, ns: Int64): Bool {
    if (g_hasAtomicWaitHook != 0u8) {
        let depth = unsafe { cjw_park_activity() }
        let status = unsafe { g_atomicWaitHook(wordAddr, expected, atomicWaitTimeout(ns)) }
        unsafe { cjw_restore_activity(depth) }
        return status != 2i32
    }
    if (WASM_THREADS) {
        let depth = unsafe { cjw_park_activity() }
        let status = defaultAtomicWait32(wordAddr, expected, ns)
        unsafe { cjw_restore_activity(depth) }
        return status != 2i32
    }
    if (g_wasip3Active != 0u8) {
        return unsafe { cjw_wasip3_wait_word(wordAddr, expected, ns) }
    }
    if (wasmAtomicLoadU32(wordAddr, CJW_MEM_SEQ_CST) != expected) { return true }
    if (unsafe { cjw_sched_drain_one() }) { return true }
    if (ns >= 0i64 && ns != 0x7FFFFFFFFFFFFFFFi64) { return false }
    cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_THREADS)
    return false
}

// ---- Sync Object Offsets (CjWasmThreads.c:386-455) ---------------------------
// Mutex:   header[8], owner:u64 @ +8, depth:u64 @ +16, state:u64 @ +24, sequence:u32 @ +32
// Monitor: header[8], mutex:u32 @ +8, waiters:u32 @ +12
// WaitQ:   header[8], waiters:u32 @ +8
// Future:  header[8], managed[4] @ +8..+24, done:u32 @ +24
const MTX_OWNER_OFF: UInt32 = 8u32
const MTX_DEPTH_OFF: UInt32 = 16u32
const MTX_STATE_OFF: UInt32 = 24u32
const MTX_SEQ_OFF: UInt32 = 32u32
const MON_MUTEX_OFF: UInt32 = 8u32
const MON_WAITERS_OFF: UInt32 = 12u32
const WQ_WAITERS_OFF: UInt32 = 8u32
const FUT_DONE_OFF: UInt32 = 24u32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MutexInit(ptr: UInt32): Int32 {
    wasmAtomicStoreU64(ptr + MTX_OWNER_OFF, 0u64, CJW_MEM_SEQ_CST)
    wasmWriteI64(ptr + MTX_DEPTH_OFF, 0i64)
    wasmAtomicStoreU64(ptr + MTX_STATE_OFF, 0u64, CJW_MEM_SEQ_CST)
    wasmAtomicStoreU32(ptr + MTX_SEQ_OFF, 0u32, CJW_MEM_SEQ_CST)
    return 0i32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MutexCheckStatus(ptr: UInt32): Bool {
    let tid = UInt64(unsafe { cjwContextPtr().read(0).id })
    return wasmAtomicLoadU64(ptr + MTX_OWNER_OFF, CJW_MEM_SEQ_CST) == tid
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MutexTryLock(ptr: UInt32): Bool {
    let tid = UInt64(unsafe { cjwContextPtr().read(0).id })
    if (wasmAtomicLoadU64(ptr + MTX_OWNER_OFF, CJW_MEM_SEQ_CST) != tid) {
        if (!wasmAtomicCasU64(ptr + MTX_STATE_OFF, 0u64, 4u64)) {
            return false
        }
        wasmAtomicStoreU64(ptr + MTX_OWNER_OFF, tid, CJW_MEM_SEQ_CST)
    }
    let d = UInt64(wasmReadI64(ptr + MTX_DEPTH_OFF))
    wasmWriteI64(ptr + MTX_DEPTH_OFF, Int64(d + 1u64))
    return true
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MutexLock(ptr: UInt32): Unit {
    while (!unsafe { CJ_MCC_MutexTryLock(ptr) }) {
        let seq = wasmAtomicLoadU32(ptr + MTX_SEQ_OFF, CJW_MEM_SEQ_CST)
        if (wasmAtomicLoadU64(ptr + MTX_STATE_OFF, CJW_MEM_SEQ_CST) != 0u64) {
            let _ = unsafe { cjw_wait_word(ptr + MTX_SEQ_OFF, seq, -1i64) }
        }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MutexUnlock(ptr: UInt32): Unit {
    if (!unsafe { CJ_MCC_MutexCheckStatus(ptr) }) {
        cjwTrapNow()
        return
    }
    let nextDepth = UInt64(wasmReadI64(ptr + MTX_DEPTH_OFF)) - 1u64
    wasmWriteI64(ptr + MTX_DEPTH_OFF, Int64(nextDepth))
    if (nextDepth == 0u64) {
        wasmAtomicStoreU64(ptr + MTX_OWNER_OFF, 0u64, CJW_MEM_SEQ_CST)
        wasmAtomicStoreU64(ptr + MTX_STATE_OFF, 0u64, CJW_MEM_SEQ_CST)
        let _ = wasmAtomicFetchAddU32(ptr + MTX_SEQ_OFF, 1u32)
        unsafe { cjw_notify_word(ptr + MTX_SEQ_OFF, 1i32) }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MutexLockSlowPath(ptr: UInt32): Unit {
    unsafe { CJ_MCC_MutexLock(ptr) }
}

// ---- Monitor, WaitQueue & MultiConditionMonitor ------------------------------
@C
struct CjwWaiter {
    var next: UInt32 = 0u32
    var signaled: UInt32 = 0u32
}

@C
struct CjwMonitorScope {
    var mutex: UInt32 = 0u32
    var waitersHeadAddr: UInt32 = 0u32
    var selfWaiter: CjwWaiter = CjwWaiter()
    var depth: UInt64 = 0u64
    var ns: Int64 = 0i64
    var reentered: UInt8 = 0u8
}

// Verified byte offsets of CjwMonitorScope (40 bytes, align 8).
const MON_SCOPE_MUTEX_OFF: UInt32 = 0u32
const MON_SCOPE_WAITERS_OFF: UInt32 = 4u32
const MON_SCOPE_SELF_OFF: UInt32 = 8u32
const MON_SCOPE_SIGNALED_OFF: UInt32 = 12u32
const MON_SCOPE_DEPTH_OFF: UInt32 = 16u32
const MON_SCOPE_NS_OFF: UInt32 = 24u32
const MON_SCOPE_REENTERED_OFF: UInt32 = 32u32

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func syncNanoTime(): Int64 {
    if (g_wasip3Active != 0u8) {
        return Int64(unsafe { cjw_wasip3_monotonic_now() })
    }
    var ts = CjwTimespec()
    if (unsafe { clock_gettime(cjw_monotonic_clock_id(), inout ts) } != 0i32) {
        return 0i64
    }
    return ts.tvSec * 1000000000i64 + Int64(ts.tvNsec)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func awaitSignalWord(wordAddr: UInt32, ns: Int64): Unit {
    if (wasmAtomicLoadU32(wordAddr, CJW_MEM_SEQ_CST) != 0u32) { return }
    let start = syncNanoTime()
    var remaining = ns
    while (wasmAtomicLoadU32(wordAddr, CJW_MEM_SEQ_CST) == 0u32) {
        if (!unsafe { cjw_wait_word(wordAddr, 0u32, remaining) }) { break }
        if (ns >= 0i64 && ns != 0x7FFFFFFFFFFFFFFFi64) {
            remaining = ns - (syncNanoTime() - start)
            if (remaining <= 0i64) { break }
        }
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func monitorNotifyImpl(mutex: UInt32, waitersHeadAddr: UInt32, notifyAll: Bool): Unit {
    if (!unsafe { CJ_MCC_MutexCheckStatus(mutex) }) {
        cjwTrapNow()
        return
    }
    while (true) {
        let w = wasmReadU32(waitersHeadAddr)
        if (w == 0u32) { break }
        wasmWriteU32(waitersHeadAddr, wasmReadU32(w)) // w->next @ +0
        wasmAtomicStoreU32(w + 4u32, 1u32, CJW_MEM_SEQ_CST) // w->signaled @ +4
        unsafe { cjw_notify_word(w + 4u32, 1i32) }
        if (!notifyAll) { break }
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func reenterMonitor(scopePtr: CPointer<CjwMonitorScope>): Unit {
    let scopeAddr = UInt32(scopePtr.toUIntNative())
    let mutex = wasmReadU32(scopeAddr + MON_SCOPE_MUTEX_OFF)
    let waitersHeadAddr = wasmReadU32(scopeAddr + MON_SCOPE_WAITERS_OFF)
    let depth = wasmReadI64(scopeAddr + MON_SCOPE_DEPTH_OFF)
    unsafe { CJ_MCC_MutexLock(mutex) }
    wasmWriteI64(mutex + MTX_DEPTH_OFF, depth)
    wasmWriteU8(scopeAddr + MON_SCOPE_REENTERED_OFF, 1u8)
    let selfAddr = scopeAddr + MON_SCOPE_SELF_OFF
    if (wasmAtomicLoadU32(scopeAddr + MON_SCOPE_SIGNALED_OFF, CJW_MEM_SEQ_CST) != 0u32) { return }
    var linkAddr = waitersHeadAddr
    while (wasmReadU32(linkAddr) != 0u32 && wasmReadU32(linkAddr) != selfAddr) {
        linkAddr = wasmReadU32(linkAddr)
    }
    if (wasmReadU32(linkAddr) == selfAddr) {
        wasmWriteU32(linkAddr, wasmReadU32(selfAddr))
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func awaitMonitorThunk(data: CPointer<Unit>): Unit {
    let scopePtr = CPointer<CjwMonitorScope>(data)
    let scopeAddr = UInt32(scopePtr.toUIntNative())
    let ns = wasmReadI64(scopeAddr + MON_SCOPE_NS_OFF)
    awaitSignalWord(scopeAddr + MON_SCOPE_SIGNALED_OFF, ns)
    reenterMonitor(scopePtr)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func leaveMonitorThunk(data: CPointer<Unit>, _: Bool): Unit {
    let scopePtr = CPointer<CjwMonitorScope>(data)
    let scopeAddr = UInt32(scopePtr.toUIntNative())
    if (wasmReadU8(scopeAddr + MON_SCOPE_REENTERED_OFF) != 0u8) { return }
    workerSet(WORKER_EXCLUSIVE_DEPTH, workerGet(WORKER_EXCLUSIVE_DEPTH) + 1u32)
    reenterMonitor(scopePtr)
    if (workerGet(WORKER_EXCLUSIVE_DEPTH) > 0u32) { workerSet(WORKER_EXCLUSIVE_DEPTH, workerGet(WORKER_EXCLUSIVE_DEPTH) - 1u32) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func monitorWaitImpl(mutex: UInt32, waitersHeadAddr: UInt32, ns: Int64): UInt8 {
    if (!unsafe { CJ_MCC_MutexCheckStatus(mutex) }) {
        cjwTrapNow()
        return 0u8
    }
    if (ns <= 0i64) { return 0u8 }
    var scope = CjwMonitorScope()
    scope.mutex = mutex
    scope.waitersHeadAddr = waitersHeadAddr
    scope.selfWaiter.next = wasmReadU32(waitersHeadAddr)
    scope.selfWaiter.signaled = 0u32
    scope.depth = UInt64(wasmReadI64(mutex + MTX_DEPTH_OFF))
    scope.ns = ns
    scope.reentered = 0u8
    let scopeAddr = UInt32(unsafe { CPointer<CjwMonitorScope>(inout scope).toUIntNative() })
    wasmWriteU32(waitersHeadAddr, scopeAddr + 8u32)
    wasmWriteI64(mutex + MTX_DEPTH_OFF, 1i64)
    unsafe {
        CJ_MCC_MutexUnlock(mutex)
        cjw_call_with_cleanup(awaitMonitorThunk, CPointer<Unit>(inout scope), leaveMonitorThunk)
    }
    return if (wasmAtomicLoadU32(scopeAddr + 12u32, CJW_MEM_SEQ_CST) != 0u32) { 1u8 } else { 0u8 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_WaitQueueForMonitorInit(ptr: UInt32): Int32 {
    wasmWriteU32(ptr + MON_WAITERS_OFF, 0u32)
    return 0i32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MonitorNotify(ptr: UInt32): Unit {
    monitorNotifyImpl(wasmReadU32(ptr + MON_MUTEX_OFF), ptr + MON_WAITERS_OFF, false)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MonitorNotifyAll(ptr: UInt32): Unit {
    monitorNotifyImpl(wasmReadU32(ptr + MON_MUTEX_OFF), ptr + MON_WAITERS_OFF, true)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MonitorWait(ptr: UInt32, ns: Int64): UInt8 {
    return monitorWaitImpl(wasmReadU32(ptr + MON_MUTEX_OFF), ptr + MON_WAITERS_OFF, ns)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_WaitQueueInit(ptr: UInt32): Int32 {
    wasmWriteU32(ptr + WQ_WAITERS_OFF, 0u32)
    return 0i32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MultiConditionMonitorWait(monitor: UInt32, queue: UInt32, ns: Int64): UInt8 {
    return monitorWaitImpl(wasmReadU32(monitor + MON_MUTEX_OFF), queue + WQ_WAITERS_OFF, ns)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MultiConditionMonitorNotify(monitor: UInt32, queue: UInt32): Unit {
    monitorNotifyImpl(wasmReadU32(monitor + MON_MUTEX_OFF), queue + WQ_WAITERS_OFF, false)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_MultiConditionMonitorNotifyAll(monitor: UInt32, queue: UInt32): Unit {
    monitorNotifyImpl(wasmReadU32(monitor + MON_MUTEX_OFF), queue + WQ_WAITERS_OFF, true)
}

// ---- Future Primitives -------------------------------------------------------
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_FutureInit(ptr: UInt32): Unit {
    wasmAtomicStoreU32(ptr + FUT_DONE_OFF, 0u32, CJW_MEM_SEQ_CST)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_FutureIsComplete(ptr: UInt32): UInt8 {
    return if (wasmAtomicLoadU32(ptr + FUT_DONE_OFF, CJW_MEM_SEQ_CST) != 0u32) { 1u8 } else { 0u8 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_FutureNotifyAll(ptr: UInt32): Unit {
    wasmAtomicStoreU32(ptr + FUT_DONE_OFF, 1u32, CJW_MEM_SEQ_CST)
    unsafe { cjw_notify_word(ptr + FUT_DONE_OFF, 0x7FFFFFFFi32) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_FutureWait(ptr: UInt32, ns: Int64): Unit {
    awaitSignalWord(ptr + FUT_DONE_OFF, ns)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_FutureWait(ptr: UInt32, ns: Int64): Unit {
    awaitSignalWord(ptr + FUT_DONE_OFF, ns)
}

// ---- Cooperative Task Queue & CJThread Spawning (CjWasmThreads.c:695-832) ----
@C
struct CjwTask {
    var next: UInt32 = 0u32
    var execute: UInt32 = 0u32
    var typeInfo: UInt32 = 0u32
    var ctx: CjwExecContext = CjwExecContext()
}


@C
struct CjwTaskScope {
    var taskAddr: UInt32 = 0u32
    var parentDepth: UInt32 = 0u32
    var parentAddr: UInt32 = 0u32
    var parentTop: UInt32 = 0u32 // Offset 12 is published as the parent's root top.
    var parentFiber: UInt32 = 0u32
    var parentSuspension: UInt32 = 0u32
    var parentSync: UInt32 = 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func executeTaskThunk(data: CPointer<Unit>): Unit {
    let sc = unsafe { CPointer<CjwTaskScope>(data).read(0) }
    let t = unsafe { CPointer<CjwTask>(wasmMemPtr(sc.taskAddr)).read(0) }
    let fnPtr = CFunc<(CPointer<UInt8>, UInt32, UInt32) -> Unit>(wasmMemPtr(t.execute))
    var unitSlot: UInt64 = 0u64
    unsafe { fnPtr(CPointer<UInt8>(inout unitSlot), t.ctx.taskRoot, t.typeInfo) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func finishTaskThunk(data: CPointer<Unit>, unwinding: Bool): Unit {
    let sc = unsafe { CPointer<CjwTaskScope>(data).read(0) }
    workerSet(WORKER_ROOT, 0u32)
    let taskPtr = CPointer<CjwTask>(wasmMemPtr(sc.taskAddr))
    let tExc = unsafe { taskPtr.read(0).ctx.inFlightException }
    if (unwinding && sc.parentAddr != 0u32 && tExc != 0u32) {
        wasmWriteU32(sc.parentAddr + CJW_CTX_IN_FLIGHT_EXC_OFF, tExc)
    }
    let unwindExc = if (unwinding) { workerGet(WORKER_UNWIND_EXC) } else { 0u32 }
    unsafe {
        cjw_thread_detach()
        free(CPointer<Unit>(taskPtr))
    }
    if (sc.parentAddr != 0u32) {
        // Detach cleared the worker's JSPI state, but it belongs to the parent frames.
        workerSet(WORKER_ACTIVE_FIBER, sc.parentFiber)
        workerSet(WORKER_HOST_SUSPENSION, sc.parentSuspension)
        workerSet(WORKER_SYNC_FIBER, sc.parentSync)
        workerSet(WORKER_UNWIND_EXC, unwindExc)
        workerSet(WORKER_CONTEXT, sc.parentAddr)
        workerSet(WORKER_ROOT, sc.parentTop)
        wasmWriteU32(sc.parentAddr + CJW_CTX_ROOT_TOP_OFF, unsafe { cjw_root_top_addr() })
        unsafe { cjw_restore_activity(sc.parentDepth) }
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func runTask(taskAddr: UInt32): Unit {
    var scope = CjwTaskScope()
    scope.taskAddr = taskAddr
    scope.parentAddr = workerGet(WORKER_CONTEXT)
    scope.parentTop = workerGet(WORKER_ROOT)
    scope.parentFiber = workerGet(WORKER_ACTIVE_FIBER)
    scope.parentSuspension = workerGet(WORKER_HOST_SUSPENSION)
    scope.parentSync = workerGet(WORKER_SYNC_FIBER)
    let curCtx = workerGet(WORKER_CONTEXT)
    if (curCtx != 0u32) {
        scope.parentDepth = unsafe { cjw_park_activity() }
        wasmWriteU32(
            curCtx + CJW_CTX_ROOT_TOP_OFF,
            UInt32(unsafe { CPointer<CjwTaskScope>(inout scope).toUIntNative() }) + 12u32 // &scope.parentTop
        )
    }
    workerSet(WORKER_ROOT, 0u32)
    // ctx starts at offset 12 in CjwTask (3 * u32)
    attachContext(taskAddr + 12u32, 1u32)
    unsafe { cjw_call_with_cleanup(executeTaskThunk, CPointer<Unit>(inout scope), finishTaskThunk) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_sched_drain_one(): Bool {
    if (WASM_THREADS) { return false }
    let taskAddr = g_readyHead
    if (taskAddr == 0u32 || unsafe { cjw_in_exclusive_scope() }) { return false }
    let nextTask = wasmReadU32(taskAddr)
    g_readyHead = nextTask
    if (nextTask == 0u32) { g_readyTail = 0u32 }
    let _ = unsafe { cjw_context() }
    runTask(taskAddr)
    return true
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func spawnTask(fnAddr: UInt32, arg: UInt32, typeInfo: UInt32): UInt32 {
    let _ = unsafe { cjw_context() }
    let buf = unsafe { calloc(1, sizeOf<CjwTask>()) }
    if (buf.isNull()) { return 0u32 }
    let taskAddr = UInt32(buf.toUIntNative())
    let tp = CPointer<CjwTask>(buf)
    var t = CjwTask()
    t.execute = fnAddr
    t.typeInfo = typeInfo
    t.ctx.taskRoot = arg
    unsafe { tp.write(0, t) }
    lockRegistry()
    registerContext(taskAddr + 12u32)
    let id = unsafe { ctxPtr(taskAddr + 12u32).read(0).id }
    unlockRegistry()
    // Publish the task root before starting the worker. On success the
    // worker owns the allocation and may have already freed it.
    if (!dispatchTask(taskAddr)) {
        lockRegistry()
        unregisterContext(taskAddr + 12u32)
        unlockRegistry()
        unsafe { free(buf) }
        return 0u32
    }
    return id
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_NewCJThread(fnAddr: UInt32, future: UInt32, _: UInt32): UInt32 {
    return spawnTask(fnAddr, future, if (future != 0u32) { wasmReadU32(future) } else { 0u32 })
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_NewCJThreadNoReturn(fnAddr: UInt32, closure: UInt32, _: UInt32, typeInfo: UInt32): UInt32 {
    return spawnTask(fnAddr, closure, typeInfo)
}
