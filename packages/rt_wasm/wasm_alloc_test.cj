// Executable Test Suite for Pure-Cangjie Wasm32 Runtime PoC (rt_wasm)
// Tests:
//   1. ABI constants, size-class tables, kClassDivMagic exactness for all 29 classes & 4096 offsets
//   2. Small & large object allocation, 8-byte header, zero-init, I-SLACK, heap queries
//   3. RawArray allocation (primitive, ref array, struct-with-ref array) & 16-byte array header
//   4. Shadow root stack (__cj_root_top), interior/one-past I-SLACK marking, CjwFrameRanges byte scan,
//      static root tables, internal roots, JSPI suspended chains, and host handles
//   5. Transitive mark-from-roots, sweep reclamation, exact byte stats, and 0xDB dead-cell poisoning
//   6. Free-list cell reuse & adjacent large-block run coalescing (zero extra chunks)
//   7. WeakRef clearing (live preserved, dead cleared, non-slot-0 fields traced, weak-to-finalizable cleared)
//   8. Post-STW finalizer queue (rescue + child retention, post-STW drain, nested GC safety, next-GC reclaim)
//   9. Runtime GCTib derivation (nested struct-with-ref generic TypeInfo) & Heap Verifier
//  10. Auto-GC threshold pacing & integrity error detection (negative control)
package rt_wasm

// ---- Global counters for @C finalizer callbacks (no heap closures!) -----------
var g_finCallCount: UInt32 = 0u32
var g_finLastObj: UInt32 = 0u32
var g_finLastTi: UInt32 = 0u32
var g_finChildSeenVal: UInt32 = 0u32
var g_finTriggerAlloc: UInt8 = 0u8
var g_finChildTi: UInt32 = 0u32

@C
public func testFinalizerCb(obj: UInt32, ti: UInt32): Unit {
    unsafe {
        g_finCallCount += 1u32
        g_finLastObj = obj
        g_finLastTi = ti
        // Read child reference at payload +0 (obj + 8) and read its integer payload at child + 8
        let child = wasmReadU32(obj + CJW_OBJECT_HEADER_SIZE)
        if (child != 0u32 && cjw_heap_is_object(child) != 0i32) {
            g_finChildSeenVal = wasmReadU32(child + CJW_OBJECT_HEADER_SIZE)
        }
        // Optionally trigger a nested GC while this finalizer is running to verify g_drainingObj pinning
        if (g_finTriggerAlloc != 0u8) {
            g_finTriggerAlloc = 0u8
            let _ = cjw_gc_collect()
        }
    }
}

// ---- Test Helpers to Construct Wasm32 TypeInfo / GCTib in Non-Heap Linear Memory ----
func makeGCTib(nBytes: UInt32, b0: UInt8, b1: UInt8): UInt32 {
    let addr = wasmAllocStatic(4u32 + nBytes, 4u32)
    wasmWriteU32(addr, nBytes)
    if (nBytes >= 1u32) { wasmWriteU8(addr + 4u32, b0) }
    if (nBytes >= 2u32) { wasmWriteU8(addr + 5u32, b1) }
    return addr
}

func makeTypeInfo(kind: Int8, flag: UInt8, size: UInt32, gctib: UInt32, superTi: UInt32): UInt32 {
    let ti = wasmAllocStatic(CJW_TI_STRUCT_SIZE, 4u32)
    wasmWriteI8(ti + CJW_TI_KIND_OFFSET, kind)
    wasmWriteU8(ti + CJW_TI_FLAG_OFFSET, flag)
    wasmWriteU32(ti + CJW_TI_SIZE_OFFSET, size)
    wasmWriteU32(ti + CJW_TI_GCTIB_OFFSET, gctib)
    wasmWriteU32(ti + CJW_TI_SUPER_OFFSET, superTi)
    return ti
}

@FastNative
foreign func putchar(c: Int32): Int32

var g_passCount: Int64 = 0
var g_failCount: Int64 = 0

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func printUInt64(val: UInt64): Unit {
    if (val >= 10u64) {
        printUInt64(val / 10u64)
    }
    unsafe { let _ = putchar(Int32(48u64 + (val % 10u64))) }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func printFailId(id: UInt32): Unit {
    unsafe {
        let _ = putchar(91i32)  // '['
        let _ = putchar(70i32)  // 'F'
        let _ = putchar(65i32)  // 'A'
        let _ = putchar(73i32)  // 'I'
        let _ = putchar(76i32)  // 'L'
        let _ = putchar(93i32)  // ']'
        let _ = putchar(32i32)  // ' '
        let _ = putchar(35i32)  // '#'
        printUInt64(UInt64(id))
        let _ = putchar(10i32)  // '\n'
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func printSummary(pass: Int64, fail: Int64): Unit {
    unsafe {
        // "rt_wasm self-hosted test suite: <pass> passed, <fail> failed\n"
        let _ = putchar(114i32); let _ = putchar(116i32); let _ = putchar(95i32)
        let _ = putchar(119i32); let _ = putchar(97i32);  let _ = putchar(115i32); let _ = putchar(109i32)
        let _ = putchar(32i32)
        let _ = putchar(115i32); let _ = putchar(101i32); let _ = putchar(108i32); let _ = putchar(102i32)
        let _ = putchar(45i32)
        let _ = putchar(104i32); let _ = putchar(111i32); let _ = putchar(115i32); let _ = putchar(116i32)
        let _ = putchar(101i32); let _ = putchar(100i32); let _ = putchar(32i32)
        let _ = putchar(116i32); let _ = putchar(101i32); let _ = putchar(115i32); let _ = putchar(116i32)
        let _ = putchar(32i32)
        let _ = putchar(115i32); let _ = putchar(117i32); let _ = putchar(105i32); let _ = putchar(116i32)
        let _ = putchar(101i32); let _ = putchar(58i32);  let _ = putchar(32i32)
        printUInt64(UInt64(pass))
        let _ = putchar(32i32)
        let _ = putchar(112i32); let _ = putchar(97i32); let _ = putchar(115i32); let _ = putchar(115i32)
        let _ = putchar(101i32); let _ = putchar(100i32); let _ = putchar(44i32); let _ = putchar(32i32)
        printUInt64(UInt64(fail))
        let _ = putchar(32i32)
        let _ = putchar(102i32); let _ = putchar(97i32); let _ = putchar(105i32); let _ = putchar(108i32)
        let _ = putchar(101i32); let _ = putchar(100i32); let _ = putchar(10i32)
    }
}

@NoHeapAlloc
@NoStackGrow
@OverflowWrapping
func check(cond: Bool, id: UInt32): Unit {
    if (cond) {
        g_passCount += 1
    } else {
        g_failCount += 1
        printFailId(id)
    }
}

// ---- Test 1: ABI Constants, Size Classes & kClassDivMagic Exactness -----------
func testAbiAndSizeClasses(): Unit {
    cjwRuntimeInit(64u32)
    check(CJW_OBJECT_HEADER_SIZE == 8u32, 1u32) // T1: 8-byte object header
    check(CJW_ARRAY_LENGTH_OFFSET == 8u32 && CJW_ARRAY_HEADER_SIZE == 16u32, 2u32) // T1: 16-byte array header
    check(CJW_NCLASSES == 29u32, 3u32) // T1: 29 size classes
    check(CJW_BLOCK_BYTES == 4096u32 && CJW_WASM_PAGE == 65536u32, 4u32) // T1: 4KiB block / 64KiB page
    // Verify target pointer-width & C struct ABI layout (wasm32: ptr=4, CjwBlock=24, CjwAllocCursor=32; 64-bit: 8, 40, 40)
    let ptrSz = unsafe { UInt64(sizeOf<CPointer<Unit>>()) }
    let blkSz = unsafe { UInt64(sizeOf<CjwBlock>()) }
    let curSz = unsafe { UInt64(sizeOf<CjwAllocCursor>()) }
    let abiOk = (ptrSz == 4u64 && blkSz == 24u64 && curSz == 32u64) ||
                (ptrSz == 8u64 && blkSz == 40u64 && curSz == 40u64)
    check(abiOk, 78u32) // T1: target pointer-width & C struct ABI layout exact
    check(!g_memBase.isNull(), 79u32) // T1: arena backing memory allocated

    // Verify kClassDivMagic[cls] produces exact floor(off / cell) for every cls in 0..28 and every off in 0..4095
    var magicOk = true
    var cls: UInt32 = 0u32
    while (cls < CJW_NCLASSES) {
        let cell = unsafe { UInt32(g_classBytes.read(Int64(cls))) }
        let magic = unsafe { g_classDivMagic.read(Int64(cls)) }
        var off: UInt32 = 0u32
        while (off < CJW_BLOCK_BYTES) {
            let approx = (off * magic) >> 24
            let exact = off / cell
            if (approx != exact) {
                magicOk = false
                break
            }
            off += 1u32
        }
        if (!magicOk) { break }
        cls += 1u32
    }
    check(magicOk, 5u32) // T1: kClassDivMagic exact across all 29 classes x 4096 offsets

    // Verify I-SLACK: for any request size <= 2047, cell > size (so base + size stays inside cell)
    var slackOk = true
    var sz: UInt32 = 1u32
    while (sz <= 2047u32) {
        let c = sizeClassOf(sz + 1u32)
        if (c >= CJW_NCLASSES) { slackOk = false; break }
        let cell = unsafe { UInt32(g_classBytes.read(Int64(c))) }
        if (cell <= sz) { slackOk = false; break }
        sz += 1u32
    }
    check(slackOk, 6u32) // T1: I-SLACK strict inequality cell > size for all small sizes 1..2047
    // size == 2048 -> size + 1 == 2049 > CJW_SMALL_MAX -> large class (CJW_NCLASSES)
    check(sizeClassOf(2049u32) == CJW_NCLASSES, 7u32) // T1: size=2048 promotes to large due to I-SLACK
    cjwRuntimeDestroy()
}

// ---- Test 2: Small & Large Allocation, 8-Byte Header, Heap Queries ------------
func testSmallAndLargeAllocation(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 16u32, 0u32, 0u32)

    let o1 = cjw_mcc_NewObject(leafTi, 16u32) // 16 + 1 = 17 -> class 1 = 24B cell
    let o2 = cjw_mcc_NewObject(leafTi, 8u32)  // 8 + 1 = 9 -> class 0 = 16B cell
    let oLarge = cjw_mcc_NewObject(leafTi, 5000u32) // (5000 + 4096) >> 12 = 2 blocks = 8192B

    check(o1 != 0u32 && (o1 & 7u32) == 0u32, 8u32) // T2: o1 8-byte aligned
    check(cjwObjTi(o1) == leafTi, 9u32) // T2: o1 TypeInfo stored at offset 0
    check(wasmReadU32(o1 + 4u32) == 0u32 && wasmReadU32(o1 + 8u32) == 0u32, 10u32) // T2: o1 zero-initialized
    check(cjw_heap_is_object(o1) == 1i32 && cjw_heap_contains(o1) == 1i32, 11u32) // T2: o1 is_object & contains
    check(cjw_heap_object_bytes(o1) == 24u32, 12u32) // T2: o1 size=16 gets 24B cell (I-SLACK)
    check(cjw_heap_object_bytes(o2) == 16u32, 13u32) // T2: o2 size=8 gets 16B cell (I-SLACK)
    check(cjw_heap_is_object(o1 + 8u32) == 0i32, 14u32) // T2: interior address is not object start
    check(cjw_heap_contains(leafTi) == 0i32, 15u32) // T2: static TypeInfo is outside managed heap

    check(oLarge != 0u32 && (oLarge & 4095u32) == 0u32, 16u32) // T2: large object block-aligned
    check(cjw_heap_is_object(oLarge) == 1i32, 17u32) // T2: large object is_object
    check(cjw_heap_object_bytes(oLarge) == 8192u32, 18u32) // T2: large object 5000B gets 2 blocks (8192B)
    check(cjw_heap_is_object(oLarge + 4096u32) == 0i32, 19u32) // T2: large continuation block not object start

    cjwRuntimeDestroy()
    }
}

// ---- Test 3: RawArray Allocation & Element Tracing (Prim / Ref / Struct) ------
func testArraysAndTracing(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()

    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 16u32, 0u32, 0u32)
    let int32Ti = makeTypeInfo(10i8, 0u8, 4u32, 0u32, 0u32) // primitive kind > 0
    let primArrTi = makeTypeInfo(CJW_KIND_RAWARRAY, 0u8, 4u32, 0u32, int32Ti)
    let objArrTi = makeTypeInfo(CJW_KIND_RAWARRAY, 0u8, 4u32, 0u32, leafTi)

    // Struct component: 8 bytes { int32 @ +0, ref @ +4 } -> gctib bit 1 = 0x02
    let structTib = makeGCTib(1u32, 0x02u8, 0u8)
    let structCompTi = makeTypeInfo(CJW_KIND_STRUCT, CJW_FLAG_HAS_REF_FIELD_BIT, 8u32, structTib, 0u32)
    let structArrTi = makeTypeInfo(CJW_KIND_RAWARRAY, 0u8, 4u32, 0u32, structCompTi)

    let primArr = cjw_mcc_NewArray32(primArrTi, 10, 0)
    check(cjwObjTi(primArr) == primArrTi && wasmReadI64(primArr + CJW_ARRAY_LENGTH_OFFSET) == 10, 20u32) // T3: prim array header

    let elemA = cjw_mcc_NewObject(leafTi, 16u32)
    let elemB = cjw_mcc_NewObject(leafTi, 16u32)
    let deadObj = cjw_mcc_NewObject(leafTi, 16u32)
    let refArr = cjw_mcc_NewObjArray(objArrTi, 2, 0)
    wasmWriteU32(refArr + CJW_ARRAY_HEADER_SIZE, elemA)
    wasmWriteU32(refArr + CJW_ARRAY_HEADER_SIZE + 4u32, elemB)

    let structElemObj = cjw_mcc_NewObject(leafTi, 16u32)
    let structArr = cjw_mcc_NewArray(structArrTi, 2, 0)
    wasmWriteU32(structArr + CJW_ARRAY_HEADER_SIZE + 4u32, structElemObj) // elem 0 ref @ +4
    wasmWriteU32(structArr + CJW_ARRAY_HEADER_SIZE + 8u32 + 4u32, 0u32)   // elem 1 ref = null

    // Root primArr, refArr, structArr via shadow frame
    let frame = wasmAllocStatic(32u32, 4u32)
    cjwFramePush(frame, 0u32, 3u32)
    cjwFrameSetSlot(frame, 0u32, primArr)
    cjwFrameSetSlot(frame, 1u32, refArr)
    cjwFrameSetSlot(frame, 2u32, structArr)

    let freed = cjw_gc_collect()
    check(freed == 24u64, 21u32) // T3: only unrooted deadObj (24B) freed
    check(cjw_heap_is_object(elemA) == 1i32 && cjw_heap_is_object(elemB) == 1i32, 22u32) // T3: ref array elements survive
    check(cjw_heap_is_object(structElemObj) == 1i32, 23u32) // T3: struct array GCTib ref survives
    check(cjw_heap_is_object(deadObj) == 0i32, 24u32) // T3: unrooted deadObj reclaimed

    cjwFramePop(frame)
    cjwRuntimeDestroy()
    }
}

// ---- Test 4: Shadow Roots, I-SLACK Interior/One-Past, Ranges, Static/Internal/JSPI/Handles ----
func testAllRootSources(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()

    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 24u32, 0u32, 0u32)
    let oExact = cjw_mcc_NewObject(leafTi, 24u32)       // class 2 = 32B
    let oInterior = cjw_mcc_NewObject(leafTi, 24u32)    // rooted via +12 interior ptr
    let oOnePast = cjw_mcc_NewObject(leafTi, 24u32)     // rooted via +24 one-past ptr (I-SLACK!)
    let oLargeCont = cjw_mcc_NewObject(leafTi, 6000u32) // 2 blocks = 8192B, rooted via +5000 (in BK_LARGE_CONT!)
    let oRange = cjw_mcc_NewObject(leafTi, 24u32)       // rooted via unaligned 4B inside CjwFrameRange
    let oStatic = cjw_mcc_NewObject(leafTi, 24u32)      // rooted via static root table
    let oInternal = cjw_mcc_NewObject(leafTi, 24u32)    // rooted via cjw_add_root
    let oJspi = cjw_mcc_NewObject(leafTi, 24u32)        // rooted via suspended JSPI frame
    let oHandle = cjw_mcc_NewObject(leafTi, 24u32)      // rooted via host handle
    let oDead = cjw_mcc_NewObject(leafTi, 24u32)        // unrooted

    // Suspended JSPI frame pushed first (at higher address, simulating older stack)
    let jspiFrame = wasmAllocStatic(24u32, 4u32)
    cjwFramePush(jspiFrame, 0u32, 1u32)
    cjwFrameSetSlot(jspiFrame, 0u32, oJspi)
    let suspRec = cjwJspiEnterSuspend()

    // Active shadow stack: two frames (callerFrame at higher addr > calleeFrame at lower addr, ascending prev!)
    let stackBuf = wasmAllocStatic(128u32, 4u32)
    let callerFrame = stackBuf + 64u32
    let calleeFrame = stackBuf + 0u32
    // Stack range buffer holding unaligned oRange at offset +1
    let rangeBuf = wasmAllocStatic(16u32, 4u32)
    wasmWriteU8(rangeBuf + 1u32, UInt8(oRange & 0xFFu32))
    wasmWriteU8(rangeBuf + 2u32, UInt8((oRange >> 8) & 0xFFu32))
    wasmWriteU8(rangeBuf + 3u32, UInt8((oRange >> 16) & 0xFFu32))
    wasmWriteU8(rangeBuf + 4u32, UInt8((oRange >> 24) & 0xFFu32))
    let rangesTbl = wasmAllocStatic(12u32, 4u32)
    wasmWriteU32(rangesTbl + 0u32, 1u32)      // nranges = 1
    wasmWriteU32(rangesTbl + 4u32, rangeBuf)  // start
    wasmWriteU32(rangesTbl + 8u32, 8u32)      // bytes

    cjwFramePush(callerFrame, 0u32, 2u32)
    cjwFrameSetSlot(callerFrame, 0u32, oExact)
    cjwFrameSetSlot(callerFrame, 1u32, oLargeCont + 5000u32) // inside BK_LARGE_CONT!

    cjwFramePush(calleeFrame, rangesTbl, 2u32)
    cjwFrameSetSlot(calleeFrame, 0u32, oInterior + 12u32)
    cjwFrameSetSlot(calleeFrame, 1u32, oOnePast + 24u32)     // exact one-past I-SLACK!

    // Static root table
    let staticSlot = wasmAllocStatic(4u32, 4u32)
    wasmWriteU32(staticSlot, oStatic)
    let staticEntries = wasmAllocStatic(4u32, 4u32)
    wasmWriteU32(staticEntries, staticSlot)
    cjw_static_root_table_register(staticEntries, 1u32)

    // Internal root
    let intSlot = wasmAllocStatic(4u32, 4u32)
    wasmWriteU32(intSlot, oInternal)
    cjw_add_root(intSlot)

    // Host handle
    let handle = cjw_handle_acquire(oHandle, 7u32)
    check(cjw_handle_deref(handle, 7u32) == oHandle, 25u32) // T4: host handle deref

    let freed = cjw_gc_collect()
    check(freed == 32u64, 26u32) // T4: only oDead (32B) reclaimed across all root types
    check(cjw_heap_is_object(oExact) == 1i32, 27u32) // T4: exact slot root survived
    check(cjw_heap_is_object(oInterior) == 1i32, 28u32) // T4: interior pointer root survived
    check(cjw_heap_is_object(oOnePast) == 1i32, 29u32) // T4: one-past I-SLACK root survived
    check(cjw_heap_is_object(oLargeCont) == 1i32, 30u32) // T4: large continuation interior root survived
    check(cjw_heap_is_object(oRange) == 1i32, 31u32) // T4: unaligned CjwFrameRanges root survived
    check(cjw_heap_is_object(oStatic) == 1i32, 32u32) // T4: static root table survived
    check(cjw_heap_is_object(oInternal) == 1i32, 33u32) // T4: internal root survived
    check(cjw_heap_is_object(oJspi) == 1i32, 34u32) // T4: JSPI suspended stack root survived
    check(cjw_heap_is_object(oHandle) == 1i32, 35u32) // T4: host handle root survived
    check(cjw_heap_is_object(oDead) == 0i32, 36u32) // T4: unrooted oDead reclaimed

    // Release handle & internal root and verify collection
    cjw_handle_release(handle, 7u32)
    cjw_remove_root(intSlot)
    let freed2 = cjw_gc_collect()
    check(freed2 == 64u64, 37u32) // T4: released handle + internal root (64B) reclaimed
    check(cjw_heap_is_object(oHandle) == 0i32 && cjw_heap_is_object(oInternal) == 0i32, 38u32) // T4: released roots gone

    cjwFramePop(calleeFrame)
    cjwFramePop(callerFrame)
    cjwJspiExitSuspend(suspRec)
    cjwFramePop(jspiFrame)
    cjwRuntimeDestroy()
    }
}

// ---- Test 5: Transitive Graph Marking, Sweep Reclamation & 0xDB Poisoning -----
func testMarkSweepAndPoison(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()
    cjwGcSetPoison(1u8)

    // Node class: 8B header + 2 ref fields (next @ +8, alt @ +12) -> payload 8B, total 16B (cell=24B)
    // GCTib bits: slot 0 & slot 1 => 0x03
    let nodeTib = makeGCTib(1u32, 0x03u8, 0u8)
    let nodeTi = makeTypeInfo(CJW_KIND_CLASS, CJW_FLAG_HAS_REF_FIELD_BIT, 8u32, nodeTib, 0u32)

    // Reachable cycle: a -> b -> c -> a
    let a = cjw_mcc_NewObject(nodeTi, 16u32)
    let b = cjw_mcc_NewObject(nodeTi, 16u32)
    let c = cjw_mcc_NewObject(nodeTi, 16u32)
    wasmWriteU32(a + 8u32, b)
    wasmWriteU32(b + 8u32, c)
    wasmWriteU32(c + 8u32, a)

    // Unreachable cycle: d <-> e
    let d = cjw_mcc_NewObject(nodeTi, 16u32)
    let e = cjw_mcc_NewObject(nodeTi, 16u32)
    wasmWriteU32(d + 8u32, e)
    wasmWriteU32(e + 8u32, d)

    let frame = wasmAllocStatic(16u32, 4u32)
    cjwFramePush(frame, 0u32, 1u32)
    cjwFrameSetSlot(frame, 0u32, a)

    let freed = cjw_gc_collect()
    check(freed == 48u64, 39u32) // T5: unreachable cycle d<->e (2 x 24B = 48B) freed
    check(cjw_heap_is_object(a) == 1i32 && cjw_heap_is_object(b) == 1i32 && cjw_heap_is_object(c) == 1i32, 40u32) // T5: reachable cycle a->b->c->a survives
    check(cjw_heap_is_object(d) == 0i32 && cjw_heap_is_object(e) == 0i32, 41u32) // T5: unreachable cycle reclaimed
    check(wasmReadU8(d) == CJW_POISON && wasmReadU8(e + 8u32) == CJW_POISON, 42u32) // T5: dead cells poisoned with 0xDB
    check(g_stats.lastMarkedObjects == 3u64 && g_stats.liveBytes == 72u64 && g_stats.collections == 1u32, 43u32) // T5: exact GC stats accounting

    cjwFramePop(frame)
    cjwRuntimeDestroy()
    }
}

// ---- Test 6: Free-List Cell Reuse & Block Run Coalescing ----------------------
func testFreeListReuseAndCoalescing(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()
    cjwGcSetPoison(1u8)

    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 16u32, 0u32, 0u32)
    // Allocate 3 small objects in same block; keep only the first so block becomes partial after sweep
    let keep = cjw_mcc_NewObject(leafTi, 16u32)
    let dead1 = cjw_mcc_NewObject(leafTi, 16u32)
    let dead2 = cjw_mcc_NewObject(leafTi, 16u32)
    let frame = wasmAllocStatic(16u32, 4u32)
    cjwFramePush(frame, 0u32, 1u32)
    cjwFrameSetSlot(frame, 0u32, keep)

    let chunksBefore = g_stats.chunks
    let freed = cjw_gc_collect()
    check(freed == 48u64, 44u32) // T6: 2 dead cells freed

    // Reallocate: must reuse dead1 & dead2 addresses from partial block AND zero-fill over 0xDB poison!
    let reused1 = cjw_mcc_NewObject(leafTi, 16u32)
    let reused2 = cjw_mcc_NewObject(leafTi, 16u32)
    check(reused1 == dead1 && reused2 == dead2, 45u32) // T6: partial-block free-list exact cell address reuse
    check(wasmReadU32(reused1 + 8u32) == 0u32 && wasmReadU32(reused2 + 8u32) == 0u32, 46u32) // T6: reused non-fresh cells zeroed over 0xDB poison
    check(g_stats.chunks == chunksBefore, 47u32) // T6: no new chunk grown for small reuse

    // Large run cross-GC coalescing:
    // Allocate l1 (100 blocks) and l2 (100 blocks) in the 256-block chunk (1 block used by `keep`).
    // Keep l1 rooted during GC#1 so l2 (100 blocks) is freed first and merges with the 55-block tail (=155).
    // Then unroot l1 on GC#2: releaseRun(l1, 100) MUST coalesce with its ALREADY-FREE right neighbor (155 -> 255)
    // for a subsequent 200-block allocation to succeed without growing a new chunk!
    let l1 = cjw_mcc_NewObject(leafTi, 100u32 * CJW_BLOCK_BYTES - 16u32) // 100 blocks
    let l2 = cjw_mcc_NewObject(leafTi, 100u32 * CJW_BLOCK_BYTES - 16u32) // 100 blocks
    check(g_stats.chunks == chunksBefore, 48u32) // T6: both 100-block runs fit in first 1MiB chunk
    let _ = l2
    let l1Slot = wasmAllocStatic(4u32, 4u32)
    wasmWriteU32(l1Slot, l1)
    cjw_add_root(l1Slot)
    let _ = cjw_gc_collect() // GC#1: frees l2 (right), l1 stays live
    cjw_remove_root(l1Slot)
    let _ = cjw_gc_collect() // GC#2: frees l1 -> must right-coalesce with already-free l2+tail!

    // Now allocate a single 200-block run: succeeds without growing chunk ONLY if right-coalescing worked!
    let lBig = cjw_mcc_NewObject(leafTi, 200u32 * CJW_BLOCK_BYTES - 16u32)
    check(lBig != 0u32 && g_stats.chunks == chunksBefore, 49u32) // T6: 200-block run fits after cross-GC right-neighbor coalescing without growing new chunk

    // Also test cross-GC left-neighbor coalescing: free lBig, allocate l3 (100B) + l4 (100B),
    // keep l4 rooted on GC#3 (l3 freed left), then unroot l4 on GC#4 (must left-coalesce!).
    let _ = cjw_gc_collect()
    let l3 = cjw_mcc_NewObject(leafTi, 100u32 * CJW_BLOCK_BYTES - 16u32)
    let l4 = cjw_mcc_NewObject(leafTi, 100u32 * CJW_BLOCK_BYTES - 16u32)
    let _ = l3
    let l4Slot = wasmAllocStatic(4u32, 4u32)
    wasmWriteU32(l4Slot, l4)
    cjw_add_root(l4Slot)
    let _ = cjw_gc_collect() // GC#3: frees l3 (left), l4 stays live
    cjw_remove_root(l4Slot)
    let _ = cjw_gc_collect() // GC#4: frees l4 -> must left-coalesce with already-free l3!
    let lBig2 = cjw_mcc_NewObject(leafTi, 200u32 * CJW_BLOCK_BYTES - 16u32)
    check(lBig2 != 0u32 && g_stats.chunks == chunksBefore, 50u32) // T6: 200-block run fits after cross-GC left-neighbor coalescing without growing new chunk

    cjwFramePop(frame)
    cjwRuntimeDestroy()
    }
}

// ---- Test 7: WeakRef Clearing Semantics ---------------------------------------
func testWeakRefClearing(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()

    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 16u32, 0u32, 0u32)
    // WeakRef<T>: payload slot 0 = _value (weak), payload slot 1 = _queue (strong!) -> GCTib bits 0x03
    let weakTib = makeGCTib(1u32, 0x03u8, 0u8)
    let weakTi = makeTypeInfo(CJW_KIND_WEAKREF, CJW_FLAG_HAS_REF_FIELD_BIT, 8u32, weakTib, 0u32)

    // Finalizable target type (to prove WeakRef clears BEFORE finalizer resurrection!)
    let finFnId = cjwRegisterFinalizerFunc(testFinalizerCb)
    let finTi = makeTypeInfo(CJW_KIND_CLASS, CJW_FLAG_HAS_FINALIZER_BIT, 16u32, 0u32, 0u32)
    wasmWriteU32(finTi + CJW_TI_SOURCE_GENERIC_OFFSET, finFnId)

    let liveTarget = cjw_mcc_NewObject(leafTi, 16u32)
    let deadTarget = cjw_mcc_NewObject(leafTi, 16u32)
    let queueObj = cjw_mcc_NewObject(leafTi, 16u32)
    let finTarget = cjw_mcc_OnFinalizerCreated(cjw_mcc_NewObject(finTi, 16u32))

    let wrLive = cjw_mcc_NewWeakRefObject(weakTi, 16u32)
    wasmWriteU32(wrLive + 8u32, liveTarget)
    wasmWriteU32(wrLive + 12u32, queueObj)

    let wrDead = cjw_mcc_NewWeakRefObject(weakTi, 16u32)
    wasmWriteU32(wrDead + 8u32, deadTarget)
    wasmWriteU32(wrDead + 12u32, 0u32)

    let wrFin = cjw_mcc_NewWeakRefObject(weakTi, 16u32)
    wasmWriteU32(wrFin + 8u32, finTarget)

    // Root liveTarget, wrLive, wrDead, wrFin (NOT deadTarget, NOT queueObj, NOT finTarget)
    let frame = wasmAllocStatic(32u32, 4u32)
    cjwFramePush(frame, 0u32, 4u32)
    cjwFrameSetSlot(frame, 0u32, liveTarget)
    cjwFrameSetSlot(frame, 1u32, wrLive)
    cjwFrameSetSlot(frame, 2u32, wrDead)
    cjwFrameSetSlot(frame, 3u32, wrFin)

    g_finCallCount = 0u32
    let _ = cjw_gc_collect()

    check(wasmReadU32(wrLive + 8u32) == liveTarget, 51u32) // T7: WeakRef to strongly-live target preserved
    check(cjw_heap_is_object(queueObj) == 1i32 && wasmReadU32(wrLive + 12u32) == queueObj, 52u32) // T7: WeakRef non-slot-0 field (_queue) strongly traced
    check(wasmReadU32(wrDead + 8u32) == 0u32 && cjw_heap_is_object(deadTarget) == 0i32, 53u32) // T7: WeakRef to unreachable target cleared to NULL & target swept
    check(wasmReadU32(wrFin + 8u32) == 0u32, 54u32) // T7: WeakRef to finalizable-only target cleared BEFORE finalizer resurrection
    check(g_finCallCount == 1u32 && g_finLastObj == finTarget, 55u32) // T7: finalizable target still finalized post-STW

    cjwFramePop(frame)
    cjwRuntimeDestroy()
    }
}

// ---- Test 8: Post-STW Finalizer Queue, Child Survival & Next-GC Reclamation ---
func testFinalizerLifecycle(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()

    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 16u32, 0u32, 0u32)
    // Finalizable parent with 1 ref field (child @ +8) -> GCTib bit 0 = 0x01
    let finTib = makeGCTib(1u32, 0x01u8, 0u8)
    let finFnId = cjwRegisterFinalizerFunc(testFinalizerCb)
    let finTi = makeTypeInfo(
        CJW_KIND_CLASS,
        CJW_FLAG_HAS_REF_FIELD_BIT | CJW_FLAG_HAS_FINALIZER_BIT,
        8u32, finTib, 0u32
    )
    wasmWriteU32(finTi + CJW_TI_SOURCE_GENERIC_OFFSET, finFnId)

    let child = cjw_mcc_NewObject(leafTi, 16u32)
    wasmWriteU32(child + 8u32, 0xCAFEBABEu32)
    let parent = cjw_mcc_OnFinalizerCreated(cjw_mcc_NewObject(finTi, 16u32))
    wasmWriteU32(parent + 8u32, child)

    g_finCallCount = 0u32
    g_finLastObj = 0u32
    g_finChildSeenVal = 0u32
    g_finTriggerAlloc = 1u8 // triggers nested cjw_gc_collect() INSIDE finalizer callback!

    // GC #1: parent & child unreachable -> parent rescued into pendingFinalizers, child kept live,
    // sweep frees 0 bytes, then post-STW cjw_finalizers_drain runs callback!
    let freed1 = cjw_gc_collect()
    check(freed1 == 0u64, 56u32) // T8: GC#1 rescues finalizable parent + child (0 freed during STW)
    check(g_finCallCount == 1u32 && g_finLastObj == parent && g_finLastTi == finTi, 57u32) // T8: post-STW finalizer invoked once with exact (obj, ti)
    check(g_finChildSeenVal == 0xCAFEBABEu32, 58u32) // T8: child payload intact when finalizer runs

    // GC #2: parent already finalized & removed from g_finalizers -> both parent & child reclaimed!
    let freed2 = cjw_gc_collect()
    check(freed2 == 48u64, 59u32) // T8: GC#2 reclaims finalized parent + child (48B)
    check(cjw_heap_is_object(parent) == 0i32 && cjw_heap_is_object(child) == 0i32, 60u32) // T8: finalized objects swept on next GC
    check(g_finCallCount == 1u32, 61u32) // T8: finalizer never invoked twice

    cjwRuntimeDestroy()
    }
}

// ---- Test 9: Runtime GCTib Derivation (Instantiated Generic) & Heap Verifier --
func testDerivedGCTibAndVerifier(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()

    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 16u32, 0u32, 0u32)
    let intTi = makeTypeInfo(10i8, 0u8, 4u32, 0u32, 0u32)
    let fakeTT = wasmAllocStatic(CJW_TT_STRUCT_SIZE, 4u32)

    // Inner struct { val: Int32 @ +0, ptr: Ref @ +4 }, runtime-instantiated (gctib = 0!)
    let innerOffs = wasmAllocStatic(8u32, 4u32)
    wasmWriteU32(innerOffs + 0u32, 0u32)
    wasmWriteU32(innerOffs + 4u32, 4u32)
    let innerFields = wasmAllocStatic(8u32, 4u32)
    wasmWriteU32(innerFields + 0u32, intTi)
    wasmWriteU32(innerFields + 4u32, leafTi)
    let innerStructTi = makeTypeInfo(CJW_KIND_STRUCT, CJW_FLAG_HAS_REF_FIELD_BIT, 8u32, 0u32, 0u32)
    wasmWriteU16(innerStructTi + CJW_TI_FIELDNUM_OFFSET, 2u16)
    wasmWriteU32(innerStructTi + CJW_TI_OFFSETS_OFFSET, innerOffs)
    wasmWriteU32(innerStructTi + CJW_TI_SOURCE_GENERIC_OFFSET, fakeTT)
    wasmWriteU32(innerStructTi + CJW_TI_FIELDS_OFFSET, innerFields)

    // Outer generic Box<Inner>: { directRef @ +0, innerStruct @ +4 } -> size 12, gctib = 0!
    // Derived GCTib must mark slot 0 (off 0) and slot 2 (off 4 + 4 = 8) => bits[0] = 0b101 = 0x05!
    let outerOffs = wasmAllocStatic(8u32, 4u32)
    wasmWriteU32(outerOffs + 0u32, 0u32)
    wasmWriteU32(outerOffs + 4u32, 4u32)
    let outerFields = wasmAllocStatic(8u32, 4u32)
    wasmWriteU32(outerFields + 0u32, leafTi)
    wasmWriteU32(outerFields + 4u32, innerStructTi)
    let outerTi = makeTypeInfo(CJW_KIND_CLASS, CJW_FLAG_HAS_REF_FIELD_BIT, 12u32, 0u32, 0u32)
    wasmWriteU16(outerTi + CJW_TI_FIELDNUM_OFFSET, 2u16)
    wasmWriteU32(outerTi + CJW_TI_OFFSETS_OFFSET, outerOffs)
    wasmWriteU32(outerTi + CJW_TI_SOURCE_GENERIC_OFFSET, fakeTT)
    wasmWriteU32(outerTi + CJW_TI_FIELDS_OFFSET, outerFields)

    let r0 = cjw_mcc_NewObject(leafTi, 16u32)
    let r2 = cjw_mcc_NewObject(leafTi, 16u32)
    let boxObj = cjw_mcc_NewObject(outerTi, 24u32)
    wasmWriteU32(boxObj + 8u32 + 0u32, r0)
    wasmWriteU32(boxObj + 8u32 + 4u32, 0x12345678u32)
    wasmWriteU32(boxObj + 8u32 + 8u32, r2)

    let frame = wasmAllocStatic(16u32, 4u32)
    cjwFramePush(frame, 0u32, 1u32)
    cjwFrameSetSlot(frame, 0u32, boxObj)

    let _ = cjw_gc_collect()
    let derivedTib = cjwTiGctib(outerTi)
    check(derivedTib != 0u32 && wasmReadU8(derivedTib + 4u32) == 0x05u8, 62u32) // T9: derived GCTib cached with exact nested ref mask 0x05
    check(cjw_heap_is_object(r0) == 1i32 && cjw_heap_is_object(r2) == 1i32, 63u32) // T9: both direct and nested-struct refs survived via derived GCTib
    check(g_stats.derivedGCTibs == 2u32, 64u32) // T9: derivedGCTibs counted both inner & outer

    // Heap verifier check
    var vstats = CjwHeapVerifyStats()
    unsafe {
        let vp = CPointer<CjwHeapVerifyStats>(calloc(1, sizeOf<CjwHeapVerifyStats>()))
        cjw_gc_verify_heap(vp)
        vstats = vp.read(0)
        free(CPointer<Unit>(vp))
    }
    check(vstats.objects == 3u64 && vstats.heapRefs == 2u64 && vstats.untraceable == 0u64 && vstats.unmarkedHeapWords == 0u64, 65u32) // T9: heap verifier confirms 3 live objects, 2 heap refs, 0 untraceable, 0 unmarked words

    cjwFramePop(frame)
    cjwRuntimeDestroy()
    }
}

// ---- Test 10: Auto-GC Threshold Pacing & Integrity Failure Negative Control ---
func testAutoThresholdAndIntegrity(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()
    cjw_gc_set_auto_threshold(1024u32) // collect every 1 KiB allocated

    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 64u32, 0u32, 0u32) // cell = 72B
    var i: UInt32 = 0u32
    while (i < 50u32) {
        let _ = cjw_mcc_NewObject(leafTi, 64u32) // unrooted garbage
        i += 1u32
    }
    check(g_stats.collections >= 3u32 && g_stats.freedBytesTotal > 0u64, 66u32) // T10: auto-GC threshold triggered multiple collections automatically

    // Positive + negative control for GC integrity detection:
    // Create a corrupt reference field pointing to an interior address inside a live object.
    g_abortOnError = 0u8
    g_lastErrorCode = CJW_ERR_NONE
    let refTib = makeGCTib(1u32, 0x01u8, 0u8)
    let refTi = makeTypeInfo(CJW_KIND_CLASS, CJW_FLAG_HAS_REF_FIELD_BIT, 8u32, refTib, 0u32)
    let target = cjw_mcc_NewObject(leafTi, 64u32)
    let holder = cjw_mcc_NewObject(refTi, 16u32)
    wasmWriteU32(holder + 8u32, target + 8u32) // ILLEGAL interior pointer in heap field!
    let frame = wasmAllocStatic(16u32, 4u32)
    cjwFramePush(frame, 0u32, 1u32)
    cjwFrameSetSlot(frame, 0u32, holder)
    let _ = cjw_gc_collect()
    check(g_lastErrorCode == CJW_ERR_INTEGRITY, 67u32) // T10: precise field interior pointer triggers CJW_ERR_INTEGRITY
    g_abortOnError = 1u8

    cjwFramePop(frame)
    cjwRuntimeDestroy()
    }
}

// ---- Test 11: Regression for High Size Classes (23..28) & Array Overflow Wraparound ----
func testHighSizeClassesAndArrayOverflow(): Unit {
    unsafe {
    cjwRuntimeInit(64u32)
    cjw_gc_enable()
    cjwGcSetPoison(1u8)

    // Regression 1: Exercise size classes 23..28 (640..2048 B) across allocation, sweep, and reuse!
    // Previously g_cursors was allocated/zeroed with 32B stride instead of sizeOf<CjwAllocCursor>() (40B),
    // causing OOB writes and stale cursor pointers across GC for classes 23..28.
    let bigSmallTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 2000u32, 0u32, 0u32)
    let cls28a = cjw_mcc_NewObject(bigSmallTi, 2000u32) // 2000 + 1 = 2001 -> class 28 (2048B cell, 2 cells/block)
    let cls28b = cjw_mcc_NewObject(bigSmallTi, 2000u32)
    check(cjw_heap_object_bytes(cls28a) == 2048u32 && cjw_heap_object_bytes(cls28b) == 2048u32, 68u32) // T11: size class 28 allocates 2048B cells cleanly
    wasmWriteU32(cls28a + 1996u32, 0xDEADBEEFu32)
    wasmWriteU32(cls28b + 1996u32, 0x11223344u32)

    // Also touch every size class 0..28 before sweep
    var cls: UInt32 = 0u32
    while (cls < CJW_NCLASSES) {
        let cell = UInt32(g_classBytes.read(Int64(cls)))
        let p = cjw_mcc_NewObject(bigSmallTi, cell - 1u32)
        if (cjw_heap_object_bytes(p) != cell) {
            check(false, 69u32) // T11: size class exact cell match
            break
        }
        cls += 1u32
    }
    check(cls == CJW_NCLASSES, 70u32) // T11: all 29 size classes (0..28) allocated without cursor OOB

    // Keep cls28a rooted, drop cls28b + all loop allocations -> sweep must reset g_cursors[28] cleanly!
    let frame = wasmAllocStatic(16u32, 4u32)
    cjwFramePush(frame, 0u32, 1u32)
    cjwFrameSetSlot(frame, 0u32, cls28a)
    let freed1 = cjw_gc_collect()
    check(freed1 > 2048u64 && cjw_heap_is_object(cls28a) == 1i32 && cjw_heap_is_object(cls28b) == 0i32, 71u32) // T11: class 28 survivor kept and dead cell swept
    check(wasmReadU32(cls28a + 1996u32) == 0xDEADBEEFu32, 72u32) // T11: class 28 survivor payload intact

    // Reallocate class 28: must reuse cls28b cell cleanly with zeroed payload (proves cursor[28] reset!)
    let cls28Reused = cjw_mcc_NewObject(bigSmallTi, 2000u32)
    check(cls28Reused == cls28b && wasmReadU32(cls28Reused + 1996u32) == 0u32, 73u32) // T11: class 28 cursor properly zeroed on sweep & reuses swept cell
    cjwFramePop(frame)

    // Sweep cls28a & cls28Reused completely (releases the entire class 28 block to BK_FREE),
    // then allocate class 28 again to prove cursor[28] does not hold a stale freed block pointer!
    let freed2 = cjw_gc_collect()
    check(freed2 == 4096u64, 74u32) // T11: full class 28 block (2 x 2048B) reclaimed on second GC
    let cls28Fresh = cjw_mcc_NewObject(bigSmallTi, 2000u32)
    check(cls28Fresh != 0u32 && cjw_heap_is_object(cls28Fresh) == 1i32 && wasmReadU32(cls28Fresh + 8u32) == 0u32, 75u32) // T11: fresh class 28 allocation succeeds cleanly after full block release

    // Regression 2: Array length * elemBytes UInt64 multiplication wraparound under @OverflowWrapping!
    let int64Ti = makeTypeInfo(11i8, 0u8, 8u32, 0u32, 0u32)
    let arr64Ti = makeTypeInfo(CJW_KIND_RAWARRAY, 0u8, 4u32, 0u32, int64Ti)
    let int32Ti = makeTypeInfo(10i8, 0u8, 4u32, 0u32, 0u32)
    let arr32Ti = makeTypeInfo(CJW_KIND_RAWARRAY, 0u8, 4u32, 0u32, int32Ti)

    g_abortOnError = 0u8
    g_lastErrorCode = CJW_ERR_NONE
    // 0x2000000000000001 * 8 wraps modulo 2^64 to 8 (+16 header = 24)! Must reject with CJW_ERR_OOM!
    let wrap64 = cjw_mcc_NewArray64(arr64Ti, 0x2000000000000001i64, 0)
    check(wrap64 == 0u32 && g_lastErrorCode == CJW_ERR_OOM, 76u32) // T11: NewArray64(0x2000000000000001) rejected with CJW_ERR_OOM (no UInt64 wraparound)

    g_lastErrorCode = CJW_ERR_NONE
    // 0x4000000000000001 * 4 wraps modulo 2^64 to 4 (+16 header = 20)! Must reject with CJW_ERR_OOM!
    let wrap32 = cjw_mcc_NewArray32(arr32Ti, 0x4000000000000001i64, 0)
    check(wrap32 == 0u32 && g_lastErrorCode == CJW_ERR_OOM, 77u32) // T11: NewArray32(0x4000000000000001) rejected with CJW_ERR_OOM (no UInt64 wraparound)
    g_abortOnError = 1u8

    cjwRuntimeDestroy()
    }
}

// ---- Test 12: Direct Wasm32 Linear Memory (g_memBase == 0 + memory.grow) ------
// Exercised on real wasm32-wasi via wasm32_wasi_harness.c (__builtin_wasm_memory_grow).
@C
public func rt_wasm_run_direct_wasm_mem_test(
    growFn: CFunc<(UInt32) -> UInt32>,
    sizeFn: CFunc<() -> UInt32>,
    staticBase: UInt32,
    staticLimit: UInt32
): Int32 {
    unsafe {
    let failBefore = g_failCount
    cjwRuntimeInitDirectWasmMemory(growFn, sizeFn, staticBase, staticLimit)
    cjw_gc_enable()
    cjwGcSetPoison(1u8)

    let pagesBefore = wasmMemorySizePages()
    check(g_memBase.isNull() && g_directWasmMem == 1u8, 80u32) // T12: direct wasm32 linear memory (g_memBase == 0)

    let leafTi = makeTypeInfo(CJW_KIND_CLASS, 0u8, 16u32, 0u32, 0u32)
    let refTib = makeGCTib(1u32, 0x01u8, 0u8)
    let nodeTi = makeTypeInfo(CJW_KIND_CLASS, CJW_FLAG_HAS_REF_FIELD_BIT, 16u32, refTib, 0u32)

    let rootObj = cjw_mcc_NewObject(nodeTi, 16u32)
    let childObj = cjw_mcc_NewObject(leafTi, 16u32)
    let deadObj = cjw_mcc_NewObject(leafTi, 16u32)
    let pagesAfter = wasmMemorySizePages()

    // Direct memory.grow must have grown Wasm linear memory 0 by >= 16 pages (1 MiB chunk)
    check(pagesAfter >= pagesBefore + 16u32, 81u32) // T12: real wasm32 memory.grow grew linear memory by >= 16 pages
    check(rootObj >= pagesBefore * CJW_WASM_PAGE && cjw_heap_is_object(rootObj) == 1i32, 82u32) // T12: direct WasmPtr inside grown linear memory

    wasmWriteU32(rootObj + CJW_OBJECT_HEADER_SIZE, childObj)
    wasmWriteU32(childObj + CJW_OBJECT_HEADER_SIZE, 0xCAFEBABEu32)

    let frame = wasmAllocStatic(16u32, 4u32)
    cjwFramePush(frame, 0u32, 1u32)
    cjwFrameSetSlot(frame, 0u32, rootObj)

    let freed = cjw_gc_collect()
    check(freed == 24u64 && cjw_heap_is_object(childObj) == 1i32 && cjw_heap_is_object(deadObj) == 0i32, 83u32) // T12: direct linear-memory mark & sweep
    check(wasmReadU32(childObj + CJW_OBJECT_HEADER_SIZE) == 0xCAFEBABEu32, 84u32) // T12: survivor payload intact in Wasm linear memory 0

    var vs = CjwHeapVerifyStats()
    cjw_gc_verify_heap(inout vs)
    check(vs.objects == 2u64 && vs.heapRefs == 1u64 && vs.untraceable == 0u64 && vs.unmarkedHeapWords == 0u64, 85u32) // T12: heap verifier green on direct Wasm linear memory

    cjwFramePop(frame)
    cjwRuntimeDestroy()
    return Int32(g_failCount - failBefore)
    }
}

@C
public func rt_wasm_get_pass_count(): Int64 { return g_passCount }

@C
public func rt_wasm_get_fail_count(): Int64 { return g_failCount }

@C
public func rt_wasm_run_all_tests(): Int32 {
    g_passCount = 0
    g_failCount = 0
    testAbiAndSizeClasses()
    testSmallAndLargeAllocation()
    testArraysAndTracing()
    testAllRootSources()
    testMarkSweepAndPoison()
    testFreeListReuseAndCoalescing()
    testWeakRefClearing()
    testFinalizerLifecycle()
    testDerivedGCTibAndVerifier()
    testAutoThresholdAndIntegrity()
    testHighSizeClassesAndArrayOverflow()
    printSummary(g_passCount, g_failCount)
    return Int32(g_failCount)
}

main(): Int64 {
    if (unsafe { rt_wasm_run_all_tests() } != 0i32) { return 1 }
    return 0
}
