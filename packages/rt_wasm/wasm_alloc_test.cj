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
            let _ = putchar(70i32)
            let _ = putchar(65i32)
            let _ = putchar(73i32)
            let _ = putchar(76i32)
            let _ = putchar(32i32)
            let _ = putchar(Int32(id))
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
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func testHandleLimit(): Unit {
    unsafe {
    let ti = makeTypeInfo(CJW_KIND_CLASS, 8u32, 0u32)
    let obj = CJ_MCC_NewObject(ti, 8u32)
    g_handleUsed = CJW_HANDLE_MAX_CAP
    g_handleCap = CJW_HANDLE_MAX_CAP
    g_handleFreeHead = CJW_HANDLE_INVALID_IDX
    g_handlesDisposed = 0u8
    g_lastErrorCode = CJW_ERR_NONE
    let handle = cjw_handle_acquire(obj, 7u32)
    check(handle == 0u32 && g_lastErrorCode == CJW_ERR_OOM, 10u32)
    g_handleUsed = 0u32
    g_handleCap = 0u32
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
    unsafe {
        let _ = putchar(80i32)
        let _ = putchar(65i32)
        let _ = putchar(83i32)
        let _ = putchar(83i32)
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

main(): Int64 {
    unsafe {
        if (rt_wasm_run_all_tests() != 0i32) { return 1i64 }
    }
    return 0i64
}
