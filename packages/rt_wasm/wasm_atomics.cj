// Pure-Cangjie Wasm32 Hardware Atomics, Direct WASI/libc Seam & Selfhost Runtime Hooks
// Replaces CjWasmSelfhostShim.c (100% pure Cangjie, 0 .c/.cpp files).
//
// Under `--wasm-threads`, `@Intrinsic ptrAtomic*` lowers directly to WebAssembly shared-memory
// atomic instructions (`i32.atomic.*`, `i64.atomic.*`, `atomic.fence`). Under single-threaded
// builds (`wasm32-wasi`, `wasm32-wasip2`, `wasm32-wasip3`, `wasm32-js`), LLVM lowers them to
// zero-overhead plain linear-memory instructions.
package rt_wasm

// ---- Compiler-Built-in Hardware Atomic Intrinsics ----------------------------
@Intrinsic
func ptrAtomicLoad<T>(ptr: CPointer<T>, order: Int32): T where T <: CType
@Intrinsic
func ptrAtomicStore<T>(ptr: CPointer<T>, val: T, order: Int32): Unit where T <: CType
@Intrinsic
func ptrAtomicSwap<T>(ptr: CPointer<T>, val: T, order: Int32): T where T <: CType
@Intrinsic
func ptrAtomicCas<T>(ptr: CPointer<T>, expected: T, desired: T, succ: Int32, fail: Int32): Bool where T <: CType
@Intrinsic
func ptrAtomicFetchAdd<T>(ptr: CPointer<T>, val: T, order: Int32): T where T <: CType
@Intrinsic
func atomicFence(order: Int32): Unit

public const CJW_MEM_RELAXED: Int32 = 0i32
public const CJW_MEM_ACQUIRE: Int32 = 2i32
public const CJW_MEM_RELEASE: Int32 = 3i32
public const CJW_MEM_ACQ_REL: Int32 = 4i32
public const CJW_MEM_SEQ_CST: Int32 = 5i32

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicLoadU32(addr: UInt32, order: Int32): UInt32 {
    unsafe { return ptrAtomicLoad<UInt32>(CPointer<UInt32>(wasmMemPtr(addr)), order) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicStoreU32(addr: UInt32, val: UInt32, order: Int32): Unit {
    unsafe { ptrAtomicStore<UInt32>(CPointer<UInt32>(wasmMemPtr(addr)), val, order) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicSwapU32(addr: UInt32, val: UInt32, order: Int32): UInt32 {
    unsafe { return ptrAtomicSwap<UInt32>(CPointer<UInt32>(wasmMemPtr(addr)), val, order) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicCasU32(addr: UInt32, expected: UInt32, desired: UInt32): Bool {
    unsafe {
        return ptrAtomicCas<UInt32>(
            CPointer<UInt32>(wasmMemPtr(addr)),
            expected,
            desired,
            CJW_MEM_SEQ_CST,
            CJW_MEM_SEQ_CST
        )
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicFetchAddU32(addr: UInt32, delta: UInt32): UInt32 {
    unsafe { return ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(wasmMemPtr(addr)), delta, CJW_MEM_SEQ_CST) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicLoadU64(addr: UInt32, order: Int32): UInt64 {
    unsafe { return ptrAtomicLoad<UInt64>(CPointer<UInt64>(wasmMemPtr(addr)), order) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicStoreU64(addr: UInt32, val: UInt64, order: Int32): Unit {
    unsafe { ptrAtomicStore<UInt64>(CPointer<UInt64>(wasmMemPtr(addr)), val, order) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicCasU64(addr: UInt32, expected: UInt64, desired: UInt64): Bool {
    unsafe {
        return ptrAtomicCas<UInt64>(
            CPointer<UInt64>(wasmMemPtr(addr)),
            expected,
            desired,
            CJW_MEM_SEQ_CST,
            CJW_MEM_SEQ_CST
        )
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func wasmAtomicFenceSeqCst(): Unit {
    unsafe { atomicFence(CJW_MEM_SEQ_CST) }
}

// ---- Direct WASI / libc Primitives (provided by wasi-libc -lc) ---------------
@C
public struct CjwTimespec {
    public var tvSec: Int64 = 0i64
    public var tvNsec: Int32 = 0i32
    public var pad: Int32 = 0i32
}

@When[arch == "wasm32"]
@FastNative
foreign func cjw_monotonic_clock_id(): Int32

@When[arch != "wasm32"]
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func cjw_monotonic_clock_id(): Int32 { return 1i32 }

public const CJW_STDERR_FILENO: Int32 = 2i32
public const CJW_EINTR: Int32 = 27i32 // WASI errno EINTR

@FastNative
foreign func sbrk(increment: IntNative): CPointer<Unit>
@FastNative
foreign func malloc(size: UIntNative): CPointer<Unit>
@FastNative
foreign func aligned_alloc(alignment: UIntNative, size: UIntNative): CPointer<Unit>
@FastNative
foreign func memcpy(dst: CPointer<Unit>, src: CPointer<Unit>, n: UIntNative): CPointer<Unit>
@FastNative
foreign func strlen(s: CPointer<UInt8>): UIntNative
@FastNative
foreign func strcmp(a: CPointer<UInt8>, b: CPointer<UInt8>): Int32
@FastNative
foreign func strncmp(a: CPointer<UInt8>, b: CPointer<UInt8>, n: UIntNative): Int32
@FastNative
foreign func strchr(s: CPointer<UInt8>, c: Int32): CPointer<UInt8>
@FastNative
foreign func strcpy(dst: CPointer<UInt8>, src: CPointer<UInt8>): CPointer<UInt8>
@FastNative
foreign func strcat(dst: CPointer<UInt8>, src: CPointer<UInt8>): CPointer<UInt8>
@FastNative
foreign func getenv(name: CPointer<UInt8>): CPointer<UInt8>
@FastNative
foreign func write(fd: Int32, buf: CPointer<Unit>, count: UIntNative): IntNative
@FastNative
foreign func clock_gettime(clockId: Int32, ts: CPointer<CjwTimespec>): Int32
@FastNative
foreign func clock_nanosleep(clockId: Int32, flags: Int32, req: CPointer<CjwTimespec>, rem: CPointer<CjwTimespec>): Int32
@FastNative
foreign func exit(status: Int32): Unit
@FastNative
foreign func atexit(fnPtr: CFunc<() -> Unit>): Int32

// ---- Pure-Cangjie Linear Memory Grow/Size via wasi-libc `sbrk` ---------------
// `sbrk(0)` executes `memory.size 0; i32.shl 16` directly in wasi-libc.
// `sbrk(pages << 16)` executes `memory.grow 0` and returns `old_pages << 16` (or -1 on OOM).
public var g_customMemGrowFn: CFunc<(UInt32) -> UInt32> = CFunc<(UInt32) -> UInt32>(CPointer<Unit>())
public var g_customMemSizeFn: CFunc<() -> UInt32> = CFunc<() -> UInt32>(CPointer<Unit>())
public var g_hasCustomMemHooks: UInt8 = 0u8

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_set_memory_hooks(growFn: CFunc<(UInt32) -> UInt32>, sizeFn: CFunc<() -> UInt32>): Unit {
    g_customMemGrowFn = growFn
    g_customMemSizeFn = sizeFn
    g_hasCustomMemHooks = 1u8
}

@When[arch == "wasm32"]
@FastNative
foreign func cjw_wasm_memory_size_pages(): UInt32

@When[arch == "wasm32"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func rawMemorySizePages(): UInt32 {
    return unsafe { cjw_wasm_memory_size_pages() }
}

@When[arch != "wasm32"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func rawMemorySizePages(): UInt32 {
    let bytes = UInt64(unsafe { sbrk(0) }.toUIntNative())
    return UInt32(bytes >> 16u64)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_memory_size(): UInt32 {
    if (g_hasCustomMemHooks != 0u8) {
        unsafe { return g_customMemSizeFn() }
    }
    return rawMemorySizePages()
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_memory_grow(pages: UInt32): UInt32 {
    if (g_hasCustomMemHooks != 0u8) {
        unsafe { return g_customMemGrowFn(pages) }
    }
    // wasi-libc sbrk rejects signed-negative increments (pages >= 0x8000 => >= 2 GiB single grow)
    if (pages == 0u32) {
        return unsafe { cjw_selfhost_memory_size() }
    }
    if (pages >= 0x8000u32) {
        return 0xFFFFFFFFu32
    }
    let res = UInt32(unsafe { sbrk(IntNative(pages << 16u32)) }.toUIntNative())
    if (res == 0xFFFFFFFFu32) {
        return 0xFFFFFFFFu32
    }
    return res >> 16u32
}

// ---- Allocation-Free Stderr Diagnostics (`cjw_diag`) -------------------------
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func writeStderrBytes(buf: CPointer<UInt8>, len: UInt32): Unit {
    if (len == 0u32 || buf.isNull()) { return }
    unsafe { let _ = write(CJW_STDERR_FILENO, CPointer<Unit>(buf), UIntNative(len)) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_diag(fmt: CPointer<UInt8>, _: CPointer<Unit>): Unit {
    if (fmt.isNull()) { return }
    let n = UInt32(unsafe { strlen(fmt) })
    writeStderrBytes(fmt, n)
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjwTrapNow(): Unit {
    // Unrecoverable trap on wasm32: exit with integrity/unsupported code or null trap.
    unsafe { _exit(CJW_RC_GC_INTEGRITY) }
}

// ---- Environment & Clock Helpers (replaces CjWasmSelfhostShim.c) -------------
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func envIsOne(name: CPointer<UInt8>): Bool {
    let v = unsafe { getenv(name) }
    if (v.isNull()) { return false }
    return unsafe { v.read(0) } == 49u8 // '1'
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func writeEnvName(dst: CPointer<UInt8>, which: UInt32): Unit {
    unsafe {
        // Common prefix: "CJ_WASM_" (8 bytes)
        dst.write(0, 67u8); dst.write(1, 74u8); dst.write(2, 95u8); dst.write(3, 87u8)
        dst.write(4, 65u8); dst.write(5, 83u8); dst.write(6, 77u8); dst.write(7, 95u8)
        if (which == 0u32) {
            // "GC_EVERY\0"
            dst.write(8, 71u8); dst.write(9, 67u8); dst.write(10, 95u8)
            dst.write(11, 69u8); dst.write(12, 86u8); dst.write(13, 69u8)
            dst.write(14, 82u8); dst.write(15, 89u8); dst.write(16, 0u8)
        } else if (which == 1u32) {
            // "GC_POISON\0"
            dst.write(8, 71u8); dst.write(9, 67u8); dst.write(10, 95u8)
            dst.write(11, 80u8); dst.write(12, 79u8); dst.write(13, 73u8)
            dst.write(14, 83u8); dst.write(15, 79u8); dst.write(16, 78u8); dst.write(17, 0u8)
        } else if (which == 2u32) {
            // "GOGC\0"
            dst.write(8, 71u8); dst.write(9, 79u8); dst.write(10, 71u8)
            dst.write(11, 67u8); dst.write(12, 0u8)
        } else if (which == 3u32) {
            // "HEAP_REDZONE\0"
            dst.write(8, 72u8); dst.write(9, 69u8); dst.write(10, 65u8); dst.write(11, 80u8)
            dst.write(12, 95u8); dst.write(13, 82u8); dst.write(14, 69u8); dst.write(15, 68u8)
            dst.write(16, 90u8); dst.write(17, 79u8); dst.write(18, 78u8); dst.write(19, 69u8)
            dst.write(20, 0u8)
        } else if (which == 4u32) {
            // "GC_STATS\0"
            dst.write(8, 71u8); dst.write(9, 67u8); dst.write(10, 95u8)
            dst.write(11, 83u8); dst.write(12, 84u8); dst.write(13, 65u8)
            dst.write(14, 84u8); dst.write(15, 83u8); dst.write(16, 0u8)
        } else {
            // "GC_VERIFY\0"
            dst.write(8, 71u8); dst.write(9, 67u8); dst.write(10, 95u8)
            dst.write(11, 86u8); dst.write(12, 69u8); dst.write(13, 82u8)
            dst.write(14, 73u8); dst.write(15, 70u8); dst.write(16, 89u8); dst.write(17, 0u8)
        }
    }
}

// ---- Redzone & GC Hook State (replaces CjWasmSelfhostShim.c:66-257) ----------
public const CJW_RZ_BYTES: UInt32 = 16u32
public const CJW_RZ_FILL: UInt8 = 0xC5u8
public const CJW_GC_PHASE_BEGIN: Int32 = 0i32
public const CJW_GC_PHASE_END: Int32 = 1i32

@C
public struct CjwRedzoneEntry {
    public var ptr: UInt32 = 0u32
    public var size: UInt32 = 0u32
    public var cell: UInt32 = 0u32
}

var g_shHeapLive: UInt8 = 0u8
var g_shDiagReady: UInt32 = 0u32
var g_shRedzoneEnabled: UInt8 = 0u8
var g_shRzEntries: UInt32 = 0u32
var g_shRzCount: UInt32 = 0u32
var g_shRzCap: UInt32 = 0u32

var g_gcHookFn: CFunc<(Int32, CPointer<CjwGcStatsAbi>, CPointer<Unit>) -> Unit> =
    CFunc<(Int32, CPointer<CjwGcStatsAbi>, CPointer<Unit>) -> Unit>(CPointer<Unit>())
var g_gcHookArg: CPointer<Unit> = CPointer<Unit>()
var g_hasGcHook: UInt8 = 0u8

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func checkRedzones(): Unit {
    if (g_shRzCount == 0u32 || g_shRzEntries == 0u32) { return }
    unsafe {
        let entries = CPointer<CjwRedzoneEntry>(wasmMemPtr(g_shRzEntries))
        var keep: UInt32 = 0u32
        var i: UInt32 = 0u32
        while (i < g_shRzCount) {
            let r = entries.read(Int64(i))
            if (cjw_heap_is_object(r.ptr) == 0i32) {
                i += 1u32
                continue
            }
            var k = r.size
            while (k < r.cell) {
                if (wasmReadU8(r.ptr + k) != CJW_RZ_FILL) {
                    cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
                    return
                }
                k += 1u32
            }
            entries.write(Int64(keep), r)
            keep += 1u32
            i += 1u32
        }
        g_shRzCount = keep
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func cjwAtExitRedzones(): Unit {
    checkRedzones()
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func cjwAtExitVerify(): Unit {
    var v = CjwHeapVerifyStatsAbi()
    unsafe { cjw_gc_verify_heap(inout v) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func initSelfhostDiagnostics(): Unit {
    if (unsafe { ptrAtomicSwap<UInt32>(CPointer<UInt32>(inout g_shDiagReady), 1u32, CJW_MEM_ACQUIRE) } != 0u32) {
        return
    }
    var nameBuf = VArray<UInt8, $32>(repeat: 0u8)
    let buf = unsafe { CPointer<UInt8>(inout nameBuf) }
    writeEnvName(buf, 3u32) // CJ_WASM_HEAP_REDZONE
    if (envIsOne(buf)) {
        g_shRedzoneEnabled = 1u8
        unsafe { let _ = atexit(cjwAtExitRedzones) }
    }
    writeEnvName(buf, 5u32) // CJ_WASM_GC_VERIFY
    let ver = unsafe { getenv(buf) }
    if (!ver.isNull()) {
        let ch = unsafe { ver.read(0) }
        if (ch >= 49u8 && ch <= 51u8) { // '1'..'3'
            unsafe { let _ = atexit(cjwAtExitVerify) }
        }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_fail(errCode: UInt32, exitCode: Int32): Unit {
    let _ = errCode
    unsafe { _exit(exitCode) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_heap_ready(): Unit {
    if (g_shHeapLive != 0u8) {
        cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_prepare(): Unit {
    if (g_shHeapLive != 0u8) { return }
    unsafe { let _ = cjw_heap_is_object(0u32) }
    g_shHeapLive = 1u8
    initSelfhostDiagnostics()
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_env(which: UInt32): UInt32 {
    var nameBuf = VArray<UInt8, $32>(repeat: 0u8)
    let buf = unsafe { CPointer<UInt8>(inout nameBuf) }
    if (which == 0u32) {
        writeEnvName(buf, 0u32)
        return if (envIsOne(buf)) { 1u32 } else { 0u32 }
    }
    if (which == 1u32) {
        writeEnvName(buf, 1u32)
        if (envIsOne(buf)) { return 1u32 }
        writeEnvName(buf, 3u32)
        return if (envIsOne(buf)) { 1u32 } else { 0u32 }
    }
    if (which == 3u32) {
        initSelfhostDiagnostics()
        return UInt32(g_shRedzoneEnabled)
    }
    // which == 2: CJ_WASM_GOGC
    writeEnvName(buf, 2u32)
    let v = unsafe { getenv(buf) }
    if (v.isNull()) { return 100u32 }
    unsafe {
        let c0 = v.read(0)
        if (c0 == 0u8) { return 100u32 }
        // Check "off\0"
        if (c0 == 111u8 && v.read(1) == 102u8 && v.read(2) == 102u8 && v.read(3) == 0u8) {
            return 0u32
        }
        var idx: Int64 = 0
        var pct: UInt64 = 0u64
        while (true) {
            let ch = v.read(idx)
            if (ch < 48u8 || ch > 57u8) { break }
            if (pct > 0xFFFFFFFFu64) { return 100u32 }
            pct = pct * 10u64 + UInt64(ch - 48u8)
            idx += 1
        }
        if (v.read(idx) == 0u8 && pct <= 0xFFFFFFFFu64) {
            return UInt32(pct)
        }
    }
    return 100u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_now_us(): UInt64 {
    var ts = CjwTimespec()
    let rc = unsafe { clock_gettime(cjw_monotonic_clock_id(), inout ts) }
    if (rc != 0i32) { return 0u64 }
    return UInt64(ts.tvSec) * 1000000u64 + UInt64(ts.tvNsec) / 1000u64
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_alloc_redzone(size: UInt32): UInt32 {
    if (size > 0xFFFFFFFFu32 - CJW_RZ_BYTES) {
        cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
        return 0u32
    }
    if (WASM_THREADS) { unsafe { cjw_heap_lock() } }
    checkRedzones()
    let p = unsafe { cjw_heap_alloc(size + CJW_RZ_BYTES) }
    if (p == 0u32) {
        if (WASM_THREADS) { unsafe { cjw_heap_unlock() } }
        return 0u32
    }
    let cell = unsafe { cjw_heap_object_bytes(p) }
    if (cell > size) {
        wasmFillMem(p + size, CJW_RZ_FILL, cell - size)
    }
    unsafe {
        if (g_shRzCount == g_shRzCap) {
            let nextCap = if (g_shRzCap != 0u32) { g_shRzCap * 2u32 } else { 256u32 }
            let grown = realloc(CPointer<Unit>(wasmMemPtr(g_shRzEntries)), UIntNative(nextCap) * sizeOf<CjwRedzoneEntry>())
            if (grown.isNull()) {
                if (WASM_THREADS) { cjw_heap_unlock() }
                cjwFail(CJW_ERR_OOM, CJW_RC_UNSUPPORTED)
                return 0u32
            }
            g_shRzEntries = UInt32(grown.toUIntNative())
            g_shRzCap = nextCap
        }
        var entry = CjwRedzoneEntry()
        entry.ptr = p
        entry.size = size
        entry.cell = cell
        CPointer<CjwRedzoneEntry>(wasmMemPtr(g_shRzEntries)).write(Int64(g_shRzCount), entry)
        g_shRzCount += 1u32
    }
    if (WASM_THREADS) { unsafe { cjw_heap_unlock() } }
    return p
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_gc_hook(phase: Int32): Unit {
    if (phase == CJW_GC_PHASE_END && g_shRedzoneEnabled != 0u8) {
        checkRedzones()
    }
    if (g_hasGcHook != 0u8) {
        var stats = CjwGcStatsAbi()
        unsafe {
            cjw_gc_get_stats(inout stats)
            g_gcHookFn(phase, inout stats, g_gcHookArg)
        }
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_gc_set_hook(
    hook: CFunc<(Int32, CPointer<CjwGcStatsAbi>, CPointer<Unit>) -> Unit>,
    arg: CPointer<Unit>
): Unit {
    g_gcHookFn = hook
    g_gcHookArg = arg
    g_hasGcHook = if (CPointer<Unit>(hook).isNull()) { 0u8 } else { 1u8 }
}

@C
public struct CjwFinalizeCall {
    public var obj: UInt32 = 0u32
    public var method: UInt32 = 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func invokeFinalizeThunk(data: CPointer<Unit>): Unit {
    let call = unsafe { CPointer<CjwFinalizeCall>(data).read(0) }
    let fnPtr = CFunc<(UInt32, UInt32) -> Unit>(wasmMemPtr(call.method))
    unsafe { fnPtr(call.obj, cjwObjTi(call.obj)) }
}

@C
struct CjwFinalizerRootFrame {
    var prev: UInt32 = 0u32
    var ranges: UInt32 = 0u32
    var nslots: UInt32 = 2u32
    var obj: UInt32 = 0u32
    var savedExc: UInt32 = 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_selfhost_invoke_finalizer(obj: UInt32, method: UInt32): Unit {
    let ctxAddr = unsafe { cjw_context() }
    var savedExc: UInt32 = 0u32
    if (ctxAddr != 0u32) {
        savedExc = wasmReadU32(ctxAddr + CJW_CTX_IN_FLIGHT_EXC_OFF)
        wasmWriteU32(ctxAddr + CJW_CTX_IN_FLIGHT_EXC_OFF, 0u32)
    }
    var rootFrame = CjwFinalizerRootFrame()
    rootFrame.prev = unsafe { cjw_get_root_top() }
    rootFrame.ranges = 0u32
    rootFrame.nslots = 2u32
    rootFrame.obj = obj
    rootFrame.savedExc = savedExc
    unsafe { cjw_set_root_top(UInt32(CPointer<CjwFinalizerRootFrame>(inout rootFrame).toUIntNative())) }
    var call = CjwFinalizeCall()
    call.obj = obj
    call.method = method
    // An exception that ends here must not look like one still unwinding.
    let unwindExc = workerGet(WORKER_UNWIND_EXC)
    let _ = unsafe { cjw_call_catching(invokeFinalizeThunk, CPointer<Unit>(inout call)) }
    workerSet(WORKER_UNWIND_EXC, unwindExc)
    unsafe { cjw_set_root_top(rootFrame.prev) }
    if (ctxAddr != 0u32) {
        wasmWriteU32(ctxAddr + CJW_CTX_IN_FLIGHT_EXC_OFF, rootFrame.savedExc)
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
public func cjw_finalizer_invoke(obj: UInt32): Unit {
    let method = unsafe { cjw_finalizer_of(obj) }
    if (method == 0u32) {
        cjwFail(CJW_ERR_INTEGRITY, CJW_RC_GC_INTEGRITY)
        return
    }
    var call = CjwFinalizeCall()
    call.obj = obj
    call.method = method
    unsafe { invokeFinalizeThunk(CPointer<Unit>(inout call)) }
}
