package rt_loader

import rt_mem.{rawReadU8, rawReadU32, rawReadU64, rawWriteU8, rawWriteU32, rawWriteU64, rawMemZero, futexMutexLock, futexMutexUnlock, atomicLoadAcquireU32, atomicFetchAddU32, atomicStoreReleaseU32, atomicLoadAcquireU64, atomicStoreReleaseU64, cpuPause}
import rt_sys.{vmemCommitAnon, vmemRelease, sysSchedYield, osAddrWakeAll32}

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
    let _ = vmemRelease(page, 4096u64)
    if (outer != sentinelOuter || g_rawArrOuterSeen != rawArrTi) {
        return 4i32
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
