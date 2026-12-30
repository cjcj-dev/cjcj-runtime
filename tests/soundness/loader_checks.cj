package rt_loader

import rt_mem.{rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64, atomicLoadAcquireU32, atomicFetchAddU32, atomicStoreReleaseU32, atomicLoadAcquireU64, atomicStoreReleaseU64, cpuPause}
import rt_sys.{vmemCommitAnon, vmemRelease, sysSchedYield}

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

@FastNative
foreign func pthread_create(id: CPointer<UInt64>, attr: UInt64, fn: CFunc<(UInt64) -> UInt64>, arg: UInt64): Int32
@FastNative
foreign func pthread_join(id: UInt64, result: CPointer<UInt64>): Int32

var g_enumRaceGo: UInt32 = 0u32
var g_enumRaceReady: UInt32 = 0u32
var g_enumCtor0Calls: UInt32 = 0u32
var g_enumCtor1Calls: UInt32 = 0u32
var g_enumCtor0Ret: UInt64 = 0u64
var g_enumCtor1Ret: UInt64 = 0u64
var g_enumRaceTi: UInt64 = 0u64
var g_enumRaceGenTi: UInt64 = 0u64

@C
func enumRaceCtor0Fn(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_enumCtor0Calls) }, 1u32)
    // Yield briefly to widen the concurrency window for competing callers.
    sysSchedYield()
    return g_enumCtor0Ret
}

@C
func enumRaceCtor1Fn(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_enumCtor1Calls) }, 1u32)
    sysSchedYield()
    return g_enumCtor1Ret
}

@C
func enumRaceWorker(_: UInt64): UInt64 {
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_enumRaceReady) }, 1u32)
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_enumRaceGo) }) == 0u32) {
        cpuPause()
    }
    timParseStaticEnumCtor(g_enumRaceTi)
    timParseStaticEnumCtor(g_enumRaceGenTi)
    let ei1 = xmEnumInfoParsed(g_enumRaceTi)
    let ei2 = xmEnumInfoParsed(g_enumRaceGenTi)
    if (ei1 == 0u64 || ei2 == 0u64) { return 1u64 }
    let ctors1 = dataRefOffset64(ei1 + EI_OFF_CTORS)
    if (rawReadU64(ctors1 + XM_ECI_OFF_TYPE_INFO) != g_enumCtor0Ret) { return 2u64 }
    if (rawReadU64(ctors1 + ENUM_CTOR_INFO_BYTES + XM_ECI_OFF_TYPE_INFO) != g_enumCtor1Ret) { return 3u64 }
    let ctors2 = dataRefOffset64(ei2 + EI_OFF_CTORS)
    if (rawReadU64(ctors2 + XM_ECI_OFF_TYPE_INFO) != g_enumCtor0Ret) { return 4u64 }
    return 0u64
}

// Regression test for Wave-4 Bugs #1 & #2: concurrent timParseStaticEnumCtor
// must execute non-generic enum ctor thunks exactly once (EI_MODIFIER_PARSING CAS)
// and publish generic FE enum EnumInfo idempotently via TI_OFF_REFLECT CAS.
@C
func enumCtorConcurrentParse(): Int32 {
    let page = vmemCommitAnon(8192u64)
    if (page == 0u64) { return 1i32 }

    let ti = page + 0x100u64
    let ei = page + 0x200u64
    let ctors = page + 0x300u64
    let ctor0Ti = page + 0x400u64
    let ctor1Ti = page + 0x500u64

    let fn0: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = enumRaceCtor0Fn
    let fn1: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = enumRaceCtor1Fn
    let fn0Addr = UInt64(CPointer<Unit>(fn0).toUIntNative())
    let fn1Addr = UInt64(CPointer<Unit>(fn1).toUIntNative())
    g_enumCtor0Ret = ctor0Ti
    g_enumCtor1Ret = ctor1Ti

    // Non-generic parent enum TypeInfo + EnumInfo with 2 ctor thunks.
    rawWriteU8(ti + TI_OFF_TYPE, 23u8) // META_KIND_ENUM
    rawWriteU64(ti + TI_OFF_REFLECT, ei)
    rawWriteU64(ei + EI_OFF_CTORS, ctors - (ei + EI_OFF_CTORS))
    rawWriteU32(ei + EI_OFF_MODIFIER, 0x2000u32) // KIND0, not yet parsed
    rawWriteU32(ei + EI_OFF_CTOR_CNT, 2u32)
    rawWriteU64(ctors + XM_ECI_OFF_TYPE_INFO, fn0Addr)
    rawWriteU64(ctors + ENUM_CTOR_INFO_BYTES + XM_ECI_OFF_TYPE_INFO, fn1Addr)

    // Generic FE-specialized parent enum TypeInfo (source != 0, TI_OFF_REFLECT == 0).
    let genTi = page + 0x600u64
    let tt = page + 0x700u64
    let ttEi = page + 0x800u64
    let ttCtors = page + 0x900u64
    rawWriteU8(genTi + TI_OFF_TYPE, 23u8)
    rawWriteU64(genTi + TI_OFF_SOURCE_GENERIC, tt)
    rawWriteU8(tt + OM_TT_OFF_TYPE, 23u8)
    rawWriteU64(tt + TT_OFF_REFLECT_INFO, ttEi)
    rawWriteU64(ttEi + EI_OFF_CTORS, ttCtors - (ttEi + EI_OFF_CTORS))
    rawWriteU32(ttEi + EI_OFF_MODIFIER, 0x2000u32)
    rawWriteU32(ttEi + EI_OFF_CTOR_CNT, 1u32)
    rawWriteU64(ttCtors + XM_ECI_OFF_TYPE_INFO, fn0Addr)

    g_enumRaceTi = ti
    g_enumRaceGenTi = genTi
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_enumRaceGo) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_enumRaceReady) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_enumCtor0Calls) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_enumCtor1Calls) }, 0u32)

    var tids = VArray<UInt64, $4>(repeat: 0u64)
    var i = 0i64
    while (i < 4) {
        let tidPtr = unsafe { CPointer<UInt64>(inout tids) + i }
        if (unsafe { pthread_create(tidPtr, 0u64, enumRaceWorker, 0u64) } != 0i32) {
            return 2i32
        }
        i += 1
    }
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_enumRaceReady) }) < 4u32) {
        cpuPause()
    }
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_enumRaceGo) }, 1u32)

    i = 0i64
    var failed = 0i32
    while (i < 4) {
        var ret = 0u64
        if (unsafe { pthread_join(tids[i], CPointer<UInt64>(inout ret)) } != 0i32 || ret != 0u64) {
            failed = 3i32
        }
        i += 1
    }
    if (failed != 0i32) { return failed }
    // Non-generic ctor1 was ONLY in the non-generic enum: must be executed EXACTLY ONCE!
    if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_enumCtor1Calls) }) != 1u32) { return 4i32 }
    if ((atomicLoadAcquireU32(timU32Ptr(ei + EI_OFF_MODIFIER)) & EI_MODIFIER_PARSED) == 0u32) { return 5i32 }
    if ((atomicLoadAcquireU32(timU32Ptr(ei + EI_OFF_MODIFIER)) & EI_MODIFIER_PARSING) != 0u32) { return 6i32 }
    let pubGenEi = atomicLoadAcquireU64(timU64Ptr(genTi + TI_OFF_REFLECT))
    if (pubGenEi == 0u64 || (atomicLoadAcquireU32(timU32Ptr(pubGenEi + EI_OFF_MODIFIER)) & EI_MODIFIER_PARSED) == 0u32) {
        return 7i32
    }
    let _ = vmemRelease(page, 8192u64)
    return 0i32
}

// Regression test for bootstrap SIGSEGV:
// 1. Unparsed FE-specialized generic parent enum (TI_OFF_REFLECT == 0, source != 0)
//    must report modifier/kind/non-ctor accurately via template fallback without eager parse.
// 2. Generic descriptor table must grow dynamically past TIM_INIT_DESCS (8192 -> 16384)
//    instead of returning NULL when the initial descriptor capacity is exceeded.
@C
func timGenericDescGrowth(): Int32 {
    let page = vmemCommitAnon(65536u64)
    if (page == 0u64) { return 1i32 }

    // Part 1: unparsed FE-specialized generic parent enum (KIND2 option-like ref enum).
    let genEnum = page + 0x100u64
    let enumTt = page + 0x200u64
    let enumTtEi = page + 0x300u64
    let fieldArr = page + 0x400u64
    let refFieldTi = page + 0x500u64
    rawWriteU8(refFieldTi + TI_OFF_TYPE, 0x01u8) // class (non-Bool)
    rawWriteU64(fieldArr, refFieldTi)
    rawWriteU8(genEnum + TI_OFF_TYPE, 23u8) // META_KIND_ENUM
    rawWriteU8(genEnum + TI_OFF_FLAG, META_FLAG_REFLECTION)
    rawWriteU64(genEnum + TI_OFF_SOURCE_GENERIC, enumTt)
    rawWriteU64(genEnum + TI_OFF_FIELDS, fieldArr)
    rawWriteU8(enumTt + OM_TT_OFF_TYPE, 23u8)
    rawWriteU64(enumTt + TT_OFF_REFLECT_INFO, enumTtEi)
    rawWriteU32(enumTtEi + EI_OFF_MODIFIER, XM_MODIFIER_ENUM_KIND2)

    if (omTypeIsEnumCtor(genEnum) != 0u32) { return 2i32 }
    if ((omTypeGetModifier(genEnum) & XM_MODIFIER_ENUM_KIND2) == 0u32) { return 3i32 }
    if (omTypeIsOptionLikeRefEnum(genEnum) != 1u32) { return 4i32 }
    if (rawReadU64(genEnum + TI_OFF_REFLECT) != 0u64) { return 5i32 }

    // Part 2: instantiate 95*95 = 9025 > TIM_INIT_DESCS (8192) distinct generic TypeInfos.
    let name = page + 0x600u64
    rawWriteU8(name, 80u8)      // 'P'
    rawWriteU8(name + 1u64, 0u8)
    let tt = page + 0x700u64
    rawWriteU64(tt + TT_OFF_NAME, name)
    rawWriteU8(tt + OM_TT_OFF_TYPE, TL_KIND_STRUCT)
    rawWriteU8(tt + TT_OFF_TYPE_ARGS_NUM, 2u8)

    let argBase = page + 0x1000u64
    let argN = 95u64
    var a = 0u64
    while (a < argN) {
        let argTi = argBase + a * 128u64
        rawWriteU64(argTi + TI_OFF_NAME, name)
        rawWriteU8(argTi + TI_OFF_TYPE, TL_KIND_STRUCT)
        rawWriteU32(argTi + TI_OFF_UUID, UInt32(100000u64 + a))
        a += 1u64
    }

    let mgr = timManager()
    if (mgr == 0u64) { return 6i32 }
    var pair = VArray<UInt64, $2>(repeat: 0u64)
    let pairPtr = UInt64(unsafe { CPointer<UInt64>(inout pair).toUIntNative() })
    var firstTi = 0u64
    var lastTi = 0u64
    a = 0u64
    while (a < argN) {
        var b = 0u64
        while (b < argN) {
            rawWriteU64(pairPtr, argBase + a * 128u64)
            rawWriteU64(pairPtr + 8u64, argBase + b * 128u64)
            let created = loaderGetOrCreateTypeInfo(tt, 2u32, pairPtr)
            if (created == 0u64) { return 7i32 }
            if (a == 0u64 && b == 0u64) { firstTi = created }
            if (a == argN - 1u64 && b == argN - 1u64) { lastTi = created }
            b += 1u64
        }
        a += 1u64
    }
    if (rawReadU64(mgr + TIM_OFF_DESC_CAP) < TIM_INIT_DESCS * 2u64) { return 8i32 }
    if (rawReadU64(mgr + TIM_OFF_DESC_COUNT) < argN * argN) { return 9i32 }
    rawWriteU64(pairPtr, argBase)
    rawWriteU64(pairPtr + 8u64, argBase)
    if (loaderGetOrCreateTypeInfo(tt, 2u32, pairPtr) != firstTi) { return 10i32 }
    rawWriteU64(pairPtr, argBase + (argN - 1u64) * 128u64)
    rawWriteU64(pairPtr + 8u64, argBase + (argN - 1u64) * 128u64)
    if (loaderGetOrCreateTypeInfo(tt, 2u32, pairPtr) != lastTi) { return 11i32 }

    let _ = vmemRelease(page, 65536u64)
    return 0i32
}
