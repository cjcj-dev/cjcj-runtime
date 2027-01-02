package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64, rawMemZero, futexMutexLock, futexMutexUnlock, atomicLoadAcquireU32, atomicFetchAddU32, atomicStoreReleaseU32, atomicLoadAcquireU64, atomicStoreReleaseU64, cpuPause}
import rt_sys.{sysMprotect, VMEM_PROT_RW, vmemCommitAnon, vmemGuardPages, vmemRelease, sysSchedYield, osAddrWakeAll32, sysSyscall4}

// Regression test: doubling past the highest power of two must return 0 rather than wrapping.
@C
func fastMapCapacityOverflow(): Int32 {
    let limit = 1u64 << 63u64
    if (tiFastMapNormalizeCapacity(0u64) != 8u64) { return 1i32 }
    if (tiFastMapNormalizeCapacity(9u64) != 16u64) { return 2i32 }
    if (tiFastMapNormalizeCapacity(limit - 1u64) != limit) { return 3i32 }
    if (tiFastMapNormalizeCapacity(limit) != limit) { return 4i32 }
    if (tiFastMapNormalizeCapacity(limit + 1u64) != 0u64) { return 5i32 }
    if (tiFastMapNormalizeCapacity(!0u64) != 0u64) { return 6i32 }
    return 0i32
}

// Regression test: loaderIndexImageMetadata must reuse cleared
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

@C
func nameCatalogOrder(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let name = page + 3073u64
    let other = name + 16u64
    rawWriteU64(name - 1u64, 0x0064726F63655200u64) // unaligned "Record"
    rawWriteU64(other - 1u64, 0x0000726568744F00u64) // "Other"
    var hdr = page
    while (hdr < page + 2048u64) {
        rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
        rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
        let tables = hdr + CJ_HDR_OFF_TABLES
        let ti = hdr + 640u64
        let tt = hdr + 768u64
        rawWriteU64(ti + TI_OFF_NAME, name)
        rawWriteU64(tt + TT_OFF_NAME, name)
        let types = tables + UInt64(CJ_TABLE_TYPE_INFO) * CJ_TABLE_RANGE_BYTES
        let templates = tables + UInt64(CJ_TABLE_TYPE_TEMPLATE) * CJ_TABLE_RANGE_BYTES
        rawWriteU64(types, ti)
        rawWriteU64(types + 8u64, ti + TYPE_INFO_BYTES)
        rawWriteU64(templates, tt)
        rawWriteU64(templates + 8u64, tt + TYPE_TEMPLATE_BYTES)
        if (loaderIndexImageMetadata(hdr) != 2u64) { return 2i32 }
        hdr += 1024u64
    }
    let first = page + 640u64
    let second = first + 1024u64
    if (loaderGetTypeByMangledName(name) != first || loaderGetTypeTemplate(name) != page + 768u64) { return 3i32 }
    let _ = loaderPurgeImageMetadata(page)
    if (loaderGetTypeByMangledName(name) != second || loaderGetTypeTemplate(name) != page + 1792u64) { return 4i32 }
    // Reuse the first slot with a new type name but the original template name.
    rawWriteU64(first + TI_OFF_NAME, other)
    let _ = loaderIndexImageMetadata(page)
    if (loaderGetTypeByMangledName(other) != first || loaderGetTypeByMangledName(name) != second) { return 5i32 }
    if (loaderGetTypeTemplate(name) != page + 768u64) { return 6i32 }
    let _ = loaderPurgeImageMetadata(page + 1024u64)
    let _ = loaderPurgeImageMetadata(page)
    if (loaderGetTypeByMangledName(other) != 0u64 || loaderGetTypeTemplate(name) != 0u64) { return 7i32 }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}

@C
func interfaceListGrowth(): Int32 {
    let ti = vmemCommitAnon(4096u64)
    if (ti == 0u64) { return 1i32 }
    let entries = ti + 128u64
    let interfaces = ti + 1536u64
    rawWriteU8(ti + TI_OFF_TYPE, 128u8)
    rawWriteU64(ti + TI_OFF_VEXT, entries)
    var i = 0u64
    while (i < 17u64) {
        let ed = ti + 320u64 + i * 64u64
        let itf = interfaces + i * 128u64
        rawWriteU8(itf + TI_OFF_TYPE, 129u8)
        rawWriteU64(entries + i * 8u64, ed)
        rawWriteU8(ed + ED_OFF_INTERFACE_TYPE_INFO_FLAG, 1u8)
        rawWriteU64(ed + ED_OFF_TARGET, ti)
        rawWriteU64(ed + ED_OFF_INTERFACE_TYPE_INFO, itf)
        i += 1u64
    }
    rawWriteU64(entries + 17u64 * 8u64, rawReadU64(entries))
    if (loaderGetNumOfInterface(ti) != 17u32) { return 2i32 }
    if (loaderGetInterface(ti, 0u32) != interfaces) { return 3i32 }
    if (loaderGetInterface(ti, 16u32) != interfaces + 2048u64) { return 4i32 }
    if (loaderGetInterface(ti, 17u32) != 0u64) { return 5i32 }
    let _ = vmemRelease(ti, 4096u64)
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

// Regression test: multiple startup DSOs registered via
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

// Regression test: TIM_OFF_BUILD_OWNER and timCacheable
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

// Regression test: repeated misses on loaderGetTypeByQualifiedName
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

// Regression test: loaderGetSubPackages must use a stack VArray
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

// Regression test: concurrent timParseStaticEnumCtor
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

// Regression test: buildPackageSnapshot must handle >64 subpackages without OOB read
// or permanent arena scratch leak.
@C
func buildPkgSnapshotOver64(): Int32 {
    let memBytes = 65536u64
    let page = vmemCommitAnon(memBytes)
    if (page == 0u64) { return 1i32 }

    let hdr = page
    let pkgTable = page + 0x1000u64
    let strArea = page + 0x8000u64
    let recStride = 80u64 // aligned pkgInfoRecordSize(0,0,0,0) = (72+15)&~15 = 80
    let subCount = 80u64
    let totalPkgs = 1u64 + subCount

    // Write parent package name "snap_root" at strArea
    let parentName = strArea
    var rootBytes: VArray<UInt8, $10> = [115, 110, 97, 112, 95, 114, 111, 111, 116, 0]
    var k = 0u64
    while (k < 10u64) {
        rawWriteU8(parentName + k, rootBytes[Int64(k)])
        k += 1u64
    }
    let parentPkg = pkgTable
    rawWriteU64(parentPkg + OM_PKG_OFF_PACKAGE_NAME, parentName - (parentPkg + OM_PKG_OFF_PACKAGE_NAME))

    // Write 80 subpackages "snap_root.s00" .. "snap_root.s79"
    var s = 0u64
    while (s < subCount) {
        let sName = strArea + 32u64 + s * 32u64
        k = 0u64
        while (k < 9u64) {
            rawWriteU8(sName + k, rootBytes[Int64(k)])
            k += 1u64
        }
        rawWriteU8(sName + 9u64, 46u8) // '.'
        rawWriteU8(sName + 10u64, 115u8) // 's'
        rawWriteU8(sName + 11u64, UInt8(48u64 + (s / 10u64)))
        rawWriteU8(sName + 12u64, UInt8(48u64 + (s % 10u64)))
        rawWriteU8(sName + 13u64, 0u8)

        let p = pkgTable + (1u64 + s) * recStride
        rawWriteU64(p + OM_PKG_OFF_PACKAGE_NAME, sName - (p + OM_PKG_OFF_PACKAGE_NAME))
        s += 1u64
    }

    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let tab = hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_PACKINFO) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(tab, pkgTable)
    rawWriteU64(tab + 8u64, pkgTable + totalPkgs * recStride)

    let added = dynIndexImagePackages(hdr, 0u64)
    if (added != totalPkgs) {
        let _ = dynRemovePackagesForImage(hdr)
        let _ = vmemRelease(page, memBytes)
        return 2i32
    }

    let snap = buildPackageSnapshot(parentPkg, 0u32)
    if (snap == 0u64) {
        let _ = dynRemovePackagesForImage(hdr)
        let _ = vmemRelease(page, memBytes)
        return 3i32
    }
    let gotSubCnt = UInt64(rawReadU32(snap + PKG_SNAP_OFF_SUB_CNT))
    let subArr = rawReadU64(snap + PKG_SNAP_OFF_SUBS)
    if (gotSubCnt != subCount || subArr == 0u64) {
        let _ = dynRemovePackagesForImage(hdr)
        let _ = vmemRelease(page, memBytes)
        return 4i32
    }
    s = 0u64
    while (s < subCount) {
        let childSnap = rawReadU64(subArr + s * 8u64)
        let childName = loaderGetPackageName(childSnap)
        if (childSnap == 0u64 || childName == 0u64 || rawReadU8(childName) != 115u8 || rawReadU8(childName + 9u64) != 46u8) {
            let _ = dynRemovePackagesForImage(hdr)
            let _ = vmemRelease(page, memBytes)
            return 5i32
        }
        s += 1u64
    }
    let _ = dynRemovePackagesForImage(hdr)
    let _ = vmemRelease(page, memBytes)
    return 0i32
}

var g_rawArrOuterRet: UInt64 = 0u64
var g_rawArrOuterSeen: UInt64 = 0u64

@C
func rawArrayOuterTiCb(childTi: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_rawArrOuterSeen = childTi
    return g_rawArrOuterRet
}

// Regression test: RawArray (typeArgsNum == 0) must be recognized by tiIsGenericInstance
// across tiVExtensionDataStart, omTypeGetFinalizeMethod, and timOuterTI.
@C
func timOuterTiRawArray(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }

    let rawArrTi = page + 0x100u64
    let tt = page + 0x200u64
    let vextArr = page + 0x300u64
    let ed = page + 0x400u64
    let ft = page + 0x500u64
    let itfTi = page + 0x600u64
    let sentinelOuter = page + 0x700u64
    let fakeFinalizer = 0x1234_5678u64

    let cb: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = rawArrayOuterTiCb
    let cbAddr = UInt64(CPointer<Unit>(cb).toUIntNative())
    g_rawArrOuterRet = sentinelOuter
    g_rawArrOuterSeen = 0u64

    // RawArray TypeInfo: kind = META_KIND_RAWARRAY (-126 / 130u8), typeArgsNum = 0, vext = 0
    rawWriteU8(rawArrTi + TI_OFF_TYPE, XM_KIND_RAWARRAY)
    rawWriteU8(rawArrTi + TI_OFF_TYPE_ARGS_NUM, 0u8)
    rawWriteU64(rawArrTi + TI_OFF_SOURCE_GENERIC, tt)
    rawWriteU64(rawArrTi + TI_OFF_VEXT, 0u64)

    rawWriteU8(tt + OM_TT_OFF_TYPE, XM_KIND_RAWARRAY)
    rawWriteU64(tt + OM_TT_OFF_FINALIZER, fakeFinalizer)
    rawWriteU64(tt + TT_OFF_VEXT, vextArr)
    rawWriteU64(vextArr, ed)

    // Generic ExtensionData (argNum == 1, target == tt, outerTiFastPath set, ftSize == 1)
    rawWriteU32(ed + ED_OFF_ARG_NUM, 1u32)
    rawWriteU8(ed + ED_OFF_FLAG, ED_FLAG_OUTER_TI_FAST_PATH)
    timWriteU16LE(ed + ED_OFF_FUNC_TABLE_SIZE, 1u16)
    rawWriteU64(ed + ED_OFF_TARGET, tt)
    rawWriteU64(ed + ED_OFF_FUNC_TABLE, ft)
    rawWriteU64(ft, 0xCAFEu64)
    rawWriteU64(ft + 8u64, cbAddr) // outerTiFunc at ft + ftSize * 8

    if (tiVExtensionDataStart(rawArrTi) != vextArr) {
        let _ = vmemRelease(page, 4096u64)
        return 2i32
    }
    if (omTypeGetFinalizeMethod(rawArrTi) != fakeFinalizer) {
        let _ = vmemRelease(page, 4096u64)
        return 3i32
    }
    var unstable = 0u64
    let outer = timOuterTI(rawArrTi, itfTi, 0u64, ed, unsafe { CPointer<UInt64>(inout unstable) })
    if (outer != sentinelOuter || g_rawArrOuterSeen != rawArrTi) {
        let _ = vmemRelease(page, 4096u64)
        return 4i32
    }

    // Closed generic instance extension (`extend R<Int64> <: I`): codegen emits
    // argNum == 0 with target = closedTi, while outer slot holds a GetOuterTiFn.
    let closedTi = page + 0x800u64
    let closedEd = page + 0x900u64
    let closedFt = page + 0xA00u64
    rawWriteU8(closedTi + TI_OFF_TYPE, 0x01u8) // class
    rawWriteU8(closedTi + TI_OFF_TYPE_ARGS_NUM, 1u8) // closed generic instance
    rawWriteU64(closedTi + TI_OFF_SOURCE_GENERIC, tt)
    rawWriteU32(closedEd + ED_OFF_ARG_NUM, 0u32)
    rawWriteU8(closedEd + ED_OFF_FLAG, ED_FLAG_OUTER_TI_FAST_PATH)
    timWriteU16LE(closedEd + ED_OFF_FUNC_TABLE_SIZE, 1u16)
    rawWriteU64(closedEd + ED_OFF_TARGET, closedTi)
    rawWriteU64(closedEd + ED_OFF_FUNC_TABLE, closedFt)
    rawWriteU64(closedFt, 0xBEEFu64)
    rawWriteU64(closedFt + 8u64, cbAddr)
    g_rawArrOuterSeen = 0u64
    let closedOuter = timOuterTI(closedTi, itfTi, 0u64, closedEd, unsafe { CPointer<UInt64>(inout unstable) })
    if (closedOuter != sentinelOuter || g_rawArrOuterSeen != closedTi) {
        let _ = vmemRelease(page, 4096u64)
        return 5i32
    }

    // SentinelI8Ptr (0x1) on a closed generic instance must be returned directly, not called.
    rawWriteU64(closedFt + 8u64, 1u64)
    g_rawArrOuterSeen = 0u64
    let sentinelRes = timOuterTI(closedTi, itfTi, 0u64, closedEd, unsafe { CPointer<UInt64>(inout unstable) })
    if (sentinelRes != 1u64 || g_rawArrOuterSeen != 0u64) {
        let _ = vmemRelease(page, 4096u64)
        return 6i32
    }

    // Concrete non-generic target (argNum == 0, typeArgsNum == 0, not RawArray): return entry directly.
    let concreteTi = page + 0xB00u64
    let concreteEd = page + 0xC00u64
    let concreteFt = page + 0xD00u64
    rawWriteU8(concreteTi + TI_OFF_TYPE, 0x01u8)
    rawWriteU8(concreteTi + TI_OFF_TYPE_ARGS_NUM, 0u8)
    rawWriteU32(concreteEd + ED_OFF_ARG_NUM, 0u32)
    rawWriteU8(concreteEd + ED_OFF_FLAG, ED_FLAG_OUTER_TI_FAST_PATH)
    timWriteU16LE(concreteEd + ED_OFF_FUNC_TABLE_SIZE, 1u16)
    rawWriteU64(concreteEd + ED_OFF_TARGET, concreteTi)
    rawWriteU64(concreteEd + ED_OFF_FUNC_TABLE, concreteFt)
    rawWriteU64(concreteFt, 0xDEADu64)
    rawWriteU64(concreteFt + 8u64, sentinelOuter)
    let concreteOuter = timOuterTI(concreteTi, itfTi, 0u64, concreteEd, unsafe { CPointer<UInt64>(inout unstable) })
    let _ = vmemRelease(page, 4096u64)
    if (concreteOuter != sentinelOuter) {
        return 7i32
    }
    return 0i32
}

// Regression test: recursive Option<Node> (META_KIND_TEMP_ENUM == 132) must be
// treated as KIND1 rather than KIND2 regardless of template EnumInfo modifier,
// and null-check TI_OFF_FIELDS safely.
@C
func recursiveOptionEnumKind(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }

    let parentTi = page + 0x100u64
    let ctorTi = page + 0x200u64
    let tt = page + 0x300u64
    let ei = page + 0x400u64
    let ctors = page + 0x500u64
    let fakeObj = page + 0x600u64

    // Parent TEMP_ENUM (132u8 == -124i8) whose EnumInfo carries KIND2 (0x8000) + PARSED
    rawWriteU8(parentTi + TI_OFF_TYPE, 132u8)
    rawWriteU64(parentTi + TI_OFF_SOURCE_GENERIC, tt)
    rawWriteU64(parentTi + TI_OFF_REFLECT, ei)
    rawWriteU64(parentTi + TI_OFF_FIELDS, 0u64) // null fields must not fault

    rawWriteU8(tt + OM_TT_OFF_TYPE, 23u8) // template is generic Option (KIND2)
    rawWriteU64(tt + TT_OFF_REFLECT_INFO, ei)

    rawWriteU64(ei + EI_OFF_CTORS, ctors - (ei + EI_OFF_CTORS))
    rawWriteU32(ei + EI_OFF_MODIFIER, XM_MODIFIER_ENUM_KIND2 | EI_MODIFIER_PARSED)
    rawWriteU32(ei + EI_OFF_CTOR_CNT, 2u32)
    rawWriteU64(ctors + XM_ECI_OFF_TYPE_INFO, ctorTi)

    // Child ctor of TEMP_ENUM (with null fields)
    rawWriteU8(ctorTi + TI_OFF_TYPE, 132u8)
    rawWriteU64(ctorTi + TI_OFF_SUPER, parentTi)
    rawWriteU32(ctorTi + TI_OFF_INSTANCE_SIZE, 16u32)
    rawWriteU64(ctorTi + TI_OFF_FIELDS, 0u64)

    // Fake object payload with 32-bit tag 0x0000_0102 (258); KIND2 would read byte 2
    rawWriteU64(fakeObj, parentTi)
    rawWriteU32(fakeObj + 8u64, 258u32)

    if (omTypeIsOptionLikeRefEnum(parentTi) != 0u32) {
        let _ = vmemRelease(page, 4096u64)
        return 2i32
    }
    if (omTypeIsOptionLikeRefEnum(ctorTi) != 0u32) {
        let _ = vmemRelease(page, 4096u64)
        return 3i32
    }
    if (omTypeIsZeroSizedEnum(parentTi) != 0u32) {
        let _ = vmemRelease(page, 4096u64)
        return 4i32
    }
    if (!fiEnumHasKind(parentTi, FI_MODIFIER_ENUM_KIND1) || fiEnumHasKind(parentTi, XM_MODIFIER_ENUM_KIND2)) {
        let _ = vmemRelease(page, 4096u64)
        return 5i32
    }
    if (omTypeIsOptionLikeUnassociatedCtor(ctorTi) != 0u32) {
        let _ = vmemRelease(page, 4096u64)
        return 6i32
    }
    if (loaderGetEnumTag(fakeObj, parentTi) != 258i32) {
        let _ = vmemRelease(page, 4096u64)
        return 7i32
    }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}

@FastNative
foreign func rtEhDecodeStackTraceRaw(
    ip: UInt64, startPc: UInt64, funcDesc: UInt64,
    outClassBuf: UInt64, classCap: Int64,
    outMethodBuf: UInt64, methodCap: Int64,
    outFileBuf: UInt64, fileCap: Int64,
    outMeta: UInt64
): UInt32

// Regression test: ehMccDecodeStackTraceRaw must pass valid 4-word `out` buffer
// and 4096B scratch to ehDemangle instead of null `out = 0` (SIGSEGV).
@C
func ehDemangleStackTraceFix(): Int32 {
    let page = vmemCommitAnon(8192u64)
    if (page == 0u64) { return 1i32 }

    let hdr = page
    let funcMap = page + 0x400u64
    let desc = page + 0x500u64
    let nameIdx = page + 0x600u64
    let fileIdx = page + 0x610u64
    let dict = page + 0x640u64
    let fakeCode = page + 0x800u64

    // Dictionary: 2 entries -> "_CN3foo3Bar3bazEHv,test.cj"
    rawWriteU32(dict, 2u32)
    rawWriteU32(dict + 4u64, 8u32)
    var dictStr: VArray<UInt8, $27> = [
        95, 67, 78, 51, 102, 111, 111, 51, 66, 97, 114, 51, 98, 97, 122, 69, 72, 118,
        44, 116, 101, 115, 116, 46, 99, 106, 0
    ]
    var k = 0u64
    while (k < 27u64) {
        rawWriteU8(dict + 8u64 + k, dictStr[Int64(k)])
        k += 1u64
    }
    rawWriteU8(nameIdx, 1u8)
    rawWriteU8(nameIdx + 1u64, 0u8)
    rawWriteU8(fileIdx, 2u8)
    rawWriteU8(fileIdx + 1u64, 0u8)

    rawWriteU32(desc + FUNC_DESC_OFF_CODE_SIZE, 64u32)
    rawWriteU32(desc + FUNC_DESC_OFF_NAME, UInt32(nameIdx - desc))
    rawWriteU32(desc + FUNC_DESC_OFF_FILENAME, UInt32(fileIdx - desc))
    rawWriteU32(desc + FUNC_DESC_OFF_DICT, UInt32(dict - desc))

    // Legacy function map entry: { startPC, desc }
    rawWriteU64(funcMap, fakeCode)
    rawWriteU64(funcMap + 8u64, desc)

    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    rawWriteU64(hdr + CJ_HDR_OFF_FLAGS, CJ_HEADER_FLAG_MANAGED_CODE_MAP)
    // Legacy func-map slot0 follows CJFileHeaderV2 immediately at hdr + CJ_HDR_SIZE_V2
    let fmTab = hdr + CJ_HDR_SIZE_V2
    rawWriteU64(fmTab, funcMap)
    rawWriteU64(fmTab + 8u64, funcMap + 16u64)
    let fdTab = hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_FUNC_DESC) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(fdTab, desc)
    rawWriteU64(fdTab + 8u64, desc + 64u64)

    if (loaderRegisterImage(hdr) < 0) {
        let _ = vmemRelease(page, 8192u64)
        return 2i32
    }

    let clsBuf = page + 0x1000u64
    let mthBuf = page + 0x1200u64
    let fileBuf = page + 0x1400u64
    let metaBuf = page + 0x1600u64
    let ok = unsafe {
        rtEhDecodeStackTraceRaw(fakeCode + 4u64, fakeCode, desc, clsBuf, 256, mthBuf, 256, fileBuf, 256, metaBuf)
    }
    let _ = loaderUnregisterImage(hdr)
    if (ok == 0u32) {
        let _ = vmemRelease(page, 8192u64)
        return 3i32
    }
    // Demangled "_CN3foo3Bar3bazHv" -> class "foo.Bar", method "baz()"
    let cLen = rawReadU64(metaBuf + 8u64)
    let mLen = rawReadU64(metaBuf + 16u64)
    let fLen = rawReadU64(metaBuf + 24u64)
    // Verify class != mangled prefix "_CN..." and method starts with 'b' ("baz()")
    if (cLen == 0u64 || mLen < 3u64 || fLen != 7u64 || rawReadU8(mthBuf) != 98u8 || rawReadU8(clsBuf) == 95u8) {
        let _ = vmemRelease(page, 8192u64)
        return 4i32
    }
    let _ = vmemRelease(page, 8192u64)
    return 0i32
}

var g_piPurgePkg: UInt64 = 0u64
var g_piPurgeUnit: UInt64 = 0u64
var g_piPurgeStarted: UInt32 = 0u32
var g_piPurgeResult: UInt32 = 0u32

@C
func piPurgeWaiterWorker(_: UInt64): UInt64 {
    var tok = 0u64
    let tokPtr = UInt64(unsafe { CPointer<UInt64>(inout tok).toUIntNative() })
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_piPurgeStarted) }, 1u32)
    let res = loaderPackageInitBegin(g_piPurgePkg, g_piPurgeUnit, 0u32, tokPtr)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_piPurgeResult) }, res)
    return 0u64
}

// Regression test: loaderPackageInitBegin must revalidate (packageEntry, unitEntry, phase)
// after reacquiring the coordinator lock upon wakeup and return PKG_INIT_UNAVAILABLE if purged.
@C
func pkgInitPurgeRevalidate(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }

    let pkgEntry = page + 0x100u64
    let unitEntry = page + 0x200u64
    g_piPurgePkg = pkgEntry
    g_piPurgeUnit = unitEntry
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_piPurgeStarted) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_piPurgeResult) }, 99u32)

    var ownerTok = 0u64
    let ownerTokPtr = UInt64(unsafe { CPointer<UInt64>(inout ownerTok).toUIntNative() })
    if (loaderPackageInitBegin(pkgEntry, unitEntry, 0u32, ownerTokPtr) != PKG_INIT_EXECUTE) {
        let _ = vmemRelease(page, 4096u64)
        return 2i32
    }

    let coord = piCoordinator()
    let lock = piLockPtr(coord)
    futexMutexLock(lock)
    let stateAddr = piFindOrCreateUnit(coord, pkgEntry, unitEntry, 0u32)
    futexMutexUnlock(lock)
    if (stateAddr == 0u64) {
        let _ = loaderPackageInitComplete(ownerTok)
        let _ = vmemRelease(page, 4096u64)
        return 3i32
    }

    var tid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout tid), 0u64, piPurgeWaiterWorker, 0u64) } != 0i32) {
        let _ = loaderPackageInitComplete(ownerTok)
        let _ = vmemRelease(page, 4096u64)
        return 4i32
    }

    // Wait until worker records its waiter edge pointing at stateAddr.
    var parked = false
    var spins = 0u64
    while (spins < 10000000u64) {
        futexMutexLock(lock)
        let waiters = rawReadU64(coord + PI_HDR_WAITERS_ADDR)
        var w = 0u64
        while (w < PI_MAX_WAITERS) {
            if (rawReadU64(waiters + w * PI_WAITER_BYTES + PI_W_STATE) == stateAddr) {
                parked = true
                break
            }
            w += 1u64
        }
        futexMutexUnlock(lock)
        if (parked) { break }
        sysSchedYield()
        spins += 1u64
    }

    // Simulate concurrent purge/zero of stateAddr while worker sleeps, then wake futex
    // under the same lock acquisition so the worker is guaranteed to observe the purged slot.
    futexMutexLock(lock)
    let tokens = rawReadU64(coord + PI_HDR_TOKENS_ADDR)
    var t = 0u64
    while (t < PI_MAX_TOKENS) {
        let te = tokens + t * PI_TOKEN_BYTES
        if (rawReadU64(te + PI_T_TOKEN) == ownerTok) {
            rawWriteU64(te + PI_T_TOKEN, 0u64)
            rawWriteU64(te + PI_T_STATE, 0u64)
            let act = rawReadU64(coord + PI_HDR_ACTIVE_TOKENS)
            if (act > 0u64) { rawWriteU64(coord + PI_HDR_ACTIVE_TOKENS, act - 1u64) }
            break
        }
        t += 1u64
    }
    rawMemZero(stateAddr, PI_UNIT_BYTES)
    let _ = atomicFetchAddU32(piU32Ptr(stateAddr + PI_U_FUTEX), 1u32)
    let _ = osAddrWakeAll32(piU32Ptr(stateAddr + PI_U_FUTEX))
    futexMutexUnlock(lock)

    var ret = 0u64
    let _ = unsafe { pthread_join(tid, CPointer<UInt64>(inout ret)) }
    let _ = vmemRelease(page, 4096u64)

    let workerRes = atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_piPurgeResult) })
    if (!parked) { return 5i32 }
    if (workerRes != PKG_INIT_UNAVAILABLE) { return 6i32 }
    return 0i32
}

// ---------------------------------------------------------------------------
// Regression test for dynamic library dlopen/unload concurrency invariants
// ---------------------------------------------------------------------------

var g_bindSafeCalls: UInt32 = 0u32
var g_bindDone: UInt32 = 0u32
var g_bindLibNamePtr: UInt64 = 0u64
var g_bindNewHandle: UInt64 = 0u64
var g_bindNewHdr: UInt64 = 0u64
var g_bindBoundEntry: UInt64 = 0u64

@C
func bindEnterSafeHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_bindSafeCalls) }, 1u32)
    return 1u64
}

@C
func bindLeaveSafeHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return 0u64
}

@C
func bindRaceWorker(_: UInt64): UInt64 {
    let e = loaderBindLibraryImage(g_bindLibNamePtr, g_bindNewHandle, g_bindNewHdr)
    atomicStoreReleaseU64(unsafe { CPointer<UInt64>(inout g_bindBoundEntry) }, e)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_bindDone) }, 1u32)
    return 0u64
}

var g_snapUnloadLibName: UInt64 = 0u64
var g_snapDlcloseCount: UInt32 = 0u32

@C
func snapDlcloseHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_snapDlcloseCount) }, 1u32)
    return 0u64
}

@C
func snapUnloadWorker(_: UInt64): UInt64 {
    let rc = loaderUnloadCJLibrary(g_snapUnloadLibName)
    return if (rc == LOADER_E_OK) { 0u64 } else { 1u64 }
}

var g_dupDlopenArrived: UInt32 = 0u32
var g_dupDlopenCount: UInt32 = 0u32
var g_dupDlcloseCount: UInt32 = 0u32
var g_dupLastClosedHandle: UInt64 = 0u64
var g_dupLibNamePtr: UInt64 = 0u64

@C
func dupDlopenHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    let seq = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_dupDlopenCount) }, 1u32) + 1u32
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_dupDlopenArrived) }, 1u32)
    // Deterministic 2-thread rendezvous outside dynLockPtr(cat) so both callers
    // finish dlopen before either binds into the library catalog.
    var spins = 0u64
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dupDlopenArrived) }) < 2u32 && spins < 10000000u64) {
        sysSchedYield()
        spins += 1u64
    }
    return 0xD300u64 + UInt64(seq)
}

@C
func dupDlsymHook(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    return 0u64
}

@C
func dupDlcloseHook(handle: UInt64, _: UInt64, _: UInt64): UInt64 {
    atomicStoreReleaseU64(unsafe { CPointer<UInt64>(inout g_dupLastClosedHandle) }, handle)
    let _ = atomicFetchAddU32(unsafe { CPointer<UInt32>(inout g_dupDlcloseCount) }, 1u32)
    return 0u64
}

@C
func dupLoaderWorker(_: UInt64): UInt64 {
    let rc = loaderLoadCJLibrary(g_dupLibNamePtr)
    return if (rc == LOADER_E_OK) { 0u64 } else { 1u64 }
}

func writeAsciiZ(dst: UInt64, bytes: VArray<UInt8, $16>, len: UInt64): Unit {
    var i = 0u64
    while (i < len) {
        rawWriteU8(dst + i, bytes[Int64(i)])
        i += 1u64
    }
    rawWriteU8(dst + len, 0u8)
}

// Regression test for dynamic library bind/snapshot/unload races:
//   1. loaderBindLibraryImage waits out a DYN_LIB_FLAG_CLOSING entry instead of binding onto it.
//   2. buildPackageSnapshot pins distinct child libraries (including >32 overflow) and skips closing ones.
//   3. concurrent first-load / duplicate handle bind closes the extra handle via LOADER_HOOK_DLCLOSE.
@C
func loaderFormalDlopenUnloadFixes(): Int32 {
    let memBytes = 131072u64
    let page = vmemCommitAnon(memBytes)
    if (page == 0u64) { return 1i32 }

    let cat = dynCatalog()
    if (cat == 0u64) {
        let _ = vmemRelease(page, memBytes)
        return 2i32
    }
    let lock = dynLockPtr(cat)

    // ---- Case 1: loaderBindLibraryImage waits out DYN_LIB_FLAG_CLOSING ----
    let bindName = page + 0x100u64
    let bindBytes: VArray<UInt8, $16> = [108, 105, 98, 100, 108, 95, 114, 97, 99, 101, 46, 115, 111, 0, 0, 0] // "libdl_race.so"
    writeAsciiZ(bindName, bindBytes, 13u64)

    let enterHook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = bindEnterSafeHook
    let leaveHook: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = bindLeaveSafeHook
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ENTER_SAFE, UInt64(CPointer<Unit>(enterHook).toUIntNative()))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_LEAVE_SAFE, UInt64(CPointer<Unit>(leaveHook).toUIntNative()))

    let bindEntry1 = loaderBindLibraryImage(bindName, 0xD101u64, 0u64)
    if (bindEntry1 == 0u64) {
        let _ = loaderSetRuntimeHook(LOADER_HOOK_ENTER_SAFE, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_LEAVE_SAFE, 0u64)
        let _ = vmemRelease(page, memBytes)
        return 10i32
    }
    futexMutexLock(lock)
    rawWriteU64(bindEntry1 + DYN_L_FLAGS, rawReadU64(bindEntry1 + DYN_L_FLAGS) | DYN_LIB_FLAG_CLOSING)
    futexMutexUnlock(lock)

    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_bindSafeCalls) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_bindDone) }, 0u32)
    atomicStoreReleaseU64(unsafe { CPointer<UInt64>(inout g_bindBoundEntry) }, 0u64)
    g_bindLibNamePtr = bindName
    g_bindNewHandle = 0xD102u64
    g_bindNewHdr = 0u64

    var bindTid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout bindTid), 0u64, bindRaceWorker, 0u64) } != 0i32) {
        let _ = loaderSetRuntimeHook(LOADER_HOOK_ENTER_SAFE, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_LEAVE_SAFE, 0u64)
        let _ = vmemRelease(page, memBytes)
        return 11i32
    }
    var spins = 0u64
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_bindSafeCalls) }) < 2u32 && spins < 10000000u64) {
        sysSchedYield()
        spins += 1u64
    }
    if (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_bindSafeCalls) }) < 2u32 ||
        atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_bindDone) }) != 0u32 ||
        rawReadU64(bindEntry1 + DYN_L_HANDLE) != 0xD101u64) {
        futexMutexLock(lock)
        rawMemZero(bindEntry1, DYN_LIB_BYTES)
        futexMutexUnlock(lock)
        var r = 0u64
        let _ = unsafe { pthread_join(bindTid, CPointer<UInt64>(inout r)) }
        let _ = loaderSetRuntimeHook(LOADER_HOOK_ENTER_SAFE, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_LEAVE_SAFE, 0u64)
        let _ = vmemRelease(page, memBytes)
        return 12i32
    }
    // Simulate loaderUnloadCJLibrary retiring the closing entry.
    futexMutexLock(lock)
    rawMemZero(bindEntry1, DYN_LIB_BYTES)
    futexMutexUnlock(lock)

    var bindRet = 0u64
    let _ = unsafe { pthread_join(bindTid, CPointer<UInt64>(inout bindRet)) }
    let _ = loaderSetRuntimeHook(LOADER_HOOK_ENTER_SAFE, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_LEAVE_SAFE, 0u64)

    let bindBound = atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_bindBoundEntry) })
    if (bindBound == 0u64 ||
        rawReadU64(bindBound + DYN_L_HANDLE) != 0xD102u64 ||
        (rawReadU64(bindBound + DYN_L_FLAGS) & DYN_LIB_FLAG_CLOSING) != 0u64) {
        let _ = vmemRelease(page, memBytes)
        return 13i32
    }
    let _ = loaderUnloadCJLibrary(bindName)

    // ---- Case 2: buildPackageSnapshot pins >32 distinct child libs and skips CLOSING libs ----
    let liveChildCount = 36u64 // >32 to exercise VArray<UInt64, $32> -> anonMap overflow
    let recStride = 80u64
    let hdrBase = page + 0x1000u64   // 38 headers * 512B = 19456B
    let pkgBase = page + 0x8000u64   // 38 packages * 80B = 3040B
    let strBase = page + 0xA000u64   // 38 * 64B strings (pkgName + libName)

    // Helper setup: index 0 = root ("dl_root"), 1..36 = live children ("dl_root.c00".."c35"),
    // index 37 = closing child ("dl_root.cls")
    let rootPkgName = strBase
    let rootPkgBytes: VArray<UInt8, $16> = [100, 108, 95, 114, 111, 111, 116, 0, 0, 0, 0, 0, 0, 0, 0, 0] // "dl_root"
    writeAsciiZ(rootPkgName, rootPkgBytes, 7u64)
    let rootLibName = strBase + 32u64
    let rootLibBytes: VArray<UInt8, $16> = [108, 105, 98, 100, 108, 95, 114, 111, 111, 116, 46, 115, 111, 0, 0, 0] // "libdl_root.so"
    writeAsciiZ(rootLibName, rootLibBytes, 13u64)

    let rootHdr = hdrBase
    let rootPkg = pkgBase
    rawWriteU64(rootPkg + OM_PKG_OFF_PACKAGE_NAME, rootPkgName - (rootPkg + OM_PKG_OFF_PACKAGE_NAME))
    rawWriteU32(rootHdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(rootHdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let rootTab = rootHdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_PACKINFO) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(rootTab, rootPkg)
    rawWriteU64(rootTab + 8u64, rootPkg + recStride)
    if (loaderBindLibraryImage(rootLibName, 0xD200u64, rootHdr) == 0u64) {
        let _ = vmemRelease(page, memBytes)
        return 20i32
    }

    var childEntries = VArray<UInt64, $36>(repeat: 0u64)
    var c = 0u64
    while (c < liveChildCount) {
        let idx = 1u64 + c
        let cHdr = hdrBase + idx * 512u64
        let cPkg = pkgBase + idx * recStride
        let cPkgName = strBase + idx * 64u64
        let cLibName = strBase + idx * 64u64 + 32u64

        // "dl_root.cNN"
        writeAsciiZ(cPkgName, rootPkgBytes, 7u64)
        rawWriteU8(cPkgName + 7u64, 46u8) // '.'
        rawWriteU8(cPkgName + 8u64, 99u8) // 'c'
        rawWriteU8(cPkgName + 9u64, UInt8(48u64 + (c / 10u64)))
        rawWriteU8(cPkgName + 10u64, UInt8(48u64 + (c % 10u64)))
        rawWriteU8(cPkgName + 11u64, 0u8)

        // "libdl_cNN.so"
        let cLibPrefix: VArray<UInt8, $16> = [108, 105, 98, 100, 108, 95, 99, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        writeAsciiZ(cLibName, cLibPrefix, 7u64)
        rawWriteU8(cLibName + 7u64, UInt8(48u64 + (c / 10u64)))
        rawWriteU8(cLibName + 8u64, UInt8(48u64 + (c % 10u64)))
        rawWriteU8(cLibName + 9u64, 46u8)  // '.'
        rawWriteU8(cLibName + 10u64, 115u8) // 's'
        rawWriteU8(cLibName + 11u64, 111u8) // 'o'
        rawWriteU8(cLibName + 12u64, 0u8)

        rawWriteU64(cPkg + OM_PKG_OFF_PACKAGE_NAME, cPkgName - (cPkg + OM_PKG_OFF_PACKAGE_NAME))
        rawWriteU32(cHdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
        rawWriteU32(cHdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
        let cTab = cHdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_PACKINFO) * CJ_TABLE_RANGE_BYTES
        rawWriteU64(cTab, cPkg)
        rawWriteU64(cTab + 8u64, cPkg + recStride)

        let ce = loaderBindLibraryImage(cLibName, 0xD210u64 + c, cHdr)
        if (ce == 0u64) {
            let _ = vmemRelease(page, memBytes)
            return 21i32
        }
        childEntries[Int64(c)] = ce
        c += 1u64
    }

    // Closing child library (index 37)
    let clIdx = 1u64 + liveChildCount
    let clHdr = hdrBase + clIdx * 512u64
    let clPkg = pkgBase + clIdx * recStride
    let clPkgName = strBase + clIdx * 64u64
    let clLibName = strBase + clIdx * 64u64 + 32u64
    let clPkgBytes: VArray<UInt8, $16> = [100, 108, 95, 114, 111, 111, 116, 46, 99, 108, 115, 0, 0, 0, 0, 0] // "dl_root.cls"
    writeAsciiZ(clPkgName, clPkgBytes, 11u64)
    let clLibBytes: VArray<UInt8, $16> = [108, 105, 98, 100, 108, 95, 99, 108, 115, 46, 115, 111, 0, 0, 0, 0] // "libdl_cls.so"
    writeAsciiZ(clLibName, clLibBytes, 12u64)
    rawWriteU64(clPkg + OM_PKG_OFF_PACKAGE_NAME, clPkgName - (clPkg + OM_PKG_OFF_PACKAGE_NAME))
    rawWriteU32(clHdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(clHdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let clTab = clHdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_PACKINFO) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(clTab, clPkg)
    rawWriteU64(clTab + 8u64, clPkg + recStride)
    let clEntry = loaderBindLibraryImage(clLibName, 0xD2FFu64, clHdr)
    if (clEntry == 0u64) {
        let _ = vmemRelease(page, memBytes)
        return 22i32
    }
    futexMutexLock(lock)
    rawWriteU64(clEntry + DYN_L_FLAGS, rawReadU64(clEntry + DYN_L_FLAGS) | DYN_LIB_FLAG_CLOSING)
    futexMutexUnlock(lock)

    // Verify pinning skips closing child, overflows >32 stack slots, and blocks unload until released.
    var subOut = VArray<UInt64, $40>(repeat: 0u64)
    var pinStack = VArray<UInt64, $32>(repeat: 0u64)
    var pinState = VArray<UInt64, $3>(repeat: 0u64)
    pinState[0] = UInt64(unsafe { CPointer<UInt64>(inout pinStack).toUIntNative() })
    pinState[1] = 32u64
    pinState[2] = 0u64
    let subOutPtr = UInt64(unsafe { CPointer<UInt64>(inout subOut).toUIntNative() })
    let pinStatePtr = UInt64(unsafe { CPointer<UInt64>(inout pinState).toUIntNative() })
    let pinnedWritten = loaderCollectSubPackagesPinned(rootPkg, subOutPtr, 40u64, pinStatePtr)
    if (pinnedWritten != liveChildCount || pinState[1] != liveChildCount || pinState[2] == 0u64) {
        loaderReleasePinnedLibs(pinStatePtr)
        let _ = vmemRelease(page, memBytes)
        return 23i32
    }
    // Every live child library must have DYN_L_SYM_READERS == 1; closing child must have 0.
    c = 0u64
    while (c < liveChildCount) {
        if (atomicLoadAcquireU32(piU32Ptr(childEntries[Int64(c)] + DYN_L_SYM_READERS)) != 1u32) {
            loaderReleasePinnedLibs(pinStatePtr)
            let _ = vmemRelease(page, memBytes)
            return 24i32
        }
        c += 1u64
    }
    if (atomicLoadAcquireU32(piU32Ptr(clEntry + DYN_L_SYM_READERS)) != 0u32) {
        loaderReleasePinnedLibs(pinStatePtr)
        let _ = vmemRelease(page, memBytes)
        return 25i32
    }

    // Spawn concurrent loaderUnloadCJLibrary on child 0 while pinned: dlclose must wait!
    let snapCloseFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = snapDlcloseHook
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, UInt64(CPointer<Unit>(snapCloseFn).toUIntNative()))
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_snapDlcloseCount) }, 0u32)
    g_snapUnloadLibName = strBase + 64u64 + 32u64 // "libdl_c00.so"
    var snapTid = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout snapTid), 0u64, snapUnloadWorker, 0u64) } != 0i32) {
        loaderReleasePinnedLibs(pinStatePtr)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, 0u64)
        let _ = vmemRelease(page, memBytes)
        return 26i32
    }
    spins = 0u64
    while ((rawReadU64(childEntries[0] + DYN_L_FLAGS) & DYN_LIB_FLAG_CLOSING) == 0u64 && spins < 10000000u64) {
        sysSchedYield()
        spins += 1u64
    }
    var y = 0u64
    while (y < 64u64) {
        sysSchedYield()
        y += 1u64
    }
    let closedWhilePinned = atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_snapDlcloseCount) })
    // Release pins so child 0 unload can complete.
    loaderReleasePinnedLibs(pinStatePtr)
    var snapRet = 0u64
    let _ = unsafe { pthread_join(snapTid, CPointer<UInt64>(inout snapRet)) }
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, 0u64)
    if (closedWhilePinned != 0u32 ||
        snapRet != 0u64 ||
        atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_snapDlcloseCount) }) != 1u32) {
        let _ = vmemRelease(page, memBytes)
        return 27i32
    }

    // End-to-end buildPackageSnapshot over remaining 35 live child libs (>32 overflow) + 1 closing child.
    let snap = buildPackageSnapshot(rootPkg, 0u32)
    if (snap == 0u64 || rawReadU32(snap + PKG_SNAP_OFF_SUB_CNT) != UInt32(liveChildCount - 1u64)) {
        let _ = vmemRelease(page, memBytes)
        return 28i32
    }
    c = 1u64
    while (c < liveChildCount) {
        if (atomicLoadAcquireU32(piU32Ptr(childEntries[Int64(c)] + DYN_L_SYM_READERS)) != 0u32) {
            let _ = vmemRelease(page, memBytes)
            return 29i32
        }
        c += 1u64
    }

    // Clean up snapshot test libraries.
    futexMutexLock(lock)
    rawWriteU64(clEntry + DYN_L_FLAGS, rawReadU64(clEntry + DYN_L_FLAGS) & !DYN_LIB_FLAG_CLOSING)
    futexMutexUnlock(lock)
    let _ = loaderUnloadCJLibrary(clLibName)
    c = 1u64
    while (c < liveChildCount) {
        let idx = 1u64 + c
        let _ = loaderUnloadCJLibrary(strBase + idx * 64u64 + 32u64)
        c += 1u64
    }
    let _ = loaderUnloadCJLibrary(rootLibName)

    // ---- Case 3: concurrent first-load & duplicate handle bind closes duplicate via LOADER_HOOK_DLCLOSE ----
    let dupName = page + 0x200u64
    let dupBytes: VArray<UInt8, $16> = [108, 105, 98, 100, 108, 95, 100, 117, 112, 46, 115, 111, 0, 0, 0, 0] // "libdl_dup.so"
    writeAsciiZ(dupName, dupBytes, 12u64)
    g_dupLibNamePtr = dupName

    let dlopenFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = dupDlopenHook
    let dlsymFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = dupDlsymHook
    let dlcloseFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = dupDlcloseHook
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLOPEN, UInt64(CPointer<Unit>(dlopenFn).toUIntNative()))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLSYM, UInt64(CPointer<Unit>(dlsymFn).toUIntNative()))
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, UInt64(CPointer<Unit>(dlcloseFn).toUIntNative()))

    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dupDlopenArrived) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dupDlopenCount) }, 0u32)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dupDlcloseCount) }, 0u32)
    atomicStoreReleaseU64(unsafe { CPointer<UInt64>(inout g_dupLastClosedHandle) }, 0u64)

    var dupTid1 = 0u64
    var dupTid2 = 0u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout dupTid1), 0u64, dupLoaderWorker, 0u64) } != 0i32 ||
        unsafe { pthread_create(CPointer<UInt64>(inout dupTid2), 0u64, dupLoaderWorker, 0u64) } != 0i32) {
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLOPEN, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLSYM, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, 0u64)
        let _ = vmemRelease(page, memBytes)
        return 30i32
    }
    var r1 = 0u64
    var r2 = 0u64
    let _ = unsafe { pthread_join(dupTid1, CPointer<UInt64>(inout r1)) }
    let _ = unsafe { pthread_join(dupTid2, CPointer<UInt64>(inout r2)) }
    if (r1 != 0u64 || r2 != 0u64 ||
        atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dupDlopenCount) }) != 2u32 ||
        atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dupDlcloseCount) }) != 1u32) {
        let _ = loaderUnloadCJLibrary(dupName)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLOPEN, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLSYM, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, 0u64)
        let _ = vmemRelease(page, memBytes)
        return 31i32
    }
    if (loaderUnloadCJLibrary(dupName) != LOADER_E_OK ||
        atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dupDlcloseCount) }) != 2u32) {
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLOPEN, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLSYM, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, 0u64)
        let _ = vmemRelease(page, memBytes)
        return 32i32
    }

    // Identical handle value returned by concurrent dlopen (POSIX refcount=2) must also be closed once.
    let dupSameName = page + 0x240u64
    let dupSameBytes: VArray<UInt8, $16> = [108, 105, 98, 100, 108, 95, 115, 97, 109, 101, 46, 115, 111, 0, 0, 0] // "libdl_same.so"
    writeAsciiZ(dupSameName, dupSameBytes, 13u64)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_dupDlcloseCount) }, 0u32)
    atomicStoreReleaseU64(unsafe { CPointer<UInt64>(inout g_dupLastClosedHandle) }, 0u64)
    if (loaderBindLibraryImage(dupSameName, 0xD3AAu64, 0u64) == 0u64 ||
        loaderBindLibraryImage(dupSameName, 0xD3AAu64, 0u64) == 0u64 ||
        atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dupDlcloseCount) }) != 1u32 ||
        atomicLoadAcquireU64(unsafe { CPointer<UInt64>(inout g_dupLastClosedHandle) }) != 0xD3AAu64) {
        let _ = loaderUnloadCJLibrary(dupSameName)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLOPEN, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLSYM, 0u64)
        let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, 0u64)
        let _ = vmemRelease(page, memBytes)
        return 33i32
    }
    let unloadSameRc = loaderUnloadCJLibrary(dupSameName)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLOPEN, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLSYM, 0u64)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_DLCLOSE, 0u64)
    let _ = vmemRelease(page, memBytes)
    if (unloadSameRc != LOADER_E_OK ||
        atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_dupDlcloseCount) }) != 2u32) {
        return 34i32
    }
    return 0i32
}

// Regression test for binary parser bounds and integer overflow (ELF, PE, Mach-O)
// backed by a real PROT_NONE guard page so any 1-byte over-read faults immediately.
@C
func binaryParserBoundsAndOverflow(): Int32 {
    let mem = vmemCommitAnon(8192u64)
    if (mem == 0u64) { return 1i32 }
    if (!vmemGuardPages(mem + 4096u64, 4096u64)) {
        let _ = vmemRelease(mem, 8192u64)
        return 2i32
    }

    // --- ELF64 tests ---
    // Place a 386-byte ELF image flush against the guard page: [mem+3710, mem+4096).
    let elfBase = mem + 4096u64 - 386u64
    rawMemZero(elfBase, 386u64)
    rawWriteU32(elfBase, 0x464c457fu32) // "\x7fELF"
    rawWriteU8(elfBase + 4u64, 2u8)     // ELFCLASS64
    rawWriteU8(elfBase + 5u64, 1u8)     // ELFDATA2LSB
    rawWriteU64(elfBase + 24u64, 0x1000u64) // e_entry
    rawWriteU64(elfBase + 32u64, 64u64)     // e_phoff
    rawWriteU64(elfBase + 40u64, 192u64)    // e_shoff
    rawWriteU8(elfBase + 54u64, 56u8)       // e_phentsize = 56
    rawWriteU8(elfBase + 56u64, 1u8)        // e_phnum = 1
    rawWriteU8(elfBase + 58u64, 64u8)       // e_shentsize = 64
    rawWriteU8(elfBase + 60u64, 3u8)        // e_shnum = 3
    rawWriteU8(elfBase + 62u64, 1u8)        // e_shstrndx = 1

    // sh[1]: strtab at offset 384, size 2 (unterminated "sy" flush against guard page!)
    rawWriteU32(elfBase + 192u64 + 64u64 + 4u64, 3u32)   // SHT_STRTAB
    rawWriteU64(elfBase + 192u64 + 64u64 + 24u64, 384u64) // sh_offset
    rawWriteU64(elfBase + 192u64 + 64u64 + 32u64, 2u64)   // sh_size
    rawWriteU8(elfBase + 384u64, 115u8) // 's'
    rawWriteU8(elfBase + 385u64, 121u8) // 'y'

    // sh[2]: symtab at offset 160, size 24, link=1, entsize=24
    rawWriteU32(elfBase + 192u64 + 128u64 + 4u64, 2u32)   // SHT_SYMTAB
    rawWriteU64(elfBase + 192u64 + 128u64 + 24u64, 160u64)
    rawWriteU64(elfBase + 192u64 + 128u64 + 32u64, 24u64)
    rawWriteU32(elfBase + 192u64 + 128u64 + 40u64, 1u32)  // sh_link = 1
    rawWriteU64(elfBase + 192u64 + 128u64 + 56u64, 24u64) // sh_entsize
    rawWriteU32(elfBase + 160u64, 0u32)      // st_name = 0 ("sy" unterminated)
    rawWriteU8(elfBase + 166u64, 1u8)        // st_shndx = 1
    rawWriteU64(elfBase + 168u64, 0x77u64)   // st_value

    var em = ElfMapping()
    em.base = elfBase
    em.size = 386u64
    var symQuery: VArray<UInt8, $4> = [115u8, 121u8, 109u8, 0u8] // "sym\0"
    let symAddr = UInt64(unsafe { CPointer<UInt8>(inout symQuery).toUIntNative() })
    // Unterminated .strtab right before PROT_NONE must return 0 without faulting.
    if (elfFindSymbolAddr(em, 1u64, symAddr) != 0u64) {
        let _ = vmemRelease(mem, 8192u64)
        return 3i32
    }

    // Wrap e_shoff + e_shnum*e_shentsize -> must return found=false without faulting.
    rawWriteU64(elfBase + 40u64, 0xFFFF_FFFF_FFFF_FFC0u64)
    rawWriteU8(elfBase + 60u64, 1u8)
    rawWriteU8(elfBase + 62u64, 0u8)
    if (elfFindSection(em, unsafe { CPointer<UInt8>(inout symQuery) }, 3).found) {
        let _ = vmemRelease(mem, 8192u64)
        return 4i32
    }
    if (elfFindSymbolAddr(em, 1u64, symAddr) != 0u64) {
        let _ = vmemRelease(mem, 8192u64)
        return 5i32
    }

    // Wrap strtab sh_offset + sh_size -> must return found=false.
    rawWriteU64(elfBase + 40u64, 192u64)
    rawWriteU8(elfBase + 60u64, 3u8)
    rawWriteU8(elfBase + 62u64, 1u8)
    rawWriteU64(elfBase + 192u64 + 64u64 + 24u64, 64u64)
    rawWriteU64(elfBase + 192u64 + 64u64 + 32u64, 0xFFFF_FFFF_FFFF_FFC0u64)
    if (elfFindSection(em, unsafe { CPointer<UInt8>(inout symQuery) }, 3).found) {
        let _ = vmemRelease(mem, 8192u64)
        return 6i32
    }

    // Wrap symtab sh_offset + sh_size -> must return 0.
    rawWriteU64(elfBase + 192u64 + 128u64 + 24u64, 0xFFFF_FFFF_FFFF_FFE8u64)
    if (elfFindSymbolAddr(em, 1u64, symAddr) != 0u64) {
        let _ = vmemRelease(mem, 8192u64)
        return 7i32
    }

    // --- PE32+ tests ---
    let peBase = mem + 4096u64 - 664u64
    rawMemZero(peBase, 664u64)
    rawWriteU8(peBase, 0x4Du8); rawWriteU8(peBase + 1u64, 0x5Au8) // "MZ"
    rawWriteU32(peBase + 0x3Cu64, 64u32)      // e_lfanew = 64
    rawWriteU32(peBase + 64u64, 0x4550u32)    // "PE\0\0"
    rawWriteU8(peBase + 70u64, 1u8)           // NumberOfSections = 1
    rawWriteU8(peBase + 84u64, 128u8)         // SizeOfOptionalHeader = 128 (112 + 2*8)
    rawWriteU8(peBase + 88u64, 0x0Bu8); rawWriteU8(peBase + 89u64, 0x02u8) // PE32+ magic 0x20B
    rawWriteU32(peBase + 196u64, 2u32)        // NumberOfRvaAndSizes = 2
    // Section 0 at offset 216: ".header", VirtualSize=336, SizeOfRawData=0, PointerToRawData=664
    rawWriteU8(peBase + 216u64, 46u8); rawWriteU8(peBase + 217u64, 104u8)
    rawWriteU8(peBase + 218u64, 101u8); rawWriteU8(peBase + 219u64, 97u8)
    rawWriteU8(peBase + 220u64, 100u8); rawWriteU8(peBase + 221u64, 101u8)
    rawWriteU8(peBase + 222u64, 114u8)
    rawWriteU32(peBase + 224u64, 336u32)      // VirtualSize = 336
    rawWriteU32(peBase + 232u64, 0u32)        // SizeOfRawData = 0
    rawWriteU32(peBase + 236u64, 664u32)      // PointerToRawData = 664 (right at guard page)

    let peImg = peImageFromFileBuffer(peBase, 664u64)
    var hdrName: VArray<UInt8, $8> = [46u8, 104u8, 101u8, 97u8, 100u8, 101u8, 114u8, 0u8] // ".header"
    let peSec = peFindSection(peImg, unsafe { CPointer<UInt8>(inout hdrName) }, 7)
    // In file-buffer mode, effective size MUST be clamped to SizeOfRawData (0), never VirtualSize (336).
    if (!peSec.found || peSec.size != 0u64) {
        let _ = vmemRelease(mem, 8192u64)
        return 8i32
    }
    // High-bit dirIndex 0x100000000 must not truncate to UInt32(0) and index 32 GiB out of bounds.
    let badDd = peGetDataDirectory(peImg, 0x1_0000_0000i64)
    if (badDd.valid) {
        let _ = vmemRelease(mem, 8192u64)
        return 9i32
    }

    // --- Mach-O 64 test ---
    let moBase = mem
    rawMemZero(moBase, 288u64)
    rawWriteU32(moBase, MACHO_MH_MAGIC_64)
    rawWriteU32(moBase + 16u64, 1u32)   // ncmds = 1
    rawWriteU32(moBase + 20u64, 152u32) // sizeofcmds = 72 + 80
    rawWriteU32(moBase + 32u64, MACHO_LC_SEGMENT_64)
    rawWriteU32(moBase + 36u64, 152u32) // cmdsize = 72 + 80
    // segname "__DATA_CONST"
    rawWriteU64(moBase + 40u64, 0x435f415441445f5fu64)
    rawWriteU64(moBase + 48u64, 0x0000000054534e4fu64)
    rawWriteU64(moBase + 56u64, 0x4000u64) // vmaddr
    rawWriteU64(moBase + 64u64, 0x1000u64) // vmsize
    rawWriteU32(moBase + 92u64, 3u32)      // initprot
    rawWriteU32(moBase + 96u64, 1u32)      // nsects = 1
    // section "__cjmetaheader" with corrupt addr=8 (outside __DATA_CONST [0x4000, 0x5000))
    rawWriteU64(moBase + 104u64, 0x6174656d6a635f5fu64)
    rawWriteU64(moBase + 112u64, 0x0000726564616568u64)
    rawWriteU64(moBase + 136u64, 8u64)     // section_64.addr = 8 (unmapped!)
    rawWriteU64(moBase + 144u64, 336u64)   // section_64.size = 336
    let moMap = MachoMapping.make(moBase, 288u64, 0i64)
    if (machoFindCjMetadataHeader(moMap) != 0u64) {
        let _ = vmemRelease(mem, 8192u64)
        return 10i32
    }

    // Two non-contiguous LC_SEGMENT_64 segments covering only endpoints [0x4000, 0x4100)
    // and [0x4120, 0x4200) with a 32-byte gap: endpoints pass machoContainsAddr,
    // but machoContainsRange and machoFindCjMetadataHeader MUST reject the gap.
    rawMemZero(moBase, 384u64)
    rawWriteU32(moBase, MACHO_MH_MAGIC_64)
    rawWriteU32(moBase + 16u64, 2u32)   // ncmds = 2
    rawWriteU32(moBase + 20u64, 224u32) // sizeofcmds = (72 + 80) + 72
    // Segment 0: __DATA_CONST [0x4000, 0x4100) with section __cjmetaheader [0x4000, 0x4150)
    rawWriteU32(moBase + 32u64, MACHO_LC_SEGMENT_64)
    rawWriteU32(moBase + 36u64, 152u32)
    rawWriteU64(moBase + 40u64, 0x435f415441445f5fu64)
    rawWriteU64(moBase + 48u64, 0x0000000054534e4fu64)
    rawWriteU64(moBase + 56u64, 0x4000u64)
    rawWriteU64(moBase + 64u64, 0x100u64)
    rawWriteU32(moBase + 92u64, 3u32)
    rawWriteU32(moBase + 96u64, 1u32)
    rawWriteU64(moBase + 104u64, 0x6174656d6a635f5fu64)
    rawWriteU64(moBase + 112u64, 0x0000726564616568u64)
    rawWriteU64(moBase + 136u64, 0x4000u64)
    rawWriteU64(moBase + 144u64, CJ_HDR_SIZE_V2)
    // Segment 1 at offset 184: [0x4120, 0x4200)
    rawWriteU32(moBase + 184u64, MACHO_LC_SEGMENT_64)
    rawWriteU32(moBase + 188u64, 72u32)
    rawWriteU64(moBase + 208u64, 0x4120u64)
    rawWriteU64(moBase + 216u64, 0xE0u64)
    rawWriteU32(moBase + 244u64, 3u32)
    let gapMap = MachoMapping.make(moBase, 384u64, 0i64)
    if (!machoContainsAddr(gapMap, 0x4000u64) || !machoContainsAddr(gapMap, 0x4000u64 + CJ_HDR_SIZE_V2 - 1u64)) {
        let _ = vmemRelease(mem, 8192u64)
        return 11i32
    }
    if (machoContainsRange(gapMap, 0x4000u64, CJ_HDR_SIZE_V2) || machoFindCjMetadataHeader(gapMap) != 0u64) {
        let _ = vmemRelease(mem, 8192u64)
        return 12i32
    }

    // --- strPoolDecode ULEB & appendDictSegment cap bounds ---
    let dict = mem + 512u64
    rawMemZero(dict, 256u64)
    rawWriteU32(dict, 1u32)            // total = 1 entry
    rawWriteU32(dict + 4u64, 16u32)    // sub[1] offset = 16
    rawWriteU8(dict + 16u64, 120u8)    // "x\0"
    rawWriteU8(dict + 17u64, 0u8)
    let outBuf = mem + 768u64
    let outPtr = unsafe { CPointer<UInt8>() + Int64(outBuf) }

    // Truncated trailing continuation byte [0x81, 0x00] must return FD_DECODE_MALFORMED_ULEB.
    let sTrunc = mem + 1024u64
    rawWriteU8(sTrunc, 0x81u8)
    rawWriteU8(sTrunc + 1u64, 0x00u8)
    if (strPoolDecode(sTrunc, dict, outPtr, 16).status != FD_DECODE_MALFORMED_ULEB) {
        let _ = vmemRelease(mem, 8192u64)
        return 13i32
    }
    // 10th-byte overflow [0x81, 0x80*8, 0x02, 0x00] (2^64 + 1) must NOT alias index 1.
    let sOvf = mem + 1088u64
    rawWriteU8(sOvf, 0x81u8)
    var k = 1u64
    while (k <= 8u64) {
        rawWriteU8(sOvf + k, 0x80u8)
        k += 1u64
    }
    rawWriteU8(sOvf + 9u64, 0x02u8)
    rawWriteU8(sOvf + 10u64, 0x00u8)
    if (strPoolDecode(sOvf, dict, outPtr, 16).status != FD_DECODE_MALFORMED_ULEB) {
        let _ = vmemRelease(mem, 8192u64)
        return 14i32
    }
    // appendDictSegment with cap = Int64.Min and null out must not wrap cap-1 or fault.
    let sOk = mem + 1152u64
    rawWriteU8(sOk, 0x01u8)
    rawWriteU8(sOk + 1u64, 0x00u8)
    let rMinCap = strPoolDecode(sOk, dict, CPointer<UInt8>(), -9223372036854775807i64 - 1i64)
    if (rMinCap.status != FD_DECODE_OK || rMinCap.len != 1) {
        let _ = vmemRelease(mem, 8192u64)
        return 15i32
    }

    let _ = vmemRelease(mem, 8192u64)
    return 0i32
}

// Both callers saw an empty registry slot. Delay publication of one private
// mapping until the other has won, then probe both ends of the losing slab.
@C
func pkgInitCoordinatorRace(): Int32 {
    let reg = loaderRegistry()
    if (reg == 0u64 || piCoordinatorPeek() != 0u64) { return 1i32 }
    let loser = anonMap(PI_COORD_BYTES)
    if (loser == 0u64 || sysMprotect(loser, pageRound(PI_COORD_BYTES), VMEM_PROT_RW).isErr()) {
        return 2i32
    }
    let winner = piCoordinator()
    if (winner == 0u64 || winner == loser) { return 3i32 }
    let slot = timU64Ptr(reg + REG_OFF_PKG_INIT)
    if (piInitAndPublishCoordinator(slot, loser) != winner || piCoordinatorPeek() != winner) { return 4i32 }
    let last = loser + pageRound(PI_COORD_BYTES) - 4096u64
    if (!sysMprotect(loser, 4096u64, VMEM_PROT_RW).isErr() ||
        !sysMprotect(last, 4096u64, VMEM_PROT_RW).isErr()) { return 5i32 }
    if (rawReadU64(winner + PI_HDR_NEXT_TOKEN) != 1u64 ||
        rawReadU64(winner + PI_HDR_UNITS_ADDR) != winner + PI_HDR_BYTES) { return 6i32 }
    return 0i32
}

// Resolve a pointer to the enclosing shell before returning the field type.
// The child must remain private if the enclosing layout subsequently fails.
@C
func recursiveLayoutField(_: UInt64, args: UInt64, _: UInt64): UInt64 {
    let parent = rawReadU64(args + 8u64)
    let child = rawReadU64(args + 16u64)
    let shell = loaderGetOrCreateTypeInfo(parent, 1u32, args)
    if (shell == 0u64) { return 0u64 }
    rawWriteU64(args + 24u64, shell)
    let ptr = loaderGetOrCreateTypeInfo(child, 1u32, args + 24u64)
    rawWriteU64(args + 32u64, ptr)
    return rawReadU64(args)
}

@C
func failedLayoutPublication(): Int32 {
    let mgr = timManager()
    let page = vmemCommitAnon(4096u64)
    if (mgr == 0u64 || page == 0u64) { return 1i32 }
    let tt = page
    let child = page + 128u64
    let field = page + 256u64
    let args = page + 384u64
    let name = page + 512u64
    let fns = page + 640u64
    rawWriteU8(name, b'T')
    rawWriteU64(tt + TT_OFF_NAME, name)
    rawWriteU64(child + TT_OFF_NAME, name)
    rawWriteU64(field + TI_OFF_NAME, name)
    rawWriteU8(child + OM_TT_OFF_TYPE, XM_KIND_CPOINTER)
    rawWriteU8(field + TI_OFF_TYPE, 255u8) // tiTypeSize returns TL_ERR | 255
    rawWriteU8(field + TI_OFF_ALIGN, 8u8)
    rawWriteU64(args, field)
    rawWriteU64(args + 8u64, tt)
    rawWriteU64(args + 16u64, child)
    let before = rawReadU64(mgr + TIM_OFF_DESC_COUNT)
    let catalog = rawReadU64(mgr + TIM_OFF_TI_COUNT)
    rawWriteU8(tt + OM_TT_OFF_TYPE, TL_KIND_TUPLE)
    if (loaderGetOrCreateTypeInfo(tt, 1u32, args) != 0u64) { return 2i32 }

    rawWriteU8(tt + OM_TT_OFF_TYPE, TL_KIND_STRUCT)
    timWriteU16LE(tt + TT_OFF_FIELD_NUM, 1u16)
    timWriteU16LE(tt + TT_OFF_TYPE_ARGS_NUM, 1u16)
    rawWriteU64(tt + TT_OFF_FIELD_FNS, fns)
    let fn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = recursiveLayoutField
    rawWriteU64(fns, UInt64(CPointer<Unit>(fn).toUIntNative()))
    if (loaderGetOrCreateTypeInfo(tt, 1u32, args) != 0u64) { return 3i32 }
    let shell = rawReadU64(args + 24u64)
    let ptr = rawReadU64(args + 32u64)
    if (shell == 0u64 || ptr == 0u64 || timTiUuid(shell) != 0u32 || timTiUuid(ptr) != 0u32) { return 4i32 }
    if (timAcquire(mgr + TIM_OFF_BUILD_OWNER) != 0u64 || rawReadU64(mgr + TIM_OFF_DESC_COUNT) != before ||
        rawReadU64(mgr + TIM_OFF_TI_COUNT) != catalog) { return 5i32 }

    // Retry the same key after correcting the metadata. Neither cache should
    // return the failed shell, and both members of the new graph must be ready.
    rawWriteU8(field + TI_OFF_TYPE, 12u8)
    rawWriteU32(field + TI_OFF_INSTANCE_SIZE, 8u32)
    let ready = loaderGetOrCreateTypeInfo(tt, 1u32, args)
    let newPtr = rawReadU64(args + 32u64)
    if (ready == 0u64 || ready == shell || newPtr == 0u64 || newPtr == ptr ||
        timTiUuid(ready) == 0u32 || timTiUuid(newPtr) == 0u32 ||
        rawReadU32(ready + TI_OFF_INSTANCE_SIZE) != 8u32 ||
        loaderGetOrCreateTypeInfo(tt, 1u32, args) != ready) { return 6i32 }
    return 0i32
}

@C
func layoutRangeErrors(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    let ti = page
    let state = page + 128u64
    let ref = page + 256u64
    let fields = page + 512u64
    rawWriteU64(ti + TI_OFF_FIELDS, fields)
    rawWriteU64(ti + TI_OFF_FIELD_OFFSETS, page + 1024u64)
    rawWriteU8(ref + TI_OFF_TYPE, TL_KIND_REF)
    rawWriteU32(state + TL_STATE_OFF_OFFSET, 0xFFFF_FFF8u32)
    if (tiLayoutAdd(state, ti, 0u32, ref) != TL_ERR_RANGE) { return 2i32 }
    rawWriteU32(state + TL_STATE_OFF_OFFSET, 0xFFFF_FFF9u32)
    rawWriteU32(state + TL_STATE_OFF_ALIGN, 8u32)
    if (tiLayoutFinish(state, ti, 0u32) != TL_ERR_RANGE) { return 3i32 }
    rawWriteU32(ti + TI_OFF_INSTANCE_SIZE, 0xFFFF_FFFFu32)
    if (tiGcTibSlots(ti) != 0x2000_0000u32) { return 4i32 }

    // Both bitmap encodings must reject a reference past the last slot
    // without attaching a partially initialized bitmap to the TypeInfo.
    rawWriteU8(ti + TI_OFF_FLAG, OM_FLAG_HAS_REF_FIELD)
    rawWriteU32(ti + TI_OFF_INSTANCE_SIZE, 0u32)
    timWriteU16LE(ti + TI_OFF_FIELD_NUM, 1u16)
    rawWriteU64(fields, ref)
    if (timCalculateGcTib(ti) || rawReadU64(ti + TI_OFF_GCTIB) != 0u64) { return 5i32 }
    rawWriteU32(ti + TI_OFF_INSTANCE_SIZE, 512u32)
    timWriteU16LE(ti + TI_OFF_FIELD_NUM, 65u16)
    var i = 1u64
    while (i < 65u64) {
        rawWriteU64(fields + i * 8u64, ref)
        i += 1u64
    }
    if (timCalculateGcTib(ti) || rawReadU64(ti + TI_OFF_GCTIB) != 0u64) { return 6i32 }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}

// Regression test: loaderGetEnumTag on ENUM_KIND2 must zero-extend the 1-byte
// tag (UInt8 -> Int32) rather than sign-extending via Int8, so tags >= 128
// (e.g. 128, 200, 255) remain positive and resolve their EnumCtorInfo entry.
@C
func enumKind2TagUnsigned(): Int32 {
    let page = vmemCommitAnon(16384u64)
    if (page == 0u64) { return 1i32 }

    let parentTi = page + 0x100u64
    let ei = page + 0x200u64
    let fakeObj = page + 0x300u64
    let ctors = page + 0x1000u64 // 256 * ENUM_CTOR_INFO_BYTES (16) = 4096 bytes

    // Non-TEMP_ENUM (META_KIND_ENUM == 23) with ENUM_KIND2 | PARSED and 256 ctors.
    rawWriteU8(parentTi + TI_OFF_TYPE, 23u8)
    rawWriteU64(parentTi + TI_OFF_REFLECT, ei)
    rawWriteU64(parentTi + TI_OFF_FIELDS, 0u64)

    rawWriteU64(ei + EI_OFF_CTORS, ctors - (ei + EI_OFF_CTORS))
    rawWriteU32(ei + EI_OFF_MODIFIER, XM_MODIFIER_ENUM_KIND2 | EI_MODIFIER_PARSED)
    rawWriteU32(ei + EI_OFF_CTOR_CNT, 256u32)

    rawWriteU64(fakeObj, parentTi)

    // Non-zero upper bytes detect any accidental 32-bit read on the KIND2 arm.
    var tags = VArray<UInt8, $6>(repeat: 0u8)
    tags[0] = 0u8
    tags[1] = 1u8
    tags[2] = 127u8
    tags[3] = 128u8
    tags[4] = 200u8
    tags[5] = 255u8
    var i: Int64 = 0
    while (i < 6) {
        let t = tags[i]
        rawWriteU32(fakeObj + 8u64, 0x5A3C_9100u32 | UInt32(t))
        if (loaderGetEnumTag(fakeObj, parentTi) != Int32(t)) {
            let _ = vmemRelease(page, 16384u64)
            return Int32(2 + i)
        }
        let expectedCtor = ctors + UInt64(t) * ENUM_CTOR_INFO_BYTES
        if (loaderGetEnumConstructorInfoFromAny(fakeObj) != expectedCtor) {
            let _ = vmemRelease(page, 16384u64)
            return Int32(10 + i)
        }
        i += 1
    }

    // Non-KIND2 enum must still read the full 32-bit tag.
    rawWriteU32(ei + EI_OFF_MODIFIER, FI_MODIFIER_ENUM_KIND1 | EI_MODIFIER_PARSED)
    rawWriteU32(fakeObj + 8u64, 0x0000_0180u32)
    if (loaderGetEnumTag(fakeObj, parentTi) != 384i32) {
        let _ = vmemRelease(page, 16384u64)
        return 20i32
    }

    let _ = vmemRelease(page, 16384u64)
    return 0i32
}

var g_tupleHookBase: UInt64 = 0u64
var g_tupleHookSlot: UInt64 = 0u64
var g_tupleHookCalls: UInt64 = 0u64

@C
func tupleOopLoadHook(baseObj: UInt64, slotAddr: UInt64, _: UInt64): UInt64 {
    g_tupleHookBase = baseObj
    g_tupleHookSlot = slotAddr
    g_tupleHookCalls += 1u64
    return rawReadU64(slotAddr)
}

// Regression test: loaderIsTupleTypeOf must guard null metadata tables,
// thread the real enclosing `baseObj` to LOADER_HOOK_OOP_LOAD across nested tuples,
// and permit Func-typed tuple fields against interface targets such as std.core:Any.
@C
func loaderIsTupleTypeOfNullGuards(): Int32 {
    let page = vmemCommitAnon(8192u64)
    if (page == 0u64) { return 1i32 }

    // 1. Null metadata table guards must return false cleanly.
    let badTi = page + 0x100u64
    let tgtTi = page + 0x180u64
    let obj = page + 0x200u64
    rawWriteU8(badTi + TI_OFF_TYPE, UInt8(TI_KIND_TUPLE))
    timWriteU16LE(badTi + TI_OFF_FIELD_NUM, 1u16)
    rawWriteU8(tgtTi + TI_OFF_TYPE, UInt8(TI_KIND_TUPLE))
    timWriteU16LE(tgtTi + TI_OFF_FIELD_NUM, 1u16)
    rawWriteU64(obj, badTi)
    if (loaderIsTupleTypeOf(obj, 0u64, tgtTi)) {
        let _ = vmemRelease(page, 8192u64)
        return 2i32
    }

    // 2. Nested tuple: boxed outer tuple ((Func,),) checked against ((Any,),).
    // Verify LOADER_HOOK_OOP_LOAD receives baseObj == outerObj (not outerObj + off)
    // and Func matches std.core:Any interface target.
    let anyName = page + 0x300u64
    var anyChars: VArray<UInt8, $13> = [
        115u8, 116u8, 100u8, 46u8, 99u8, 111u8, 114u8, 101u8, 58u8, 65u8, 110u8, 121u8, 0u8
    ]
    var i = 0u64
    while (i < 13u64) {
        rawWriteU8(anyName + i, anyChars[Int64(i)])
        i += 1u64
    }
    let anyTi = page + 0x380u64
    rawWriteU8(anyTi + TI_OFF_TYPE, 0x81u8) // TI_KIND_INTERFACE (-127i8)
    rawWriteU64(anyTi + TI_OFF_NAME, anyName)

    let funcTi = page + 0x400u64
    rawWriteU8(funcTi + TI_OFF_TYPE, 0x83u8) // TI_KIND_FUNC (-125i8)

    let innerSrcTi = page + 0x480u64
    let innerSrcFields = page + 0x500u64
    let innerSrcOffs = page + 0x520u64
    rawWriteU8(innerSrcTi + TI_OFF_TYPE, UInt8(TI_KIND_TUPLE))
    timWriteU16LE(innerSrcTi + TI_OFF_FIELD_NUM, 1u16)
    rawWriteU64(innerSrcTi + TI_OFF_FIELDS, innerSrcFields)
    rawWriteU64(innerSrcTi + TI_OFF_FIELD_OFFSETS, innerSrcOffs)
    rawWriteU64(innerSrcFields, funcTi)
    rawWriteU32(innerSrcOffs, 8u32)

    let innerTgtTi = page + 0x580u64
    let innerTgtFields = page + 0x600u64
    rawWriteU8(innerTgtTi + TI_OFF_TYPE, UInt8(TI_KIND_TUPLE))
    timWriteU16LE(innerTgtTi + TI_OFF_FIELD_NUM, 1u16)
    rawWriteU64(innerTgtTi + TI_OFF_FIELDS, innerTgtFields)
    rawWriteU64(innerTgtFields, anyTi)

    let outerSrcTi = page + 0x680u64
    let outerSrcFields = page + 0x700u64
    let outerSrcOffs = page + 0x720u64
    rawWriteU8(outerSrcTi + TI_OFF_TYPE, UInt8(TI_KIND_TUPLE))
    timWriteU16LE(outerSrcTi + TI_OFF_FIELD_NUM, 1u16)
    rawWriteU64(outerSrcTi + TI_OFF_FIELDS, outerSrcFields)
    rawWriteU64(outerSrcTi + TI_OFF_FIELD_OFFSETS, outerSrcOffs)
    rawWriteU64(outerSrcFields, innerSrcTi)
    rawWriteU32(outerSrcOffs, 16u32)

    let outerTgtTi = page + 0x780u64
    let outerTgtFields = page + 0x800u64
    rawWriteU8(outerTgtTi + TI_OFF_TYPE, UInt8(TI_KIND_TUPLE))
    timWriteU16LE(outerTgtTi + TI_OFF_FIELD_NUM, 1u16)
    rawWriteU64(outerTgtTi + TI_OFF_FIELDS, outerTgtFields)
    rawWriteU64(outerTgtFields, innerTgtTi)

    let funcObj = page + 0x900u64
    rawWriteU64(funcObj, funcTi)

    // Boxed outer tuple: header(8) + outerOff(16) + innerOff(8) = +32 bytes from outerObj.
    let outerObj = page + 0xA00u64
    rawWriteU64(outerObj, outerSrcTi)
    let expectedSlot = outerObj + 8u64 + 16u64 + 8u64
    rawWriteU64(expectedSlot, funcObj)

    g_tupleHookBase = 0u64
    g_tupleHookSlot = 0u64
    g_tupleHookCalls = 0u64
    let hookFn: CFunc<(UInt64, UInt64, UInt64) -> UInt64> = tupleOopLoadHook
    let prevHook = loaderSetRuntimeHook(LOADER_HOOK_OOP_LOAD, UInt64(CPointer<Unit>(hookFn).toUIntNative()))
    let ok = loaderIsTupleTypeOf(outerObj, 0u64, outerTgtTi)
    let _ = loaderSetRuntimeHook(LOADER_HOOK_OOP_LOAD, prevHook)

    if (!ok) {
        let _ = vmemRelease(page, 8192u64)
        return 3i32
    }
    if (g_tupleHookCalls != 1u64 || g_tupleHookBase != outerObj || g_tupleHookSlot != expectedSlot) {
        let _ = vmemRelease(page, 8192u64)
        return 4i32
    }

    // Null field entry inside non-null fields array must also return false cleanly.
    rawWriteU64(innerSrcFields, 0u64)
    if (loaderIsTupleTypeOf(outerObj, 0u64, outerTgtTi)) {
        let _ = vmemRelease(page, 8192u64)
        return 5i32
    }

    let _ = vmemRelease(page, 8192u64)
    return 0i32
}

// Regression test: a failed name copy must fail the registration and
// leave the symbol table untouched, never publish a NULL name.
@C
func loaderSymbolNameAllocFailure(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    rawWriteU64(page, 0x6D7973u64) // "sym"
    let handle = 0x7777_0001u64
    let cat = dynCatalog()
    let reg = loaderRegistry()
    if (cat == 0u64 || reg == 0u64) { return 2i32 }
    let count = rawReadU64(cat + DYN_HDR_SYM_COUNT)
    // Use up the arena chunk, then forbid new mappings (prlimit64 = 302, RLIMIT_AS = 9).
    let pos = rawReadU64(reg + REG_OFF_ARENA_POS)
    rawWriteU64(reg + REG_OFF_ARENA_POS, rawReadU64(reg + REG_OFF_ARENA_END))
    let old = page + 256u64
    let none = page + 512u64
    if (sysSyscall4(302i64, 0i64, 9i64, 0i64, Int64(old)).isErr()) { return 3i32 }
    rawWriteU64(none, 4096u64)
    rawWriteU64(none + 8u64, rawReadU64(old + 8u64))
    if (sysSyscall4(302i64, 0i64, 9i64, Int64(none), 0i64).isErr()) { return 4i32 }
    let failed = loaderRegisterLibrarySymbol(handle, page, 0x1234u64)
    let _ = sysSyscall4(302i64, 0i64, 9i64, Int64(old), 0i64)
    if (failed != 0u64) { return 5i32 }
    if (rawReadU64(cat + DYN_HDR_SYM_COUNT) != count) { return 6i32 }
    rawWriteU64(reg + REG_OFF_ARENA_POS, pos)
    // The table still works, and updating an entry allocates no second name.
    if (loaderRegisterLibrarySymbol(handle, page, 0x1234u64) != 1u64) { return 7i32 }
    let entry = rawReadU64(cat + DYN_HDR_SYMS) + count * DYN_SYM_BYTES
    if (rawReadU64(cat + DYN_HDR_SYM_COUNT) != count + 1u64 || rawReadU64(entry + DYN_S_HANDLE) != handle ||
        !omCStrEquals(rawReadU64(entry + DYN_S_NAME), page)) { return 8i32 }
    let used = rawReadU64(reg + REG_OFF_ARENA_POS)
    if (loaderRegisterLibrarySymbol(handle, page, 0x5678u64) != 1u64 || rawReadU64(entry + DYN_S_ADDR) != 0x5678u64 ||
        rawReadU64(reg + REG_OFF_ARENA_POS) != used) { return 9i32 }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}

var g_pendOrder: UInt64 = 0u64
var g_pendVictim: UInt64 = 0u64
var g_pendUnloadStarted: UInt32 = 0u32
var g_pendUnloadDone: UInt32 = 0u32
var g_pendDoneDuringInit: UInt32 = 0u32
var g_pendThread: UInt64 = 0u64

@C
func pendUnloadVictim(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_pendOrder = g_pendOrder * 10u64 + 1u64
    let _ = loaderLibraryUnLoad(g_pendVictim)
    return 0u64
}

@C
func pendPlain(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_pendOrder = g_pendOrder * 10u64 + 2u64
    return 0u64
}

@C
func pendUnloadThread(hdr: UInt64): UInt64 {
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_pendUnloadStarted) }, 1u32)
    let ok = loaderLibraryUnLoad(hdr)
    atomicStoreReleaseU32(unsafe { CPointer<UInt32>(inout g_pendUnloadDone) }, 1u32)
    return ok
}

@C
func pendRacingInit(_: UInt64, _: UInt64, _: UInt64): UInt64 {
    g_pendOrder = g_pendOrder * 10u64 + 3u64
    if (unsafe { pthread_create(CPointer<UInt64>(inout g_pendThread), 0u64, pendUnloadThread, g_pendVictim) } != 0i32) {
        g_pendDoneDuringInit = 2u32
        return 0u64
    }
    while (atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_pendUnloadStarted) }) == 0u32) {
        let _ = sysSchedYield()
    }
    var i = 0
    while (i < 20000) {
        let _ = sysSchedYield()
        i++
    }
    g_pendDoneDuringInit = atomicLoadAcquireU32(unsafe { CPointer<UInt32>(inout g_pendUnloadDone) })
    return 0u64
}

func initPendingTestImage(hdr: UInt64, first: CFunc<(UInt64, UInt64, UInt64) -> UInt64>, second: CFunc<(UInt64, UInt64, UInt64) -> UInt64>): Unit {
    rawWriteU32(hdr + CJ_HDR_OFF_MAGIC, CJ_METADATA_MAGIC)
    rawWriteU32(hdr + CJ_HDR_OFF_VERSION, CJ_METADATA_VERSION_V2)
    let range = hdr + CJ_HDR_OFF_TABLES + UInt64(CJ_TABLE_GLOBAL_INIT_FUNC) * CJ_TABLE_RANGE_BYTES
    rawWriteU64(range, hdr + 1024u64)
    rawWriteU64(range + 8u64, hdr + 1040u64)
    rawWriteU64(hdr + 1024u64, UInt64(CPointer<Unit>(first).toUIntNative()))
    rawWriteU64(hdr + 1032u64, UInt64(CPointer<Unit>(second).toUIntNative()))
}

// Regression test: the pending-init drain must not use the header of an
// image that was unloaded, must let initializers call the loader, and must keep an image
// registered until its running initializers return.
@C
func loaderPendingInitUnloadSafety(): Int32 {
    let page = vmemCommitAnon(8192u64)
    if (page == 0u64) { return 1i32 }
    let hdr1 = page
    let hdr2 = page + 4096u64

    // An initializer of image 1 unloads image 2, which is queued but has not run.
    initPendingTestImage(hdr1, pendUnloadVictim, pendPlain)
    initPendingTestImage(hdr2, pendPlain, pendPlain)
    g_pendVictim = hdr2
    if (loaderLibraryOnLoad(hdr1, 0u32) == 0u64 || loaderLibraryOnLoad(hdr2, 0u32) == 0u64) { return 2i32 }
    let _ = loaderRunPendingInitializers(0u64)
    if (g_pendOrder != 12u64) { return 3i32 }
    if (loaderImageSlot(hdr2) != 0u64 || loaderImageSlot(hdr1) == 0u64) { return 4i32 }
    if (loaderLibraryUnLoad(hdr1) != 1u64) { return 5i32 }

    // An initializer unloads its own image: no deadlock, and the walk stops.
    g_pendOrder = 0u64
    g_pendVictim = hdr1
    if (loaderLibraryOnLoad(hdr1, 0u32) == 0u64) { return 6i32 }
    let _ = loaderRunPendingInitializers(0u64)
    if (g_pendOrder != 1u64 || loaderImageSlot(hdr1) != 0u64) { return 7i32 }

    // Another thread's unload waits for both initializers, then succeeds.
    g_pendOrder = 0u64
    g_pendVictim = hdr2
    initPendingTestImage(hdr2, pendRacingInit, pendPlain)
    if (loaderLibraryOnLoad(hdr2, 0u32) == 0u64) { return 8i32 }
    let _ = loaderRunPendingInitializers(0u64)
    if (g_pendDoneDuringInit != 0u32 || g_pendOrder != 32u64) { return 9i32 }
    var unloaded = 0u64
    if (unsafe { pthread_join(g_pendThread, CPointer<UInt64>(inout unloaded)) } != 0i32 || unloaded != 1u64) { return 10i32 }
    if (loaderImageSlot(hdr2) != 0u64) { return 11i32 }

    // Nothing is left pending or claimed: the image can be loaded and initialized again.
    g_pendOrder = 0u64
    initPendingTestImage(hdr2, pendPlain, pendPlain)
    if (loaderLibraryOnLoad(hdr2, 0u32) == 0u64) { return 12i32 }
    let _ = loaderRunPendingInitializers(0u64)
    let _ = loaderRunPendingInitializers(0u64)
    if (g_pendOrder != 22u64 || loaderLibraryUnLoad(hdr2) != 1u64) { return 13i32 }
    let _ = vmemRelease(page, 8192u64)
    return 0i32
}

// A failed name copy must fail the library binding and leave the table untouched. An entry
// with a NULL name owns the handle but looks like a free slot to the next binding.
@C
func libraryNameAllocFailure(): Int32 {
    let page = vmemCommitAnon(4096u64)
    if (page == 0u64) { return 1i32 }
    rawWriteU64(page, 0x6F732E61u64) // "a.so"
    let handle = 0x7777_0002u64
    let cat = dynCatalog()
    let reg = loaderRegistry()
    if (cat == 0u64 || reg == 0u64) { return 2i32 }
    let count = rawReadU64(cat + DYN_HDR_LIB_COUNT)
    // Use up the arena chunk, then forbid new mappings (prlimit64 = 302, RLIMIT_AS = 9).
    let pos = rawReadU64(reg + REG_OFF_ARENA_POS)
    rawWriteU64(reg + REG_OFF_ARENA_POS, rawReadU64(reg + REG_OFF_ARENA_END))
    let old = page + 256u64
    let none = page + 512u64
    if (sysSyscall4(302i64, 0i64, 9i64, 0i64, Int64(old)).isErr()) { return 3i32 }
    rawWriteU64(none, 4096u64)
    rawWriteU64(none + 8u64, rawReadU64(old + 8u64))
    if (sysSyscall4(302i64, 0i64, 9i64, Int64(none), 0i64).isErr()) { return 4i32 }
    let failed = loaderBindLibraryImage(page, handle, 0u64)
    let _ = sysSyscall4(302i64, 0i64, 9i64, Int64(old), 0i64)
    if (failed != 0u64) { return 5i32 }
    if (rawReadU64(cat + DYN_HDR_LIB_COUNT) != count) { return 6i32 }
    rawWriteU64(reg + REG_OFF_ARENA_POS, pos)
    // The table still works once memory is available.
    let entry = loaderBindLibraryImage(page, handle, 0u64)
    if (entry == 0u64 || rawReadU64(cat + DYN_HDR_LIB_COUNT) != count + 1u64 ||
        rawReadU64(entry + DYN_L_HANDLE) != handle ||
        !omCStrEquals(rawReadU64(entry + DYN_L_BASE_NAME), page)) { return 7i32 }
    let _ = vmemRelease(page, 4096u64)
    return 0i32
}
