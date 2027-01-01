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

        // Bug 1: CJ_MCC_WriteGenericPayload / ReadGenericPayload must preserve 8-byte TypeInfo* header
        // and copy headerless payload to/from obj + CJW_OBJECT_HEADER_SIZE.
        let boxObj = CJ_MCC_NewObject(ti, CJW_OBJECT_HEADER_SIZE + 16u32)
        let nativeSrc = wasmAllocStatic(16u32)
        wasmWriteU32(nativeSrc, 0x11223344u32)
        wasmWriteU32(nativeSrc + 4u32, 0x55667788u32)
        wasmWriteU32(nativeSrc + 8u32, 0x99AABBCCu32)
        wasmWriteU32(nativeSrc + 12u32, 0xDDEEFF00u32)
        g_lastErrorCode = CJW_ERR_NONE
        CJ_MCC_WriteGenericPayload(boxObj, nativeSrc, 16u32)
        check(
            g_lastErrorCode == CJW_ERR_NONE &&
            cjwObjTi(boxObj) == ti &&
            wasmReadU32(boxObj + CJW_OBJECT_HEADER_SIZE) == 0x11223344u32 &&
            wasmReadU32(boxObj + CJW_OBJECT_HEADER_SIZE + 12u32) == 0xDDEEFF00u32,
            87u32
        )
        let nativeDst = wasmAllocStatic(16u32)
        wasmWriteU32(nativeDst, 0xAAAAAAAAu32)
        wasmWriteU32(nativeDst + 12u32, 0xBBBBBBBBu32)
        CJ_MCC_ReadGenericPayload(nativeDst, boxObj, 16u32)
        // Also verify null src/dst no-ops do not fault or set error.
        CJ_MCC_WriteGenericPayload(boxObj, 0u32, 16u32)
        CJ_MCC_ReadGenericPayload(0u32, boxObj, 16u32)
        check(
            g_lastErrorCode == CJW_ERR_NONE &&
            cjwObjTi(boxObj) == ti &&
            wasmReadU32(nativeDst) == 0x11223344u32 &&
            wasmReadU32(nativeDst + 4u32) == 0x55667788u32 &&
            wasmReadU32(nativeDst + 8u32) == 0x99AABBCCu32 &&
            wasmReadU32(nativeDst + 12u32) == 0xDDEEFF00u32,
            88u32
        )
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

// T8: Exceptions, cjw_call_catching, cjw_call_with_cleanup, CJ_MCC_WasmRethrow
var g_testCleanupRan: UInt32 = 0u32
var g_testCleanupUnwind: UInt32 = 0u32
var g_testCleanupSp: UInt32 = 0u32
var g_testAfterThrowReached: UInt32 = 0u32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ehNormalBody(_: CPointer<Unit>): Unit {}

// Allocate a non-trivial linear stack frame before throwing so SP restoration
// in cjw_call_catching / cjw_call_with_cleanup is genuinely exercised.
@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ehThrowBody(data: CPointer<Unit>): Unit {
    var framePad = VArray<UInt64, $16>(repeat: 0u64)
    let padPtr = unsafe { CPointer<UInt64>(inout framePad) }
    unsafe { padPtr.write(0, UInt64(data.toUIntNative())) }
    let excAddr = UInt32(data.toUIntNative())
    unsafe { CJ_MCC_ThrowException(excAddr) }
    g_testAfterThrowReached += 1u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ehRethrowBody(_: CPointer<Unit>): Unit {
    var framePad = VArray<UInt64, $16>(repeat: 0u64)
    let padPtr = unsafe { CPointer<UInt64>(inout framePad) }
    unsafe { padPtr.write(0, 1u64) }
    unsafe { CJ_MCC_WasmRethrow() }
    g_testAfterThrowReached += 1u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ehCleanupCb(_: CPointer<Unit>, unwinding: Bool): Unit {
    g_testCleanupRan += 1u32
    g_testCleanupUnwind = if (unwinding) { 1u32 } else { 0u32 }
    g_testCleanupSp = unsafe { cjw_wasm_sp() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func ehThrowThroughCleanup(data: CPointer<Unit>): Unit {
    unsafe { cjw_call_with_cleanup(ehThrowBody, data, ehCleanupCb) }
    g_testAfterThrowReached += 1u32
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testExceptions(): Unit {
    unsafe {
        let ti = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        let excObj = CJ_MCC_NewObject(ti, 16u32)
        let sp0 = cjw_wasm_sp()
        g_testAfterThrowReached = 0u32

        let okNormal = cjw_call_catching(ehNormalBody, CPointer<Unit>())
        check(okNormal, 24u32)
        check(cjw_wasm_sp() == sp0, 63u32)

        // cjw_call_catching must catch the Wasm throw, restore __stack_pointer,
        // and leave inFlightException inspectable until CJ_MCC_EndCatch.
        let okThrow = cjw_call_catching(ehThrowBody, CPointer<Unit>(wasmMemPtr(excObj)))
        check(!okThrow && g_testAfterThrowReached == 0u32, 25u32)
        check(cjw_wasm_sp() == sp0, 64u32)
        check(cjw_inflight_exception() == excObj, 26u32)

        // CJ_MCC_WasmRethrow must actually rethrow the in-flight exception and never return.
        let okRethrow = cjw_call_catching(ehRethrowBody, CPointer<Unit>())
        check(!okRethrow && g_testAfterThrowReached == 0u32 && cjw_wasm_sp() == sp0, 65u32)
        CJ_MCC_EndCatch()
        check(cjw_inflight_exception() == 0u32, 66u32)

        // cjw_call_with_cleanup normal path invokes cleanup(data, false).
        g_testCleanupRan = 0u32
        g_testCleanupUnwind = 99u32
        g_testCleanupSp = 0u32
        cjw_call_with_cleanup(ehNormalBody, CPointer<Unit>(), ehCleanupCb)
        check(g_testCleanupRan == 1u32 && g_testCleanupUnwind == 0u32 && cjw_wasm_sp() == sp0, 27u32)

        // cjw_call_with_cleanup unwind path must restore __stack_pointer, run cleanup(data, true),
        // AND rethrow out to the enclosing cjw_call_catching boundary.
        g_testCleanupRan = 0u32
        g_testCleanupUnwind = 99u32
        g_testCleanupSp = 0u32
        let okCleanup = cjw_call_catching(ehThrowThroughCleanup, CPointer<Unit>(wasmMemPtr(excObj)))
        check(!okCleanup && g_testAfterThrowReached == 0u32, 67u32)
        check(g_testCleanupRan == 1u32 && g_testCleanupUnwind == 1u32 && cjw_wasm_sp() == sp0, 28u32)
        check(g_testCleanupSp == sp0 || g_testCleanupSp == 0u32, 68u32)

        let wrapper = CJ_MCC_GetExceptionWrapper()
        let caught = CJ_MCC_BeginCatch(wrapper)
        check(caught == excObj, 29u32)
        CJ_MCC_EndCatch()
        check(cjw_inflight_exception() == 0u32, 30u32)
    }
}

// T8b: JSPI Fiber stack-pivot (cjw_jspi_entry / cjw_fiber_import) on normal return and unwind
var g_jspiHostSp: UInt32 = 0u32
var g_jspiFiberSp: UInt32 = 0u32
var g_jspiFiberLimit: UInt32 = 0u32
var g_jspiFiberAddr: UInt32 = 0u32
var g_jspiImportSp: UInt32 = 0u32
var g_jspiImportActive: UInt32 = 99u32
var g_jspiAfterImportSp: UInt32 = 0u32
var g_jspiAfterImportActive: UInt32 = 0u32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiImportNormal(_: CPointer<Unit>): Unit {
    var framePad = VArray<UInt64, $8>(repeat: 0u64)
    let p = unsafe { CPointer<UInt64>(inout framePad) }
    unsafe { p.write(0, 7u64) }
    g_jspiImportSp = unsafe { cjw_wasm_sp() }
    g_jspiImportActive = unsafe { cjw_active_fiber() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiImportThrow(data: CPointer<Unit>): Unit {
    // Allocate a 128-byte frame on the host stack before throwing to verify
    // cjw_fiber_import restores savedHostSP instead of leaking the frame into fiber->hostSP.
    var framePad = VArray<UInt64, $16>(repeat: 0u64)
    let p = unsafe { CPointer<UInt64>(inout framePad) }
    unsafe { p.write(0, 9u64) }
    unsafe { p.write(15, 11u64) }
    unsafe { CJ_MCC_ThrowException(UInt32(data.toUIntNative())) }
}

var g_jspiCaughtInFiberOk: UInt32 = 0u32
var g_jspiCaughtInFiberExc: UInt32 = 0u32

@C
struct CjwFiberCatchCall {
    var fiber: UInt32 = 0u32
    var excObj: UInt32 = 0u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiInvokeThrowingImport(data: CPointer<Unit>): Unit {
    let c = unsafe { CPointer<CjwFiberCatchCall>(data).read(0) }
    unsafe { cjw_jspi_fiber_call(c.fiber, jspiImportThrow, CPointer<Unit>(wasmMemPtr(c.excObj))) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiCatchImportThrowBody(fiber: UInt32, data: CPointer<Unit>): Unit {
    var call = CjwFiberCatchCall()
    call.fiber = fiber
    call.excObj = UInt32(data.toUIntNative())
    let ok = unsafe { cjw_call_catching(jspiInvokeThrowingImport, CPointer<Unit>(inout call)) }
    g_jspiCaughtInFiberOk = if (!ok) { 1u32 } else { 0u32 }
    g_jspiCaughtInFiberExc = unsafe { cjw_inflight_exception() }
    unsafe { CJ_MCC_EndCatch() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiNormalBody(fiber: UInt32, _: CPointer<Unit>): Unit {
    var framePad = VArray<UInt64, $8>(repeat: 0u64)
    let p = unsafe { CPointer<UInt64>(inout framePad) }
    unsafe { p.write(0, UInt64(fiber)) }
    g_jspiFiberAddr = fiber
    g_jspiFiberLimit = unsafe { cjw_jspi_stack_limit() }
    g_jspiFiberSp = unsafe { cjw_wasm_sp() }
    unsafe { cjw_jspi_fiber_call(fiber, jspiImportNormal, CPointer<Unit>()) }
    g_jspiAfterImportSp = unsafe { cjw_wasm_sp() }
    g_jspiAfterImportActive = unsafe { cjw_active_fiber() }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiThrowBody(fiber: UInt32, data: CPointer<Unit>): Unit {
    var framePad = VArray<UInt64, $16>(repeat: 0u64)
    let p = unsafe { CPointer<UInt64>(inout framePad) }
    unsafe { p.write(0, UInt64(fiber)) }
    g_jspiFiberAddr = fiber
    g_jspiFiberLimit = unsafe { cjw_jspi_stack_limit() }
    g_jspiFiberSp = unsafe { cjw_wasm_sp() }
    unsafe { CJ_MCC_ThrowException(UInt32(data.toUIntNative())) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiThrowViaImportBody(fiber: UInt32, data: CPointer<Unit>): Unit {
    var framePad = VArray<UInt64, $8>(repeat: 0u64)
    let p = unsafe { CPointer<UInt64>(inout framePad) }
    unsafe { p.write(0, UInt64(fiber)) }
    unsafe { cjw_jspi_fiber_call(fiber, jspiImportThrow, data) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiRunThrowEntry(data: CPointer<Unit>): Unit {
    unsafe { cjw_jspi_entry(jspiThrowBody, data) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiRunThrowImportEntry(data: CPointer<Unit>): Unit {
    unsafe { cjw_jspi_entry(jspiThrowViaImportBody, data) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func throwingFinalizer(obj: UInt32, _: UInt32): Unit {
    unsafe { CJ_MCC_ThrowException(obj) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testJspiFiberPivotAndUnwind(): Unit {
    unsafe {
        let hostSp = cjw_wasm_sp()
        g_jspiHostSp = hostSp
        g_jspiFiberAddr = 0u32
        g_jspiFiberLimit = 0u32
        g_jspiFiberSp = 0u32
        g_jspiImportSp = 0u32
        g_jspiImportActive = 99u32
        g_jspiAfterImportSp = 0u32
        g_jspiAfterImportActive = 0u32

        // 1. Normal return: __stack_pointer pivots into [limit, fiber], suspends back to host
        //    stack across cjw_fiber_import, resumes into fiber slab, and restores host SP on exit.
        cjw_jspi_entry(jspiNormalBody, CPointer<Unit>())
        let inFiberSlab = (g_jspiFiberAddr != 0u32) &&
            (g_jspiFiberSp >= g_jspiFiberLimit) &&
            (g_jspiFiberSp <= g_jspiFiberAddr) &&
            ((g_jspiFiberSp & 15u32) == 0u32) &&
            (g_jspiFiberSp != hostSp)
        check(inFiberSlab, 69u32)
        let importOnHost = (g_jspiImportActive == 0u32) &&
            ((g_jspiImportSp < g_jspiFiberLimit) || (g_jspiImportSp > g_jspiFiberAddr))
        check(importOnHost, 70u32)
        let resumedInFiber = (g_jspiAfterImportActive == g_jspiFiberAddr) &&
            (g_jspiAfterImportSp >= g_jspiFiberLimit) &&
            (g_jspiAfterImportSp <= g_jspiFiberAddr)
        check(resumedInFiber, 71u32)
        check(cjw_active_fiber() == 0u32 && cjw_jspi_stack_limit() == 0u32 && cjw_wasm_sp() == hostSp, 72u32)

        // 2. Exception unwinding out of fiber body must destroy fiber, restore host SP,
        //    propagate inFlightException back to host context, and leave g_activeFiber == 0.
        let ti = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        let excObj = CJ_MCC_NewObject(ti, 16u32)
        g_jspiFiberSp = 0u32
        g_jspiFiberAddr = 0u32
        let okBodyThrow = cjw_call_catching(jspiRunThrowEntry, CPointer<Unit>(wasmMemPtr(excObj)))
        check(!okBodyThrow, 73u32)
        check(g_jspiFiberSp >= g_jspiFiberLimit && g_jspiFiberSp <= g_jspiFiberAddr && g_jspiFiberSp != hostSp, 74u32)
        check(cjw_active_fiber() == 0u32 && cjw_jspi_stack_limit() == 0u32 && cjw_wasm_sp() == hostSp, 75u32)
        check(cjw_inflight_exception() == excObj, 81u32)
        CJ_MCC_EndCatch()

        // 3. Exception unwinding out of cjw_fiber_import (with 128B host frame) caught INSIDE
        //    the fiber must propagate inFlightException into the fiber, clear host inFlightException
        //    (no host leak), and preserve exact hostSP when cjw_jspi_entry returns normally.
        g_jspiCaughtInFiberOk = 0u32
        g_jspiCaughtInFiberExc = 0u32
        cjw_jspi_entry(jspiCatchImportThrowBody, CPointer<Unit>(wasmMemPtr(excObj)))
        check(g_jspiCaughtInFiberOk == 1u32 && g_jspiCaughtInFiberExc == excObj, 82u32)
        check(cjw_wasm_sp() == hostSp && cjw_inflight_exception() == 0u32 && cjw_active_fiber() == 0u32, 83u32)

        // 4. Exception unwinding out of cjw_fiber_import all the way out of cjw_jspi_entry
        //    must resume & destroy fiber, propagate inFlightException back to host, and restore host SP.
        let okImportThrow = cjw_call_catching(jspiRunThrowImportEntry, CPointer<Unit>(wasmMemPtr(excObj)))
        check(!okImportThrow, 76u32)
        check(cjw_active_fiber() == 0u32 && cjw_jspi_stack_limit() == 0u32 && cjw_wasm_sp() == hostSp, 77u32)
        check(cjw_inflight_exception() == excObj, 84u32)
        CJ_MCC_EndCatch()

        // 5. Subsequent fiber entry still works cleanly (not wedged).
        g_jspiFiberAddr = 0u32
        cjw_jspi_entry(jspiNormalBody, CPointer<Unit>())
        check(g_jspiFiberAddr != 0u32 && cjw_active_fiber() == 0u32 && cjw_wasm_sp() == hostSp, 78u32)

        // 6. Async JSPI rejection after an outer fiber exited (slab freed) or an
        //    ordinary export returned (SP raised) must adopt curSP, not stale savedHostSP.
        let outerFiber = cjw_fiber_create(hostSp)
        let innerSavedSp = outerFiber - 64u32
        let innerFiber = cjw_fiber_create(innerSavedSp)
        let _ = cjw_fiber_suspend(innerFiber, innerFiber)
        cjw_fiber_destroy(outerFiber, outerFiber)
        // Event loop now has g_activeFiber == 0 and curSP == hostSp; innerFiber's savedHostSP
        // pointed inside the freed outerFiber slab.
        cjw_fiber_resume_unwind(innerFiber, hostSp, innerSavedSp)
        check(wasmReadU32(innerFiber + 0u32) == hostSp && cjw_active_fiber() == innerFiber, 85u32)
        cjw_fiber_destroy(innerFiber, innerFiber)

        // Ordinary export raised SP back to hostSp after suspending at loweredSp.
        let loweredSp = hostSp - 128u32
        let exportFiber = cjw_fiber_create(loweredSp)
        let _ = cjw_fiber_suspend(exportFiber, exportFiber)
        cjw_fiber_resume_unwind(exportFiber, hostSp, loweredSp)
        check(wasmReadU32(exportFiber + 0u32) == hostSp && cjw_active_fiber() == exportFiber, 86u32)
        cjw_fiber_destroy(exportFiber, exportFiber)
        check(cjw_active_fiber() == 0u32 && cjw_wasm_sp() == hostSp, 87u32)

        // 7. Async JSPI rejection while host is at a deeper
        //    linear stack (curSP < savedHostSP) and inside an unrelated catch block
        //    must adopt curSP (not stale savedHostSP) and NOT steal host's inFlightException.
        let deeperSavedSp = hostSp - 128u32
        let deeperCurSp = hostSp - 256u32
        let deeperFiber = cjw_fiber_create(deeperSavedSp)
        let _ = cjw_fiber_suspend(deeperFiber, deeperFiber)
        // Simulate host inside an active catch block (inFlightException != 0, WORKER_UNWIND_EXC == 0).
        let hostCtx = cjw_context()
        wasmWriteU32(hostCtx + CJW_CTX_IN_FLIGHT_EXC_OFF, excObj)
        let _ = CJ_MCC_BeginCatch(hostCtx + CJW_CTX_IN_FLIGHT_EXC_OFF)
        cjw_fiber_resume_unwind(deeperFiber, deeperCurSp, deeperSavedSp)
        check(wasmReadU32(deeperFiber + 0u32) == deeperCurSp && cjw_active_fiber() == deeperFiber, 98u32)
        check(cjw_inflight_exception() == 0u32 && wasmReadU32(hostCtx + CJW_CTX_IN_FLIGHT_EXC_OFF) == excObj, 99u32)
        cjw_fiber_destroy(deeperFiber, deeperFiber)
        check(cjw_inflight_exception() == excObj, 100u32)
        CJ_MCC_EndCatch()

        // 8. The same rejection after a finalizer threw on the host. The runtime
        //    swallowed that exception, so nothing is unwinding.
        let quietFiber = cjw_fiber_create(deeperSavedSp)
        let _ = cjw_fiber_suspend(quietFiber, quietFiber)
        wasmWriteU32(hostCtx + CJW_CTX_IN_FLIGHT_EXC_OFF, excObj)
        let _ = CJ_MCC_BeginCatch(hostCtx + CJW_CTX_IN_FLIGHT_EXC_OFF)
        let finalizer: CFunc<(UInt32, UInt32) -> Unit> = throwingFinalizer
        cjw_selfhost_invoke_finalizer(excObj, UInt32(CPointer<Unit>(finalizer).toUIntNative()))
        cjw_fiber_resume_unwind(quietFiber, deeperCurSp, deeperSavedSp)
        check(wasmReadU32(quietFiber + 0u32) == deeperCurSp && cjw_inflight_exception() == 0u32, 109u32)
        cjw_fiber_destroy(quietFiber, quietFiber)
        check(cjw_inflight_exception() == excObj, 110u32)
        CJ_MCC_EndCatch()
    }
}

// Nested host suspension: a task drained while its parent is inside a fiber or a host suspension
// runs on the parent's worker and must leave the parent's JSPI state in place.
var g_nestedRuns: UInt32 = 0u32
var g_nestedActive: UInt32 = 0u32
var g_nestedExc: UInt32 = 0u32

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func nestedTask(_: CPointer<UInt8>, _: UInt32, _: UInt32): Unit {
    g_nestedRuns += 1u32
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func nestedThrowingTask(_: CPointer<UInt8>, _: UInt32, _: UInt32): Unit {
    g_nestedRuns += 1u32
    unsafe { CJ_MCC_ThrowException(g_nestedExc) }
}

// Start a task and run it from the current frame, as cjw_wait_word does.
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func drainNested(task: CFunc<(CPointer<UInt8>, UInt32, UInt32) -> Unit>): Unit {
    unsafe {
        let _ = CJ_MCC_NewCJThreadNoReturn(UInt32(CPointer<Unit>(task).toUIntNative()), 0u32, 0u32, 0u32)
        let _ = cjw_sched_drain_one()
    }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiDrainImport(_: CPointer<Unit>): Unit {
    drainNested(nestedTask)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiDrainThrowImport(_: CPointer<Unit>): Unit {
    drainNested(nestedThrowingTask)
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiDrainInFiberBody(fiber: UInt32, _: CPointer<Unit>): Unit {
    g_jspiFiberAddr = fiber
    drainNested(nestedTask)
    g_nestedActive = unsafe { cjw_active_fiber() }
    unsafe { cjw_jspi_fiber_call(fiber, jspiImportNormal, CPointer<Unit>()) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiInvokeDrainThrowImport(data: CPointer<Unit>): Unit {
    unsafe { cjw_jspi_fiber_call(UInt32(data.toUIntNative()), jspiDrainThrowImport, CPointer<Unit>()) }
}

@C
@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func jspiCatchDrainThrowBody(fiber: UInt32, _: CPointer<Unit>): Unit {
    let ok = unsafe { cjw_call_catching(jspiInvokeDrainThrowImport, CPointer<Unit>(wasmMemPtr(fiber))) }
    g_jspiCaughtInFiberOk = if (!ok) { 1u32 } else { 0u32 }
    g_jspiCaughtInFiberExc = unsafe { cjw_inflight_exception() }
    unsafe { CJ_MCC_EndCatch() }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testJspiNestedTask(): Unit {
    if (WASM_THREADS) { return }
    unsafe {
        let hostSp = cjw_wasm_sp()
        g_nestedRuns = 0u32

        // 1. Host suspension: another export drains a task before the import returns.
        cjw_jspi_call(jspiDrainImport, CPointer<Unit>())
        check(g_nestedRuns == 1u32 && cjw_wasm_sp() == hostSp, 104u32)

        // 2. Fiber: wait for a task, then suspend the fiber.
        cjw_jspi_entry(jspiDrainInFiberBody, CPointer<Unit>())
        check(g_nestedRuns == 2u32 && g_nestedActive == g_jspiFiberAddr, 105u32)
        check(cjw_active_fiber() == 0u32 && cjw_wasm_sp() == hostSp, 106u32)

        // 3. The task throws through a fiber import. The fiber gets the exception.
        let ti = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        g_nestedExc = CJ_MCC_NewObject(ti, 16u32)
        g_jspiCaughtInFiberOk = 0u32
        g_jspiCaughtInFiberExc = 0u32
        cjw_jspi_entry(jspiCatchDrainThrowBody, CPointer<Unit>())
        check(g_nestedRuns == 3u32 && g_jspiCaughtInFiberOk == 1u32 && g_jspiCaughtInFiberExc == g_nestedExc, 107u32)
        check(cjw_inflight_exception() == 0u32 && cjw_active_fiber() == 0u32 && cjw_wasm_sp() == hostSp, 108u32)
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
        testJspiFiberPivotAndUnwind()
        testJspiNestedTask()
        testTypeInfoSyncAndMath()
        testTypeInfoSameTypeAndBounds()
        testP3DeadlineSaturation()
        testReenterMonitorAndMtWait()
        testConcurrentRootsAndHandles()
        testConcurrentFinalizersAndVerify()
        testTaskDispatch()
        if (g_failCount == 0i64) {
            let _ = putchar(80i32) // 'P'
            let _ = putchar(65i32) // 'A'
            let _ = putchar(83i32) // 'S'
            let _ = putchar(83i32) // 'S'
            let _ = putchar(32i32) // ' '
            if (g_passCount >= 100i64) {
                let p2 = Int32(48i64 + (g_passCount / 100i64) % 10i64)
                let _ = putchar(p2)
            }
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

// T10: Multi-threaded concurrent cjw_add_root / cjw_remove_root / handles stress under WASM_THREADS
var g_mtRootObj: UInt32 = 0u32
var g_mtStartFlag: UInt32 = 0u32
var g_mtDoneCount: UInt32 = 0u32
var g_mtErrors: UInt32 = 0u32

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func mtRootsHandlesWorker(_: CPointer<UInt8>, _: UInt32, _: UInt32): Unit {
    unsafe {
        let startP = CPointer<UInt32>(inout g_mtStartFlag)
        while (ptrAtomicLoad<UInt32>(startP, CJW_MEM_ACQUIRE) == 0u32) {}
        let obj = g_mtRootObj
        var slots = VArray<UInt32, $8>(repeat: 0u32)
        let baseAddr = UInt32(CPointer<UInt32>(inout slots).toUIntNative())
        var iter: UInt32 = 0u32
        while (iter < 120u32) {
            var k: UInt32 = 0u32
            while (k < 8u32) {
                let addr = baseAddr + k * 4u32
                wasmWriteU32(addr, obj)
                cjw_add_root(addr)
                k += 1u32
            }
            let h = cjw_handle_acquire(obj, 9u32)
            let eh = CJ_MCC_CreateExportHandle(obj)
            if (h == 0u32 || cjw_handle_deref(h, 9u32) != obj) {
                let _ = ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_mtErrors), 1u32, CJW_MEM_SEQ_CST)
            }
            if (eh == 0xFFFFFFFFFFFFFFFFu64 || CJ_MCC_GetExportedRef(eh) != obj) {
                let _ = ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_mtErrors), 1u32, CJW_MEM_SEQ_CST)
            }
            if (h != 0u32) { cjw_handle_release(h, 9u32) }
            if (eh != 0xFFFFFFFFFFFFFFFFu64) { CJ_MCC_RemoveExportedRef(eh) }
            k = 8u32
            while (k > 0u32) {
                k -= 1u32
                cjw_remove_root(baseAddr + k * 4u32)
            }
            iter += 1u32
        }
        let _ = ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_mtDoneCount), 1u32, CJW_MEM_SEQ_CST)
    }
}

@NoHeapAlloc @NoStackGrow @OverflowWrapping
func testConcurrentRootsAndHandles(): Unit {
    if (!WASM_THREADS) { return }
    unsafe {
        let ti = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        g_mtRootObj = CJ_MCC_NewObject(ti, 16u32)
        let pin = CJ_MCC_CreateExportHandle(g_mtRootObj)
        let baseInternal = g_ninternal
        g_lastErrorCode = CJW_ERR_NONE
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtStartFlag), 0u32, CJW_MEM_RELEASE)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtDoneCount), 0u32, CJW_MEM_RELEASE)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtErrors), 0u32, CJW_MEM_RELEASE)

        let workerFn: CFunc<(CPointer<UInt8>, UInt32, UInt32) -> Unit> = mtRootsHandlesWorker
        let fnAddr = UInt32(CPointer<Unit>(workerFn).toUIntNative())
        var spawned: UInt32 = 0u32
        while (spawned < 4u32) {
            let tid = CJ_MCC_NewCJThreadNoReturn(fnAddr, 0u32, 0u32, 0u32)
            if (tid != 0u32) { spawned += 1u32 } else { break }
        }
        check(spawned == 4u32, 79u32)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtStartFlag), 1u32, CJW_MEM_RELEASE)

        // Parent thread also hammers roots and handles concurrently with the 4 workers!
        var parentSlot: UInt32 = g_mtRootObj
        let pAddr = UInt32(CPointer<UInt32>(inout parentSlot).toUIntNative())
        var pIter: UInt32 = 0u32
        while (pIter < 120u32) {
            cjw_add_root(pAddr)
            let h = cjw_handle_acquire(g_mtRootObj, 11u32)
            if (h == 0u32 || cjw_handle_deref(h, 11u32) != g_mtRootObj) {
                let _ = ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_mtErrors), 1u32, CJW_MEM_SEQ_CST)
            }
            if (h != 0u32) { cjw_handle_release(h, 11u32) }
            cjw_remove_root(pAddr)
            pIter += 1u32
        }

        while (ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_mtDoneCount), CJW_MEM_ACQUIRE) < spawned) {}
        let errs = ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_mtErrors), CJW_MEM_ACQUIRE)
        check(errs == 0u32 && g_lastErrorCode == CJW_ERR_NONE && g_ninternal == baseInternal, 80u32)
        CJ_MCC_RemoveExportedRef(pin)
    }
}

// T11: Multi-threaded cjw_finalizer_register + cjw_gc_verify_heap + stats under WASM_THREADS
var g_mtFinTi: UInt32 = 0u32
var g_mtFinReady: UInt32 = 0u32
var g_mtFinStart: UInt32 = 0u32
var g_mtFinDone: UInt32 = 0u32
var g_mtFinErrors: UInt32 = 0u32

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func mtNoopFinalizer(_: UInt32, _: UInt32): Unit {}

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func mtFinalizerWorker(_: CPointer<UInt8>, _: UInt32, _: UInt32): Unit {
    unsafe {
        let ti = g_mtFinTi
        var objs = VArray<UInt32, $120>(repeat: 0u32)
        let base = UInt32(CPointer<UInt32>(inout objs).toUIntNative())
        var i: UInt32 = 0u32
        while (i < 120u32) {
            let obj = CJ_MCC_NewObject(ti, 16u32)
            if (obj == 0u32) {
                let _ = ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_mtFinErrors), 1u32, CJW_MEM_SEQ_CST)
            }
            wasmWriteU32(base + i * 4u32, obj)
            i += 1u32
        }
        let _ = ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_mtFinReady), 1u32, CJW_MEM_SEQ_CST)
        let startP = CPointer<UInt32>(inout g_mtFinStart)
        while (ptrAtomicLoad<UInt32>(startP, CJW_MEM_ACQUIRE) == 0u32) {
            cjw_safepoint()
        }
        i = 0u32
        while (i < 120u32) {
            let obj = wasmReadU32(base + i * 4u32)
            if (obj != 0u32) {
                cjw_finalizer_register(obj)
            }
            i += 1u32
        }
        let _ = cjw_arena_bytes()
        let _ = ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_mtFinDone), 1u32, CJW_MEM_SEQ_CST)
    }
}

@NoHeapAlloc @NoStackGrow @OverflowWrapping
func testConcurrentFinalizersAndVerify(): Unit {
    if (!WASM_THREADS) { return }
    unsafe {
        let finFn: CFunc<(UInt32, UInt32) -> Unit> = mtNoopFinalizer
        let finIdx = UInt32(CPointer<Unit>(finFn).toUIntNative())
        let ti = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        wasmWriteU8(ti + CJW_TI_FLAG_OFFSET, CJW_FLAG_HAS_FINALIZER_BIT)
        wasmWriteU32(ti + CJW_TI_SOURCE_GENERIC_OFFSET, finIdx)
        g_mtFinTi = ti
        let finBefore = g_nfinalizers
        g_lastErrorCode = CJW_ERR_NONE
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtFinReady), 0u32, CJW_MEM_RELEASE)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtFinStart), 0u32, CJW_MEM_RELEASE)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtFinDone), 0u32, CJW_MEM_RELEASE)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtFinErrors), 0u32, CJW_MEM_RELEASE)

        let workerFn: CFunc<(CPointer<UInt8>, UInt32, UInt32) -> Unit> = mtFinalizerWorker
        let fnAddr = UInt32(CPointer<Unit>(workerFn).toUIntNative())
        var spawned: UInt32 = 0u32
        while (spawned < 4u32) {
            let tid = CJ_MCC_NewCJThreadNoReturn(fnAddr, 0u32, 0u32, 0u32)
            if (tid != 0u32) { spawned += 1u32 } else { break }
        }
        check(spawned == 4u32, 85u32)
        while (ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_mtFinReady), CJW_MEM_ACQUIRE) < spawned) {
            cjw_safepoint()
        }
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_mtFinStart), 1u32, CJW_MEM_RELEASE)

        // Concurrently verify heap, query stats, and register finalizers while 4 workers hammer cjw_finalizer_register.
        var verifyOk = true
        var vstats = CjwHeapVerifyStatsAbi()
        var gstats = CjwGcStatsAbi()
        var pIter: UInt32 = 0u32
        while (pIter < 12u32) {
            let o = CJ_MCC_NewObject(ti, 16u32)
            if (o != 0u32) { cjw_finalizer_register(o) }
            cjw_gc_verify_heap(inout vstats)
            cjw_gc_get_stats(inout gstats)
            if (vstats.objects == 0u32 || gstats.liveBytes == 0u32) { verifyOk = false }
            pIter += 1u32
        }

        while (ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_mtFinDone), CJW_MEM_ACQUIRE) < spawned) {
            cjw_safepoint()
        }
        let errs = ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_mtFinErrors), CJW_MEM_ACQUIRE)
        // Exact count check: 4*120 + 12 = 492 newly registered finalizers (no lost updates under contention).
        let added = g_nfinalizers - finBefore
        check(errs == 0u32 && verifyOk && g_lastErrorCode == CJW_ERR_NONE && added == 492u32, 86u32)
    }
}

// T12: sameType for static vs runtime RawArray/CPointer/VArray, null typeArgs guard,
// and CJ_MCC_GetOrCreateTypeInfo bounds fail-closed check.
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func testTypeInfoSameTypeAndBounds(): Unit {
    unsafe {
        let elemTi = makeTypeInfo(CJW_KIND_STRUCT, 8u32, 0u32)
        let otherElemTi = makeTypeInfo(CJW_KIND_STRUCT, 4u32, 0u32)
        let argSlot = wasmAllocStatic(4u32)
        let otherArgSlot = wasmAllocStatic(4u32)
        wasmWriteU32(argSlot, elemTi)
        wasmWriteU32(otherArgSlot, otherElemTi)

        // Static RawArray<elemTi> (typeArgNum=0, sourceGeneric=0) vs runtime RawArray<elemTi>.
        let staticRawArr = makeTypeInfo(CJW_KIND_RAWARRAY, 4u32, elemTi)
        let rawArrTt = wasmAllocStatic(CJW_TT_STRUCT_SIZE)
        wasmWriteI8(rawArrTt + CJW_TT_KIND_OFFSET, CJW_KIND_RAWARRAY)
        let dynRawArr = CJ_MCC_GetOrCreateTypeInfo(rawArrTt, 1u32, argSlot)
        let dynRawArrOther = CJ_MCC_GetOrCreateTypeInfo(rawArrTt, 1u32, otherArgSlot)
        check(
            dynRawArr != 0u32 &&
            CJ_MCC_IsSubType(staticRawArr, dynRawArr) == 1u8 &&
            CJ_MCC_IsSubType(dynRawArr, staticRawArr) == 1u8 &&
            CJ_MCC_IsSubType(staticRawArr, dynRawArrOther) == 0u8,
            89u32
        )

        // Static CPointer<elemTi> vs runtime CPointer<elemTi>.
        let staticCptr = makeTypeInfo(CJW_KIND_CPOINTER, 4u32, elemTi)
        let cptrTt = wasmAllocStatic(CJW_TT_STRUCT_SIZE)
        wasmWriteI8(cptrTt + CJW_TT_KIND_OFFSET, CJW_KIND_CPOINTER)
        wasmWriteU16(cptrTt + CJW_TT_TYPEARGSNUM_OFFSET, 1u16)
        let dynCptr = CJ_MCC_GetOrCreateTypeInfo(cptrTt, 1u32, argSlot)
        let dynCptrOther = CJ_MCC_GetOrCreateTypeInfo(cptrTt, 1u32, otherArgSlot)
        check(
            dynCptr != 0u32 &&
            CJ_MCC_IsSubType(staticCptr, dynCptr) == 1u8 &&
            CJ_MCC_IsSubType(dynCptr, staticCptr) == 1u8 &&
            CJ_MCC_IsSubType(staticCptr, dynCptrOther) == 0u8,
            90u32
        )

        // VArray<elemTi, $4> vs VArray<elemTi, $4>, VArray<elemTi, $5>, VArray<otherElemTi, $4>,
        // plus nested RawArray<VArray<elemTi, $4>>.
        let va4a = makeTypeInfo(CJW_KIND_VARRAY, 32u32, elemTi)
        wasmWriteU16(va4a + CJW_TI_FIELDNUM_OFFSET, 4u16)
        let va4b = makeTypeInfo(CJW_KIND_VARRAY, 32u32, elemTi)
        wasmWriteU16(va4b + CJW_TI_FIELDNUM_OFFSET, 4u16)
        let va5 = makeTypeInfo(CJW_KIND_VARRAY, 40u32, elemTi)
        wasmWriteU16(va5 + CJW_TI_FIELDNUM_OFFSET, 5u16)
        let va4Other = makeTypeInfo(CJW_KIND_VARRAY, 16u32, otherElemTi)
        wasmWriteU16(va4Other + CJW_TI_FIELDNUM_OFFSET, 4u16)
        let nestedA = makeTypeInfo(CJW_KIND_RAWARRAY, 4u32, va4a)
        let nestedB = makeTypeInfo(CJW_KIND_RAWARRAY, 4u32, va4b)
        check(
            CJ_MCC_IsSubType(va4a, va4b) == 1u8 &&
            CJ_MCC_IsSubType(va4a, va5) == 0u8 &&
            CJ_MCC_IsSubType(va4a, va4Other) == 0u8 &&
            CJ_MCC_IsSubType(nestedA, nestedB) == 1u8,
            91u32
        )

        // Null typeArgs guard in sameType: must return false cleanly without dereferencing null.
        let fakeSg = wasmAllocStatic(CJW_TT_STRUCT_SIZE)
        let badA = makeTypeInfo(CJW_KIND_STRUCT, 4u32, 0u32)
        let badB = makeTypeInfo(CJW_KIND_STRUCT, 4u32, 0u32)
        wasmWriteU8(badA + CJW_TI_TYPEARGNUM_OFFSET, 1u8)
        wasmWriteU8(badB + CJW_TI_TYPEARGNUM_OFFSET, 1u8)
        wasmWriteU32(badA + CJW_TI_SOURCE_GENERIC_OFFSET, fakeSg)
        wasmWriteU32(badB + CJW_TI_SOURCE_GENERIC_OFFSET, fakeSg)
        wasmWriteU32(badA + CJW_TI_TYPEARGS_OFFSET, 0u32)
        wasmWriteU32(badB + CJW_TI_TYPEARGS_OFFSET, 0u32)
        check(CJ_MCC_IsSubType(badA, badB) == 0u8, 92u32)

        // CJ_MCC_GetOrCreateTypeInfo fail-closed when typeArgNum > 255 or fieldNum > 65535.
        let tupleTt = wasmAllocStatic(CJW_TT_STRUCT_SIZE)
        wasmWriteI8(tupleTt + CJW_TT_KIND_OFFSET, CJW_KIND_TUPLE)
        let manyArgs = wasmAllocStatic(256u32 * 4u32)
        var k: UInt32 = 0u32
        while (k < 256u32) {
            wasmWriteU32(manyArgs + k * 4u32, elemTi)
            k += 1u32
        }
        let instBefore = g_instCount
        g_lastErrorCode = CJW_ERR_NONE
        let tooMany = CJ_MCC_GetOrCreateTypeInfo(tupleTt, 256u32, manyArgs)
        check(tooMany == 0u32 && g_lastErrorCode == CJW_ERR_UNSUPPORTED && g_instCount == instBefore, 93u32)
        g_lastErrorCode = CJW_ERR_NONE

        // VArray of reference component with instance alignment 8 must use pointer alignment 4.
        let refComp = makeTypeInfo(CJW_KIND_CLASS, 16u32, 0u32)
        wasmWriteU8(refComp + CJW_TI_ALIGN_OFFSET, 8u8)
        let refVa = makeTypeInfo(CJW_KIND_VARRAY, 0u32, refComp)
        wasmWriteU16(refVa + CJW_TI_FIELDNUM_OFFSET, 3u16)
        check(typeSize(refVa) == 12u32, 994u32)
    }
}

// T13: WASI P3 p3WaitWordThunk deadline saturation (near UInt64 max must not wrap and spuriously timeout).
var g_p3SatWord: UInt32 = 0u32
var g_p3SatSleepNs: UInt64 = 0u64

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func mockP3NowNearMax(): UInt64 {
    return 0xFFFFFFFFFFFFFF00u64
}

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func mockP3WaitForFlip(ns: UInt64): UInt32 {
    g_p3SatSleepNs = ns
    unsafe { ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_p3SatWord), 1u32, CJW_MEM_SEQ_CST) }
    return CJW_P3_SUBTASK_RETURNED
}

@NoHeapAlloc @NoStackGrow @OverflowWrapping
func testP3DeadlineSaturation(): Unit {
    unsafe {
        let savedOps = g_p3Ops
        let savedActive = g_wasip3Active
        var ops = CjwP3HostOps()
        ops.monotonicNow = mockP3NowNearMax
        ops.monotonicWaitFor = mockP3WaitForFlip
        g_p3Ops = ops
        g_wasip3Active = 1u8
        g_p3SatWord = 0u32
        g_p3SatSleepNs = 0u64
        let wordAddr = UInt32(CPointer<UInt32>(inout g_p3SatWord).toUIntNative())
        let ok = cjw_wasip3_wait_word(wordAddr, 0u32, 0x1000i64)
        g_p3Ops = savedOps
        g_wasip3Active = savedActive
        check(ok && g_p3SatSleepNs == 0xFFu64 && g_p3SatWord == 1u32, 98u32)
    }
}

// T14: reenterMonitor lost-wakeup fix + default memory.atomic.wait32/notify under WASM_THREADS
// + concurrent CjwExecContext targeted writes.
var g_rmMtx: UInt32 = 0u32
var g_rmHead: UInt32 = 0u32
var g_rmScopeAddr: UInt32 = 0u32
var g_rmMainCtx: UInt32 = 0u32
var g_rmStage: UInt32 = 0u32
var g_rmDone: UInt32 = 0u32

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func rmRaceWorker(_: CPointer<UInt8>, _: UInt32, _: UInt32): Unit {
    unsafe {
        let mtx = g_rmMtx
        CJ_MCC_MutexLock(mtx)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_rmStage), 1u32, CJW_MEM_SEQ_CST)
        // Wait until main has entered reenterMonitor -> CJ_MCC_MutexLock -> cjw_wait_word (activeDepth == 0).
        while (wasmAtomicLoadU32(g_rmMainCtx + CJW_CTX_ACTIVE_DEPTH_OFF, CJW_MEM_ACQUIRE) != 0u32) {
            cjw_safepoint()
        }
        // Simulate monitorNotifyImpl signaling main's waiter while main is blocked inside CJ_MCC_MutexLock!
        wasmWriteU32(g_rmHead, 0u32)
        wasmAtomicStoreU32(g_rmScopeAddr + MON_SCOPE_SIGNALED_OFF, 1u32, CJW_MEM_SEQ_CST)
        CJ_MCC_MutexUnlock(mtx)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_rmDone), 1u32, CJW_MEM_SEQ_CST)
    }
}

var g_syncMon: UInt32 = 0u32
var g_syncMtx: UInt32 = 0u32
var g_syncFut: UInt32 = 0u32
var g_syncMonFlag: UInt32 = 0u32
var g_syncFutFlag: UInt32 = 0u32
var g_syncWorkerDone: UInt32 = 0u32

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func syncWaitNotifyWorker(_: CPointer<UInt8>, _: UInt32, _: UInt32): Unit {
    unsafe {
        // Wait until main enters MonitorWait (which releases g_syncMtx and enqueues waiter).
        while (wasmAtomicLoadU32(g_syncMon + MON_WAITERS_OFF, CJW_MEM_ACQUIRE) == 0u32) {
            cjw_safepoint()
        }
        CJ_MCC_MutexLock(g_syncMtx)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_syncMonFlag), 1u32, CJW_MEM_SEQ_CST)
        CJ_MCC_MonitorNotify(g_syncMon)
        CJ_MCC_MutexUnlock(g_syncMtx)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_syncFutFlag), 1u32, CJW_MEM_SEQ_CST)
        CJ_MCC_FutureNotifyAll(g_syncFut)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_syncWorkerDone), 1u32, CJW_MEM_SEQ_CST)
    }
}

var g_gcHookPhases: UInt32 = 0u32
var g_gcHookThreads: UInt32 = 0u32
var g_waitSeenNs: Int64 = 0i64

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func gcHookQueryThreads(phase: Int32, _: CPointer<CjwGcStatsAbi>, _: CPointer<Unit>): Unit {
    if (phase == 0i32) { g_gcHookPhases |= 1u32 }
    if (phase == 1i32) { g_gcHookPhases |= 2u32 }
    // Acquires g_registryLock under threads=ON; would self-deadlock if called during STW lock.
    let n = UInt32(unsafe { CJ_MCC_GetCJThreadNumber() })
    if (n > g_gcHookThreads) { g_gcHookThreads = n }
}

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func atomicWaitProbe(_: UInt32, _: UInt32, ns: Int64): Int32 {
    g_waitSeenNs = ns
    return 0i32
}

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func atomicNotifyProbe(_: UInt32, _: Int32): Int32 {
    return 0i32
}

var g_ctxWorkerDone: UInt32 = 0u32

@C
@NoHeapAlloc @NoStackGrow @OverflowWrapping
func ctxMutatorWorker(_: CPointer<UInt8>, _: UInt32, _: UInt32): Unit {
    unsafe {
        CJ_MCC_SetCurrentCJThreadObject(0x12345678u32)
        let _ = ptrAtomicFetchAdd<UInt32>(CPointer<UInt32>(inout g_ctxWorkerDone), 1u32, CJW_MEM_SEQ_CST)
    }
}

@NoHeapAlloc @NoStackGrow @OverflowWrapping
func testReenterMonitorAndMtWait(): Unit {
    unsafe {
        // 1. Deterministic reenterMonitor check (runs in both threads=off and threads=on).
        let mtx = wasmAllocStatic(64u32)
        let _ = CJ_MCC_MutexInit(mtx)
        let head = wasmAllocStatic(4u32)
        wasmWriteU32(head, 0u32)
        var sc = CjwMonitorScope()
        sc.mutex = mtx
        sc.waitersHeadAddr = head
        sc.selfWaiter.signaled = 1u32
        sc.depth = 2u64
        sc.reentered = 0u8
        let scPtr = CPointer<CjwMonitorScope>(inout sc)
        let scAddr = UInt32(scPtr.toUIntNative())
        reenterMonitor(scPtr)
        let okBasic = wasmReadU8(scAddr + MON_SCOPE_REENTERED_OFF) == 1u8 &&
            wasmAtomicLoadU32(scAddr + MON_SCOPE_SIGNALED_OFF, CJW_MEM_SEQ_CST) == 1u32 &&
            CJ_MCC_MutexCheckStatus(mtx) &&
            wasmReadI64(mtx + MTX_DEPTH_OFF) == 2i64
        CJ_MCC_MutexUnlock(mtx)
        CJ_MCC_MutexUnlock(mtx)
        check(okBasic, 94u32)

        // GC hook thread-query and infinite atomic-wait checks (run on both threads=OFF and threads=ON).
        check(cjw_selfhost_memory_size() > 0u32, 101u32)
        g_gcHookPhases = 0u32
        g_gcHookThreads = 0u32
        cjw_gc_set_hook(gcHookQueryThreads, CPointer<Unit>())
        let _ = cjw_gc_collect()
        cjw_gc_set_hook(CFunc<(Int32, CPointer<CjwGcStatsAbi>, CPointer<Unit>) -> Unit>(CPointer<Unit>()), CPointer<Unit>())
        check(g_gcHookPhases == 3u32 && g_gcHookThreads >= 1u32, 102u32)

        let waitWord = wasmAllocStatic(4u32)
        wasmWriteU32(waitWord, 0u32)
        g_waitSeenNs = 0i64
        cjw_set_atomic_wait_hooks(atomicWaitProbe, atomicNotifyProbe)
        let _ = cjw_wait_word(waitWord, 0u32, 0x7FFFFFFFFFFFFFFFi64)
        check(g_waitSeenNs == -1i64, 103u32)
        let _ = cjw_wait_word(waitWord, 0u32, -7i64)
        check(g_waitSeenNs == -1i64, 103u32)
        let _ = cjw_wait_word(waitWord, 0u32, 0x7FFFFFFFFFFFFFFEi64)
        check(g_waitSeenNs == 0x7FFFFFFFFFFFFFFEi64, 103u32)
        g_hasAtomicWaitHook = 0u8

        if (!WASM_THREADS) { return }

        // 2. Exact Bug 4 lost-wakeup race + Bug 3 default memory.atomic.wait32/notify on contended Mutex!
        let raceMtx = wasmAllocStatic(64u32)
        let _ = CJ_MCC_MutexInit(raceMtx)
        let raceHead = wasmAllocStatic(4u32)
        let scopeBuf = calloc(1, sizeOf<CjwMonitorScope>())
        let scopeAddr = UInt32(scopeBuf.toUIntNative())
        let scopePtr = CPointer<CjwMonitorScope>(scopeBuf)
        var initSc = CjwMonitorScope()
        initSc.mutex = raceMtx
        initSc.waitersHeadAddr = raceHead
        initSc.selfWaiter.next = 0u32
        initSc.selfWaiter.signaled = 0u32
        initSc.depth = 2u64
        initSc.reentered = 0u8
        scopePtr.write(0, initSc)
        wasmWriteU32(raceHead, scopeAddr + MON_SCOPE_SELF_OFF)

        g_rmMtx = raceMtx
        g_rmHead = raceHead
        g_rmScopeAddr = scopeAddr
        g_rmMainCtx = cjw_context()
        g_lastErrorCode = CJW_ERR_NONE
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_rmStage), 0u32, CJW_MEM_RELEASE)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_rmDone), 0u32, CJW_MEM_RELEASE)

        let rmFn: CFunc<(CPointer<UInt8>, UInt32, UInt32) -> Unit> = rmRaceWorker
        let rmTid = CJ_MCC_NewCJThreadNoReturn(UInt32(CPointer<Unit>(rmFn).toUIntNative()), 0u32, 0u32, 0u32)
        while (ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_rmStage), CJW_MEM_ACQUIRE) == 0u32) {
            cjw_safepoint()
        }
        reenterMonitor(scopePtr)
        let sigAfter = wasmAtomicLoadU32(scopeAddr + MON_SCOPE_SIGNALED_OFF, CJW_MEM_SEQ_CST)
        let reentAfter = wasmReadU8(scopeAddr + MON_SCOPE_REENTERED_OFF)
        let depthAfter = wasmReadI64(raceMtx + MTX_DEPTH_OFF)
        CJ_MCC_MutexUnlock(raceMtx)
        CJ_MCC_MutexUnlock(raceMtx)
        while (ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_rmDone), CJW_MEM_ACQUIRE) == 0u32) {
            cjw_safepoint()
        }
        free(scopeBuf)
        check(
            rmTid != 0u32 && sigAfter == 1u32 && reentAfter == 1u8 &&
            depthAfter == 2i64 && g_lastErrorCode == CJW_ERR_NONE,
            95u32
        )

        // 3. Contended MonitorWait/MonitorNotify & FutureWait/FutureNotifyAll via default wait32/notify.
        let sMtx = wasmAllocStatic(64u32)
        let _ = CJ_MCC_MutexInit(sMtx)
        let sMon = wasmAllocStatic(64u32)
        wasmWriteU32(sMon + MON_MUTEX_OFF, sMtx)
        let _ = CJ_MCC_WaitQueueForMonitorInit(sMon)
        let sFut = wasmAllocStatic(64u32)
        CJ_MCC_FutureInit(sFut)
        g_syncMtx = sMtx
        g_syncMon = sMon
        g_syncFut = sFut
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_syncMonFlag), 0u32, CJW_MEM_RELEASE)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_syncFutFlag), 0u32, CJW_MEM_RELEASE)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_syncWorkerDone), 0u32, CJW_MEM_RELEASE)

        CJ_MCC_MutexLock(sMtx)
        let syncFn: CFunc<(CPointer<UInt8>, UInt32, UInt32) -> Unit> = syncWaitNotifyWorker
        let syncTid = CJ_MCC_NewCJThreadNoReturn(UInt32(CPointer<Unit>(syncFn).toUIntNative()), 0u32, 0u32, 0u32)
        let woken = CJ_MCC_MonitorWait(sMon, 5000000000i64)
        CJ_MCC_MutexUnlock(sMtx)
        CJ_MCC_FutureWait(sFut, 5000000000i64)
        while (ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_syncWorkerDone), CJW_MEM_ACQUIRE) == 0u32) {
            cjw_safepoint()
        }
        check(
            syncTid != 0u32 && woken == 1u8 &&
            CJ_MCC_FutureIsComplete(sFut) == 1u8 &&
            ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_syncMonFlag), CJW_MEM_ACQUIRE) == 1u32 &&
            ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_syncFutFlag), CJW_MEM_ACQUIRE) == 1u32 &&
            g_lastErrorCode == CJW_ERR_NONE,
            96u32
        )

        // 4. Bug 2: targeted CjwExecContext writes preserve sibling fields under concurrent detach.
        let savedObj = CJ_MCC_GetCurrentCJThreadObject()
        CJ_MCC_SetCurrentCJThreadObject(0xCAFEBABEu32)
        let nameBuf = wasmAllocStatic(8u32)
        wasmWriteU8(nameBuf, 109u8); wasmWriteU8(nameBuf + 1u32, 97u8)
        wasmWriteU8(nameBuf + 2u32, 105u8); wasmWriteU8(nameBuf + 3u32, 110u8); wasmWriteU8(nameBuf + 4u32, 0u8)
        CJ_MRT_SetCJThreadName(CJ_MRT_GetCurrentCJThread(), nameBuf, 4u32)
        ptrAtomicStore<UInt32>(CPointer<UInt32>(inout g_ctxWorkerDone), 0u32, CJW_MEM_RELEASE)
        let ctxFn: CFunc<(CPointer<UInt8>, UInt32, UInt32) -> Unit> = ctxMutatorWorker
        let ctxFnAddr = UInt32(CPointer<Unit>(ctxFn).toUIntNative())
        let _ = CJ_MCC_NewCJThreadNoReturn(ctxFnAddr, 0u32, 0u32, 0u32)
        let _ = CJ_MCC_NewCJThreadNoReturn(ctxFnAddr, 0u32, 0u32, 0u32)
        while (ptrAtomicLoad<UInt32>(CPointer<UInt32>(inout g_ctxWorkerDone), CJW_MEM_ACQUIRE) < 2u32) {
            cjw_safepoint()
        }
        let mainCtx = cjw_context()
        check(
            CJ_MCC_GetCurrentCJThreadObject() == 0xCAFEBABEu32 &&
            wasmReadU8(mainCtx + CJW_CTX_NAME_OFF) == 109u8,
            97u32
        )
        CJ_MCC_SetCurrentCJThreadObject(savedObj)
    }
}
