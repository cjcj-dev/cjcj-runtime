package rt_loader

import rt_mem.{rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64, atomicStoreReleaseU64}
import rt_sys.{vmemCommitAnon, vmemRelease}

// Regression test for Bug 6: loaderIndexImageMetadata must reuse cleared
// outer-extension slots after loaderPurgeImageMetadata instead of exhausting
// TIM_MAX_OUTER_EXTS across unload/reload cycles.
@C
func outerExtSlotReuse(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }

    let hdr = page
    let slot = page + 512u64
    let ed = page + 1024u64

    // Minimal valid CJFileHeaderV2 with 1 OuterTypeExtension entry pointing to `ed`.
    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let tableOff = hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_OUTER_TYPE_EXTENSIONS) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(tableOff, slot)
    rawWriteU64(tableOff + 8u64, slot + 4u64)
    rawWriteU32(slot, UInt32(ed - slot))

    let mgr = timManager()
    if (mgr == 0u64) { return 2i32 }

    var cycle = 0u64
    let total = TIM_MAX_OUTER_EXTS + 64u64
    while (cycle < total) {
        let _ = loaderIndexImageMetadata(hdr)
        let cnt = rawReadU64(mgr + TIM_OFF_EXT_COUNT)
        let list = rawReadU64(mgr + TIM_OFF_EXT_LIST)
        if (cnt != 1u64 || rawReadU64(list + OEXT_OFF_ED) != ed) {
            let _ = vmemRelease(page, 4096u64)
            return 3i32
        }
        let _ = loaderPurgeImageMetadata(hdr)
        cycle += 1u64
    }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}

var g_multiDsoOrder: UInt64 = 0u64

@C
func multiDsoInit1(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_multiDsoOrder = g_multiDsoOrder * 10u64 + 1u64
    return 0u64
}

@C
func multiDsoInit2(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_multiDsoOrder = g_multiDsoOrder * 10u64 + 2u64
    return 0u64
}

// Regression test for Wave-2B1 Bug #11: multiple startup DSOs registered via
// loaderLibraryOnLoad before LOADER_HOOK_DLOPEN must all run in registration order.
@C
func multiDsoPendingInit(): Int32 {
    let page = vmemCommitAnon(8192u64)
    if (page == 0u64) { return 1i32 }
    let hdr1 = page
    let hdr2 = page + 4096u64
    let tab1 = page + 1024u64
    let tab2 = page + 5120u64

    let fn1: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = multiDsoInit1
    let fn2: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = multiDsoInit2
    let addr1 = UInt64(CPointer<Unit>(fn1).toUIntNative())
    let addr2 = UInt64(CPointer<Unit>(fn2).toUIntNative())

    rawWriteU32(hdr1 + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr1 + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let t1 = hdr1 + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GLOBAL_INIT_FUNC) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(t1, tab1)
    rawWriteU64(t1 + 8u64, tab1 + 8u64)
    rawWriteU64(tab1, addr1)

    rawWriteU32(hdr2 + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr2 + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let t2 = hdr2 + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GLOBAL_INIT_FUNC) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(t2, tab2)
    rawWriteU64(t2 + 8u64, tab2 + 8u64)
    rawWriteU64(tab2, addr2)

    g_multiDsoOrder = 0u64
    if (loaderLibraryOnLoad(hdr1, 0u32) == 0u64) { return 2i32 }
    if (loaderLibraryOnLoad(hdr2, 0u32) == 0u64) { return 3i32 }
    let _ = loaderRunPendingInitializers(0u64)
    let _ = loaderLibraryUnLoad(hdr2)
    let _ = loaderLibraryUnLoad(hdr1)
    let _ = vmemRelease(page, 8192u64)
    return if (g_multiDsoOrder == 12u64) { 0i32 } else { 4i32 }
}

var g_fakeLogicalTid: UInt64 = 0u64

@C
func fakeLogicalThreadHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return g_fakeLogicalTid
}

// Regression test for Wave-2B1 Bug #13: TIM_OFF_BUILD_OWNER and timCacheable
// must key off logical CJThread ID via LOADER_HOOK_CURRENT_THREAD, not OS TID.
@C
func timBuildOwnerLogicalTid(): Int32 {
    let mgr = timManager()
    if (mgr == 0u64) { return 1i32 }
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 2i32 }
    let tiA = page
    let tiB = page + 256u64
    rawWriteU8(tiA + TI_OFF_TYPE, 0x01u8) // non-generic class
    rawWriteU8(tiB + TI_OFF_TYPE, 0x01u8)
    rawWriteU32(tiA + TI_OFF_UUID, 11u32)
    rawWriteU32(tiB + TI_OFF_UUID, 12u32)

    let hook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = fakeLogicalThreadHook
    let _ = loaderSetRuntimeHook(LOADER_HOOK_CURRENT_THREAD, UInt64(CPointer<Unit>(hook).toUIntNative()))

    // Owner is logical CJThread 0x1001001 (distinct from OS sysCarrierTid).
    let ownerId = 0x1001001u64
    atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_BUILD_OWNER), ownerId)

    g_fakeLogicalTid = ownerId
    let ownerCacheable = timCacheable(mgr, tiA, tiB)
    g_fakeLogicalTid = 0x2002002u64
    let otherCacheable = timCacheable(mgr, tiA, tiB)

    atomicStoreReleaseU64(timU64Ptr(mgr + TIM_OFF_BUILD_OWNER), 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_CURRENT_THREAD, 0u64)
    let _ = vmemRelease(page, 4096u64)
    if (ownerCacheable) { return 3i32 }
    if (!otherCacheable) { return 4i32 }
    return 0i32
}

// Regression test for Wave-2B1 Bug #22: repeated misses on loaderGetTypeByQualifiedName
// and loaderGetTypeTemplate must not leak permanent bump-arena memory.
@C
func qualNameNoArenaLeak(): Int32 {
    let reg = loaderRegistry()
    if (reg == 0u64) { return 1i32 }
    var nameBuf: VArray<UInt8, $24> = [
        115, 116, 100, 46, 99, 111, 114, 101, 58, 58,
        78, 111, 83, 117, 99, 104, 84, 121, 112, 101, 0, 0, 0, 0
    ]
    let namePtr = UInt64(unsafe { CPointer<UInt8>(inout nameBuf).toUIntNative() })
    // Warm up once so initial lazy allocations are excluded.
    let _ = loaderGetTypeByQualifiedName(namePtr)
    let _ = loaderGetTypeTemplate(namePtr)
    let before = rawReadU64(reg + REG_OFF_ARENA_POS)
    var i = 0i64
    while (i < 50) {
        if (loaderGetTypeByQualifiedName(namePtr) != 0u64) { return 2i32 }
        if (loaderGetTypeTemplate(namePtr) != 0u64) { return 3i32 }
        i += 1
    }
    let after = rawReadU64(reg + REG_OFF_ARENA_POS)
    return if (after == before) { 0i32 } else { 4i32 }
}

// Regression test for Wave-3 Bug #7: loaderGetSubPackages must use a stack VArray
// scratch buffer instead of leaking 1 KiB per call from the permanent bump arena.
@C
func loaderSubPkgNoArenaLeak(): Int32 {
    let reg = loaderRegistry()
    if (reg == 0u64) { return 1i32 }
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 2i32 }
    let pkg = page
    let arrayTi = page + 256u64
    // Provide minimal valid TI_OFF_FIELD_NUM=1 + TI_OFF_FIELDS slot so tlFieldType(arrayTi, 0) is valid.
    rawWriteU32(arrayTi + TI_OFF_FIELD_NUM, 1u32)
    rawWriteU64(arrayTi + TI_OFF_FIELDS, page + 512u64)
    // Warm up once so any one-time catalog allocation is excluded.
    let _ = loaderGetSubPackages(pkg, arrayTi)
    let before = rawReadU64(reg + REG_OFF_ARENA_POS)
    var i = 0i64
    while (i < 32) {
        let _ = loaderGetSubPackages(pkg, arrayTi)
        i += 1
    }
    let after = rawReadU64(reg + REG_OFF_ARENA_POS)
    let _ = vmemRelease(page, 4096u64)
    return if (after == before) { 0i32 } else { 3i32 }
}
