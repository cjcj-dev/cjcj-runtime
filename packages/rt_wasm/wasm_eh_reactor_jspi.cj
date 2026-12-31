// Pure-Cangjie Wasm32 Exceptions, Cleanup/Catch, Reactor Lifecycle, JSPI Fibers,
// Image Startup, Package Initialization, Runtime Queries & compiler-rt Math Builtins.
// Direct 1:1 port of runtime/src/wasm/{CjWasmRuntime.c:936-1355, CjWasmReactor.c,
// CjWasmJspi.c, CjstartWasm.c, CjWasmCleanup.cpp, CjWasmCatch*.s, CjWasmJspiAsm*.s}
// with 0 .c/.cpp files.
package rt_wasm

public const CJW_RC_EXCEPTION: Int32 = 134i32
public const CJW_RC_PKGINIT: Int32 = 136i32

// =============================================================================
// 1. Exceptions, Cleanup & Catch Boundary
//    (CjWasmRuntime.c:1233-1276, CjWasmCleanup.cpp, CjWasmCatch*.s)
// =============================================================================
var g_ehThrowHook: CFunc<(UInt32) -> Unit> = CFunc<(UInt32) -> Unit>(CPointer<Unit>())
var g_hasEhThrowHook: UInt8 = 0u8

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_set_eh_throw_hook(hook: CFunc<(UInt32) -> Unit>): Unit {
    g_ehThrowHook = hook
    g_hasEhThrowHook = if (CPointer<Unit>(hook).isNull()) { 0u8 } else { 1u8 }
}

@When[arch == "wasm32"]
@FastNative
foreign func cjw_wasm_throw(exception: UInt32): Unit

@When[arch == "wasm32"]
@FastNative
foreign func cjw_wasm_sp(): UInt32

@When[arch == "wasm32"]
@FastNative
foreign func cjw_call_with_cleanup(
    call: CFunc<(CPointer<Unit>) -> Unit>,
    data: CPointer<Unit>,
    cleanup: CFunc<(CPointer<Unit>, Bool) -> Unit>
): Unit

@When[arch == "wasm32"]
@FastNative
foreign func cjw_call_catching(
    call: CFunc<(CPointer<Unit>) -> Unit>,
    data: CPointer<Unit>
): Bool

@When[arch != "wasm32"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func cjw_wasm_throw(_: UInt32): Unit {
    if (workerGet(WORKER_CATCH_DEPTH) == 0u32 && g_abortOnError != 0u8) {
        unsafe { _exit(CJW_RC_EXCEPTION) }
    }
}

@When[arch != "wasm32"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func cjw_wasm_sp(): UInt32 { return 0u32 }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_inflight_exception(): UInt32 {
    return wasmReadU32(unsafe { cjw_context() } + 16u32)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_ThrowException(exception: UInt32): Unit {
    wasmWriteU32(unsafe { cjw_context() } + 16u32, exception)
    workerSet(WORKER_UNWIND_EXC, 1u32)
    if (g_hasEhThrowHook != 0u8) {
        unsafe { g_ehThrowHook(exception) }
    }
    unsafe { cjw_wasm_throw(exception) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_WasmRethrow(): Unit {
    let exc = wasmReadU32(unsafe { cjw_context() } + 16u32)
    workerSet(WORKER_UNWIND_EXC, 1u32)
    if (g_hasEhThrowHook != 0u8) {
        unsafe { g_ehThrowHook(exc) }
    }
    unsafe { cjw_wasm_throw(exc) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetExceptionWrapper(): UInt32 {
    // inFlightException is at byte offset +16 inside CjwExecContext
    return unsafe { cjw_context() } + 16u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_PostThrowException(wrapper: UInt32): UInt32 {
    return if (wrapper != 0u32) { wasmReadU32(wrapper) } else { 0u32 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_BeginCatch(wrapper: UInt32): UInt32 {
    workerSet(WORKER_UNWIND_EXC, 0u32)
    return unsafe { CJ_MCC_PostThrowException(wrapper) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_EndCatch(): Unit {
    workerSet(WORKER_UNWIND_EXC, 0u32)
    wasmWriteU32(unsafe { cjw_context() } + 16u32, 0u32)
}

@When[arch != "wasm32"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_call_with_cleanup(
    call: CFunc<(CPointer<Unit>) -> Unit>,
    data: CPointer<Unit>,
    cleanup: CFunc<(CPointer<Unit>, Bool) -> Unit>
): Unit {
    let prevExc = wasmReadU32(unsafe { cjw_context() } + 16u32)
    workerSet(WORKER_CATCH_DEPTH, workerGet(WORKER_CATCH_DEPTH) + 1u32)
    unsafe { call(data) }
    if (workerGet(WORKER_CATCH_DEPTH) > 0u32) { workerSet(WORKER_CATCH_DEPTH, workerGet(WORKER_CATCH_DEPTH) - 1u32) }
    let nowExc = wasmReadU32(unsafe { cjw_context() } + 16u32)
    let unwinding = (nowExc != 0u32) && (nowExc != prevExc)
    unsafe { cleanup(data, unwinding) }
}

@When[arch != "wasm32"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_call_catching(
    call: CFunc<(CPointer<Unit>) -> Unit>,
    data: CPointer<Unit>
): Bool {
    let ctxSlot = unsafe { cjw_context() } + 16u32
    let saved = wasmReadU32(ctxSlot)
    wasmWriteU32(ctxSlot, 0u32)
    workerSet(WORKER_CATCH_DEPTH, workerGet(WORKER_CATCH_DEPTH) + 1u32)
    unsafe { call(data) }
    if (workerGet(WORKER_CATCH_DEPTH) > 0u32) { workerSet(WORKER_CATCH_DEPTH, workerGet(WORKER_CATCH_DEPTH) - 1u32) }
    let thrown = wasmReadU32(ctxSlot)
    wasmWriteU32(ctxSlot, saved)
    return thrown == 0u32
}

// =============================================================================
// 2. Runtime Queries, Reference, Sleep, Stack Traces & Static Refs
//    (CjWasmRuntime.c:938-1155)
// =============================================================================
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_Sleep(ns: Int64): Unit {
    if (ns <= 0i64) { return }
    if (g_wasip3Active != 0u8) {
        let _ = unsafe { cjw_wasip3_sleep_ns(UInt64(ns)) }
        return
    }
    let depth = unsafe { cjw_park_activity() }
    hostSleep(ns)
    unsafe { cjw_restore_activity(depth) }
}

@When[os == "JS"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func hostSleep(ns: Int64): Unit {
    let _ = jsSleepNs(UInt64(ns))
}

@When[os != "JS"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func hostSleep(ns: Int64): Unit {
    var ts = CjwTimespec()
    ts.tvSec = ns / 1000000000i64
    ts.tvNsec = Int32(ns % 1000000000i64)
    while (unsafe { clock_nanosleep(cjw_monotonic_clock_id(), 0i32, inout ts, inout ts) } == CJW_EINTR) {}
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_SetReferenceMethods(_: UInt32, _: UInt32, _: UInt32): Unit {}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_RegisterImplicitExceptionRaisers(_: UInt32): Unit {}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_ReferenceInvokeFinalize(obj: UInt32): Unit {
    unsafe { cjw_finalizer_invoke(obj) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_ReferenceRuntimeRunning(): UInt8 { return 0u8 }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_ReferenceWaitPending(): UInt32 {
    cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_THREADS)
    return 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_ReferenceNanoTime(): Int64 {
    var ts = CjwTimespec()
    if (unsafe { clock_gettime(cjw_monotonic_clock_id(), inout ts) } != 0i32) { return 0i64 }
    return ts.tvSec * 1000000000i64 + Int64(ts.tvNsec)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetGCTimeUs(): UInt64 {
    return g_gcTimeUs
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_gc_freed_bytes(): UInt64 {
    return g_stats_freedBytesTotal
}

// Keep the original size_t ABI for already compiled clients.
@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
public func CJ_MCC_GetGCFreedSize(): UIntNative {
    return UIntNative(unsafe { cjw_gc_freed_bytes() })
}

@When[arch == "wasm32"]
@FastNative
foreign func cjw_memory_max_pages(): UInt32

@When[arch != "wasm32"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func cjw_memory_max_pages(): UInt32 { return 65535u32 }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetMaxHeapSize(): UIntNative {
    let pages = unsafe { cjw_memory_max_pages() }
    // A 65536-page limit cannot be represented as a wasm32 size_t.
    let limit = if (pages < 65535u32) { pages } else { 65535u32 }
    return UIntNative(limit * CJW_WASM_PAGE)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetCJThreadNumber(): UIntNative {
    var total: UInt32 = 1u32
    unsafe { cjw_thread_counts(UInt32(CPointer<UInt32>(inout total).toUIntNative()), 0u32) }
    return UIntNative(total)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetBlockingCJThreadNumber(): UIntNative {
    var blocked: UInt32 = 0u32
    unsafe { cjw_thread_counts(0u32, UInt32(CPointer<UInt32>(inout blocked).toUIntNative())) }
    return UIntNative(blocked)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_GetNativeThreadNumber(): UIntNative {
    if (!WASM_THREADS) { return 1 }
    return UIntNative(countWorkers())
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_DumpCJHeapData(_: Int32): Bool { return false }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_StartCpuProfiling(): Bool { return false }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_StopCpuProfiling(_: Int32): Bool { return false }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_FillInStackTrace(arrayTypeInfo: UInt32, _: UInt32): UInt32 {
    if (arrayTypeInfo == 0u32) {
        cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_UNSUPPORTED)
        return 0u32
    }
    return unsafe { CJ_MCC_NewArray8(arrayTypeInfo, 0i64, 0i64) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_DecodeStackTrace(_: UInt32, _: Int64, _: Int64, _: Int64, _: UInt32): Unit {
    cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_UNSUPPORTED)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_WriteStaticRef(ref: UInt32, field: UInt32): Unit {
    wasmWriteU32(field, ref)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_ReadStaticRef(field: UInt32): UInt32 {
    return wasmReadU32(field)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_CheckThreadLocalDataOffset(): Unit {}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_StackCheck(): Unit {
    unsafe { cjw_safepoint() }
}

// =============================================================================
// 3. Package Initialization State Machine (CjWasmRuntime.c:1158-1231)
// =============================================================================
public const CJW_PI_EXECUTE: UInt32 = 0u32
public const CJW_PI_READY: UInt32 = 1u32
public const CJW_PI_FAILED: UInt32 = 2u32
public const CJW_PI_REENTRANT: UInt32 = 3u32

const CJW_ST_RUNNING: UInt32 = 1u32
const CJW_ST_DONE: UInt32 = 2u32
const CJW_ST_FAILED: UInt32 = 3u32
const CJW_INIT_SLAB_SLOTS: UInt32 = 64u32
const CJW_INIT_BUCKETS: UInt32 = 64u32

@C
struct CjwInitSlot {
    var pkg: UInt32 = 0u32
    var unit: UInt32 = 0u32
    var phase: UInt32 = 0u32
    var state: UInt32 = 0u32    // offset +12 (atomic)
    var owner: UInt32 = 0u32    // offset +16 (CjwExecContext*)
    var hashNext: UInt32 = 0u32 // offset +20
}

var g_initSlabs: UInt32 = 0u32
var g_initSlabUsed: UInt32 = CJW_INIT_SLAB_SLOTS
var g_initBuckets: UInt32 = 0u32 // [64] UInt32

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func allocInitSlot(): UInt32 {
    if (g_initSlabUsed == CJW_INIT_SLAB_SLOTS) {
        let slotSz = UInt32(unsafe { sizeOf<CjwInitSlot>() })
        let slabBytes = 4u32 + CJW_INIT_SLAB_SLOTS * slotSz
        let buf = unsafe { calloc(1, UIntNative(slabBytes)) }
        if (buf.isNull()) {
            cjwFail(CJW_ERR_OOM, CJW_RC_PKGINIT)
            return 0u32
        }
        let slabAddr = UInt32(buf.toUIntNative())
        wasmWriteU32(slabAddr, g_initSlabs)
        g_initSlabs = slabAddr
        g_initSlabUsed = 0u32
    }
    let slotSz = UInt32(unsafe { sizeOf<CjwInitSlot>() })
    let addr = g_initSlabs + 4u32 + g_initSlabUsed * slotSz
    g_initSlabUsed += 1u32
    return addr
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func findOrCreateInitSlot(pkg: UInt32, unit: UInt32, phase: UInt32): UInt32 {
    if (g_initBuckets == 0u32) {
        let b = unsafe { calloc(UIntNative(CJW_INIT_BUCKETS), 4) }
        if (b.isNull()) {
            cjwFail(CJW_ERR_OOM, CJW_RC_PKGINIT)
            return 0u32
        }
        g_initBuckets = UInt32(b.toUIntNative())
    }
    let h = (pkg * 2654435761u32) ^ (unit * 2246822519u32) ^ phase
    let bucketIdx = (h ^ (h >> 16u32)) & (CJW_INIT_BUCKETS - 1u32)
    let bucketAddr = g_initBuckets + bucketIdx * 4u32
    var s = wasmReadU32(bucketAddr)
    while (s != 0u32) {
        let sv = unsafe { CPointer<CjwInitSlot>(wasmMemPtr(s)).read(0) }
        if (sv.pkg == pkg && sv.unit == unit && sv.phase == phase) {
            return s
        }
        s = sv.hashNext
    }
    let ns = allocInitSlot()
    if (ns == 0u32) { return 0u32 }
    var entry = CjwInitSlot()
    entry.pkg = pkg
    entry.unit = unit
    entry.phase = phase
    entry.state = 0u32
    entry.owner = 0u32
    entry.hashNext = wasmReadU32(bucketAddr)
    unsafe { CPointer<CjwInitSlot>(wasmMemPtr(ns)).write(0, entry) }
    wasmWriteU32(bucketAddr, ns)
    return ns
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_PackageInitBegin(pkg: UInt32, unit: UInt32, phase: UInt32, ownerTokenOut: UInt32): UInt32 {
    if (ownerTokenOut != 0u32) { wasmWriteU32(ownerTokenOut, 0u32) }
    let ctxAddr = unsafe { cjw_context() }
    unsafe { cjw_heap_lock() }
    let slot = findOrCreateInitSlot(pkg, unit, phase)
    if (slot == 0u32) {
        unsafe { cjw_heap_unlock() }
        return CJW_PI_FAILED
    }
    let stateAddr = slot + 12u32
    let st = wasmAtomicLoadU32(stateAddr, CJW_MEM_SEQ_CST)
    if (st == CJW_ST_DONE) {
        unsafe { cjw_heap_unlock() }
        return CJW_PI_READY
    }
    if (st == CJW_ST_FAILED) {
        unsafe { cjw_heap_unlock() }
        return CJW_PI_FAILED
    }
    if (st != CJW_ST_RUNNING) {
        wasmWriteU32(slot + 16u32, ctxAddr) // slot->owner
        wasmAtomicStoreU32(stateAddr, CJW_ST_RUNNING, CJW_MEM_SEQ_CST)
        if (ownerTokenOut != 0u32) { wasmWriteU32(ownerTokenOut, slot) }
        unsafe { cjw_heap_unlock() }
        return CJW_PI_EXECUTE
    }
    if (!WASM_THREADS) {
        unsafe { cjw_heap_unlock() }
        return CJW_PI_REENTRANT
    }
    // Cycle detection across waiting threads
    var c = wasmReadU32(slot + 16u32)
    while (c != 0u32) {
        if (c == ctxAddr) {
            unsafe { cjw_heap_unlock() }
            return CJW_PI_REENTRANT
        }
        let w = wasmReadU32(c + CJW_CTX_WAITING_INIT_OFF)
        c = if (w != 0u32) { wasmReadU32(w + 16u32) } else { 0u32 }
    }
    wasmWriteU32(ctxAddr + CJW_CTX_WAITING_INIT_OFF, slot)
    unsafe { cjw_heap_unlock() }
    while (wasmAtomicLoadU32(stateAddr, CJW_MEM_SEQ_CST) == CJW_ST_RUNNING) {
        let _ = unsafe { cjw_wait_word(stateAddr, CJW_ST_RUNNING, -1i64) }
    }
    unsafe { cjw_heap_lock() }
    wasmWriteU32(ctxAddr + CJW_CTX_WAITING_INIT_OFF, 0u32)
    let finalSt = wasmAtomicLoadU32(stateAddr, CJW_MEM_SEQ_CST)
    unsafe { cjw_heap_unlock() }
    return if (finalSt == CJW_ST_DONE) { CJW_PI_READY } else { CJW_PI_FAILED }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func finishPackageInit(token: UInt32, state: UInt32): Unit {
    if (token == 0u32) { return }
    unsafe { cjw_heap_lock() }
    wasmWriteU32(token + 16u32, 0u32) // owner = NULL
    wasmAtomicStoreU32(token + 12u32, state, CJW_MEM_SEQ_CST)
    unsafe {
        cjw_notify_word(token + 12u32, 0x7FFFFFFFi32)
        cjw_heap_unlock()
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_PackageInitComplete(token: UInt32): Unit {
    finishPackageInit(token, CJW_ST_DONE)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_PackageInitFail(token: UInt32, _: UInt32): Unit {
    finishPackageInit(token, CJW_ST_FAILED)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MCC_PackageInitAbort(_: UInt32, _: UInt32, _: UInt32, _: UInt32): Unit {
    cjwFail(CJW_ERR_UNSUPPORTED, CJW_RC_PKGINIT)
    unsafe { exit(CJW_RC_PKGINIT) }
}

// =============================================================================
// 4. Image Metadata Startup & Process Entry (CjstartWasm.c + CjWasmRuntime.c)
// =============================================================================
public const CJW_CFILE_MAGIC: UInt32 = 0x12345678u32
public const CJW_CFILE_VERSION: UInt32 = 0x80000000u32
public const CJW_CFILE_MAX: UInt32 = 19u32
public const CJW_CFILE_HDR_BYTES: UInt32 = 172u32
const CJW_TBL_GLOBAL_INIT: UInt32 = 1u32
const CJW_TBL_GCROOTS: UInt32 = 6u32
const CJW_TBL_INNER_EXT: UInt32 = 11u32
const CJW_TBL_OUTER_EXT: UInt32 = 12u32
const CJW_TBL_STATIC_GI: UInt32 = 13u32

var g_argc: Int32 = 0i32
var g_argv: UInt32 = 0u32
var g_imageUnitMarker: UInt8 = 0u8
var g_defaultMetadataAddr: UInt32 = 0u32
var g_wasmCtorsHook: CFunc<() -> Unit> = CFunc<() -> Unit>(CPointer<Unit>())
var g_hasWasmCtorsHook: UInt8 = 0u8
var g_cangjieMainHook: CFunc<(Int32, UInt32) -> Unit> = CFunc<(Int32, UInt32) -> Unit>(CPointer<Unit>())
var g_hasCangjieMainHook: UInt8 = 0u8

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_set_default_metadata(addr: UInt32): Unit {
    g_defaultMetadataAddr = addr
}

@When[os == "JS"]
@FastNative
foreign func cjw_linked_metadata(): UInt32

@When[os == "JS"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func defaultMetadataAddr(): UInt32 {
    if (g_defaultMetadataAddr != 0u32) { return g_defaultMetadataAddr }
    return unsafe { cjw_linked_metadata() }
}

@When[os != "JS"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func defaultMetadataAddr(): UInt32 { return g_defaultMetadataAddr }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_set_wasm_ctors_hook(fnPtr: CFunc<() -> Unit>): Unit {
    g_wasmCtorsHook = fnPtr
    g_hasWasmCtorsHook = if (CPointer<Unit>(fnPtr).isNull()) { 0u8 } else { 1u8 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_set_cangjie_main_hook(fnPtr: CFunc<(Int32, UInt32) -> Unit>): Unit {
    g_cangjieMainHook = fnPtr
    g_hasCangjieMainHook = if (CPointer<Unit>(fnPtr).isNull()) { 0u8 } else { 1u8 }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_SetCommandLineArgs(argc: Int32, argv: UInt32): Unit {
    g_argc = argc
    g_argv = argv
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_argc(): Int32 { return g_argc }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_argv(): UInt32 { return g_argv }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_GetCommandLineArgs(): UInt32 { return g_argv }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_CjRuntimeInit(): Unit {
    let _ = unsafe { cjw_context() }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func validMetadataHeader(hdr: UInt32): Bool {
    if (hdr == 0u32 || (hdr & 3u32) != 0u32) { return false }
    let limit = UInt64(wasmMemorySizePages()) << 16u64
    if (UInt64(hdr) + UInt64(CJW_CFILE_HDR_BYTES) > limit) { return false }
    if (wasmReadU32(hdr) != CJW_CFILE_MAGIC || wasmReadU32(hdr + 4u32) != CJW_CFILE_VERSION) {
        return false
    }
    var i: UInt32 = 0u32
    while (i < CJW_CFILE_MAX) {
        let base = hdr + 20u32 + i * 8u32
        let b = wasmReadU32(base)
        let e = wasmReadU32(base + 4u32)
        if ((b == 0u32 && e != 0u32) || e < b || UInt64(e) > limit) { return false }
        if (i == CJW_TBL_GCROOTS || i == CJW_TBL_INNER_EXT || i == CJW_TBL_OUTER_EXT ||
            i == CJW_TBL_STATIC_GI || i == CJW_TBL_GLOBAL_INIT) {
            if (((b | e) & 3u32) != 0u32) { return false }
        }
        i += 1u32
    }
    let initBegin = wasmReadU32(hdr + 20u32 + CJW_TBL_GLOBAL_INIT * 8u32)
    let initEnd = wasmReadU32(hdr + 20u32 + CJW_TBL_GLOBAL_INIT * 8u32 + 4u32)
    var p = initBegin
    while (p < initEnd) {
        if (wasmReadU32(p) == 0u32) { return false }
        p += 4u32
    }
    return true
}

@C
struct CjwImageInit {
    var header: UInt32 = 0u32
    var token: UInt32 = 0u32
    var top: UInt32 = 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func initializeImageThunk(data: CPointer<Unit>): Unit {
    let hdr = unsafe { CPointer<CjwImageInit>(data).read(0).header }
    let rootsBegin = wasmReadU32(hdr + 20u32 + CJW_TBL_GCROOTS * 8u32)
    let rootsEnd = wasmReadU32(hdr + 20u32 + CJW_TBL_GCROOTS * 8u32 + 4u32)
    if (rootsEnd > rootsBegin) {
        unsafe { cjw_static_root_table_register(rootsBegin, (rootsEnd - rootsBegin) >> 2u32) }
    }
    var extIdx = CJW_TBL_INNER_EXT
    while (extIdx <= CJW_TBL_OUTER_EXT) {
        let b = wasmReadU32(hdr + 20u32 + extIdx * 8u32)
        let e = wasmReadU32(hdr + 20u32 + extIdx * 8u32 + 4u32)
        if (e > b) {
            unsafe { CJ_MCC_WasmRegisterExtensionDefs(b, (e - b) >> 2u32) }
        }
        extIdx += 1u32
    }
    let sgiBegin = wasmReadU32(hdr + 20u32 + CJW_TBL_STATIC_GI * 8u32)
    let sgiEnd = wasmReadU32(hdr + 20u32 + CJW_TBL_STATIC_GI * 8u32 + 4u32)
    if (sgiEnd > sgiBegin) {
        unsafe { cjw_init_static_generic_tis(sgiBegin, (sgiEnd - sgiBegin) >> 2u32) }
    }
    let initBegin = wasmReadU32(hdr + 20u32 + CJW_TBL_GLOBAL_INIT * 8u32)
    let initEnd = wasmReadU32(hdr + 20u32 + CJW_TBL_GLOBAL_INIT * 8u32 + 4u32)
    var p = initBegin
    while (p < initEnd) {
        let fnAddr = wasmReadU32(p)
        let fnPtr = CFunc<() -> Unit>(wasmMemPtr(fnAddr))
        unsafe { fnPtr() }
        p += 4u32
    }
    if (hdr == defaultMetadataAddr()) {
        unsafe { cjw_gc_enable() }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func finishImageThunk(data: CPointer<Unit>, unwinding: Bool): Unit {
    let img = unsafe { CPointer<CjwImageInit>(data).read(0) }
    if (unwinding) {
        workerSet(WORKER_ROOT, img.top)
        unsafe { CJ_MCC_PackageInitFail(img.token, 0u32) }
    } else {
        unsafe { CJ_MCC_PackageInitComplete(img.token) }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_initialize_image(address: UInt32): Unit {
    let hdr = if (address != 0u32) { address } else { defaultMetadataAddr() }
    if (hdr == 0u32) {
        // Standalone module without a registered metadata header: prepare heap & enable GC.
        unsafe {
            cjw_selfhost_prepare()
            cjw_gc_enable()
        }
        return
    }
    if (!validMetadataHeader(hdr)) {
        unsafe { cjw_reactor_fail_initialization() }
        cjwTrapNow()
        return
    }
    unsafe { cjw_selfhost_prepare() }
    var image = CjwImageInit()
    image.header = hdr
    image.token = 0u32
    image.top = workerGet(WORKER_ROOT)
    let unitAddr = UInt32(unsafe { CPointer<UInt8>(inout g_imageUnitMarker).toUIntNative() })
    let tokOutAddr = UInt32(unsafe { CPointer<CjwImageInit>(inout image).toUIntNative() }) + 4u32
    let st = unsafe { CJ_MCC_PackageInitBegin(hdr, unitAddr, 0u32, tokOutAddr) }
    if (st == CJW_PI_READY || st == CJW_PI_REENTRANT) { return }
    if (st == CJW_PI_EXECUTE) {
        unsafe { cjw_call_with_cleanup(initializeImageThunk, CPointer<Unit>(inout image), finishImageThunk) }
        return
    }
    unsafe { cjw_reactor_fail_initialization() }
    cjwTrapNow()
}

@When[os == "JS"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func isJsTarget(): Bool { return true }

@When[os != "JS"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func isJsTarget(): Bool { return false }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_PreInitializePackage(address: UInt32): Unit {
    if (isJsTarget() && address == 0u32) {
        unsafe { cjw_initialize_library() }
        return
    }
    unsafe { cjw_initialize_image(address) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func CJ_MRT_CjRuntimeStart(entry: CFunc<() -> Int32>): Unit {
    unsafe { cjw_initialize_image(0u32) }
    let rc = unsafe { entry() }
    if (g_wasip3Active != 0u8 && unsafe { cjw_wasip3_finish_main(rc) }) {
        return
    }
    unsafe { exit(rc) }
}

@FastNative
foreign func cjw_call_main(argc: Int32, argv: UInt32): Unit

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __main_argc_argv(argc: Int32, argv: UInt32): Int32 {
    if (g_hasCangjieMainHook != 0u8) {
        unsafe { g_cangjieMainHook(argc, argv) }
    } else {
        // WASI crt1 supplies argv. The compiler's main initializes the runtime and starts cj_entry$.
        unsafe { cjw_call_main(argc, argv) }
    }
    return 0i32
}

// =============================================================================
// 5. Reactor Lifecycle State Machine (CjWasmReactor.c)
// =============================================================================
const REACTOR_UNINIT: UInt32 = 0u32
const REACTOR_INITIALIZING: UInt32 = 1u32
const REACTOR_READY: UInt32 = 2u32
const REACTOR_FAILED: UInt32 = 3u32
const REACTOR_DISPOSED: UInt32 = 4u32

var g_reactorState: UInt32 = REACTOR_UNINIT
var g_reactorGuestCalls: UInt32 = 0u32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_reactor_state(): UInt32 {
    unsafe { return ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_reactorState), CJW_MEM_SEQ_CST) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_reactor_fail_initialization(): Unit {
    unsafe {
        let _ = ptrAtomicCas<UInt32>(
            CPointer<UInt32>(inout g_reactorState),
            REACTOR_INITIALIZING,
            REACTOR_FAILED,
            CJW_MEM_SEQ_CST,
            CJW_MEM_SEQ_CST
        )
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_reactor_check_ready(): Unit {
    let ctxAddr = unsafe { cjw_host_context() }
    unsafe { cjw_heap_lock() }
    if (unsafe { cjw_reactor_state() } != REACTOR_READY) {
        unsafe {
            cjw_reactor_fail_initialization()
            cjw_heap_unlock()
        }
        cjwTrapNow()
        return
    }
    g_reactorGuestCalls += 1u32
    let depth = unsafe { ctxPtr(ctxAddr).read(0).activeDepth }
    unsafe {
        cjw_restore_activity(depth + 1u32)
        cjw_heap_unlock()
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_reactor_leave(): Unit {
    let ctxAddr = unsafe { cjw_context() }
    unsafe { cjw_heap_lock() }
    let depth = unsafe { ctxPtr(ctxAddr).read(0).activeDepth }
    if (g_reactorGuestCalls == 0u32 || depth == 0u32) {
        unsafe { cjw_heap_unlock() }
        cjwTrapNow()
        return
    }
    unsafe { cjw_restore_activity(depth - 1u32) }
    g_reactorGuestCalls -= 1u32
    unsafe { cjw_heap_unlock() }
}

@C
struct CjwReactorExport {
    var call: CFunc<(CPointer<Unit>) -> Unit> = CFunc<(CPointer<Unit>) -> Unit>(CPointer<Unit>())
    var arg: CPointer<Unit> = CPointer<Unit>()
    var top: UInt32 = 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func invokeExportThunk(data: CPointer<Unit>): Unit {
    let e = unsafe { CPointer<CjwReactorExport>(data).read(0) }
    unsafe { e.call(e.arg) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func leaveExportThunk(data: CPointer<Unit>, unwinding: Bool): Unit {
    if (unwinding) {
        workerSet(WORKER_ROOT, unsafe { CPointer<CjwReactorExport>(data).read(0).top })
    }
    unsafe { cjw_reactor_leave() }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func callReactorExport(call: CFunc<(CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit {
    unsafe { cjw_reactor_check_ready() }
    var e = CjwReactorExport()
    e.call = call
    e.arg = arg
    e.top = workerGet(WORKER_ROOT)
    unsafe { cjw_call_with_cleanup(invokeExportThunk, CPointer<Unit>(inout e), leaveExportThunk) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_reactor_call(call: CFunc<(CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit {
    if (unsafe { cjw_active_fiber() } != 0u32) {
        cjwTrapNow()
        return
    }
    callReactorExport(call, arg)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_reactor_fiber_call(owner: UInt32, call: CFunc<(CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit {
    if (owner == 0u32 || owner != unsafe { cjw_active_fiber() }) {
        cjwTrapNow()
        return
    }
    callReactorExport(call, arg)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_reactor_dispose(): Unit {
    let _ = unsafe { cjw_host_context() }
    unsafe { cjw_heap_lock() }
    while (true) {
        let obs = unsafe { cjw_reactor_state() }
        if (obs == REACTOR_INITIALIZING || g_reactorGuestCalls != 0u32) {
            unsafe { cjw_heap_unlock() }
            cjwTrapNow()
            return
        }
        if (obs == REACTOR_DISPOSED) {
            unsafe { cjw_heap_unlock() }
            return
        }
        if (unsafe {
            ptrAtomicCas<UInt32>(
                CPointer<UInt32>(inout g_reactorState),
                obs,
                REACTOR_DISPOSED,
                CJW_MEM_SEQ_CST,
                CJW_MEM_SEQ_CST
            )
        }) {
            break
        }
    }
    unsafe {
        cjw_handles_dispose()
        cjw_heap_unlock()
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_dispose(): Unit {
    unsafe { cjw_reactor_dispose() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func reactorInitThunk(data: CPointer<Unit>): Unit {
    let runCtors = unsafe { CPointer<UInt8>(data).read(0) }
    if (runCtors != 0u8 && g_hasWasmCtorsHook != 0u8) {
        unsafe { g_wasmCtorsHook() }
    }
    unsafe {
        CJ_MRT_CjRuntimeInit()
        cjw_initialize_image(0u32)
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func reactorFinishInitThunk(_: CPointer<Unit>, unwinding: Bool): Unit {
    if (unwinding) {
        workerSet(WORKER_ROOT, 0u32)
        unsafe { cjw_reactor_fail_initialization() }
    } else {
        let ok = unsafe {
            ptrAtomicCas<UInt32>(
                CPointer<UInt32>(inout g_reactorState),
                REACTOR_INITIALIZING,
                REACTOR_READY,
                CJW_MEM_SEQ_CST,
                CJW_MEM_SEQ_CST
            )
        }
        if (!ok) {
            unsafe { cjw_park() }
            cjwTrapNow()
            return
        }
    }
    unsafe { cjw_park() }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func reactorStart(runCtors: Bool): Unit {
    let ok = unsafe {
        ptrAtomicCas<UInt32>(
            CPointer<UInt32>(inout g_reactorState),
            REACTOR_UNINIT,
            REACTOR_INITIALIZING,
            CJW_MEM_SEQ_CST,
            CJW_MEM_SEQ_CST
        )
    }
    if (!ok) {
        if (unsafe { cjw_reactor_state() } == REACTOR_READY) { return }
        unsafe { cjw_reactor_fail_initialization() }
        cjwTrapNow()
        return
    }
    var flag: UInt8 = if (runCtors) { 1u8 } else { 0u8 }
    unsafe {
        cjw_resume()
        cjw_call_with_cleanup(reactorInitThunk, CPointer<Unit>(inout flag), reactorFinishInitThunk)
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_initialize_library(): Unit { reactorStart(false) }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func _initialize(): Unit { reactorStart(true) }

// =============================================================================
// 6. JSPI Fibers & Suspensions (CjWasmJspi.c + CjWasmJspiAsm*.s)
// =============================================================================
const JSPI_STACK_BYTES: UInt32 = 1u32 << 20u32
const JSPI_GUARD_BYTES: UInt32 = 4096u32
const JSPI_CANARY: UInt32 = 0x434A5350u32 // "CJSP"
const JSPI_FIBER_OFFSET: UInt32 = JSPI_GUARD_BYTES + JSPI_STACK_BYTES

@C
public struct CjwJspiFiber {
    public var hostSP: UInt32 = 0u32        // +0 (trampoline ABI)
    public var parent: UInt32 = 0u32        // +4
    public var host: UInt32 = 0u32          // +8
    public var owner: UInt32 = 0u32         // +12
    public var context: CjwExecContext = CjwExecContext() // +16 (76B -> +16..+91)
    public var prevSyncFiber: UInt32 = 0u32 // +92 (total = 96B, 16B aligned)
}

const FIBER_PREV_SYNC_OFF: UInt32 = 92u32

@C
struct CjwJspiSuspension {
    var next: UInt32 = 0u32
    var rootTop: UInt32 = 0u32
    var hostTop: UInt32 = 0u32
    var inFlightException: UInt32 = 0u32
    var owner: UInt32 = 0u32
    var activeDepth: UInt32 = 0u32
}

// Global list of suspended host calls traced by GC during STW; all mutations
// hold `cjw_heap_lock()`. Active fiber and host suspension are per-worker TLS
// (`WORKER_ACTIVE_FIBER`, `WORKER_HOST_SUSPENSION` in `.tbss.cjw_worker`).
var g_suspendedList: UInt32 = 0u32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_active_fiber(): UInt32 { return workerGet(WORKER_ACTIVE_FIBER) }

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_jspi_stack_limit(): UInt32 {
    let active = workerGet(WORKER_ACTIVE_FIBER)
    if (active == 0u32) { return 0u32 }
    return active - JSPI_STACK_BYTES
}

@When[arch == "wasm32"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func checkFiberStack(fiberAddr: UInt32, sp: UInt32): Unit {
    let slabAddr = fiberAddr - JSPI_FIBER_OFFSET
    let stackStart = slabAddr + JSPI_GUARD_BYTES
    let canary = wasmReadU32(stackStart - 4u32)
    if (fiberAddr != workerGet(WORKER_ACTIVE_FIBER) ||
        sp < stackStart || sp > fiberAddr || (sp & 15u32) != 0u32 ||
        canary != JSPI_CANARY) {
        cjwTrapNow()
    }
}

@When[arch != "wasm32"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func checkFiberStack(fiberAddr: UInt32, sp: UInt32): Unit {
    let slabAddr = fiberAddr - JSPI_FIBER_OFFSET
    let stackStart = slabAddr + JSPI_GUARD_BYTES
    let canary = wasmReadU32(stackStart - 4u32)
    if (fiberAddr != workerGet(WORKER_ACTIVE_FIBER) ||
        (sp != 0u32 && (sp < stackStart || sp > fiberAddr || (sp & 15u32) != 0u32)) ||
        canary != JSPI_CANARY) {
        cjwTrapNow()
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func enterFiberEx(fiberAddr: UInt32, hostSP: UInt32, propagateExc: Bool): Unit {
    let _ = unsafe { cjw_host_context() }
    unsafe { cjw_heap_lock() }
    // Write only header fields (+0..+12) and prevSyncFiber (+92) so
    // fiber->context (+16) mutated by cjw_switch_context is never clobbered.
    let owner = wasmReadU32(fiberAddr + 12u32)
    var exc: UInt32 = 0u32
    if (propagateExc) {
        let cur = unsafe { cjw_context() }
        exc = wasmReadU32(cur + 16u32)
        if (exc != 0u32) {
            wasmWriteU32(cur + 16u32, 0u32)
        }
    }
    let prevSync = workerGet(WORKER_SYNC_FIBER)
    wasmWriteU32(fiberAddr + 0u32, hostSP)
    wasmWriteU32(fiberAddr + 4u32, workerGet(WORKER_ACTIVE_FIBER))
    wasmWriteU32(fiberAddr + FIBER_PREV_SYNC_OFF, prevSync)
    let host = unsafe { cjw_switch_context(owner, false) }
    wasmWriteU32(fiberAddr + 8u32, host)
    if (exc != 0u32) {
        wasmWriteU32(owner + 16u32, exc)
        workerSet(WORKER_UNWIND_EXC, 1u32)
    } else {
        workerSet(WORKER_UNWIND_EXC, 0u32)
    }
    workerSet(WORKER_SYNC_FIBER, 0u32)
    workerSet(WORKER_ACTIVE_FIBER, fiberAddr)
    unsafe { cjw_heap_unlock() }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func enterFiber(fiberAddr: UInt32, hostSP: UInt32): Unit {
    enterFiberEx(fiberAddr, hostSP, false)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_fiber_create(hostSP: UInt32): UInt32 {
    let totalBytes = JSPI_FIBER_OFFSET + UInt32(unsafe { sizeOf<CjwJspiFiber>() })
    let alignedTotal = (totalBytes + 15u32) & (!15u32)
    let slab = unsafe { aligned_alloc(16, UIntNative(alignedTotal)) }
    if (slab.isNull()) {
        cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
        unsafe { exit(CJW_RC_UNSUPPORTED) }
        return 0u32
    }
    let slabAddr = UInt32(slab.toUIntNative())
    wasmWriteU32(slabAddr + JSPI_GUARD_BYTES - 4u32, JSPI_CANARY)
    let fiberAddr = slabAddr + JSPI_FIBER_OFFSET
    var f = CjwJspiFiber()
    f.owner = fiberAddr + 16u32 // &fiber->context
    unsafe { CPointer<CjwJspiFiber>(wasmMemPtr(fiberAddr)).write(0, f) }
    enterFiber(fiberAddr, hostSP)
    return fiberAddr
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_fiber_suspend(fiberAddr: UInt32, sp: UInt32): UInt32 {
    checkFiberStack(fiberAddr, sp)
    unsafe { cjw_heap_lock() }
    let hostSP = wasmReadU32(fiberAddr + 0u32)
    let parent = wasmReadU32(fiberAddr + 4u32)
    let host = wasmReadU32(fiberAddr + 8u32)
    let owner = unsafe { cjw_switch_context(host, false) }
    wasmWriteU32(fiberAddr + 12u32, owner)
    workerSet(WORKER_ACTIVE_FIBER, parent)
    workerSet(WORKER_SYNC_FIBER, fiberAddr)
    workerSet(WORKER_UNWIND_EXC, 0u32)
    unsafe { cjw_heap_unlock() }
    return hostSP
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_fiber_resume(fiberAddr: UInt32, hostSP: UInt32): Unit {
    enterFiberEx(fiberAddr, hostSP, false)
}

// Synchronous Cangjie throw from importFn sets WORKER_UNWIND_EXC while
// WORKER_SYNC_FIBER still identifies this fiber, with the same owner/stack:
// restore savedHostSP (discarding importFn's Wasm frame) and propagate the
// unwinding exception. On synchronous JS throws (curSP == savedHostSP) or
// asynchronous JSPI Promise rejections, adopt curSP and do NOT steal any
// unrelated host inFlightException.
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_fiber_resume_unwind(fiberAddr: UInt32, curSP: UInt32, savedHostSP: UInt32): Unit {
    let _ = unsafe { cjw_host_context() }
    unsafe { cjw_heap_lock() }
    let parent = wasmReadU32(fiberAddr + 4u32)
    let host = wasmReadU32(fiberAddr + 8u32)
    let curCtx = unsafe { cjw_context() }
    let syncMatched = workerGet(WORKER_SYNC_FIBER) == fiberAddr
    let unwindingExc = workerGet(WORKER_UNWIND_EXC) != 0u32
    workerSet(WORKER_SYNC_FIBER, 0u32)
    workerSet(WORKER_UNWIND_EXC, 0u32)
    let sameOwner = (workerGet(WORKER_ACTIVE_FIBER) == parent) && (curCtx == host)
    let inSameStack = if (parent != 0u32) {
        let stackStart = parent - JSPI_STACK_BYTES
        curSP >= stackStart && curSP <= savedHostSP && savedHostSP <= parent
    } else {
        curSP <= savedHostSP
    }
    let isSyncCangjieThrow = syncMatched && unwindingExc && sameOwner && inSameStack
    let hostSP = if (isSyncCangjieThrow) { savedHostSP } else { curSP }
    unsafe { cjw_heap_unlock() }
    enterFiberEx(fiberAddr, hostSP, isSyncCangjieThrow)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func destroyFiberEx(fiberAddr: UInt32, sp: UInt32, propagateExc: Bool): Unit {
    workerSet(WORKER_ROOT, 0u32)
    checkFiberStack(fiberAddr, sp)
    unsafe { cjw_heap_lock() }
    let parent = wasmReadU32(fiberAddr + 4u32)
    let host = wasmReadU32(fiberAddr + 8u32)
    let prevSync = wasmReadU32(fiberAddr + FIBER_PREV_SYNC_OFF)
    let exc = if (propagateExc) { wasmReadU32(unsafe { cjw_context() } + 16u32) } else { 0u32 }
    let _ = unsafe { cjw_switch_context(host, true) }
    if (exc != 0u32) {
        wasmWriteU32(host + 16u32, exc)
        workerSet(WORKER_SYNC_FIBER, prevSync)
        workerSet(WORKER_UNWIND_EXC, 1u32)
    } else {
        workerSet(WORKER_SYNC_FIBER, 0u32)
        workerSet(WORKER_UNWIND_EXC, 0u32)
    }
    workerSet(WORKER_ACTIVE_FIBER, parent)
    unsafe {
        cjw_heap_unlock()
        free(CPointer<Unit>(wasmMemPtr(fiberAddr - JSPI_FIBER_OFFSET)))
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_fiber_destroy(fiberAddr: UInt32, sp: UInt32): Unit {
    destroyFiberEx(fiberAddr, sp, false)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_fiber_destroy_unwind(fiberAddr: UInt32, sp: UInt32): Unit {
    destroyFiberEx(fiberAddr, sp, true)
}

@When[arch == "wasm32"]
@FastNative
foreign func cjw_jspi_entry(body: CFunc<(UInt32, CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit

@When[arch == "wasm32"]
@FastNative
foreign func cjw_fiber_import(fiber: UInt32, importFn: CFunc<(CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit

@When[arch != "wasm32"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_jspi_entry(body: CFunc<(UInt32, CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit {
    let fiber = unsafe { cjw_fiber_create(0u32) }
    if (fiber == 0u32) { return }
    unsafe {
        body(fiber, arg)
        cjw_fiber_destroy(fiber, 0u32)
    }
}

@When[arch != "wasm32"]
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_fiber_import(fiber: UInt32, importFn: CFunc<(CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit {
    let _ = unsafe { cjw_fiber_suspend(fiber, 0u32) }
    unsafe {
        importFn(arg)
        cjw_fiber_resume(fiber, 0u32)
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_jspi_fiber_call(owner: UInt32, importFn: CFunc<(CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit {
    if (owner == 0u32 || owner != workerGet(WORKER_ACTIVE_FIBER)) {
        cjwTrapNow()
        return
    }
    unsafe { cjw_fiber_import(owner, importFn, arg) }
}

@C
struct CjwSuspendedCall {
    var record: CjwJspiSuspension = CjwJspiSuspension()
    var importFn: CFunc<(CPointer<Unit>) -> Unit> = CFunc<(CPointer<Unit>) -> Unit>(CPointer<Unit>())
    var arg: CPointer<Unit> = CPointer<Unit>()
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiEnterSuspend(recAddr: UInt32): Unit {
    unsafe { cjw_heap_lock() }
    let ctxAddr = unsafe { cjw_context() }
    workerSet(WORKER_HOST_SUSPENSION, recAddr)
    workerSet(WORKER_SYNC_FIBER, 0u32)
    workerSet(WORKER_UNWIND_EXC, 0u32)
    let rp = CPointer<CjwJspiSuspension>(wasmMemPtr(recAddr))
    var rv = CjwJspiSuspension()
    rv.owner = ctxAddr
    rv.rootTop = workerGet(WORKER_ROOT)
    rv.inFlightException = wasmReadU32(ctxAddr + CJW_CTX_IN_FLIGHT_EXC_OFF)
    rv.next = g_suspendedList
    g_suspendedList = recAddr
    workerSet(WORKER_ROOT, 0u32)
    wasmWriteU32(ctxAddr + CJW_CTX_IN_FLIGHT_EXC_OFF, 0u32)
    rv.activeDepth = unsafe { cjw_park_activity() }
    rv.hostTop = unsafe { cjw_enter_host(recAddr + 4u32) } // &record->rootTop
    unsafe {
        rp.write(0, rv)
        cjw_heap_unlock()
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiExitSuspend(recAddr: UInt32): Unit {
    unsafe { cjw_heap_lock() }
    let rp = CPointer<CjwJspiSuspension>(wasmMemPtr(recAddr))
    let rv = unsafe { rp.read(0) }
    var prev: UInt32 = 0u32
    var cur = g_suspendedList
    while (cur != 0u32 && cur != recAddr) {
        prev = cur
        cur = wasmReadU32(cur)
    }
    if (cur == 0u32 || workerGet(WORKER_HOST_SUSPENSION) != recAddr) {
        unsafe { cjw_heap_unlock() }
        cjwTrapNow()
        return
    }
    if (rv.hostTop != 0u32) {
        unsafe { cjw_leave_host(rv.owner, rv.hostTop) }
    }
    if (unsafe { cjw_context() } != rv.owner) {
        unsafe { cjw_heap_unlock() }
        cjwTrapNow()
        return
    }
    unsafe { cjw_restore_activity(rv.activeDepth) }
    if (prev == 0u32) {
        g_suspendedList = rv.next
    } else {
        wasmWriteU32(prev, rv.next)
    }
    workerSet(WORKER_ROOT, rv.rootTop)
    if (wasmReadU32(rv.owner + CJW_CTX_IN_FLIGHT_EXC_OFF) == 0u32) {
        wasmWriteU32(rv.owner + CJW_CTX_IN_FLIGHT_EXC_OFF, rv.inFlightException)
    }
    unsafe { rp.write(0, CjwJspiSuspension()) }
    workerSet(WORKER_HOST_SUSPENSION, 0u32)
    unsafe { cjw_heap_unlock() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func invokeImportThunk(data: CPointer<Unit>): Unit {
    let sc = unsafe { CPointer<CjwSuspendedCall>(data).read(0) }
    unsafe { sc.importFn(sc.arg) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func finishImportThunk(data: CPointer<Unit>, _: Bool): Unit {
    jspiExitSuspend(UInt32(data.toUIntNative()))
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_jspi_call(importFn: CFunc<(CPointer<Unit>) -> Unit>, arg: CPointer<Unit>): Unit {
    if (workerGet(WORKER_ACTIVE_FIBER) != 0u32 || workerGet(WORKER_HOST_SUSPENSION) != 0u32) {
        cjwTrapNow()
        return
    }
    var call = CjwSuspendedCall()
    call.importFn = importFn
    call.arg = arg
    let recAddr = UInt32(unsafe { CPointer<CjwSuspendedCall>(inout call).toUIntNative() })
    jspiEnterSuspend(recAddr)
    unsafe { cjw_call_with_cleanup(invokeImportThunk, CPointer<Unit>(inout call), finishImportThunk) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_trace_suspended(
    chain: CFunc<(UInt32) -> Unit>,
    root: CFunc<(UInt32, UInt32) -> Unit>
): Unit {
    var p = g_suspendedList
    while (p != 0u32) {
        let sv = unsafe { CPointer<CjwJspiSuspension>(wasmMemPtr(p)).read(0) }
        let top = if (sv.hostTop != 0u32) { wasmReadU32(sv.hostTop) } else { sv.rootTop }
        if (top != 0u32) {
            unsafe { chain(top) }
        }
        // inFlightException @ +12
        unsafe { root(sv.inFlightException, p + 12u32) }
        p = sv.next
    }
}

// =============================================================================
// 7. compiler-rt Math Builtins (CjWasmRuntime.c:1066-1145, 1320-1355)
//    Exact wasm32 ABI verified against Clang IR.
// =============================================================================
@C
public struct CjwU128 {
    public var lo: UInt64 = 0u64
    public var hi: UInt64 = 0u64
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __multi3(alo: UInt64, ahi: UInt64, blo: UInt64, bhi: UInt64): CjwU128 {
    let a0 = alo & 0xFFFFFFFFu64
    let a1 = alo >> 32u64
    let b0 = blo & 0xFFFFFFFFu64
    let b1 = blo >> 32u64
    let p00 = a0 * b0
    let p01 = a0 * b1
    let p10 = a1 * b0
    let p11 = a1 * b1
    let mid = (p00 >> 32u64) + (p01 & 0xFFFFFFFFu64) + (p10 & 0xFFFFFFFFu64)
    var r = CjwU128()
    r.lo = (mid << 32u64) | (p00 & 0xFFFFFFFFu64)
    r.hi = p11 + (p01 >> 32u64) + (p10 >> 32u64) + (mid >> 32u64) + alo * bhi + ahi * blo
    return r
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func negU128(lo: UInt64, hi: UInt64): CjwU128 {
    var r = CjwU128()
    let nlo = 0u64 - lo
    let borrow = if (lo != 0u64) { 1u64 } else { 0u64 }
    r.lo = nlo
    r.hi = (0u64 - hi) - borrow
    return r
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __muloti4(alo: UInt64, ahi: UInt64, blo: UInt64, bhi: UInt64, overflowOut: CPointer<Int32>): CjwU128 {
    let aNeg = (ahi >> 63u64) != 0u64
    let bNeg = (bhi >> 63u64) != 0u64
    let ua = if (aNeg) { negU128(alo, ahi) } else {
        var t = CjwU128(); t.lo = alo; t.hi = ahi; t
    }
    let ub = if (bNeg) { negU128(blo, bhi) } else {
        var t = CjwU128(); t.lo = blo; t.hi = bhi; t
    }
    let prod = unsafe { __multi3(ua.lo, ua.hi, ub.lo, ub.hi) }
    // Compute unsigned overflow check:
    // Both high limbs non-zero OR high limb * low limb overflows 64 bits OR carry into bit 128.
    let ah = ua.hi
    let al = ua.lo
    let bh = ub.hi
    let bl = ub.lo
    var ov = (ah != 0u64) && (bh != 0u64)
    if (!ov && ah != 0u64) {
        let p = unsafe { __multi3(ah, 0u64, bl, 0u64) }
        if (p.hi != 0u64) { ov = true }
    }
    if (!ov && bh != 0u64) {
        let p = unsafe { __multi3(bh, 0u64, al, 0u64) }
        if (p.hi != 0u64) { ov = true }
    }
    let lowProd = unsafe { __multi3(al, 0u64, bl, 0u64) }
    let crossLo = ah * bl + bh * al
    let magHi = lowProd.hi + crossLo
    if (magHi < lowProd.hi) { ov = true }
    let sameSign = aNeg == bNeg
    if (!ov) {
        if (sameSign) {
            if ((magHi >> 63u64) != 0u64) { ov = true }
        } else {
            if (magHi > 0x8000000000000000u64 || (magHi == 0x8000000000000000u64 && lowProd.lo != 0u64)) {
                ov = true
            }
        }
    }
    if (!overflowOut.isNull()) {
        unsafe { overflowOut.write(0, if (ov) { 1i32 } else { 0i32 }) }
    }
    let res = unsafe { __multi3(alo, ahi, blo, bhi) }
    let _ = prod
    return res
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __extendhfsf2(h: UInt32): Float32 {
    let sign = (h & 0x8000u32) << 16u32
    let exp = (h >> 10u32) & 0x1Fu32
    var mant = h & 0x3FFu32
    var bits: UInt32 = 0u32
    if (exp == 0u32) {
        if (mant == 0u32) {
            bits = sign
        } else {
            var e: Int32 = -1i32
            while ((mant & 0x400u32) == 0u32) {
                e += 1i32
                mant <<= 1u32
            }
            bits = sign | (UInt32(127i32 - 15i32 - e) << 23u32) | ((mant & 0x3FFu32) << 13u32)
        }
    } else if (exp == 0x1Fu32) {
        bits = sign | 0x7F800000u32 | (mant << 13u32)
    } else {
        bits = sign | ((exp + 127u32 - 15u32) << 23u32) | (mant << 13u32)
    }
    var tmp = bits
    return unsafe { CPointer<Float32>(CPointer<Unit>(inout tmp)).read(0) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __truncsfhf2(f: Float32): UInt32 {
    var tmp = f
    let x = unsafe { CPointer<UInt32>(CPointer<Unit>(inout tmp)).read(0) }
    let sign = (x >> 16u32) & 0x8000u32
    let absx = x & 0x7FFFFFFFu32
    if (absx >= 0x7F800000u32) {
        let payload = if (absx > 0x7F800000u32) { 0x200u32 | ((absx >> 13u32) & 0x3FFu32) } else { 0u32 }
        return sign | 0x7C00u32 | payload
    }
    if (absx >= 0x477FF000u32) { return sign | 0x7C00u32 }
    if (absx < 0x38800000u32) {
        if (absx < 0x33000000u32) { return sign }
        let m = (absx & 0x7FFFFFu32) | 0x800000u32
        let shift = 126u32 - (absx >> 23u32)
        var half = m >> shift
        let rem = m & ((1u32 << shift) - 1u32)
        let mid = 1u32 << (shift - 1u32)
        if (rem > mid || (rem == mid && (half & 1u32) != 0u32)) { half += 1u32 }
        return sign | half
    }
    var half = (absx >> 13u32) - ((127u32 - 15u32) << 10u32)
    let rem = absx & 0x1FFFu32
    if (rem > 0x1000u32 || (rem == 0x1000u32 && (half & 1u32) != 0u32)) { half += 1u32 }
    return sign | half
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func __truncdfhf2(a: Float64): UInt16 {
    var tmp = a
    let b = unsafe { CPointer<UInt64>(CPointer<Unit>(inout tmp)).read(0) }
    let sign = UInt16((b >> 48u64) & 0x8000u64)
    let exp = Int32((b >> 52u64) & 0x7FFu64)
    var mant = b & 0x000FFFFFFFFFFFFFu64
    if (exp == 0x7FFi32) {
        return if (mant != 0u64) {
            sign | 0x7E00u16 | UInt16((mant >> 42u64) & 0x1FFu64)
        } else {
            sign | 0x7C00u16
        }
    }
    let e = exp - 1023i32 + 15i32
    if (e >= 0x1Fi32) { return sign | 0x7C00u16 }
    var half: UInt64 = 0u64
    var rem: UInt64 = 0u64
    var mid: UInt64 = 0u64
    if (e <= 0i32) {
        if (e < -10i32) { return sign }
        mant |= 1u64 << 52u64
        let shift = UInt64(43i32 - e)
        half = mant >> shift
        rem = mant & ((1u64 << shift) - 1u64)
        mid = 1u64 << (shift - 1u64)
    } else {
        half = (UInt64(e) << 10u64) | (mant >> 42u64)
        rem = mant & ((1u64 << 42u64) - 1u64)
        mid = 1u64 << 41u64
    }
    if (rem > mid || (rem == mid && (half & 1u64) != 0u64)) { half += 1u64 }
    return sign | UInt16(half)
}
