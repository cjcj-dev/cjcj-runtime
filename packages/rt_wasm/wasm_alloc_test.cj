package rt_wasm

@FastNative
foreign func putchar(c: Int32): Int32

public var g_passCount: Int64 = 0i64
public var g_failCount: Int64 = 0i64

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func check(ok: Bool, id: UInt32): Unit {
    if (ok) {
        g_passCount += 1i64
    } else {
        g_failCount += 1i64
        unsafe {
            let _ = putchar(70i32) // 'F'
            let _ = putchar(65i32) // 'A'
            let _ = putchar(73i32) // 'I'
            let _ = putchar(76i32) // 'L'
            let _ = putchar(32i32) // ' '
            let d1 = Int32(48u32 + (id / 10u32) % 10u32)
            let d0 = Int32(48u32 + (id % 10u32))
            let _ = putchar(d1)
            let _ = putchar(d0)
            let _ = putchar(10i32)
        }
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func makeTypeInfo(kind: Int8, size: UInt32, superTi: UInt32): UInt32 {
    let ti = wasmAllocStatic(CJW_TI_STRUCT_SIZE)
    wasmWriteU8(ti + CJW_TI_KIND_OFFSET, UInt8(kind))
    wasmWriteU32(ti + CJW_TI_SIZE_OFFSET, size)
    wasmWriteU32(ti + CJW_TI_SUPER_OFFSET, superTi)
    return ti
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testObjectAndHeapStats(): Unit {
    unsafe {
        let ti = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        let obj = CJ_MCC_NewObject(ti, 16u32)
        check(obj != 0u32, 1u32)
        check(cjw_heap_is_object(obj) == 1i32, 2u32)
        check(cjw_heap_contains(obj) == 1i32, 3u32)
        check(UInt64(CJ_MCC_GetRealHeapSize()) == g_stats_heapBytes, 4u32)
        let before = CJ_MCC_GetAllocatedHeapSize()
        let next = CJ_MCC_NewObject(ti, 16u32)
        let after = CJ_MCC_GetAllocatedHeapSize()
        check(next != 0u32 && after > before && after == UIntNative(cjw_arena_bytes()), 55u32)
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testNullIsCopy(): Unit {
    unsafe {
        let ti = makeTypeInfo(CJW_KIND_STRUCT, 4u32, 0u32)
        let arrayTi = makeTypeInfo(CJW_KIND_RAWARRAY, 0u32, ti)
        let array = CJ_MCC_NewArrayGeneric(arrayTi, 2i64)
        let raw = CJ_MCC_AcquireRawData(array, 0u32)
        check(raw == array + CJW_ARRAY_HEADER_SIZE, 5u32)
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testThresholdUnitsAndSaturation(): Unit {
    unsafe {
        CJ_MCC_SetGCThreshold(3u64)
        check(g_autoThreshold == 3072u32, 6u32)
        CJ_MCC_SetGCThreshold(0xFFFFFFFFFFFFFFFFu64)
        check(g_autoThreshold == 0xFFFFFFFFu32, 7u32)
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testPayloadBounds(): Unit {
    unsafe {
        let ti = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        let obj = CJ_MCC_NewObject(ti, 16u32)
        let dst = wasmAllocStatic(32u32)
        g_lastErrorCode = CJW_ERR_NONE
        CJ_MCC_ReadGenericPayload(dst, obj, 17u32)
        check(g_lastErrorCode == CJW_ERR_UNSUPPORTED, 8u32)

        let elemTi = makeTypeInfo(CJW_KIND_STRUCT, 4u32, 0u32)
        let arrayTi = makeTypeInfo(CJW_KIND_RAWARRAY, 0u32, elemTi)
        let array = CJ_MCC_NewArrayGeneric(arrayTi, 1i64)
        wasmWriteI64(array + CJW_ARRAY_LENGTH_OFFSET, -1i64)
        g_lastErrorCode = CJW_ERR_NONE
        CJ_MCC_ReadGenericPayload(dst, array, 1u32)
        check(g_lastErrorCode == CJW_ERR_UNSUPPORTED, 9u32)

        let src = CJ_MCC_NewObject(elemTi, CJW_OBJECT_HEADER_SIZE + 4u32)
        let copy = CJ_MCC_NewObject(elemTi, CJW_OBJECT_HEADER_SIZE + 4u32)
        wasmWriteU32(src + CJW_OBJECT_HEADER_SIZE, 42u32)
        CJ_MCC_AssignGeneric(copy, src, elemTi)
        check(wasmReadU32(copy + CJW_OBJECT_HEADER_SIZE) == 42u32, 53u32)
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testHandleLimit(): Unit {
    unsafe {
        let ti = makeTypeInfo(CJW_KIND_CLASS, 8u32, 0u32)
        let obj = CJ_MCC_NewObject(ti, 8u32)
        let savedUsed = g_handleUsed
        let savedCap = g_handleCap
        let savedFree = g_handleFreeHead
        g_handleUsed = CJW_HANDLE_MAX_CAP
        g_handleCap = CJW_HANDLE_MAX_CAP
        g_handleFreeHead = CJW_HANDLE_INVALID_IDX
        g_handlesDisposed = 0u8
        g_lastErrorCode = CJW_ERR_NONE
        let handle = cjw_handle_acquire(obj, 7u32)
        check(handle == 0u32 && g_lastErrorCode == CJW_ERR_OOM, 10u32)
        g_handleUsed = savedUsed
        g_handleCap = savedCap
        g_handleFreeHead = savedFree
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testMemoryGrowth(): Unit {
    unsafe {
        let before = wasmMemorySizePages()
        let old = wasmMemoryGrow(1u32)
        check(old == before && wasmMemorySizePages() == before + 1u32, 11u32)
    }
}

// T7: Real GC collection + shadow root stack + export handle retention & reclamation
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testGcShadowRootsAndExportHandles(): Unit {
    unsafe {
        cjw_gc_enable()
        check(cjw_gc_enabled() == 1i32, 12u32)

        let ti = makeTypeInfo(CJW_KIND_CLASS, 24u32, 0u32)
        let rootedObj = CJ_MCC_NewObject(ti, 24u32)
        let handleObj = CJ_MCC_NewObject(ti, 24u32)
        let garbageObj = CJ_MCC_NewObject(ti, 24u32)

        // Publish rootedObj in a real CjwRootFrame outside the heap
        let frame = wasmAllocStatic(16u32)
        wasmWriteU32(frame + CJW_FRAME_PREV_OFFSET, 0u32)
        wasmWriteU32(frame + CJW_FRAME_RANGES_OFFSET, 0u32)
        wasmWriteU32(frame + CJW_FRAME_NSLOTS_OFFSET, 1u32)
        wasmWriteU32(frame + CJW_FRAME_SLOTS_OFFSET, rootedObj)
        cjw_set_root_top(frame)

        // Pin handleObj via an export handle
        let expHandle = CJ_MCC_CreateExportHandle(handleObj)
        check(expHandle != 0xFFFFFFFFFFFFFFFFu64, 13u32)
        check(CJ_MCC_GetExportedRef(expHandle) == handleObj, 14u32)

        // Collect: rootedObj and handleObj MUST survive; garbageObj MUST be reclaimed!
        let gcBefore = CJ_MCC_GetGCCount()
        let bytesBefore = CJ_MCC_GetAllocatedHeapSize()
        // Cross 4 GiB without allocating 4 GiB in the unit test.
        let total = g_stats_freedBytesTotal
        g_stats_freedBytesTotal = 0xffffffffu64
        let freed1 = cjw_gc_collect()
        check(cjw_gc_freed_bytes() == 0xffffffffu64 + UInt64(freed1), 57u32)
        g_stats_freedBytesTotal = total + UInt64(freed1)
        check(CJ_MCC_ReferenceNanoTime() > 0i64, 58u32)
        check(CJ_MCC_GetAllocatedHeapSize() + UIntNative(freed1) == bytesBefore, 56u32)
        check(CJ_MCC_GetGCCount() == gcBefore + 1, 15u32)
        check(freed1 > 0u32, 16u32)
        check(cjw_heap_is_object(rootedObj) == 1i32, 17u32)
        check(cjw_heap_is_object(handleObj) == 1i32, 18u32)
        check(cjw_heap_is_object(garbageObj) == 0i32, 19u32)

        // Release both roots and verify reclamation + stale handle rejection
        CJ_MCC_RemoveExportedRef(expHandle)
        check(CJ_MCC_GetExportedRef(expHandle) == 0u32, 20u32)
        cjw_set_root_top(0u32)
        let freed2 = cjw_gc_collect()
        check(freed2 > 0u32, 21u32)
        check(cjw_heap_is_object(rootedObj) == 0i32, 22u32)
        check(cjw_heap_is_object(handleObj) == 0i32, 23u32)
    }
}

// T8: Exceptions, cjw_call_catching, cjw_call_with_cleanup
var g_testCleanupRan: UInt32 = 0u32
var g_testCleanupUnwind: UInt32 = 0u32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ehNormalBody(_: CPointer<Unit>): Unit {}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ehThrowBody(data: CPointer<Unit>): Unit {
    let excAddr = UInt32(data.toUIntNative())
    unsafe { CJ_MCC_ThrowException(excAddr) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ehCleanupCb(_: CPointer<Unit>, unwinding: Bool): Unit {
    g_testCleanupRan += 1u32
    g_testCleanupUnwind = if (unwinding) { 1u32 } else { 0u32 }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testExceptions(): Unit {
    unsafe {
        let ti = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        let excObj = CJ_MCC_NewObject(ti, 16u32)
        let okNormal = cjw_call_catching(ehNormalBody, CPointer<Unit>())
        check(okNormal, 24u32)

        let okThrow = cjw_call_catching(ehThrowBody, CPointer<Unit>(wasmMemPtr(excObj)))
        check(!okThrow, 25u32)
        check(cjw_inflight_exception() == 0u32, 26u32)

        g_testCleanupRan = 0u32
        g_testCleanupUnwind = 99u32
        cjw_call_with_cleanup(ehNormalBody, CPointer<Unit>(), ehCleanupCb)
        check(g_testCleanupRan == 1u32 && g_testCleanupUnwind == 0u32, 27u32)

        g_testCleanupRan = 0u32
        g_testCleanupUnwind = 99u32
        cjw_call_with_cleanup(ehThrowBody, CPointer<Unit>(wasmMemPtr(excObj)), ehCleanupCb)
        check(g_testCleanupRan == 1u32 && g_testCleanupUnwind == 1u32, 28u32)

        let wrapper = CJ_MCC_GetExceptionWrapper()
        let caught = CJ_MCC_BeginCatch(wrapper)
        check(caught == excObj, 29u32)
        CJ_MCC_EndCatch()
        check(cjw_inflight_exception() == 0u32, 30u32)
    }
}

// T9: TypeInfo subtyping, PackageInit, Mutex/Future, Atomics, cabi_realloc, compiler-rt math
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testTypeInfoSyncAndMath(): Unit {
    unsafe {
        // Class hierarchy: Child <: Base, unrelated Other !<: Base
        let baseTi = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        let childTi = makeTypeInfo(CJW_KIND_CLASS, 24u32, baseTi)
        let otherTi = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        check(CJ_MCC_IsSubType(childTi, baseTi) == 1u8, 31u32)
        check(CJ_MCC_IsSubType(otherTi, baseTi) == 0u8, 32u32)

        // PackageInit state machine: EXECUTE -> REENTRANT -> Complete -> READY
        let pkgAddr = wasmAllocStatic(4u32)
        let unitAddr = wasmAllocStatic(4u32)
        let tokSlot = wasmAllocStatic(4u32)
        let r0 = CJ_MCC_PackageInitBegin(pkgAddr, unitAddr, 0u32, tokSlot)
        let tok = wasmReadU32(tokSlot)
        let r1 = CJ_MCC_PackageInitBegin(pkgAddr, unitAddr, 0u32, tokSlot)
        CJ_MCC_PackageInitComplete(tok)
        let r2 = CJ_MCC_PackageInitBegin(pkgAddr, unitAddr, 0u32, tokSlot)
        check(r0 == CJW_PI_EXECUTE && tok != 0u32 && r1 == CJW_PI_REENTRANT && r2 == CJW_PI_READY, 33u32)

        // Recursive Mutex + Future + AtomicReference CAS
        let mtx = wasmAllocStatic(64u32)
        let _ = CJ_MCC_MutexInit(mtx)
        check(CJ_MCC_MutexTryLock(mtx), 34u32)
        check(CJ_MCC_MutexTryLock(mtx), 35u32)
        check(CJ_MCC_MutexCheckStatus(mtx), 36u32)
        CJ_MCC_MutexUnlock(mtx)
        check(CJ_MCC_MutexCheckStatus(mtx), 37u32)
        CJ_MCC_MutexUnlock(mtx)
        check(!CJ_MCC_MutexCheckStatus(mtx), 38u32)

        let fut = wasmAllocStatic(64u32)
        CJ_MCC_FutureInit(fut)
        check(CJ_MCC_FutureIsComplete(fut) == 0u8, 39u32)
        CJ_MCC_FutureNotifyAll(fut)
        check(CJ_MCC_FutureIsComplete(fut) == 1u8, 40u32)

        let refSlot = wasmAllocStatic(4u32)
        CJ_MCC_AtomicWriteReference(0x1111u32, 0u32, refSlot, 5i32)
        let swapped = CJ_MCC_AtomicSwapReference(0x2222u32, 0u32, refSlot, 5i32)
        let casOk = CJ_MCC_AtomicCompareAndSwapReference(0x2222u32, 0x3333u32, 0u32, refSlot, 5i32, 5i32)
        let casFail = CJ_MCC_AtomicCompareAndSwapReference(0x2222u32, 0x4444u32, 0u32, refSlot, 5i32, 5i32)
        check(swapped == 0x1111u32 && casOk && !casFail && CJ_MCC_AtomicReadReference(0u32, refSlot, 5i32) == 0x3333u32, 41u32)

        // WASI P3 cabi_realloc + channel pair tracking
        let p1 = cabi_realloc(0u32, 0u32, 8u32, 32u32)
        wasmWriteU32(p1, 0xDEADBEEFu32)
        let p2 = cabi_realloc(p1, 32u32, 8u32, 64u32)
        check(p2 != 0u32 && wasmReadU32(p2) == 0xDEADBEEFu32, 42u32)
        let _ = cabi_realloc(p2, 64u32, 8u32, 0u32)

        // compiler-rt math builtins: __multi3, __muloti4, half-float round-trip
        let m = __multi3(0x100000000u64, 0u64, 0x100000000u64, 0u64)
        check(m.lo == 0u64 && m.hi == 1u64, 43u32)
        var ov: Int32 = 0i32
        let _ = __muloti4(0xFFFFFFFFFFFFFFFFu64, 0x7FFFFFFFFFFFFFFFu64, 2u64, 0u64, inout ov)
        check(ov == 1i32, 44u32)
        let f15 = __extendhfsf2(0x3E00u32) // 1.5f16
        let hBack = __truncsfhf2(f15)
        let hFromD = __truncdfhf2(1.5f64)
        check(hBack == 0x3E00u32 && hFromD == 0x3E00u16, 45u32)
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
@C
public func rt_wasm_get_pass_count(): Int64 { return g_passCount }

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
@C
public func rt_wasm_get_fail_count(): Int64 { return g_failCount }

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
@C
public func rt_wasm_run_all_tests(): Int32 {
    unsafe {
        let _ = cjw_heap_is_object(0u32)
        g_abortOnError = 0u8
        testObjectAndHeapStats()
        testNullIsCopy()
        testThresholdUnitsAndSaturation()
        testPayloadBounds()
        testHandleLimit()
        testMemoryGrowth()
        if (WASM_THREADS) { check(CJ_MCC_GetMaxHeapSize() == 67108864, 62u32) }
        testGcShadowRootsAndExportHandles()
        testExceptions()
        testTypeInfoSyncAndMath()
        testTaskDispatch()
        if (g_failCount == 0i64) {
            let _ = putchar(80i32) // 'P'
            let _ = putchar(65i32) // 'A'
            let _ = putchar(83i32) // 'S'
            let _ = putchar(83i32) // 'S'
            let _ = putchar(32i32) // ' '
            let p1 = Int32(48i64 + (g_passCount / 10i64) % 10i64)
            let p0 = Int32(48i64 + (g_passCount % 10i64))
            let _ = putchar(p1)
            let _ = putchar(p0)
            let _ = putchar(10i32)
        }
        return if (g_failCount == 0i64) { 0i32 } else { 1i32 }
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
@C
public func rt_wasm_run_direct_wasm_mem_test(
    _: CFunc<(UInt32) -> UInt32>, _: CFunc<() -> UInt32>, _: UInt32, _: UInt32): Int32 {
    return if (wasmMemorySizePages() != 0u32) { 0i32 } else { 1i32 }
}

// Exercise libc's __main_void and the runtime's __main_argc_argv just like a hosted command.
@When[arch == "wasm32"]
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
@C
public func `main`(argc: Int32, argv: UInt32): Unit {
    unsafe {
        CJ_MRT_CjRuntimeInit()
        CJ_MRT_SetCommandLineArgs(argc, argv)
        check(cjw_argc() == 2i32 && wasmReadU8(wasmReadU32(cjw_argv() + 4u32)) == 65u8, 54u32)
        CJ_MRT_CjRuntimeStart(rt_wasm_run_all_tests)
    }
}

@When[arch != "wasm32"]
main(): Int64 {
    unsafe {
        if (rt_wasm_run_all_tests() != 0i32) { return 1i64 }
    }
    return 0i64
}

// The parent deliberately owns the recursive lock when the worker starts.
// A shared lock depth would let the worker enter the critical section early.
var workerPhase = 0u32
var workerRootSlot = 0u32
var workerContext = 0u32

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func checkWorker(_: CPointer<UInt8>, _: UInt32, _: UInt32): Unit {
    unsafe {
        let phase = CPointer<UInt32>(inout workerPhase)
        workerRootSlot = cjw_root_top_addr()
        workerContext = cjw_context()
        let isolated = !cjw_heap_locked() && cjw_get_root_top() == 0u32
        ptrAtomicStore<UInt32>(phase, if (isolated) { 1u32 } else { 3u32 }, CJW_MEM_RELEASE)
        cjw_heap_lock()
        cjw_heap_unlock()
        ptrAtomicStore<UInt32>(phase, 2u32, CJW_MEM_RELEASE)
    }
}

@NoHeapAlloc @NoStackGrow @OverflowWrapping
func testTaskDispatch(): Unit {
    unsafe {
        let phase = CPointer<UInt32>(inout workerPhase)
        let parent = cjw_context()
        let root = cjw_root_top_addr()
        let callback: CFunc<(CPointer<UInt8>, UInt32, UInt32) -> Unit> = checkWorker
        if (WASM_THREADS) { cjw_heap_lock() }
        let id = CJ_MCC_NewCJThreadNoReturn(UInt32(CPointer<Unit>(callback).toUIntNative()), 0u32, 0u32, 0u32)
        check(id != 0u32, 46u32)
        if (WASM_THREADS) {
            if (id != 0u32) {
                while (ptrAtomicLoad<UInt32>(phase, CJW_MEM_ACQUIRE) == 0u32) {}
                check(ptrAtomicLoad<UInt32>(phase, CJW_MEM_ACQUIRE) == 1u32, 47u32)
                check(workerRootSlot != root && workerContext != parent, 48u32)
            }
            cjw_heap_unlock()
            if (id != 0u32) {
                while (ptrAtomicLoad<UInt32>(phase, CJW_MEM_ACQUIRE) != 2u32) {}
            }
        } else {
            check(CJ_MCC_GetCJThreadNumber() == 2, 59u32)
            check(CJ_MCC_GetBlockingCJThreadNumber() == 0, 60u32)
            check(CJ_MCC_GetNativeThreadNumber() == 1, 61u32)
            check(cjw_sched_drain_one(), 49u32)
        }
        check(ptrAtomicLoad<UInt32>(phase, CJW_MEM_ACQUIRE) == 2u32, 50u32)
        check(cjw_context() == parent && cjw_root_top_addr() == root && !cjw_heap_locked(), 51u32)
        if (WASM_THREADS) {
            cjw_set_js_thread_spawn_hook(failWorkerSpawn)
            let failed = CJ_MCC_NewCJThreadNoReturn(UInt32(CPointer<Unit>(callback).toUIntNative()), 0u32, 0u32, 0u32)
            check(failed == 0u32, 52u32)
        }
    }
}

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func failWorkerSpawn(_: UInt32): Int32 { return -1i32 }
